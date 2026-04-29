import AVFoundation
import FluidAudio

private func voiceLog(_ message: String) {
    let df = DateFormatter()
    df.dateFormat = "HH:mm:ss.SSS"
    let line = "[Voice \(df.string(from: Date()))] \(message)\n"
    guard let data = line.data(using: .utf8) else { return }
    let logDir = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Logs/ivi")
    let logFile = logDir.appendingPathComponent("swift.log")
    if let fp = fopen(logFile.path, "a") {
        fwrite((data as NSData).bytes, 1, data.count, fp)
        fclose(fp)
    }
}

/// Push-to-talk voice input using FluidAudio (Parakeet TDT CoreML on ANE).
/// Hold Control to record, release to transcribe and send.
@MainActor
final class VoiceManager: ObservableObject {
    static let shared = VoiceManager()

    @Published var isModelLoaded = false
    @Published var isRecording = false
    @Published var isTranscribing = false
    @Published var isVoiceLoading = false

    /// Live mic amplitude during recording (0...1 after scaling). Smoothed RMS.
    /// Drives the DashMascot pulse.
    @Published var audioLevel: Float = 0
    /// Fast-decaying peak for snap-on-loud-syllable effect.
    @Published var audioPeak: Float = 0

    private var asrManager: AsrManager?
    private var models: AsrModels?

    /// Kept alive across recordings — `.prepare()`ing a reused engine is fast,
    /// `AVAudioEngine()`+`.prepare()` fresh takes 20-60ms on first run.
    private var audioEngine: AVAudioEngine?
    private var tapInstalled: Bool = false
    /// Off-main task that calls `engine.start()` — cancellable so a fast release
    /// after commit doesn't leave the engine running after cancel/stop fired.
    private var engineStartTask: Task<Void, Never>?
    private let bufferLock = NSLock()
    private var audioBuffers: [AVAudioPCMBuffer] = []

    private init() {}

    // MARK: - Pre-warm

    /// Allocate the `AVAudioEngine` at launch so the first record doesn't pay
    /// the `AVAudioEngine()` construction cost. Deliberately does NOT call
    /// `.prepare()` or touch any node — preparing with only `outputNode`
    /// referenced leaves the engine in a state where a later `inputNode` tap
    /// fails to `start()` with error -10867 (kAudioUnitErr_Uninitialized).
    /// prepare() runs just-in-time inside `startRecording`'s detached task,
    /// after the input tap is installed.
    func warmUp() {
        guard audioEngine == nil else { return }
        let engine = AVAudioEngine()
        audioEngine = engine
        observeConfigurationChange(on: engine)
        voiceLog("AVAudioEngine allocated")
    }

    // MARK: - Engine invalidation (sleep/wake, device swap, route change)

