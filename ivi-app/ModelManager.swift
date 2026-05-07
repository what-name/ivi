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

    static let sttDir: URL = modelsDir.appendingPathComponent("parakeet-v3")
    static let ttsDir: URL = modelsDir.appendingPathComponent("holler-6voice-v1-6bit")

    // R2 bucket base URL — public read
    private static let r2Base = "https://ivi-models.sentium.one"
    private static let sttArchive = "\(r2Base)/parakeet-v3.tar.gz"
    private static let ttsArchive = "\(r2Base)/holler-6voice-v1-6bit.tar.gz"

    // Expected archive sizes for progress (approximate)
    private static let sttExpectedBytes: Int64 = 480_000_000   // ~460MB
    private static let ttsExpectedBytes: Int64 = 1_800_000_000 // ~1.7GB

    private static let minimumDiskSpaceBytes: Int64 = 5_000_000_000 // 5GB

    private var sttTask: URLSessionDownloadTask?
    private var ttsTask: URLSessionDownloadTask?
    private var sttDelegate: DownloadDelegate?
    private var ttsDelegate: DownloadDelegate?

    private init() {
        refreshState()
    }

    /// Check what's already downloaded on disk.
    func refreshState() {
        sttState = Self.isModelComplete(at: Self.sttDir, requiredFiles: Self.sttRequiredFiles)
            ? .downloaded : .notDownloaded
        ttsState = Self.isModelComplete(at: Self.ttsDir, requiredFiles: Self.ttsRequiredFiles)
            ? .downloaded : .notDownloaded
        log.info("Model state: STT=\(String(describing: self.sttState)), TTS=\(String(describing: self.ttsState))")
    }

    // MARK: - Disk Space

    /// Returns available disk space in bytes, or nil if check fails.
    static func availableDiskSpace() -> Int64? {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        guard let values = try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let available = values.volumeAvailableCapacityForImportantUsage else {
            return nil
        }
        return available
    }

    /// Returns nil if OK, or an error message if not enough space.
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

    // MARK: - Download

    /// Start downloading both models. Safe to call multiple times — skips already-downloaded or in-progress models.
    func startDownloads() {
        if case .notDownloaded = sttState { downloadSTT() }
        if case .failed = sttState { downloadSTT() }
        if case .notDownloaded = ttsState { downloadTTS() }
        if case .failed = ttsState { downloadTTS() }
    }

    func retrySTT() { downloadSTT() }
    func retryTTS() { downloadTTS() }

    private func downloadSTT() {
        sttState = .downloading(progress: 0)
        let delegate = DownloadDelegate(
            expectedBytes: Self.sttExpectedBytes,
            targetDir: Self.sttDir,
            label: "STT"
        ) { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                switch result {
                case .success:
                    self.sttState = .downloaded
                    log.info("STT model download complete")
                case .failure(let error):
                    self.sttState = .failed(error.localizedDescription)
                    log.error("STT download failed: \(error.localizedDescription)")
                }
            }
        }
        delegate.onProgress = { [weak self] progress in
            Task { @MainActor in
                self?.sttState = .downloading(progress: progress)
            }
        }
        self.sttDelegate = delegate
        let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
        let task = session.downloadTask(with: URL(string: Self.sttArchive)!)
        self.sttTask = task
        task.resume()
        log.info("Starting STT download from \(Self.sttArchive)")
    }

    private func downloadTTS() {
        ttsState = .downloading(progress: 0)
        let delegate = DownloadDelegate(
            expectedBytes: Self.ttsExpectedBytes,
            targetDir: Self.ttsDir,
            label: "TTS"
        ) { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                switch result {
                case .success:
                    self.ttsState = .downloaded
                    log.info("TTS model download complete")
                case .failure(let error):
                    self.ttsState = .failed(error.localizedDescription)
                    log.error("TTS download failed: \(error.localizedDescription)")
                }
            }
        }
        delegate.onProgress = { [weak self] progress in
            Task { @MainActor in
                self?.ttsState = .downloading(progress: progress)
            }
        }
        self.ttsDelegate = delegate
        let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
        let task = session.downloadTask(with: URL(string: Self.ttsArchive)!)
        self.ttsTask = task
        task.resume()
        log.info("Starting TTS download from \(Self.ttsArchive)")
    }

    // MARK: - Validation

    private static let sttRequiredFiles = [
        "Preprocessor.mlmodelc",
        "Encoder.mlmodelc",
        "Decoder.mlmodelc",
        "JointDecision.mlmodelc",
        "parakeet_vocab.json",
    ]

    private static let ttsRequiredFiles = [
        "config.json",
        "model.safetensors",
        "tokenizer.json",
        "speech_tokenizer/config.json",
        "speech_tokenizer/model.safetensors",
    ]

    private static func isModelComplete(at dir: URL, requiredFiles: [String]) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: dir.path) else { return false }
        for file in requiredFiles {
            let path = dir.appendingPathComponent(file).path
            guard fm.fileExists(atPath: path) else { return false }
        }
        return true
    }
}

// MARK: - Download Delegate

/// Handles URLSession download with progress, extraction, and completion callback.
private final class DownloadDelegate: NSObject, URLSessionDownloadDelegate {
    let expectedBytes: Int64
    let targetDir: URL
    let label: String
    let completion: (Result<Void, Error>) -> Void
    var onProgress: ((Double) -> Void)?

    init(expectedBytes: Int64, targetDir: URL, label: String, completion: @escaping (Result<Void, Error>) -> Void) {
        self.expectedBytes = expectedBytes
        self.targetDir = targetDir
        self.label = label
        self.completion = completion
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        do {
            let fm = FileManager.default

            // Remove partial/old directory if exists
            if fm.fileExists(atPath: targetDir.path) {
                try fm.removeItem(at: targetDir)
            }
            try fm.createDirectory(at: targetDir.deletingLastPathComponent(), withIntermediateDirectories: true)

            // Extract tar.gz to parent dir (creates the model subfolder)
            let extractDir = targetDir.deletingLastPathComponent()
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
            process.arguments = ["xzf", location.path, "-C", extractDir.path]
            try process.run()
            process.waitUntilExit()

            guard process.terminationStatus == 0 else {
                throw NSError(domain: "ModelManager", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "tar extraction failed with exit code \(process.terminationStatus)"
                ])
            }

            log.info("\(self.label) model extracted to \(self.targetDir.path)")
            completion(.success(()))
        } catch {
            log.error("\(self.label) extraction failed: \(error.localizedDescription)")
            completion(.failure(error))
        }
        session.invalidateAndCancel()
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let expected = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : expectedBytes
        let progress = min(1.0, Double(totalBytesWritten) / Double(expected))
        onProgress?(progress)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            log.error("\(self.label) download error: \(error.localizedDescription)")
            completion(.failure(error))
        }
    }
}
