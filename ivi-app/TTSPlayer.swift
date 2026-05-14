import AVFoundation
import CoreAudio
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

/// Plays streaming float32 audio from the TTS pipeline.
///
/// Key design decisions:
/// - Engine + playerNode stay running permanently once started
/// - `isAutoShutdownEnabled = false` prevents macOS from tearing down
///   the audio graph during idle (critical for Bluetooth)
/// - Bluetooth keepalive: a separate node loops silence to keep the codec
///   pipeline warm, started on hotkey press, stopped after idle cooldown
/// - Audio drains naturally through hardware — stop() only for interruption
final class TTSPlayer {
    static let shared = TTSPlayer()

    private var engine = AVAudioEngine()
    private var playerNode = AVAudioPlayerNode()
    private var keepAliveNode = AVAudioPlayerNode()
    private let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 24000,
        channels: 1,
        interleaved: false
    )!

    private let queue = DispatchQueue(label: "com.cortex.ivi.tts-player")
    private var isEngineRunning = false
    private(set) var isPlaying = false
    private var isKeepAliveActive = false
    private var configObserver: NSObjectProtocol?
    private var cooldownTimer: DispatchSourceTimer?
    private var scheduledSamples: Int = 0
    private var scheduleCount: Int = 0
    var onRouteChange: (() -> Void)?

    private static let cooldownSeconds: TimeInterval = 5

    private init() {
        setupEngine()
    }

    private func setupEngine() {
        engine.attach(playerNode)
        engine.attach(keepAliveNode)
        engine.connect(playerNode, to: engine.mainMixerNode, format: format)
        engine.connect(keepAliveNode, to: engine.mainMixerNode, format: format)
        if #available(macOS 13.0, *) {
            engine.isAutoShutdownEnabled = false
        }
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
            keepAliveNode.stop()
            engine.stop()
            cancelCooldown()
            isKeepAliveActive = false
            if let configObserver {
                NotificationCenter.default.removeObserver(configObserver)
                self.configObserver = nil
            }
            engine = AVAudioEngine()
            playerNode = AVAudioPlayerNode()
            keepAliveNode = AVAudioPlayerNode()
            isEngineRunning = false
            isPlaying = false
            setupEngine()
        }
        onRouteChange?()
    }

    private func ensureRunning() {
        guard !engine.isRunning else {
            isEngineRunning = true
            if !playerNode.isPlaying {
                playerNode.play()
            }
            return
        }
        do {
            engine.prepare()
            try engine.start()
            isEngineRunning = true
            playerNode.play()
            let outRate = engine.outputNode.outputFormat(forBus: 0).sampleRate
            let mixRate = engine.mainMixerNode.outputFormat(forBus: 0).sampleRate
            playerLog("engine started, player primed (output: \(Int(outRate))Hz, mixer: \(Int(mixRate))Hz)")
        } catch {
            playerLog("engine start FAILED: \(error.localizedDescription)")
            rebuildEngine(reason: "start failed")
        }
    }

    // MARK: - Bluetooth Keepalive

    /// Pre-warm the audio pipeline for Bluetooth devices.
    /// Call when a voice response is expected (e.g. hotkey press).
    /// No-op on wired/built-in output.
    func warmUp() {
        queue.sync {
            guard Self.isBluetoothOutput() else { return }
            cancelCooldown()
            ensureRunning()
            startKeepAlive()
            playerLog("warmup (bluetooth detected)")
        }
    }

    private func startKeepAlive() {
        guard !isKeepAliveActive else { return }
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2400)!
        buffer.frameLength = 2400
        memset(buffer.floatChannelData![0], 0, 2400 * 4)
        keepAliveNode.stop()
        keepAliveNode.play()
        keepAliveNode.scheduleBuffer(buffer, at: nil, options: .loops)
        isKeepAliveActive = true
        playerLog("keepalive started")
    }

    private func stopKeepAlive() {
        guard isKeepAliveActive else { return }
        keepAliveNode.stop()
        isKeepAliveActive = false
        playerLog("keepalive stopped")
    }

    private func startCooldown() {
        guard Self.isBluetoothOutput() else { return }
        startKeepAlive()
        cancelCooldown()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.stopKeepAlive()
            self.cooldownTimer = nil
            playerLog("cooldown expired — bluetooth released")
        }
        timer.schedule(deadline: .now() + Self.cooldownSeconds)
        timer.resume()
        cooldownTimer = timer
    }

    private func cancelCooldown() {
        cooldownTimer?.cancel()
        cooldownTimer = nil
    }

    private static func isBluetoothOutput() -> Bool {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID
        ) == noErr else { return false }

        var transportType: UInt32 = 0
        size = UInt32(MemoryLayout<UInt32>.size)
        address.mSelector = kAudioDevicePropertyTransportType
        guard AudioObjectGetPropertyData(
            deviceID, &address, 0, nil, &size, &transportType
        ) == noErr else { return false }

        return transportType == kAudioDeviceTransportTypeBluetooth
            || transportType == kAudioDeviceTransportTypeBluetoothLE
    }

    // MARK: - Playback

    /// Schedule raw float32 audio data for playback.
    /// Data is little-endian float32, 24kHz mono.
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
            cancelCooldown()
            stopKeepAlive()
            ensureRunning()
            let wasIdle = !isPlaying
            isPlaying = true
            scheduleCount += 1
            scheduledSamples += sampleCount
            playerNode.scheduleBuffer(buffer)
            if wasIdle {
                playerLog("playback started")
            }
        }
    }

    /// Signal that no more buffers will arrive for this turn.
    /// Lets audio drain fully through the hardware before resetting state.
    func finishTurn() {
        queue.sync {
            guard isPlaying, scheduleCount > 0 else { return }
            let totalMs = Int(Double(scheduledSamples) / 24.0)
            let count = scheduleCount
            let samples = scheduledSamples

            // Flush buffer: 300ms of silence on the same node so the Bluetooth AAC
            // encoder can complete its last 1024-sample frame and the transport
            // buffer drains fully before we signal "done."
            let flushFrames: AVAudioFrameCount = 7200 // 300ms at 24kHz
            let flush = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: flushFrames)!
            flush.frameLength = flushFrames
            memset(flush.floatChannelData![0], 0, Int(flushFrames) * 4)
            playerNode.scheduleBuffer(flush, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                self?.queue.async {
                    self?.isPlaying = false
                    self?.scheduledSamples = 0
                    self?.scheduleCount = 0
                    playerLog("drained — \(count) buffers, \(samples) samples (\(totalMs)ms audio)")
                    self?.startCooldown()
                }
            }
        }
    }

    /// Hard stop — interrupt playback immediately. Clears all scheduled buffers.
    /// Only use for actual interruption (user starts talking while TTS is playing).
    /// Keepalive persists through interruption to stay warm for the next response.
    func stop() {
        queue.sync {
            let totalMs = scheduledSamples > 0 ? Int(Double(scheduledSamples) / 24.0) : 0
            if scheduleCount > 0 {
                playerLog("interrupted — \(scheduleCount) buffers, \(scheduledSamples) samples (\(totalMs)ms audio)")
            }
            playerNode.stop()
            if isEngineRunning {
                playerNode.play()
            }
            isPlaying = false
            scheduledSamples = 0
            scheduleCount = 0
        }
    }
}
