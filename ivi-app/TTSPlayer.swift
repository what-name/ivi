import AVFoundation
import os

private let log = Logger(subsystem: "com.cortex.ivi", category: "TTSPlayer")

/// Plays streaming float32 audio from the TTS sidecar.
/// Owns a separate AVAudioEngine from VoiceManager to avoid lifecycle coupling.
final class TTSPlayer {
    static let shared = TTSPlayer()

    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 24000,
        channels: 1,
        interleaved: false
    )!

    private var isEngineRunning = false
    private(set) var isPlaying = false

    private init() {
        engine.attach(playerNode)
        engine.connect(playerNode, to: engine.mainMixerNode, format: format)
    }

    func start() {
        guard !isEngineRunning else { return }
        do {
            engine.prepare()
            try engine.start()
            isEngineRunning = true
            log.info("Audio engine started")
        } catch {
            log.error("Failed to start audio engine: \(error.localizedDescription)")
        }
    }

    /// Schedule raw float32 audio data for playback.
    /// Data is little-endian float32, 24kHz mono — straight from the TTS sidecar.
    func scheduleAudio(_ data: Data) {
        guard !data.isEmpty else { return }
        let sampleCount = data.count / 4 // 4 bytes per float32
        guard sampleCount > 0 else { return }

        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sampleCount)) else {
            log.error("Failed to create PCM buffer for \(sampleCount) samples")
            return
        }
        buffer.frameLength = AVAudioFrameCount(sampleCount)

        data.withUnsafeBytes { raw in
            if let src = raw.baseAddress {
                memcpy(buffer.floatChannelData![0], src, data.count)
            }
        }

        if !isEngineRunning { start() }
        if !playerNode.isPlaying {
            playerNode.play()
            isPlaying = true
        }

        playerNode.scheduleBuffer(buffer)
    }

    /// Schedule a buffer and get notified when it finishes playing.
    func scheduleAudio(_ data: Data, completion: @escaping () -> Void) {
        guard !data.isEmpty else { completion(); return }
        let sampleCount = data.count / 4
        guard sampleCount > 0 else { completion(); return }

        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sampleCount)) else {
            completion()
            return
        }
        buffer.frameLength = AVAudioFrameCount(sampleCount)

        data.withUnsafeBytes { raw in
            if let src = raw.baseAddress {
                memcpy(buffer.floatChannelData![0], src, data.count)
            }
        }

        if !isEngineRunning { start() }
        if !playerNode.isPlaying {
            playerNode.play()
            isPlaying = true
        }

        playerNode.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { _ in
            completion()
        }
    }

    /// Stop playback immediately — clears all scheduled buffers.
    func stop() {
        playerNode.stop()
        isPlaying = false
        log.info("Playback stopped")
    }
}
