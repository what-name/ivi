import AVFoundation
import FluidAudio
import os

private let log = Logger(subsystem: "com.cortex.notchai", category: "Voice")

/// Push-to-talk voice input using FluidAudio (Parakeet TDT CoreML on ANE).
/// Hold Option+Space to record, release to transcribe and send.
@MainActor
final class VoiceManager: ObservableObject {
    static let shared = VoiceManager()

    @Published var isModelLoaded = false
    @Published var isRecording = false
    @Published var isTranscribing = false

    private var asrManager: AsrManager?
    private var models: AsrModels?

    private var audioEngine: AVAudioEngine?
    private var audioBuffers: [AVAudioPCMBuffer] = []

    private init() {}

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

        do {
            let engine = AVAudioEngine()
            let inputNode = engine.inputNode
            let format = inputNode.outputFormat(forBus: 0)

            audioBuffers = []

            inputNode.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
                // Accumulate buffers on the audio thread
                self?.audioBuffers.append(buffer)
            }

            engine.prepare()
            try engine.start()
            audioEngine = engine
            isRecording = true
            log.info("Recording started")

            // TODO: play start sound
        } catch {
            log.error("Failed to start recording: \(error.localizedDescription)")
        }
    }

    /// Stop recording, transcribe, return text. Returns nil if no speech detected.
    func stopAndTranscribe() async -> String? {
        guard isRecording, let engine = audioEngine else { return nil }

        // Stop capture
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        audioEngine = nil
        isRecording = false
        log.info("Recording stopped, \(self.audioBuffers.count) buffers captured")

        // TODO: play stop sound

        guard let asr = asrManager, !audioBuffers.isEmpty else { return nil }

        // Merge buffers into one
        guard let merged = mergeBuffers(audioBuffers) else {
            log.error("Failed to merge audio buffers")
            return nil
        }
        audioBuffers = []

        // Check if audio is basically silence — skip transcription if so
        if audioIsSilent(merged) {
            log.info("Audio is silence — skipping transcription (accidental hold)")
            return nil
        }

        // Transcribe
        isTranscribing = true
        let startTime = CFAbsoluteTimeGetCurrent()

        do {
            let result = try await asr.transcribe(merged, source: .microphone)
            let elapsed = (CFAbsoluteTimeGetCurrent() - startTime) * 1000
            isTranscribing = false

            let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            log.info("Transcribed in \(Int(elapsed))ms: \(text.prefix(80))")

            return text.isEmpty ? nil : text
        } catch {
            log.error("Transcription failed: \(error.localizedDescription)")
            isTranscribing = false
            return nil
        }
    }

    // MARK: - Audio Analysis

    /// Check if audio buffer is essentially silence (RMS below threshold).
    /// Catches accidental holds where user didn't actually speak.
    private func audioIsSilent(_ buffer: AVAudioPCMBuffer, threshold: Float = 0.01) -> Bool {
        guard let channelData = buffer.floatChannelData?[0] else { return true }
        let count = Int(buffer.frameLength)
        guard count > 0 else { return true }

        var sum: Float = 0
        for i in 0..<count {
            let s = channelData[i]
            sum += s * s
        }
        let rms = sqrt(sum / Float(count))
        return rms < threshold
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
