import Foundation
import HollerKit
import os

private let log = Logger(subsystem: "com.cortex.ivi", category: "TTS")

private let ttsLogDateFormatter: DateFormatter = {
    let df = DateFormatter()
    df.dateFormat = "HH:mm:ss.SSS"
    return df
}()

private func ttsLog(_ message: String) {
    let line = "[TTS \(ttsLogDateFormatter.string(from: Date()))] \(message)\n"
    guard let data = line.data(using: .utf8) else { return }
    let logDir = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Logs/ivi")
    let logFile = logDir.appendingPathComponent("swift.log")
    if let fp = fopen(logFile.path, "a") {
        fwrite((data as NSData).bytes, 1, data.count, fp)
        fclose(fp)
    }
}

/// Manages the TTS pipeline: preloads HollerKit model on demand,
/// creates a SpeechSession per LLM turn, and pipes audio to TTSPlayer.
@MainActor
final class TTSService: ObservableObject {
    static let shared = TTSService()

    @Published var isSpeaking = false

    private enum ModelState {
        case unloaded
        case loading(Task<HollerModel, Error>)
        case loaded(HollerModel)
    }

    private var modelState: ModelState = .unloaded
    private var currentSession: SpeechSession?
    private var audioConsumerTask: Task<Void, Never>?
    private var pendingTokens: [String] = []
    private var isCancelled = false
    private var flushRequested = false
    private var idleTimer: DispatchSourceTimer?
    private var debugSentences: [String] = []

    private let idleTimeout: TimeInterval = 60
    private let voice = "kit"
    private var modelRepo: String { ModelManager.ttsDir.resolvingSymlinksInPath().path }

    // Pre-compiled regexes for preprocess() — avoids recompilation per token
    private static let rxCitation = try! NSRegularExpression(pattern: "\\n\\s*(Sources|References)\\s*:.*", options: .caseInsensitive)
    private static let rxIvi = try! NSRegularExpression(pattern: "\\bivi\\b", options: .caseInsensitive)
    private static let rxBold = try! NSRegularExpression(pattern: "\\*\\*(.+?)\\*\\*")
    private static let rxItalic = try! NSRegularExpression(pattern: "(?<!\\*)\\*(?!\\*)(.+?)(?<!\\*)\\*(?!\\*)")
    private static let rxUnderline = try! NSRegularExpression(pattern: "__(.+?)__")
    private static let rxCode = try! NSRegularExpression(pattern: "`([^`]+)`")
    private static let rxLink = try! NSRegularExpression(pattern: "\\[([^\\]]+)\\]\\([^)]+\\)")
    private static let rxUrl = try! NSRegularExpression(pattern: "https?://\\S+")
    private static let rxListMarker = try! NSRegularExpression(pattern: "(?:^|\\n)\\s*[-*]\\s+", options: .anchorsMatchLines)
    private static let rxVerticalWs = try! NSRegularExpression(pattern: "[\\t\\n\\r]+")
    private static let rxMultiSpace = try! NSRegularExpression(pattern: "  +")

    private init() {
        TTSPlayer.shared.onRouteChange = { [weak self] in
            Task { @MainActor in self?.cancel() }
        }
    }

    // MARK: - Model Lifecycle

    /// Warm up the model in the background. Call early (e.g. hotkey press)
    /// so the model is ready by the time LLM tokens arrive.
    /// Safe to call multiple times — no-ops if already loaded or loading.
    func preload() {
        switch modelState {
        case .loaded, .loading:
            return
        case .unloaded:
            break
        }
        ttsLog("Preloading model: \(modelRepo)")
        let repo = modelRepo
        modelState = .loading(Task.detached {
            let model = try await HollerModel.load(repo: repo)
            await MainActor.run { ttsLog("Model loaded") }
            return model
        })
    }

    private func ensureModel() async throws -> HollerModel {
        switch modelState {
        case .loaded(let model):
            return model
        case .loading(let task):
            let model = try await task.value
            modelState = .loaded(model)
            return model
        case .unloaded:
            ttsLog("Model not preloaded — loading on hot path")
            let model = try await HollerModel.load(repo: modelRepo)
            modelState = .loaded(model)
            return model
        }
    }

