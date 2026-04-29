import Foundation
import os

private let log = Logger(subsystem: "com.cortex.ivi", category: "TTS")

private func ttsLog(_ message: String) {
    let df = DateFormatter()
    df.dateFormat = "HH:mm:ss.SSS"
    let line = "[TTS \(df.string(from: Date()))] \(message)\n"
    guard let data = line.data(using: .utf8) else { return }
    let logDir = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Logs/ivi")
    let logFile = logDir.appendingPathComponent("swift.log")
    if let fp = fopen(logFile.path, "a") {
        fwrite((data as NSData).bytes, 1, data.count, fp)
        fclose(fp)
    }
}

/// Manages the TTS pipeline: sentence buffering, text preprocessing,
/// HTTP streaming to the Python TTS sidecar, and audio scheduling.
@MainActor
final class TTSService: ObservableObject {
    static let shared = TTSService()

    @Published var isSpeaking = false

    private let ttsBase = URL(string: "http://localhost:52946")!
    private var sentenceBuffer = ""
    private var sentenceQueue: [String] = []
    private var isGenerating = false
    private var currentTask: Task<Void, Never>?
    private var activeSession: URLSession?
    private var isCancelled = false
    private var sentenceIndex = 0
    private var consecutiveFailures = 0
    private let maxConsecutiveFailures = 2

    private let abbreviations: Set<String> = [
        "mr.", "mrs.", "ms.", "dr.", "prof.", "sr.", "jr.",
        "u.s.", "u.k.", "e.g.", "i.e.", "vs.", "etc.", "st.",
        "gen.", "gov.", "sgt.", "col.", "lt.", "capt."
    ]

    private init() {
        TTSPlayer.shared.onRouteChange = { [weak self] in
            Task { @MainActor in self?.cancel() }
        }
    }

    // MARK: - Public API

    /// Feed a streaming token from the LLM response.
    func feedToken(_ token: String) {
        if sentenceBuffer.isEmpty && sentenceQueue.isEmpty && !isGenerating {
            isCancelled = false
            sentenceIndex = 0
            consecutiveFailures = 0
            AppDelegate.shared?.ensureTTSSidecarRunning()
            ttsLog("First token received, TTS pipeline active")
        }
        sentenceBuffer += preprocess(token)
        extractAndQueueSentences()
    }

    /// Flush remaining text when LLM turn completes.
    func flush() {
        let remaining = sentenceBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
        ttsLog("flush() — remaining='\(remaining)' isCancelled=\(isCancelled) isGenerating=\(isGenerating) queueCount=\(sentenceQueue.count)")
        sentenceBuffer = ""
        if !remaining.isEmpty && remaining.rangeOfCharacter(from: .alphanumerics) != nil {
            sentenceQueue.append(remaining)
            ttsLog("flush() — queued, now \(sentenceQueue.count) items. calling processQueue")
        }
        processQueue()
    }

    /// Cancel everything — stop audio, clear queue, abort in-flight HTTP request.
    func cancel() {
        isCancelled = true
        currentTask?.cancel()
        currentTask = nil
        activeSession?.invalidateAndCancel()
        activeSession = nil
        sentenceBuffer = ""
        sentenceQueue.removeAll()
        sentenceIndex = 0
        isGenerating = false
        TTSPlayer.shared.stop()
        isSpeaking = false
        ttsLog("TTS cancelled — queue cleared, audio stopped")
    }

    /// Reset state for a new turn.
    func reset() {
        cancel()
        isCancelled = false
    }

    // MARK: - Sentence Extraction

