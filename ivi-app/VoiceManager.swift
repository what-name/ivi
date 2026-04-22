import AVFoundation
import FluidAudio
import os

private let log = Logger(subsystem: "com.cortex.ivi", category: "Voice")

/// Push-to-talk voice input using FluidAudio (Parakeet TDT CoreML on ANE).
/// Hold Control to record, release to transcribe and send.
@MainActor
final class VoiceManager: ObservableObject {
    static let shared = VoiceManager()

    @Published var isModelLoaded = false
    @Published var isRecording = false
    @Published var isTranscribing = false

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
        log.info("AVAudioEngine allocated")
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
            Task { @MainActor in self?.invalidateEngine(reason: "configuration change") }
        }
    }

    /// Tear the engine down. Next `startRecording` lazily rebuilds it.
    private func invalidateEngine(reason: String) {
        log.info("Invalidating AVAudioEngine: \(reason, privacy: .public)")
        engineStartTask?.cancel()
        engineStartTask = nil
        if let engine = audioEngine {
            if engine.isRunning { engine.stop() }
            // Best-effort tap removal. removeTap is a no-op if none is installed.
            engine.inputNode.removeTap(onBus: 0)
        }
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
            self.configObserver = nil
        }
        audioEngine = nil
        tapInstalled = false
        isRecording = false
        audioBuffers = []
        audioLevel = 0
        audioPeak = 0
    }

    // MARK: - Model Loading

    /// Load Parakeet models. Call once at app launch.
    /// First run downloads ~800MB, subsequent loads are fast (~170ms warm).
    func loadModels() {
        guard !isModelLoaded else { return }
        log.info("Loading Parakeet models...")

        Task.detached(priority: .userInitiated) {
            do {
                let models = try await AsrModels.downloadAndLoad()
                let manager = AsrManager(config: .default)
                try await manager.initialize(models: models)

                await MainActor.run {
                    self.models = models
                    self.asrManager = manager
                    self.isModelLoaded = true
                    log.info("Parakeet models loaded")
                }
            } catch {
                log.error("Failed to load models: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Recording

    func startRecording() {
        guard isModelLoaded, !isRecording else { return }

        // Fallback if warmUp wasn't called — construct on the fly.
        if audioEngine == nil {
            let engine = AVAudioEngine()
            audioEngine = engine
            observeConfigurationChange(on: engine)
        }
        guard let engine = audioEngine else { return }

        audioBuffers = []
        audioLevel = 0
        audioPeak = 0

        let inputNode = engine.inputNode
        // Read format fresh every time — sample rate can change under us
        // (AirPods connect, external interface swap) even without the config-
        // change notification firing in time for the next press.
        let format = inputNode.outputFormat(forBus: 0)

        // Defensive: clear any lingering tap before installing. removeTap is a
        // safe no-op when no tap is installed. Catches state desync gaps the
        // config-change observer might miss (race between notification and
        // user pressing the hotkey).
        inputNode.removeTap(onBus: 0)
        tapInstalled = false

        // installTap throws NSException on invalid state (tap already installed,
        // bad format, engine in unrecoverable state). Swift can't catch
        // NSException natively, so without this shim the app dies with SIGABRT.
        // With it, we rebuild the engine and let the user retry.
        var installError: NSError?
        let installed = ObjCExceptionTry({
            inputNode.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
                guard let self else { return }
                self.audioBuffers.append(buffer)

                // Perceptual amplitude curve — human hearing is logarithmic,
                // so linear scaling wastes the visible range on quiet speech.
                // pow(x, 0.45) stretches quiet end, compresses loud end.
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
            log.error("installTap threw NSException: \(reason, privacy: .public) — rebuilding engine")
            invalidateEngine(reason: "installTap NSException: \(reason)")
            return
        }

        tapInstalled = true
        isRecording = true

        // engine.start() can block 50–150ms on cold hardware / first run;
        // move it off the main thread so the notch animation is not starved.
        engineStartTask = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                // prepare() must be called after installTap — it preallocates
                // resources for the graph as currently configured. Skipping
                // this causes start() to fail on the first real recording.
                engine.prepare()
                try engine.start()
                await MainActor.run {
                    log.info("Recording engine started")
                }
            } catch {
                let message = error.localizedDescription
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    log.error("Failed to start recording: \(message, privacy: .public)")
                    if self.tapInstalled {
                        inputNode.removeTap(onBus: 0)
                        self.tapInstalled = false
                    }
                    self.isRecording = false
                }
            }
        }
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
            // Don't re-prepare here — prepare() with no tap installed is what
            // put the engine into the -10867 state. Let the next startRecording
            // install its tap, then prepare() inside the Task before start().
        }

        isRecording = false
        audioBuffers = []
        audioLevel = 0
        audioPeak = 0
        log.info("Recording cancelled")
    }

    /// Stop recording, transcribe, return text. Returns nil if no speech detected.
    func stopAndTranscribe() async -> String? {
        guard isRecording else { return nil }

        // If engine.start() is still in flight (user released within 50-150ms
        // of commit on a cold start), wait for it so we don't race the stop.
        await engineStartTask?.value
        engineStartTask = nil

        guard let engine = audioEngine else {
            isRecording = false
            return nil
        }

        // Stop capture but keep the engine alive for next use.
        if engine.isRunning { engine.stop() }
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        // Skip re-prepare here — next startRecording will install a tap and
        // prepare() inside its Task just before start().

        isRecording = false
        audioLevel = 0
        audioPeak = 0
        log.info("Recording stopped, \(self.audioBuffers.count) buffers captured")

        // TODO: play stop sound

        guard let asr = asrManager, !audioBuffers.isEmpty else { return nil }

        // Merge buffers into one
        guard let merged = mergeBuffers(audioBuffers) else {
            log.error("Failed to merge audio buffers")
            return nil
        }
        audioBuffers = []

        let duration = Float(merged.frameLength) / Float(merged.format.sampleRate)
        let rms = rmsLevel(merged)
        log.info("Audio: \(String(format: "%.2f", duration))s, RMS: \(String(format: "%.4f", rms))")

        // Parakeet requires ≥1s of audio. Pad short recordings with silence.
        let audioToTranscribe: AVAudioPCMBuffer
        if duration < 1.0 {
            log.info("Padding audio from \(String(format: "%.2f", duration))s to 1.0s")
            audioToTranscribe = padToMinimumDuration(merged, minSeconds: 1.0) ?? merged
        } else {
            audioToTranscribe = merged
        }

        // Transcribe
        isTranscribing = true
        let startTime = CFAbsoluteTimeGetCurrent()

        do {
            let result = try await asr.transcribe(audioToTranscribe, source: .microphone)
            let elapsed = (CFAbsoluteTimeGetCurrent() - startTime) * 1000
            // NOTE: isTranscribing intentionally left true here — App.swift
            // clears it *after* submit() fires so currentMode stays continuous
            // (.thinking) through the handoff. If called from a path that
            // doesn't set isTranscribing, the caller owns the lifecycle.

            var text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            log.info("Transcribed in \(Int(elapsed))ms: \(text.prefix(80))")

            // Normalize "Ivy"/"ivy"/"IVY" → "ivi" (STT misrecognizes the name)
            text = Self.normalizeIviName(text)

            return text.isEmpty ? nil : text
        } catch {
            log.error("Transcription failed: \(error.localizedDescription)")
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
