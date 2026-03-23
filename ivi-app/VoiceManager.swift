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

    /// Cancel recording without transcribing (e.g., user started Ctrl+key combo).
    func cancelRecording() {
        guard isRecording, let engine = audioEngine else { return }
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        audioEngine = nil
        isRecording = false
        audioBuffers = []
        log.info("Recording cancelled")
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
            isTranscribing = false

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