    private func extractAndQueueSentences() {
        while let range = findSentenceBoundary(in: sentenceBuffer) {
            let sentence = String(sentenceBuffer[sentenceBuffer.startIndex..<range.upperBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            sentenceBuffer = String(sentenceBuffer[range.upperBound...])

            if !sentence.isEmpty && sentence.rangeOfCharacter(from: .alphanumerics) != nil {
                sentenceQueue.append(sentence)
            }
        }
        processQueue()
    }

    private func findSentenceBoundary(in text: String) -> Range<String.Index>? {
        let chars = Array(text)
        for i in 0..<chars.count {
            let ch = chars[i]
            guard ch == "." || ch == "!" || ch == "?" else { continue }

            // Must have at least one character after to confirm boundary
            guard i < chars.count - 1 else { continue }

            let next = chars[i + 1]

            if ch == "." {
                // Anything directly after the period (no space) → not a sentence end
                // Catches: fast.py, 3.5, 0.31.2, fatsecret.com, ivi.app
                if next.isLetter || next.isNumber { continue }

                // Numbered lists: "1. ", "2. ", "10. "
                if next == " " || next == "\t" {
                    var j = i - 1
                    while j >= 0 && chars[j].isNumber { j -= 1 }
                    if j < i - 1 && (j < 0 || chars[j] == " " || chars[j] == "\n" || chars[j] == "\t") {
                        continue
                    }
                }

                // Known abbreviations: mr., dr., u.s., etc.
                let beforeDot = String(text[text.startIndex...text.index(text.startIndex, offsetBy: i)]).lowercased()
                if abbreviations.contains(where: { beforeDot.hasSuffix($0) }) {
                    continue
                }
            }

            // For ! and ?, require a space after (same logic: "what?!" shouldn't split)
            if (ch == "!" || ch == "?") && next.isLetter { continue }

            let idx = text.index(text.startIndex, offsetBy: i + 1)
            return text.startIndex..<idx
        }
        return nil
    }

    // MARK: - Queue Processing

    private func processQueue() {
        guard !isGenerating, !sentenceQueue.isEmpty, !isCancelled else {
            if isCancelled && !sentenceQueue.isEmpty {
                ttsLog("processQueue BLOCKED — isCancelled=true, queue has \(sentenceQueue.count) items")
            } else if sentenceQueue.isEmpty {
                ttsLog("processQueue — queue empty")
            }
            return
        }
        isGenerating = true
        isSpeaking = true

        let sentence = sentenceQueue.removeFirst()
        let isContinuation = sentenceIndex > 0
        sentenceIndex += 1
        ttsLog("Generating [\(sentenceIndex - 1)]\(isContinuation ? " [cont]" : ""): \(sentence)")

        currentTask = Task { [weak self] in
            AppDelegate.shared?.notifyTTSActivity()
            let success = await self?.generateAndPlay(sentence, continueProsody: isContinuation) ?? false
            guard let self else { return }
            if success {
                self.consecutiveFailures = 0
            } else {
                self.consecutiveFailures += 1
                if self.consecutiveFailures >= self.maxConsecutiveFailures {
                    ttsLog("TTS failed \(self.consecutiveFailures)x consecutively — skipping remaining queue (\(self.sentenceQueue.count) items)")
                    self.sentenceQueue.removeAll()
                }
            }
            self.isGenerating = false
            if self.sentenceQueue.isEmpty && self.sentenceBuffer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                self.isSpeaking = false
            }
            self.processQueue()
        }
    }

    // MARK: - HTTP Streaming to TTS Sidecar

    private func waitForSidecar() async -> Bool {
        for _ in 0..<30 {
            var req = URLRequest(url: ttsBase.appendingPathComponent("health"))
            req.timeoutInterval = 1
            if let (_, resp) = try? await URLSession.shared.data(for: req),
               (resp as? HTTPURLResponse)?.statusCode == 200 { return true }
            try? await Task.sleep(for: .milliseconds(500))
            if isCancelled { return false }
        }
        ttsLog("TTS sidecar did not become healthy in 15s")
        return false
    }

    @discardableResult
    private func generateAndPlay(_ text: String, continueProsody: Bool = false) async -> Bool {
        if sentenceIndex == 1 {
            guard await waitForSidecar() else { return false }
        }
        let url = ttsBase.appendingPathComponent("speak")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 30
        let body: [String: Any] = ["text": text, "continue": continueProsody]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)

        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let delegate = TTSStreamDelegate(
                onChunk: { data in
                    TTSPlayer.shared.scheduleAudio(data)
                },
                onComplete: { totalBytes in
                    ttsLog("Streamed \(totalBytes) bytes (\(String(format: "%.1f", Double(totalBytes) / 4.0 / 24000.0))s) for: \(text)")
                    continuation.resume(returning: totalBytes > 0)
                },
                onError: { error in
                    ttsLog("TTS error: \(error)")
                    continuation.resume(returning: false)
                }
            )
            let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
            self.activeSession = session
            let task = session.dataTask(with: request)
            delegate.task = task
            task.resume()
        }
    }

    // MARK: - Text Preprocessing

    func preprocess(_ text: String) -> String {
        var result = text

        // Strip citation/source blocks — everything after "Sources:" or "References:"
        if let range = result.range(of: "\\n\\s*(Sources|References)\\s*:.*",
                                     options: [.regularExpression, .caseInsensitive]) {
            result = String(result[result.startIndex..<range.lowerBound])
        }

        // ivi → ivy (case-insensitive)
        result = result.replacingOccurrences(
            of: "\\bivi\\b",
            with: "ivy",
            options: [.regularExpression, .caseInsensitive]
        )

        // Strip markdown bold/italic: **text** → text, *text* → text, __text__ → text
        result = result.replacingOccurrences(
            of: "\\*\\*(.+?)\\*\\*",
            with: "$1",
            options: .regularExpression
        )
        result = result.replacingOccurrences(
            of: "(?<!\\*)\\*(?!\\*)(.+?)(?<!\\*)\\*(?!\\*)",
            with: "$1",
            options: .regularExpression
        )
        result = result.replacingOccurrences(
            of: "__(.+?)__",
            with: "$1",
            options: .regularExpression
        )

        // Strip inline code: `code` → code
        result = result.replacingOccurrences(
            of: "`([^`]+)`",
            with: "$1",
            options: .regularExpression
        )

        // Strip markdown links: [text](url) → text
        result = result.replacingOccurrences(
            of: "\\[([^\\]]+)\\]\\([^)]+\\)",
            with: "$1",
            options: .regularExpression
        )

        // Replace bare URLs with "a link"
        result = result.replacingOccurrences(
            of: "https?://\\S+",
            with: "a link",
            options: .regularExpression
        )

        // Strip markdown list markers: "- item" → "item"
        result = result.replacingOccurrences(
            of: "(?:^|\\n)\\s*[-*]\\s+",
            with: " ",
            options: .regularExpression
        )

        // Collapse multiple spaces/newlines into single space (but preserve leading/trailing
        // so chunk boundaries don't lose word spacing)
        result = result.replacingOccurrences(
            of: "[\\t\\n\\r]+",
            with: " ",
            options: .regularExpression
        )
        result = result.replacingOccurrences(
            of: "  +",
            with: " ",
            options: .regularExpression
        )

        return result
    }
}

// MARK: - URLSession Delegate for Streaming Audio Chunks

/// Receives raw data chunks from the HTTP response without byte-by-byte degradation.
/// Each `urlSession(_:dataTask:didReceive:)` call delivers a network-level data chunk
/// (~7680 bytes from the TTS sidecar) which maps directly to one AVAudioPCMBuffer.
private class TTSStreamDelegate: NSObject, URLSessionDataDelegate {
    let onChunk: (Data) -> Void
    let onComplete: (Int) -> Void
    let onError: (String) -> Void
    var task: URLSessionDataTask?
    private var totalBytes = 0
    private var gotResponse = false

    init(onChunk: @escaping (Data) -> Void,
         onComplete: @escaping (Int) -> Void,
         onError: @escaping (String) -> Void) {
        self.onChunk = onChunk
        self.onComplete = onComplete
        self.onError = onError
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        if status == 200 {
            gotResponse = true
            completionHandler(.allow)
        } else {
            onError("HTTP \(status)")
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        totalBytes += data.count
        onChunk(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if let error {
            onError(error.localizedDescription)
        } else {
            onComplete(totalBytes)
        }
        session.invalidateAndCancel()
    }
}