    private func resetIdleTimer() {
        if idleTimer == nil {
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                self.unloadModel()
            }
            timer.resume()
            idleTimer = timer
        }
        idleTimer?.schedule(deadline: .now() + idleTimeout)
    }

    private func unloadModel() {
        guard case .loaded(let model) = modelState else { return }
        ttsLog("Unloading model (idle \(Int(idleTimeout))s)")
        modelState = .unloaded
        Task.detached {
            await model.unload()
        }
    }

    // MARK: - Public API

    /// Feed a streaming token from the LLM response.
    func feedToken(_ token: String) {
        resetIdleTimer()
        let cleaned = preprocess(token)

        if currentSession == nil && audioConsumerTask == nil {
            isCancelled = false
            isSpeaking = true
            ttsLog("Starting TTS session")
            audioConsumerTask = Task { [weak self] in
                await self?.runSession()
            }
        }

        if let session = currentSession {
            ttsLog("feed: \(cleaned.debugDescription)")
            session.feed(cleaned)
        } else {
            ttsLog("pending: \(cleaned.debugDescription)")
            pendingTokens.append(cleaned)
        }
    }

    /// Flush remaining text when LLM turn completes.
    func flush() {
        ttsLog("flush() — pending=\(pendingTokens.count) hasSession=\(currentSession != nil)")
        if let session = currentSession {
            if !pendingTokens.isEmpty {
                let remaining = pendingTokens.joined()
                ttsLog("flush pending: \(remaining.debugDescription)")
                pendingTokens.removeAll()
                session.feed(remaining)
            }
            Task { await session.finish() }
        } else {
            // Session still loading — signal runSession() to flush after draining
            flushRequested = true
            ttsLog("flush deferred — session not ready, \(pendingTokens.count) tokens waiting")
        }
    }

    /// Cancel everything — stop audio, discard buffered text.
    func cancel() {
        let wasActive = currentSession != nil || audioConsumerTask != nil
        isCancelled = true
        flushRequested = false
        currentSession?.cancel()
        currentSession = nil
        audioConsumerTask?.cancel()
        audioConsumerTask = nil
        pendingTokens.removeAll()
        debugSentences.removeAll()
        if wasActive {
            TTSPlayer.shared.stop()
            ttsLog("TTS cancelled (interrupted)")
        }
        isSpeaking = false
    }

    /// Reset state for a new turn.
    func reset() {
        cancel()
        isCancelled = false
    }

    // MARK: - Session

    private func runSession() async {
        do {
            let model = try await ensureModel()
            model.configuration.log = { [weak self] msg in
                if !msg.contains("[generate] raw chunk") { ttsLog("[Holler] \(msg)") }
                if msg.contains("[session] synthesize:") {
                    Task { @MainActor in self?.debugSentences.append(msg) }
                }
            }
            let session = model.makeSession(voice: voice)
            self.currentSession = session
            if !self.pendingTokens.isEmpty {
                let joined = self.pendingTokens.joined()
                ttsLog("draining \(self.pendingTokens.count) pending tokens: \(joined.debugDescription)")
                session.feed(joined)
                self.pendingTokens.removeAll()
            }
            if self.flushRequested {
                ttsLog("honoring deferred flush")
                self.flushRequested = false
                await session.finish()
            }

            var allSamples: [Float] = []

            for try await chunk in session.audio {
                if isCancelled { break }
                allSamples.append(contentsOf: chunk.samples)
                let data = chunk.samples.withUnsafeBufferPointer { buffer in
                    Data(bytes: buffer.baseAddress!, count: buffer.count * MemoryLayout<Float>.size)
                }
                TTSPlayer.shared.scheduleAudio(data)
            }

            if !isCancelled {
                TTSPlayer.shared.finishTurn()
            }

            if !allSamples.isEmpty {
                Self.saveDebugAudio(samples: allSamples, text: self.debugSentences.joined(separator: " | "))
                self.debugSentences.removeAll()
            }
        } catch {
            ttsLog("TTS session error: \(error)")
        }

        if self.currentSession != nil {
            self.isSpeaking = false
            self.currentSession = nil
            self.audioConsumerTask = nil
        }
    }

    // MARK: - Text Preprocessing

    private static func saveDebugAudio(samples: [Float], text: String) {
        let dir = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".ivi/tts-debug")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let ts = ISO8601DateFormatter().string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        let baseName = ts

        // WAV: 24kHz mono 16-bit PCM
        let int16Samples = samples.map { sample -> Int16 in
            let clamped = max(-1.0, min(1.0, sample))
            return Int16(clamped * 32767)
        }
        var wavData = Data()
        let dataSize = UInt32(int16Samples.count * 2)
        let fileSize = dataSize + 36
        wavData.append(contentsOf: "RIFF".utf8)
        wavData.append(contentsOf: withUnsafeBytes(of: fileSize.littleEndian) { Array($0) })
        wavData.append(contentsOf: "WAVE".utf8)
        wavData.append(contentsOf: "fmt ".utf8)
        wavData.append(contentsOf: withUnsafeBytes(of: UInt32(16).littleEndian) { Array($0) })
        wavData.append(contentsOf: withUnsafeBytes(of: UInt16(1).littleEndian) { Array($0) })   // PCM
        wavData.append(contentsOf: withUnsafeBytes(of: UInt16(1).littleEndian) { Array($0) })   // mono
        wavData.append(contentsOf: withUnsafeBytes(of: UInt32(24000).littleEndian) { Array($0) }) // sample rate
        wavData.append(contentsOf: withUnsafeBytes(of: UInt32(48000).littleEndian) { Array($0) }) // byte rate
        wavData.append(contentsOf: withUnsafeBytes(of: UInt16(2).littleEndian) { Array($0) })   // block align
        wavData.append(contentsOf: withUnsafeBytes(of: UInt16(16).littleEndian) { Array($0) })  // bits per sample
        wavData.append(contentsOf: "data".utf8)
        wavData.append(contentsOf: withUnsafeBytes(of: dataSize.littleEndian) { Array($0) })
        for sample in int16Samples {
            withUnsafeBytes(of: sample.littleEndian) { wavData.append(contentsOf: $0) }
        }

        let wavFile = dir.appendingPathComponent("\(baseName).wav")
        let txtFile = dir.appendingPathComponent("\(baseName).txt")
        try? wavData.write(to: wavFile)
        try? text.write(to: txtFile, atomically: true, encoding: .utf8)

        let durationMs = Int(Double(samples.count) / 24.0)
        ttsLog("saved debug audio: \(baseName).wav (\(durationMs)ms, \(samples.count) samples)")
    }

    private func preprocess(_ text: String) -> String {
        var result = text
        let fullRange = { NSRange(result.startIndex..., in: result) }

        result = Self.rxCitation.stringByReplacingMatches(in: result, range: fullRange(), withTemplate: "")
        result = Self.rxIvi.stringByReplacingMatches(in: result, range: fullRange(), withTemplate: "ivy")
        result = Self.rxBold.stringByReplacingMatches(in: result, range: fullRange(), withTemplate: "$1")
        result = Self.rxItalic.stringByReplacingMatches(in: result, range: fullRange(), withTemplate: "$1")
        result = Self.rxUnderline.stringByReplacingMatches(in: result, range: fullRange(), withTemplate: "$1")
        result = Self.rxCode.stringByReplacingMatches(in: result, range: fullRange(), withTemplate: "$1")
        result = Self.rxLink.stringByReplacingMatches(in: result, range: fullRange(), withTemplate: "$1")
        result = Self.rxUrl.stringByReplacingMatches(in: result, range: fullRange(), withTemplate: "a link")
        result = Self.rxListMarker.stringByReplacingMatches(in: result, range: fullRange(), withTemplate: " ")
        result = Self.rxVerticalWs.stringByReplacingMatches(in: result, range: fullRange(), withTemplate: " ")
        result = Self.rxMultiSpace.stringByReplacingMatches(in: result, range: fullRange(), withTemplate: " ")

        return result
    }
}
