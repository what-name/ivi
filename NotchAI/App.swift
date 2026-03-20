import AppKit
import Carbon
import os
import SwiftUI

private let logger = Logger(subsystem: "com.cortex.notchai", category: "App")

@main
struct NotchAIApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        Settings {
            EmptyView()
        }
    }
}

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private var eventTap: CFMachPort?
    private var sidecarProcess: Process?

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppDelegate.shared = self

        // Load speech models in background
        VoiceManager.shared.loadModels()

        // Menu bar icon
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem?.button {
            button.image = NSImage(systemSymbolName: "brain.head.profile", accessibilityDescription: "NotchAI")
        }

        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "Toggle (⌥ Space)", action: #selector(toggleNotch), keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(quitApp), keyEquivalent: "q"))
        statusItem?.menu = menu

        requestAccessibilityIfNeeded()
        setupFallbackMonitors()
        setupEventTap()

        // Launch sidecar
        launchSidecar()
    }

    func applicationWillTerminate(_ notification: Notification) {
        killSidecar()
    }

    // MARK: - Sidecar Management

    private func launchSidecar() {
        // Kill anything holding port 52945 from a previous run
        killExistingOnPort()

        let sidecarDir = findSidecarDir()
        guard let sidecarDir else {
            logger.error("Could not find sidecar directory")
            return
        }

        let bunPath = findBun()
        guard let bunPath else {
            logger.error("Could not find bun binary")
            return
        }

        let serverPath = sidecarDir.appendingPathComponent("server.ts").path

        logger.info("Launching sidecar: \(bunPath) run \(serverPath)")

        let process = Process()
        process.executableURL = URL(fileURLWithPath: bunPath)
        process.arguments = ["run", serverPath]
        process.currentDirectoryURL = sidecarDir

        // Log sidecar output to file
        let logDir = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Logs/ivi")
        try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let logFile = logDir.appendingPathComponent("sidecar.log")
        if !FileManager.default.fileExists(atPath: logFile.path) {
            FileManager.default.createFile(atPath: logFile.path, contents: nil)
        }
        let handle = try? FileHandle(forWritingTo: logFile)
        handle?.seekToEndOfFile()

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        // Stream sidecar output to log file
        pipe.fileHandleForReading.readabilityHandler = { fh in
            let data = fh.availableData
            if !data.isEmpty {
                handle?.write(data)
                if let text = String(data: data, encoding: .utf8) {
                    for line in text.split(separator: "\n") {
                        logger.info("sidecar: \(line)")
                    }
                }
            }
        }

        process.terminationHandler = { [weak self] proc in
            logger.warning("Sidecar exited with code \(proc.terminationStatus)")
            // Auto-restart after 3 seconds
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                self?.launchSidecar()
            }
        }

        do {
            try process.run()
            sidecarProcess = process
            logger.info("Sidecar PID: \(process.processIdentifier)")

            // Poll for port to be open, then mark sidecar as connected
            waitForPort(52945, attempts: 20, interval: 0.5) {
                logger.info("Port 52945 is open — sidecar ready")
                ClaudeService.shared.connect()
            }
        } catch {
            logger.error("Failed to launch sidecar: \(error)")
        }
    }

    /// Poll until port is listening, then call completion on main queue
    private func waitForPort(_ port: UInt16, attempts: Int, interval: TimeInterval, completion: @escaping () -> Void) {
        guard attempts > 0 else {
            logger.error("Port \(port) never opened — giving up")
            return
        }

        DispatchQueue.global().async {
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")

            let sock = socket(AF_INET, SOCK_STREAM, 0)
            guard sock >= 0 else {
                DispatchQueue.main.asyncAfter(deadline: .now() + interval) {
                    self.waitForPort(port, attempts: attempts - 1, interval: interval, completion: completion)
                }
                return
            }

            let result = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.connect(sock, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            close(sock)

            if result == 0 {
                DispatchQueue.main.async { completion() }
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + interval) {
                    self.waitForPort(port, attempts: attempts - 1, interval: interval, completion: completion)
                }
            }
        }
    }

    private func killExistingOnPort() {
        let pipe = Pipe()
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        proc.arguments = ["-ti", ":52945"]
        proc.standardOutput = pipe
        proc.standardError = Pipe()
        try? proc.run()
        proc.waitUntilExit()

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        if let output = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !output.isEmpty {
            for pidStr in output.split(separator: "\n") {
                if let pid = Int32(pidStr), pid != ProcessInfo.processInfo.processIdentifier {
                    logger.info("Killing existing process on port 52945: PID \(pid)")
                    kill(pid, SIGTERM)
                }
            }
            // Give processes time to die
            Thread.sleep(forTimeInterval: 0.5)
        }
    }

    private func killSidecar() {
        if let proc = sidecarProcess, proc.isRunning {
            proc.terminationHandler = nil // Don't auto-restart on quit
            proc.terminate()
            logger.info("Sidecar terminated")
        }
    }

    private func findSidecarDir() -> URL? {
        // Check relative to the app bundle first, then known paths
        let knownPath = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Desktop/Files/AI/ivi/sidecar")
        if FileManager.default.fileExists(atPath: knownPath.appendingPathComponent("server.ts").path) {
            return knownPath
        }
        return nil
    }

    private func findBun() -> String? {
        let paths = [
            "\(NSHomeDirectory())/.bun/bin/bun",
            "/usr/local/bin/bun",
            "/opt/homebrew/bin/bun",
        ]
        return paths.first { FileManager.default.fileExists(atPath: $0) }
    }

    // MARK: - Hotkey

    /// Track Option+Space hold state for push-to-talk
    private var optionSpaceDownTime: Date?
    private var isVoiceRecording = false
    private static let holdThreshold: TimeInterval = 0.2 // 200ms
    /// Whether we consumed the Option+Space keyDown — only consume the matching keyUp when true.
    /// Accessed only from the event tap's runloop thread, so no synchronization needed.
    nonisolated(unsafe) private static var optionSpaceActive = false

    private func requestAccessibilityIfNeeded() {
        let trusted = AXIsProcessTrustedWithOptions(
            [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary
        )
        logger.info("Accessibility trusted: \(trusted)")
    }

    private func setupEventTap() {
        // Listen for both keyDown AND keyUp to detect hold vs tap
        let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue) | (1 << CGEventType.flagsChanged.rawValue)

        let callback: CGEventTapCallBack = { proxy, type, event, refcon in
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let refcon = refcon {
                    let tap = Unmanaged<AnyObject>.fromOpaque(refcon).takeUnretainedValue() as! CFMachPort
                    CGEvent.tapEnable(tap: tap, enable: true)
                }
                return Unmanaged.passUnretained(event)
            }

            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            let flags = event.flags
            let isOptionSpace = keyCode == 49 && flags.contains(.maskAlternate) &&
                !flags.contains(.maskCommand) && !flags.contains(.maskControl) && !flags.contains(.maskShift)

            // Option+Space keyDown — consume it, mark active
            if type == .keyDown && isOptionSpace {
                AppDelegate.optionSpaceActive = true
                DispatchQueue.main.async {
                    AppDelegate.shared?.handleOptionSpaceDown()
                }
                return nil
            }

            // Space keyUp — only consume if WE consumed the matching keyDown
            if type == .keyUp && keyCode == 49 && AppDelegate.optionSpaceActive {
                AppDelegate.optionSpaceActive = false
                DispatchQueue.main.async {
                    AppDelegate.shared?.handleOptionSpaceUp()
                }
                return nil
            }

            // Option key released while recording (flagsChanged, option no longer held)
            if type == .flagsChanged && !flags.contains(.maskAlternate) && AppDelegate.optionSpaceActive {
                AppDelegate.optionSpaceActive = false
                DispatchQueue.main.async {
                    if AppDelegate.shared?.isVoiceRecording == true {
                        AppDelegate.shared?.handleOptionSpaceUp()
                    }
                }
                // Don't consume flagsChanged — not ours to take
            }

            return Unmanaged.passUnretained(event)
        }

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: nil
        ) else {
            logger.warning("CGEventTap failed — accessibility permission not granted yet")
            return
        }

        self.eventTap = tap
        let runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        logger.info("CGEventTap active — Option+Space hotkey ready")
    }

    static weak var shared: AppDelegate?

    func handleOptionSpaceDown() {
        // Ignore key repeat
        guard optionSpaceDownTime == nil else { return }
        optionSpaceDownTime = Date()

        // After hold threshold, start recording
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.holdThreshold) { [weak self] in
            guard let self, let downTime = self.optionSpaceDownTime else { return }
            let elapsed = Date().timeIntervalSince(downTime)
            if elapsed >= Self.holdThreshold && !self.isVoiceRecording {
                self.isVoiceRecording = true
                logger.info("Hold detected — starting voice recording")
                NotchManager.shared.show()
                // Interrupt Claude if responding — user is about to speak
                ClaudeService.shared.interrupt()
                NotchState.shared.clearStreaming()
                VoiceManager.shared.startRecording()
                NotchState.shared.isRecording = true
            }
        }
    }

    func handleOptionSpaceUp() {
        let downTime = optionSpaceDownTime
        optionSpaceDownTime = nil

        if isVoiceRecording {
            // Was recording — stop and transcribe (fire and forget)
            // NEVER cancel transcriptions. If user re-holds quickly,
            // this transcription still completes and sends. Nothing is lost.
            isVoiceRecording = false
            logger.info("Released — stopping recording, transcribing")
            NotchState.shared.isRecording = false
            Task { @MainActor in
                if let text = await VoiceManager.shared.stopAndTranscribe() {
                    NotchState.shared.inputText = text
                    NotchState.shared.submit()
                }
            }
        } else {
            // Quick tap — toggle notch (normal behavior)
            if let downTime, Date().timeIntervalSince(downTime) < Self.holdThreshold {
                NotchManager.shared.toggle()
            }
        }
    }

    private func setupFallbackMonitors() {
        // Fallback monitors for when event tap isn't available
        // These only handle tap (not hold) since NSEvent monitors can't reliably
        // track keyUp for global events
        NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.modifierFlags.contains(.option) && event.keyCode == 49
                && !event.modifierFlags.contains(.command) && !event.modifierFlags.contains(.control)
            {
                Task { @MainActor in
                    self?.toggleNotch()
                }
            }
        }
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.modifierFlags.contains(.option) && event.keyCode == 49
                && !event.modifierFlags.contains(.command) && !event.modifierFlags.contains(.control)
            {
                Task { @MainActor in
                    self?.toggleNotch()
                }
                return nil
            }
            return event
        }
        logger.info("Fallback NSEvent monitors active")
    }

    @objc func toggleNotch() {
        NotchManager.shared.toggle()
    }

    @objc func quitApp() {
        killSidecar()
        NSApplication.shared.terminate(nil)
    }
}
