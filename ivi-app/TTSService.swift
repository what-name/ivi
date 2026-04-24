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

    private let abbreviations: Set<String> = [
        "mr.", "mrs.", "ms.", "dr.", "prof.", "sr.", "jr.",
        "u.s.", "u.k.", "e.g.", "i.e.", "vs.", "etc.", "st.",
        "gen.", "gov.", "sgt.", "col.", "lt.", "capt."
    ]

    private init() {}

    // MARK: - Public API

    /// Feed a streaming token from the LLM response.
    func feedToken(_ token: String) {
        if sentenceBuffer.isEmpty && sentenceQueue.isEmpty && !isGenerating {
            isCancelled = false
            sentenceIndex = 0
            ttsLog("First token received, TTS pipeline active")
        }
        sentenceBuffer += token
        extractAndQueueSentences()
    }

    /// Flush remaining text when LLM turn completes.
    func flush() {
        let remaining = sentenceBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
        ttsLog("flush() — remaining='\(remaining.prefix(80))' isCancelled=\(isCancelled) isGenerating=\(isGenerating) queueCount=\(sentenceQueue.count)")
        sentenceBuffer = ""
        if !remaining.isEmpty {
            let preprocessed = preprocess(remaining)
            ttsLog("flush() — preprocessed='\(preprocessed.prefix(80))'")
            if !preprocessed.isEmpty {
                sentenceQueue.append(preprocessed)
                ttsLog("flush() — queued, now \(sentenceQueue.count) items. calling processQueue")
            }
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

            let preprocessed = preprocess(sentence)
            if !preprocessed.isEmpty {
                sentenceQueue.append(preprocessed)
            }
        }
        processQueue()
    }

    private func findSentenceBoundary(in text: String) -> Range<String.Index>? {
        let chars = Array(text)
        for i in 0..<chars.count {
            let ch = chars[i]
            guard ch == "." || ch == "!" || ch == "?" else { continue }

            // Skip decimal numbers: "3.5", "46.70"
            if ch == "." && i > 0 && i < chars.count - 1 && chars[i-1].isNumber && chars[i+1].isNumber {
                continue
            }

            // Skip known abbreviations
            if ch == "." {
                let beforeDot = String(text[text.startIndex...text.index(text.startIndex, offsetBy: i)]).lowercased()
                if abbreviations.contains(where: { beforeDot.hasSuffix($0) }) {
                    continue
                }
            }

            // Need at least one character after the boundary (space or more text)
            // to confirm it's a real sentence end, not a partial token
            if i < chars.count - 1 {
                let idx = text.index(text.startIndex, offsetBy: i + 1)
                return text.startIndex..<idx
            }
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
        ttsLog("Generating [\(sentenceIndex - 1)]\(isContinuation ? " [cont]" : ""): \(sentence.prefix(80))")

        currentTask = Task { [weak self] in
            await self?.generateAndPlay(sentence, continueProsody: isContinuation)
            guard let self else { return }
            self.isGenerating = false
            if self.sentenceQueue.isEmpty && self.sentenceBuffer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                self.isSpeaking = false
            }
            self.processQueue()
        }
    }

    // MARK: - HTTP Streaming to TTS Sidecar

    private func generateAndPlay(_ text: String, continueProsody: Bool = false) async {
        let url = ttsBase.appendingPathComponent("speak")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 30
        let body: [String: Any] = ["text": text, "continue": continueProsody]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let delegate = TTSStreamDelegate(
                onChunk: { data in
                    TTSPlayer.shared.scheduleAudio(data)
                },
                onComplete: { totalBytes in
                    ttsLog("Streamed \(totalBytes) bytes (\(String(format: "%.1f", Double(totalBytes) / 4.0 / 24000.0))s) for: \(text.prefix(40))")
                    continuation.resume()
                },
                onError: { error in
                    ttsLog("TTS error: \(error)")
                    continuation.resume()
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

        // Collapse multiple spaces/newlines
        result = result.replacingOccurrences(
            of: "\\s+",
            with: " ",
            options: .regularExpression
        )

        return result.trimmingCharacters(in: .whitespacesAndNewlines)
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