    /// CoreAudio fires `.AVAudioEngineConfigurationChange` when the graph is
    /// invalidated — headphones (un)plugged, AirPods connect, sleep/wake,
    /// sample-rate change, media services reset. After that notification the
    /// engine is no longer usable; next `startRecording` will throw NSException
    /// from `installTap` (our previous crash pattern). Observing the event lets
    /// us tear the engine down *before* the user hits the hotkey, so recording
    /// just rebuilds fresh on the next press instead of killing the app.
    private var configObserver: NSObjectProtocol?
    private func observeConfigurationChange(on engine: AVAudioEngine) {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.engineStartTask != nil {
                    voiceLog("Config change during engine startup — deferring to startTask completion")
                    return
                }
                self.invalidateEngine(reason: "configuration change")
            }
        }
    }

    /// Tear the engine down. Next `startRecording` lazily rebuilds it.
    private func invalidateEngine(reason: String) {
        voiceLog("Invalidating engine: \(reason)")
        engineStartTask?.cancel()
        engineStartTask = nil
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
            self.configObserver = nil
        }
        if let engine = audioEngine {
            if engine.isRunning { engine.stop() }
            if tapInstalled { engine.inputNode.removeTap(onBus: 0) }
            engine.reset()
        }
        audioEngine = nil
        tapInstalled = false
        isRecording = false
        NotchState.shared.isRecording = false
        bufferLock.lock()
        audioBuffers = []
        bufferLock.unlock()
        audioLevel = 0
        audioPeak = 0
    }

    // MARK: - Model Loading

    /// Load Parakeet models. Call once at app launch.
    /// First run downloads ~800MB, subsequent loads are fast (~170ms warm).
    func loadModels() {
        guard !isModelLoaded else { return }
        let start = CFAbsoluteTimeGetCurrent()
        voiceLog("Loading Parakeet models...")

        Task.detached(priority: .userInitiated) {
            do {
                let models = try await AsrModels.downloadAndLoad()
                let dlMs = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
                let manager = AsrManager(config: .default)
                try await manager.initialize(models: models)
                let totalMs = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)

                await MainActor.run {
                    self.models = models
                    self.asrManager = manager
                    self.isModelLoaded = true
                    self.isVoiceLoading = false
                    voiceLog("Parakeet models loaded in \(totalMs)ms (download+compile: \(dlMs)ms)")
                }
            } catch {
                let elapsed = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
                voiceLog("FATAL: Model load failed after \(elapsed)ms — \(error.localizedDescription). Recording will not work until restart.")
            }
        }
    }

    // MARK: - Recording

    /// Returns true if recording actually started, false if blocked.
    @discardableResult
    func startRecording() -> Bool {
        if !isModelLoaded {
            voiceLog("startRecording BLOCKED — models not loaded")
            isVoiceLoading = true
            return false
        }
        AppDelegate.shared?.ensureTTSSidecarRunning()

        if isRecording {
            voiceLog("startRecording — isRecording stuck true, force-resetting")
            invalidateEngine(reason: "isRecording stuck true")
        }

        if audioEngine == nil {
            let engine = AVAudioEngine()
            audioEngine = engine
            observeConfigurationChange(on: engine)
            voiceLog("AVAudioEngine constructed on-demand")
        }
        guard let engine = audioEngine else {
            voiceLog("startRecording FAILED — audioEngine nil after construction")
            return false
        }

        bufferLock.lock()
        audioBuffers = []
        bufferLock.unlock()
        audioLevel = 0
        audioPeak = 0

        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)

        if format.channelCount == 0 || format.sampleRate == 0 {
            voiceLog("startRecording FAILED — degenerate format: \(format.channelCount)ch \(format.sampleRate)Hz. Rebuilding engine.")
            invalidateEngine(reason: "degenerate format \(format.channelCount)ch \(format.sampleRate)Hz")
            return false
        }

        inputNode.removeTap(onBus: 0)
        tapInstalled = false

        var installError: NSError?
        let installed = ObjCExceptionTry({
            inputNode.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
                guard let self else { return }
                self.bufferLock.lock()
                self.audioBuffers.append(buffer)
                self.bufferLock.unlock()

                let rms = Self.rmsStatic(buffer)
                let peak = Self.peakStatic(buffer)
                let scaledLevel = min(1.0, Float(pow(Double(rms), 0.45)) * 2.0)
                let scaledPeak  = min(1.0, Float(pow(Double(peak), 0.5))  * 1.8)

                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let smooth: Float = 0.55
                    self.audioLevel = self.audioLevel * (1 - smooth) + scaledLevel * smooth
                    self.audioPeak *= 0.55
                    if scaledPeak > self.audioPeak { self.audioPeak = scaledPeak }
                }
            }
        }, &installError)

        if !installed {
            let reason = installError?.localizedDescription ?? "unknown"
            voiceLog("installTap NSException: \(reason) — rebuilding engine")
            invalidateEngine(reason: "installTap NSException: \(reason)")
            return false
        }

        tapInstalled = true
        voiceLog("Tap installed — \(format.channelCount)ch \(Int(format.sampleRate))Hz, starting engine...")

        engineStartTask = Task.detached(priority: .userInitiated) { [weak self] in
            var prepareError: NSError?
            let prepared = ObjCExceptionTry({
                engine.prepare()
            }, &prepareError)

            if !prepared {
                let reason = prepareError?.localizedDescription ?? "unknown"
                await MainActor.run { [weak self] in
                    voiceLog("engine.prepare() NSException: \(reason) — invalidating")
                    self?.invalidateEngine(reason: "prepare NSException: \(reason)")
                }
                return
            }

            guard !Task.isCancelled else { return }

            do {
                try engine.start()
                await MainActor.run { [weak self] in
                    guard let self, !Task.isCancelled else { return }
                    self.isRecording = true
                    NotchState.shared.isRecording = true
                    voiceLog("Engine running — isRecording=true")
                }
            } catch {
                let message = error.localizedDescription
                await MainActor.run { [weak self] in
                    voiceLog("engine.start() failed: \(message) — invalidating")
                    self?.invalidateEngine(reason: "start failed: \(message)")
                }
            }
        }
        return true
    }

    /// Cancel recording without transcribing (e.g., user started Ctrl+key combo).
    func cancelRecording() {
        engineStartTask?.cancel()
        engineStartTask = nil

        if let engine = audioEngine {
            if engine.isRunning { engine.stop() }
            if tapInstalled {
                engine.inputNode.removeTap(onBus: 0)
                tapInstalled = false
            }
        }

        isRecording = false
        NotchState.shared.isRecording = false
        bufferLock.lock()
        audioBuffers = []
        bufferLock.unlock()
        audioLevel = 0
        audioPeak = 0
        voiceLog("Recording cancelled")
    }

    /// Stop recording, transcribe, return text. Returns nil if no speech detected.
    func stopAndTranscribe() async -> String? {
        if let task = engineStartTask {
            await task.value
            engineStartTask = nil
        }

        guard isRecording else {
            voiceLog("stopAndTranscribe — not recording, returning nil")
            NotchState.shared.isRecording = false
            return nil
        }

        guard let engine = audioEngine else {
            voiceLog("stopAndTranscribe — engine nil, returning nil")
            isRecording = false
            NotchState.shared.isRecording = false
            return nil
        }

        if engine.isRunning { engine.stop() }
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }

        isRecording = false
        NotchState.shared.isRecording = false
        audioLevel = 0
        audioPeak = 0

        bufferLock.lock()
        let capturedBuffers = audioBuffers
        audioBuffers = []
        bufferLock.unlock()

        voiceLog("Recording stopped — \(capturedBuffers.count) buffers captured")

        guard let asr = asrManager, !capturedBuffers.isEmpty else {
            if asrManager == nil { voiceLog("stopAndTranscribe — asrManager nil") }
            if capturedBuffers.isEmpty { voiceLog("stopAndTranscribe — 0 buffers, nothing to transcribe") }
            return nil
        }

        guard let merged = mergeBuffers(capturedBuffers) else {
            voiceLog("stopAndTranscribe — buffer merge failed")
            return nil
        }

        let duration = Float(merged.frameLength) / Float(merged.format.sampleRate)
        let rms = rmsLevel(merged)
        voiceLog("Audio: \(String(format: "%.2f", duration))s, RMS: \(String(format: "%.4f", rms))")

        let audioToTranscribe: AVAudioPCMBuffer
        if duration < 1.0 {
            voiceLog("Padding audio from \(String(format: "%.2f", duration))s to 1.0s")
            audioToTranscribe = padToMinimumDuration(merged, minSeconds: 1.0) ?? merged
        } else {
            audioToTranscribe = merged
        }

        isTranscribing = true
        let startTime = CFAbsoluteTimeGetCurrent()

        do {
            let result = try await asr.transcribe(audioToTranscribe, source: .microphone)
            let elapsed = (CFAbsoluteTimeGetCurrent() - startTime) * 1000

            var text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            voiceLog("Transcribed in \(Int(elapsed))ms: \(text.prefix(80))")

            text = Self.normalizeIviName(text)

            return text.isEmpty ? nil : text
        } catch {
            voiceLog("Transcription FAILED: \(error.localizedDescription)")
            isTranscribing = false
            return nil
        }
    }

    // MARK: - Text Normalization

    /// Replace common STT misrecognitions of "ivi" (Ivy, ivy, IVY, I.V., etc.)
    private static func normalizeIviName(_ text: String) -> String {
        // Word-boundary replacement: "Ivy" in all case variants → "ivi"
        // Also catches "I.V." and "I.V.I." style transcriptions
        var result = text
        // \b word boundaries, case-insensitive
        if let regex = try? NSRegularExpression(pattern: "\\bivy\\b", options: .caseInsensitive) {
            result = regex.stringByReplacingMatches(in: result, range: NSRange(result.startIndex..., in: result), withTemplate: "ivi")
        }
        if let regex = try? NSRegularExpression(pattern: "\\bi\\.?v\\.?i\\.?\\b", options: .caseInsensitive) {
            result = regex.stringByReplacingMatches(in: result, range: NSRange(result.startIndex..., in: result), withTemplate: "ivi")
        }
        return result
    }

    // MARK: - Audio Analysis

    /// Compute RMS level of audio buffer (for diagnostics).
    private func rmsLevel(_ buffer: AVAudioPCMBuffer) -> Float {
        Self.rmsStatic(buffer)
    }

    /// Static RMS — called from audio thread tap; no self capture.
    fileprivate static func rmsStatic(_ buffer: AVAudioPCMBuffer) -> Float {
        guard let channelData = buffer.floatChannelData?[0] else { return 0 }
        let count = Int(buffer.frameLength)
        guard count > 0 else { return 0 }
        var sum: Float = 0
        for i in 0..<count {
            let s = channelData[i]
            sum += s * s
        }
        return sqrt(sum / Float(count))
    }

    /// Absolute peak amplitude in the buffer.
    fileprivate static func peakStatic(_ buffer: AVAudioPCMBuffer) -> Float {
        guard let channelData = buffer.floatChannelData?[0] else { return 0 }
        let count = Int(buffer.frameLength)
        guard count > 0 else { return 0 }
        var peak: Float = 0
        for i in 0..<count {
            let v = abs(channelData[i])
            if v > peak { peak = v }
        }
        return peak
    }

    // MARK: - Audio Padding

    /// Pad buffer with trailing silence to meet Parakeet's minimum duration.
    private func padToMinimumDuration(_ buffer: AVAudioPCMBuffer, minSeconds: Float) -> AVAudioPCMBuffer? {
        let sampleRate = Float(buffer.format.sampleRate)
        let minFrames = AVAudioFrameCount(minSeconds * sampleRate)
        guard buffer.frameLength < minFrames else { return buffer }

        guard let padded = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: minFrames) else {
            return nil
        }

        // Copy original audio
        if let src = buffer.floatChannelData, let dst = padded.floatChannelData {
            for ch in 0..<Int(buffer.format.channelCount) {
                dst[ch].update(from: src[ch], count: Int(buffer.frameLength))
                // Zero-fill the rest (silence)
                dst[ch].advanced(by: Int(buffer.frameLength))
                    .update(repeating: 0, count: Int(minFrames - buffer.frameLength))
            }
        }
        padded.frameLength = minFrames
        return padded
    }

    // MARK: - Audio Buffer Merging

    private func mergeBuffers(_ buffers: [AVAudioPCMBuffer]) -> AVAudioPCMBuffer? {
        guard let first = buffers.first else { return nil }
        let format = first.format
        let totalFrames = buffers.reduce(0) { $0 + AVAudioFrameCount($1.frameLength) }

        guard let merged = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: totalFrames) else {
            return nil
        }

        var offset: AVAudioFrameCount = 0
        for buf in buffers {
            let frames = buf.frameLength
            guard let srcData = buf.floatChannelData, let dstData = merged.floatChannelData else { continue }
            for ch in 0..<Int(format.channelCount) {
                dstData[ch].advanced(by: Int(offset)).update(from: srcData[ch], count: Int(frames))
            }
            offset += frames
        }
        merged.frameLength = totalFrames

        return merged
    }
}
