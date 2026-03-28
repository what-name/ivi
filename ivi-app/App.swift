import AppKit
import Carbon
import os
import SwiftUI

private let logger = Logger(subsystem: "com.cortex.ivi", category: "App")

@main
struct iviApp: App {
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

        // Menu bar icon — ivi "--" eyes
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem?.button {
            button.image = makeIviMenuBarIcon()
        }

        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "Toggle (Control)", action: #selector(toggleNotch), keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(quitApp), keyEquivalent: "q"))
        statusItem?.menu = menu

        requestAccessibilityIfNeeded()
        setupEventTap()

        // Launch sidecar
        launchSidecar()
    }

    func applicationWillTerminate(_ notification: Notification) {
        killSidecar()
    }

    // MARK: - Menu Bar Icon

    /// Draws the ivi "--" eyes as a template image for the menu bar.
    private func makeIviMenuBarIcon() -> NSImage {
        let size = NSSize(width: 22, height: 22)
        let image = NSImage(size: size, flipped: false) { rect in
            // Two horizontal dashes centered in the 22x22 canvas
            // Proportions adapted from favicon.svg (32x32 viewBox: two 14×5 rects, 4px gap)
            let dashWidth: CGFloat = 10
            let dashHeight: CGFloat = 4
            let gap: CGFloat = 2
            let totalWidth = dashWidth * 2 + gap  // 13.5
            let x = (rect.width - totalWidth) / 2
            let y = (rect.height - dashHeight) / 2

            NSColor.black.setFill()
            NSRect(x: x, y: y, width: dashWidth, height: dashHeight).fill()
            NSRect(x: x + dashWidth + gap, y: y, width: dashWidth, height: dashHeight).fill()
            return true
        }
        image.isTemplate = true  // adapts to light/dark menu bar automatically
        return image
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
                SidecarService.shared.connect()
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

    /// Track Control key hold state for push-to-talk
    private var controlDownTime: Date?
    private var isVoiceRecording = false
    private static let holdThreshold: TimeInterval = 0.2 // 200ms
    /// Whether Control is being held as our hotkey (not as a modifier for Ctrl+C etc.)
    /// Accessed only from the event tap's runloop thread, so no synchronization needed.
    nonisolated(unsafe) private static var controlActive = false
    /// Set to true if any key is pressed while Control is held — means user is doing Ctrl+something
    nonisolated(unsafe) private static var controlCancelled = false

    private func requestAccessibilityIfNeeded() {
        let trusted = AXIsProcessTrustedWithOptions(
            [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary
        )
        logger.info("Accessibility trusted: \(trusted)")
    }

    private func setupEventTap() {
        // Listen for keyDown (to detect Ctrl+key combos) and flagsChanged (Control press/release)
        let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.flagsChanged.rawValue)

        let callback: CGEventTapCallBack = { proxy, type, event, refcon in
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let refcon = refcon {
                    let tap = Unmanaged<AnyObject>.fromOpaque(refcon).takeUnretainedValue() as! CFMachPort
                    CGEvent.tapEnable(tap: tap, enable: true)
                }
                return Unmanaged.passUnretained(event)
            }

            let flags = event.flags

            if type == .flagsChanged {
                let controlDown = flags.contains(.maskControl)
                let otherModifiers = flags.contains(.maskCommand) || flags.contains(.maskAlternate) || flags.contains(.maskShift)

                if controlDown && !otherModifiers && !AppDelegate.controlActive {
                    // Control just pressed alone — start tracking
                    AppDelegate.controlActive = true
                    AppDelegate.controlCancelled = false
                    DispatchQueue.main.async {
                        AppDelegate.shared?.handleControlDown()
                    }
                } else if controlDown && otherModifiers && AppDelegate.controlActive && !AppDelegate.controlCancelled {
                    // Control still held but another modifier added (e.g. Ctrl+Option for Magnet) — cancel
                    AppDelegate.controlCancelled = true
                    DispatchQueue.main.async {
                        if AppDelegate.shared?.isVoiceRecording == true {
                            AppDelegate.shared?.cancelVoiceRecording()
                        }
                    }
                } else if !controlDown && AppDelegate.controlActive {
                    // Control released
                    let wasCancelled = AppDelegate.controlCancelled
                    AppDelegate.controlActive = false
                    AppDelegate.controlCancelled = false
                    if !wasCancelled {
                        DispatchQueue.main.async {
                            AppDelegate.shared?.handleControlUp()
                        }
                    }
                }
            }

            // Any key pressed while Control is held → user is doing Ctrl+something, abort
            if type == .keyDown && AppDelegate.controlActive && !AppDelegate.controlCancelled {
                AppDelegate.controlCancelled = true
                DispatchQueue.main.async {
                    // If we already started recording, cancel it
                    if AppDelegate.shared?.isVoiceRecording == true {
                        AppDelegate.shared?.cancelVoiceRecording()
                    }
                }
            }

            // Never consume events — Control alone has no output, and we must not block Ctrl+key combos
            return Unmanaged.passUnretained(event)
        }

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: nil
        ) else {
            logger.warning("CGEventTap failed — falling back to NSEvent monitors (tap only, no hold)")
            setupFallbackMonitors()
            return
        }

        self.eventTap = tap
        let runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        logger.info("CGEventTap active — Control key hotkey ready")
    }

    static weak var shared: AppDelegate?

    func handleControlDown() {
        // Ignore if already tracking
        guard controlDownTime == nil else { return }
        controlDownTime = Date()
        NotchState.shared.startScreenCapture()

        // After hold threshold, start recording
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.holdThreshold) { [weak self] in
            guard let self, let downTime = self.controlDownTime else { return }
            let elapsed = Date().timeIntervalSince(downTime)
            if elapsed >= Self.holdThreshold && !self.isVoiceRecording && !AppDelegate.controlCancelled {
                self.isVoiceRecording = true
                logger.info("Hold detected — starting voice recording")
                NotchManager.shared.show()
                // Interrupt ivi if responding — user is about to speak
                SidecarService.shared.interrupt()
                NotchState.shared.clearStreaming()
                VoiceManager.shared.startRecording()
                NotchState.shared.isRecording = true
            }
        }
    }

    func handleControlUp() {
        let downTime = controlDownTime
        controlDownTime = nil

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

    func cancelVoiceRecording() {
        guard isVoiceRecording else { return }
        isVoiceRecording = false
        controlDownTime = nil
        logger.info("Voice recording cancelled — Ctrl+key combo detected")
        NotchState.shared.isRecording = false
        VoiceManager.shared.cancelRecording()
    }

    /// Whether Control was the last modifier pressed (for fallback monitors).
    private var fallbackControlWasDown = false

    private func setupFallbackMonitors() {
        // Fallback monitors for when event tap isn't available
        // These only handle tap (not hold) — track Control specifically
        NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            guard let self else { return }
            let controlDown = event.modifierFlags.contains(.control)
            let otherModifiers = event.modifierFlags.contains(.command) || event.modifierFlags.contains(.option) || event.modifierFlags.contains(.shift)
            if controlDown && !otherModifiers {
                self.fallbackControlWasDown = true
            } else if controlDown && otherModifiers {
                // Ctrl+Option/Cmd/Shift — not our hotkey
                self.fallbackControlWasDown = false
            } else if !controlDown && self.fallbackControlWasDown {
                self.fallbackControlWasDown = false
                if !otherModifiers {
                    Task { @MainActor in self.toggleNotch() }
                }
            } else {
                self.fallbackControlWasDown = false
            }
        }
        NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            guard let self else { return event }
            let controlDown = event.modifierFlags.contains(.control)
            let otherModifiers = event.modifierFlags.contains(.command) || event.modifierFlags.contains(.option) || event.modifierFlags.contains(.shift)
            if controlDown && !otherModifiers {
                self.fallbackControlWasDown = true
            } else if controlDown && otherModifiers {
                // Ctrl+Option/Cmd/Shift — not our hotkey
                self.fallbackControlWasDown = false
            } else if !controlDown && self.fallbackControlWasDown {
                self.fallbackControlWasDown = false
                if !otherModifiers {
                    Task { @MainActor in self.toggleNotch() }
                }
            } else {
                self.fallbackControlWasDown = false
            }
            return event
        }
        logger.info("Fallback NSEvent monitors active (tap only)")
    }

    @objc func toggleNotch() {
        NotchManager.shared.toggle()
    }

    @objc func quitApp() {
        killSidecar()
        NSApplication.shared.terminate(nil)
    }
}
