import Foundation
import os

private let log = Logger(subsystem: "com.cortex.ivi", category: "Models")

/// Downloads and tracks STT + TTS model files from R2.
/// Shared between onboarding and settings — observe `sttState`/`ttsState` for UI.
@MainActor
final class ModelManager: ObservableObject {
    static let shared = ModelManager()

    enum ModelState: Equatable {
        case notDownloaded
        case downloading(progress: Double)
        case downloaded
        case failed(String)
    }

    @Published var sttState: ModelState = .notDownloaded
    @Published var ttsState: ModelState = .notDownloaded

    var allDownloaded: Bool {
        sttState == .downloaded && ttsState == .downloaded
    }

    var isDownloading: Bool {
        if case .downloading = sttState { return true }
        if case .downloading = ttsState { return true }
        return false
    }

    static let modelsDir: URL = {
        let dir = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".ivi/models")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    static let sttDir: URL = modelsDir.appendingPathComponent("parakeet-v2")
    static let ttsDir: URL = modelsDir.appendingPathComponent("holler-tts-0.6b-6bit")

    static let sttSizeLabel = "443 MB"
    static let ttsSizeLabel = "1.7 GB"

    private static let r2Base = "https://pub-46312efcd8dd4adaa2691e28cb85707b.r2.dev/release"
    private static let minimumDiskSpaceBytes: Int64 = 5_000_000_000

    private var sttDownloadTask: Task<Void, Never>?
    private var ttsDownloadTask: Task<Void, Never>?

    private init() { refreshState() }

    private static let sttValidationFiles = [
        "Preprocessor.mlmodelc/weights/weight.bin",
        "Encoder.mlmodelc/weights/weight.bin",
        "Decoder.mlmodelc/weights/weight.bin",
        "JointDecision.mlmodelc/weights/weight.bin",
        "parakeet_vocab.json",
    ]

    private static let ttsValidationFiles = [
        "config.json",
        "model.safetensors",
        "tokenizer.json",
        "speech_tokenizer/model.safetensors",
    ]

    func refreshState() {
        sttState = Self.isModelComplete(at: Self.sttDir, requiredFiles: Self.sttValidationFiles)
            ? .downloaded : .notDownloaded
        ttsState = Self.isModelComplete(at: Self.ttsDir, requiredFiles: Self.ttsValidationFiles)
            ? .downloaded : .notDownloaded
        log.info("Model state: STT=\(String(describing: self.sttState)), TTS=\(String(describing: self.ttsState))")
    }

    // MARK: - Disk Space

    static func availableDiskSpace() -> Int64? {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        guard let values = try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let available = values.volumeAvailableCapacityForImportantUsage else {
            return nil
        }
        return available
    }

    static func checkDiskSpace() -> String? {
        guard let available = availableDiskSpace() else {
            return "Could not check available disk space."
        }
        if available < minimumDiskSpaceBytes {
            let availableGB = String(format: "%.1f", Double(available) / 1_000_000_000)
            return "Not enough disk space. ivi needs at least 5 GB free, but only \(availableGB) GB is available."
        }
        return nil
    }

    // MARK: - File Manifests

    private struct ModelFile {
        let path: String
        let size: Int64
    }

    private static let sttFiles: [ModelFile] = [
        .init(path: "config.json", size: 3),
        .init(path: "parakeet_vocab.json", size: 18_762),
        .init(path: "Preprocessor.mlmodelc/analytics/coremldata.bin", size: 243),
        .init(path: "Preprocessor.mlmodelc/coremldata.bin", size: 494),
        .init(path: "Preprocessor.mlmodelc/metadata.json", size: 2_974),
        .init(path: "Preprocessor.mlmodelc/model.mil", size: 27_166),
        .init(path: "Preprocessor.mlmodelc/weights/weight.bin", size: 298_880),
        .init(path: "Encoder.mlmodelc/analytics/coremldata.bin", size: 243),
        .init(path: "Encoder.mlmodelc/coremldata.bin", size: 485),
        .init(path: "Encoder.mlmodelc/metadata.json", size: 2_926),
        .init(path: "Encoder.mlmodelc/model.mil", size: 959_769),
        .init(path: "Encoder.mlmodelc/weights/weight.bin", size: 445_187_200),
        .init(path: "Decoder.mlmodelc/analytics/coremldata.bin", size: 243),
        .init(path: "Decoder.mlmodelc/coremldata.bin", size: 554),
        .init(path: "Decoder.mlmodelc/metadata.json", size: 3_427),
        .init(path: "Decoder.mlmodelc/model.mil", size: 13_106),
        .init(path: "Decoder.mlmodelc/weights/weight.bin", size: 14_429_952),
        .init(path: "JointDecision.mlmodelc/analytics/coremldata.bin", size: 243),
        .init(path: "JointDecision.mlmodelc/coremldata.bin", size: 534),
        .init(path: "JointDecision.mlmodelc/metadata.json", size: 2_936),
        .init(path: "JointDecision.mlmodelc/model.mil", size: 9_722),
        .init(path: "JointDecision.mlmodelc/weights/weight.bin", size: 3_453_388),
    ]

