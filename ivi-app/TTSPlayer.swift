import AVFoundation
import os

private let log = Logger(subsystem: "com.cortex.ivi", category: "TTSPlayer")

private let playerLogDateFormatter: DateFormatter = {
    let df = DateFormatter()
    df.dateFormat = "HH:mm:ss.SSS"
    return df
}()

private func playerLog(_ message: String) {
    let line = "[Player \(playerLogDateFormatter.string(from: Date()))] \(message)\n"
    guard let data = line.data(using: .utf8) else { return }
    let logDir = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Logs/ivi")
    let logFile = logDir.appendingPathComponent("swift.log")
    if let fp = fopen(logFile.path, "a") {
        fwrite((data as NSData).bytes, 1, data.count, fp)
        fclose(fp)
    }
}

/// Plays streaming float32 audio from the TTS sidecar.
/// Owns a separate AVAudioEngine from VoiceManager to avoid lifecycle coupling.
/// Handles audio route changes (AirPods disconnect, speaker switch) by rebuilding the engine.
final class TTSPlayer {
    static let shared = TTSPlayer()

    private var engine = AVAudioEngine()
    private var playerNode = AVAudioPlayerNode()
    private let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 24000,
        channels: 1,
        interleaved: false
    )!

    private let queue = DispatchQueue(label: "com.cortex.ivi.tts-player")
    private var isEngineRunning = false
    private(set) var isPlaying = false
    private var configObserver: NSObjectProtocol?
    private var scheduledSamples: Int = 0
    private var scheduleCount: Int = 0
    var onRouteChange: (() -> Void)?

    private init() {
        setupEngine()
    }

    private func setupEngine() {
        engine.attach(playerNode)
        engine.connect(playerNode, to: engine.mainMixerNode, format: format)
        observeConfigurationChange()
    }

    private func observeConfigurationChange() {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            self?.rebuildEngine(reason: "audio route change")
        }
    }

    private func rebuildEngine(reason: String) {
        queue.sync {
            log.info("Rebuilding audio engine: \(reason, privacy: .public)")
            playerNode.stop()
            engine.stop()
            if let configObserver {
                NotificationCenter.default.removeObserver(configObserver)
                self.configObserver = nil
            }
            engine = AVAudioEngine()
            playerNode = AVAudioPlayerNode()
            isEngineRunning = false
            isPlaying = false
            setupEngine()
        }
        onRouteChange?()
    }

    private func ensureRunning() {
        guard !isEngineRunning else { return }
        do {
            engine.prepare()
            try engine.start()
            isEngineRunning = true
            playerLog("engine started")
        } catch {
            playerLog("engine start FAILED: \(error.localizedDescription)")
            rebuildEngine(reason: "start failed")
        }
    }

    /// Schedule raw float32 audio data for playback.
    /// Data is little-endian float32, 24kHz mono — straight from the TTS sidecar.
    func scheduleAudio(_ data: Data) {
        guard !data.isEmpty else { return }
        let sampleCount = data.count / 4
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

        queue.sync {
            let wasCold = !isEngineRunning
            ensureRunning()
            if !playerNode.isPlaying {
                playerNode.play()
                isPlaying = true
                playerLog("playback started (engine was \(wasCold ? "cold" : "warm"))")
            }
            scheduleCount += 1
            scheduledSamples += sampleCount
            playerNode.scheduleBuffer(buffer)
        }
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

        queue.sync {
            ensureRunning()
            if !playerNode.isPlaying {
                playerNode.play()
                isPlaying = true
            }
            playerNode.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { _ in
                completion()
            }
        }
    }

    /// Stop playback immediately — clears all scheduled buffers.
    func stop() {
        queue.sync {
            let totalMs = scheduledSamples > 0 ? Int(Double(scheduledSamples) / 24.0) : 0
            if scheduleCount > 0 {
                playerLog("stopped — \(scheduleCount) buffers, \(scheduledSamples) samples (\(totalMs)ms audio)")
            }
            playerNode.stop()
            isPlaying = false
            scheduledSamples = 0
            scheduleCount = 0
        }
    }
}
