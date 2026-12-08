import Foundation
import os

private let log = Logger(subsystem: "com.cortex.ivi", category: "Sidecar")

/// File-based logging
private let iviLogFile: URL = {
    let logDir = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Logs/ivi")
    try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
    return logDir.appendingPathComponent("swift.log")
}()

private func iviLog(_ message: String) {
    let df = DateFormatter()
    df.dateFormat = "HH:mm:ss.SSS"
    let line = "[\(df.string(from: Date()))] \(message)\n"
    guard let data = line.data(using: .utf8) else { return }
    if let fp = fopen(iviLogFile.path, "a") {
        fwrite((data as NSData).bytes, 1, data.count, fp)
        fclose(fp)
    }
}

/// Connects to the ivi sidecar via HTTP POST + SSE streaming
/// (URLSessionWebSocketTask deadlocks inside DynamicNotchKit's NSPanel context,
///  so we use plain HTTP instead)
@MainActor
final class SidecarService: ObservableObject {
    static let shared = SidecarService()

    private let sidecarBase = URL(string: "http://127.0.0.1:52945")!
    @Published var isConnected = false

    var onToken: ((String) -> Void)?
    var onDone: (() -> Void)?
    var onError: ((String) -> Void)?
    var onTool: ((String, String) -> Void)?
    var onActivity: ((String) -> Void)?

    /// Track in-flight request so we can cancel it before sending a new one
    private var currentTask: Task<Void, Never>?
    /// Monotonic counter — incremented on each sendMessage so stale SSE events
    /// from interrupted/cancelled turns are silently dropped.
    private var messageGeneration: UInt64 = 0

    private init() {
        iviLog("SidecarService initialized (HTTP mode)")
    }

    /// Check if sidecar is reachable
    func connect() {
        iviLog("Checking sidecar at \(sidecarBase.absoluteString)")
        Task {
            do {
                var req = URLRequest(url: sidecarBase)
                req.timeoutInterval = 5
                let (_, response) = try await URLSession.shared.data(for: req)
                if let http = response as? HTTPURLResponse, http.statusCode == 200 {
                    iviLog("Sidecar reachable")
                    isConnected = true
                }
            } catch {
                iviLog("Sidecar not reachable: \(error.localizedDescription)")
                isConnected = false
            }
        }
    }

    func sendMessage(_ content: String, screenContext: String? = nil,
                     screenFingerprint: String? = nil, cursorContext: String? = nil,
                     systemState: String? = nil, systemStateFingerprint: String? = nil) {
        iviLog("SEND: \(content.prefix(60))")
        if let sc = screenContext {
            iviLog("Screen context: \(sc.count) chars")
        }

        // Cancel any in-flight request first — prevents concurrent session corruption
        currentTask?.cancel()
        messageGeneration &+= 1
        let generation = messageGeneration

        // Fire HTTP POST on a background task — stream SSE response back to main
        currentTask = Task.detached(priority: .userInitiated) {
            await self.doHTTPSend(content, screenContext: screenContext,
                                  screenFingerprint: screenFingerprint, cursorContext: cursorContext,
                                  systemState: systemState, systemStateFingerprint: systemStateFingerprint,
                                  generation: generation)
        }
    }

    private func doHTTPSend(_ content: String, screenContext: String? = nil,
                            screenFingerprint: String? = nil, cursorContext: String? = nil,
                            systemState: String? = nil, systemStateFingerprint: String? = nil,
                            generation: UInt64) async {
        let url = sidecarBase.appendingPathComponent("message")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 600 // 10 min — ivi multi-tool tasks can be long

        var bodyDict: [String: Any] = ["content": content]
        if let sc = screenContext { bodyDict["screenContext"] = sc }
        if let sf = screenFingerprint { bodyDict["screenFingerprint"] = sf }
        if let cc = cursorContext { bodyDict["cursorContext"] = cc }
        if let ss = systemState { bodyDict["systemState"] = ss }
        if let ssf = systemStateFingerprint { bodyDict["systemStateFingerprint"] = ssf }
        request.httpBody = try? JSONSerialization.data(withJSONObject: bodyDict)

        do {
            let (bytes, response) = try await URLSession.shared.bytes(for: request)

            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                let status = (response as? HTTPURLResponse)?.statusCode ?? -1
                iviLog("SEND HTTP error: status \(status)")
                await MainActor.run { self.onError?("HTTP error \(status)") }
                return
            }

            // Parse SSE stream — accumulate raw bytes, decode only on event boundary
            // (decoding byte-by-byte corrupts multi-byte UTF-8 like em dashes)
            var rawBuffer = Data()
            let newline = UInt8(0x0A) // \n

            for try await byte in bytes {
                rawBuffer.append(byte)

                // Check for \n\n (SSE event boundary) — last two bytes are both newlines
                if rawBuffer.count >= 2,
                   rawBuffer[rawBuffer.count - 1] == newline,
                   rawBuffer[rawBuffer.count - 2] == newline {
                    // Decode entire event as UTF-8
                    if let eventStr = String(data: rawBuffer, encoding: .utf8) {
                        for line in eventStr.split(separator: "\n") {
                            let lineStr = String(line)
                            if lineStr.hasPrefix("data: ") {
                                let jsonStr = String(lineStr.dropFirst(6))
                                await self.processSSEData(jsonStr, generation: generation)
                            }
                        }
                    }
                    rawBuffer.removeAll(keepingCapacity: true)
                }
            }

            // Process any remaining buffer
            if !rawBuffer.isEmpty, let eventStr = String(data: rawBuffer, encoding: .utf8) {
                for line in eventStr.split(separator: "\n") {
                    let lineStr = String(line)
                    if lineStr.hasPrefix("data: ") {
                        let jsonStr = String(lineStr.dropFirst(6))
                        await self.processSSEData(jsonStr, generation: generation)
                    }
                }
            }
        } catch {
            iviLog("SEND error: \(error.localizedDescription)")
            await MainActor.run { self.onError?(error.localizedDescription) }
        }
    }

    private func processSSEData(_ jsonStr: String, generation: UInt64) async {
        guard let data = jsonStr.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else { return }

        await MainActor.run {
            guard generation == self.messageGeneration else {
                iviLog("SSE \(type) SKIPPED — stale generation \(generation) (current: \(self.messageGeneration))")
                return
            }
            switch type {
            case "text":
                if let content = json["content"] as? String {
                    self.onToken?(content)
                }
            case "done":
                self.onDone?()
            case "error":
                if let content = json["content"] as? String {
                    self.onError?(content)
                }
            case "tool":
                if let name = json["name"] as? String, let status = json["status"] as? String {
                    self.onTool?(name, status)
                }
            case "activity":
                if let summary = json["summary"] as? String {
                    self.onActivity?(summary)
                }
            default:
                break
            }
        }
    }

    /// Interrupt current turn — stops ivi mid-response but keeps session alive
    func interrupt() {
        iviLog("INTERRUPT")
        let url = sidecarBase.appendingPathComponent("interrupt")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        Task.detached {
            _ = try? await URLSession.shared.data(for: request)
        }
    }

    func newConversation() {
        let url = sidecarBase.appendingPathComponent("new")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        Task.detached {
            _ = try? await URLSession.shared.data(for: request)
        }
    }
}