    private static let ttsFiles: [ModelFile] = [
        .init(path: "config.json", size: 5_870),
        .init(path: "generation_config.json", size: 245),
        .init(path: "merges.txt", size: 1_671_839),
        .init(path: "model.safetensors", size: 1_146_758_090),
        .init(path: "model.safetensors.index.json", size: 71_447),
        .init(path: "preprocessor_config.json", size: 127),
        .init(path: "tokenizer.json", size: 4_762_740),
        .init(path: "tokenizer_config.json", size: 7_344),
        .init(path: "vocab.json", size: 2_776_833),
        .init(path: "speech_tokenizer/config.json", size: 2_336),
        .init(path: "speech_tokenizer/configuration.json", size: 76),
        .init(path: "speech_tokenizer/model.safetensors", size: 682_293_092),
        .init(path: "speech_tokenizer/preprocessor_config.json", size: 234),
    ]

    // MARK: - Download

    func startDownloads() {
        guard !isDownloading else { return }
        let needsSTT: Bool
        switch sttState {
        case .notDownloaded, .failed: needsSTT = true
        default: needsSTT = false
        }
        let needsTTS: Bool
        switch ttsState {
        case .notDownloaded, .failed: needsTTS = true
        default: needsTTS = false
        }

        if needsSTT {
            downloadModel(.stt, then: needsTTS ? .tts : nil)
        } else if needsTTS {
            downloadModel(.tts)
        }
    }

    func retrySTT() { downloadModel(.stt) }
    func retryTTS() { downloadModel(.tts) }

    private enum ModelKind {
        case stt, tts
        var label: String { self == .stt ? "STT" : "TTS" }
        var targetDir: URL { self == .stt ? ModelManager.sttDir : ModelManager.ttsDir }
        var remotePath: String { self == .stt ? "parakeet-v2" : "holler-tts-0.6b-6bit" }
        var files: [ModelFile] { self == .stt ? ModelManager.sttFiles : ModelManager.ttsFiles }
        var totalBytes: Int64 { files.reduce(0) { $0 + $1.size } }
    }

    private func downloadModel(_ kind: ModelKind, then next: ModelKind? = nil) {
        switch kind {
        case .stt: guard sttDownloadTask == nil else { return }
        case .tts: guard ttsDownloadTask == nil else { return }
        }

        setState(kind, .downloading(progress: 0))

        let task = Task.detached(priority: .utility) {
            do {
                try await Self.downloadAllFiles(kind: kind) { progress in
                    Task { @MainActor in
                        self.setState(kind, .downloading(progress: progress))
                    }
                }
                await MainActor.run {
                    self.clearTask(kind)
                    self.setState(kind, .downloaded)
                    log.info("\(kind.label) model download complete")
                    if kind == .stt {
                        VoiceManager.shared.loadModels()
                        VoiceManager.shared.warmUp()
                    }
                    if let next { self.downloadModel(next) }
                }
            } catch {
                await MainActor.run {
                    self.clearTask(kind)
                    self.setState(kind, .failed(error.localizedDescription))
                    log.error("\(kind.label) download failed: \(error.localizedDescription)")
                    if let next { self.downloadModel(next) }
                }
            }
        }

        switch kind {
        case .stt: sttDownloadTask = task
        case .tts: ttsDownloadTask = task
        }
        log.info("Starting \(kind.label) download (\(kind.files.count) files, \(kind.totalBytes / 1_000_000) MB)")
    }

    private func clearTask(_ kind: ModelKind) {
        switch kind {
        case .stt: sttDownloadTask = nil
        case .tts: ttsDownloadTask = nil
        }
    }

    /// Download all files for a model using a single shared URLSession.
    private nonisolated static func downloadAllFiles(
        kind: ModelKind,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let fm = FileManager.default
        let targetDir = kind.targetDir
        let totalBytes = kind.totalBytes
        var completedBytes: Int64 = 0
        var lastReportedPercent = -1

        let delegate = ProgressDelegate()
        let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)

        for file in kind.files {
            let localPath = targetDir.appendingPathComponent(file.path)
            try fm.createDirectory(at: localPath.deletingLastPathComponent(), withIntermediateDirectories: true)

            // Skip already-downloaded files
            if fm.fileExists(atPath: localPath.path),
               let attrs = try? fm.attributesOfItem(atPath: localPath.path),
               let size = attrs[.size] as? Int64, size > 0 {
                completedBytes += size
                let pct = Int(Double(completedBytes) / Double(totalBytes) * 100)
                if pct != lastReportedPercent { lastReportedPercent = pct; onProgress(Double(completedBytes) / Double(totalBytes)) }
                continue
            }

            let remoteURL = URL(string: "\(r2Base)/\(kind.remotePath)/\(file.path)")!
            let baseCompleted = completedBytes

            // Set up per-file progress reporting (throttled to 1% of total)
            delegate.onProgress = { bytesWritten in
                let current = baseCompleted + bytesWritten
                let pct = Int(Double(current) / Double(totalBytes) * 100)
                if pct != lastReportedPercent {
                    lastReportedPercent = pct
                    onProgress(Double(current) / Double(totalBytes))
                }
            }

            // Download via continuation — delegate drives completion
            let tempURL: URL = try await withCheckedThrowingContinuation { continuation in
                delegate.continuation = continuation
                session.downloadTask(with: remoteURL).resume()
            }

            // Move to final location
            if fm.fileExists(atPath: localPath.path) { try fm.removeItem(at: localPath) }
            try fm.moveItem(at: tempURL, to: localPath)

            let actualSize = (try? fm.attributesOfItem(atPath: localPath.path))?[.size] as? Int64 ?? file.size
            completedBytes = baseCompleted + actualSize
        }

        onProgress(1.0)
    }

    private func setState(_ kind: ModelKind, _ state: ModelState) {
        switch kind {
        case .stt: sttState = state
        case .tts: ttsState = state
        }
    }

    // MARK: - Validation

    private static func isModelComplete(at dir: URL, requiredFiles: [String]) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: dir.path) else { return false }
        for file in requiredFiles {
            guard fm.fileExists(atPath: dir.appendingPathComponent(file).path) else { return false }
        }
        return true
    }
}

// MARK: - Shared Download Delegate

/// Single delegate reused across all file downloads within one model.
/// Reusing one URLSession + delegate keeps the TCP/TLS connection alive.
/// Properties are guarded by a lock since URLSession callbacks fire on its
/// own serial queue while the async download loop sets them from a Task thread.
private final class ProgressDelegate: NSObject, URLSessionDownloadDelegate {
    private let lock = NSLock()
    private var _onProgress: ((_ bytesWritten: Int64) -> Void)?
    private var _continuation: CheckedContinuation<URL, Error>?

    var onProgress: ((_ bytesWritten: Int64) -> Void)? {
        get { lock.withLock { _onProgress } }
        set { lock.withLock { _onProgress = newValue } }
    }

    var continuation: CheckedContinuation<URL, Error>? {
        get { lock.withLock { _continuation } }
        set { lock.withLock { _continuation = newValue } }
    }

    private func takeContinuation() -> CheckedContinuation<URL, Error>? {
        lock.withLock {
            let c = _continuation
            _continuation = nil
            return c
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        lock.withLock { _onProgress }?(totalBytesWritten)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do {
            try FileManager.default.moveItem(at: location, to: tmp)
            takeContinuation()?.resume(returning: tmp)
        } catch {
            takeContinuation()?.resume(throwing: error)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        takeContinuation()?.resume(throwing: error)
    }
}
