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
            SettingsView()
        }
    }
}

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private var eventTap: CFMachPort?
    private var sidecarProcess: Process?
    private var ttsProcess: Process?
    private var ttsStdinPipe: Pipe?
    private nonisolated(unsafe) var isShuttingDown = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppDelegate.shared = self

        // Load speech models in background
        VoiceManager.shared.loadModels()
        // Pre-allocate the AVAudioEngine graph (no tap installed yet, no mic dot).
        // Removes 20-60ms of cold-start cost from the first voice recording.
        VoiceManager.shared.warmUp()

        // Menu bar icon — ivi "--" eyes
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem?.button {
            button.image = makeIviMenuBarIcon()
        }

        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "Toggle (Control)", action: #selector(toggleNotch), keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Settings...", action: #selector(openSettings), keyEquivalent: ","))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Quit ivi", action: #selector(quitApp), keyEquivalent: "q"))
        statusItem?.menu = menu

        requestAccessibilityIfNeeded()
        setupEventTap()

        // Launch main sidecar (TTS launched on demand by TTSService)
        launchSidecar()
    }

    func applicationWillTerminate(_ notification: Notification) {
        isShuttingDown = true
        ttsIdleTimer?.cancel()
        killSidecar()
        killTTSSidecar()
        killProcessesByName("tts-sidecar-holler.py")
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
        var env = ProcessInfo.processInfo.environment
        env["BUN_PATH"] = bunPath
        process.environment = env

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
            guard let self, !self.isShuttingDown else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                guard !self.isShuttingDown else { return }
                self.launchSidecar()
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

    // MARK: - TTS Sidecar Management

    private var ttsIdleTimer: DispatchSourceTimer?
    private nonisolated(unsafe) var ttsIdleShutdown = false
    private let ttsIdleTimeout: TimeInterval = 300
    private var ttsRestartCount = 0
    private let ttsMaxRestarts = 5
    private let ttsBackoffBase: TimeInterval = 3

    func ensureTTSSidecarRunning() {
        resetTTSIdleTimer()
        ttsIdleShutdown = false
        ttsRestartCount = 0
        guard ttsProcess == nil || ttsProcess?.isRunning != true else { return }
        launchTTSSidecar()
    }

    func notifyTTSActivity() {
        resetTTSIdleTimer()
    }

    private func resetTTSIdleTimer() {
        ttsIdleTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + ttsIdleTimeout)
        timer.setEventHandler { [weak self] in
            guard let self, !self.isShuttingDown else { return }
            guard self.ttsProcess?.isRunning == true else { return }
            logger.info("TTS sidecar idle for \(Int(self.ttsIdleTimeout))s — shutting down to free RAM")
            self.ttsIdleShutdown = true
            self.killTTSSidecar()
            self.killProcessesByName("tts-sidecar-holler.py")
        }
        timer.resume()
        ttsIdleTimer = timer
    }

    private func launchTTSSidecar() {
        killProcessesByName("tts-sidecar-holler.py")
        killProcessOnPort(52946)

        guard let sidecarDir = findSidecarDir() else { return }

        let venvPython = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Desktop/Files/AI/ivi/audio-test/.venv-tts-bench/bin/python3").path
        let scriptPath = sidecarDir.appendingPathComponent("tts-sidecar-holler.py").path

        guard FileManager.default.fileExists(atPath: venvPython) else {
            logger.warning("TTS venv not found at \(venvPython) — TTS disabled")
            return
        }

        logger.info("Launching TTS sidecar: \(venvPython) \(scriptPath)")

        let process = Process()
        process.executableURL = URL(fileURLWithPath: venvPython)
        process.arguments = [scriptPath]
        process.currentDirectoryURL = sidecarDir
        let stdinPipe = Pipe()
        process.standardInput = stdinPipe
        self.ttsStdinPipe = stdinPipe

        let logDir = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Logs/ivi")
        try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let logFile = logDir.appendingPathComponent("tts-sidecar.log")
        if !FileManager.default.fileExists(atPath: logFile.path) {
            FileManager.default.createFile(atPath: logFile.path, contents: nil)
        }
        let handle = try? FileHandle(forWritingTo: logFile)
        handle?.seekToEndOfFile()

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        pipe.fileHandleForReading.readabilityHandler = { fh in
            let data = fh.availableData
            if !data.isEmpty {
                handle?.write(data)
                if let text = String(data: data, encoding: .utf8) {
                    for line in text.split(separator: "\n") {
                        logger.info("tts: \(line)")
                    }
                }
            }
        }

        process.terminationHandler = { [weak self] proc in
            logger.warning("TTS sidecar exited with code \(proc.terminationStatus)")
            guard let self, !self.isShuttingDown, !self.ttsIdleShutdown else { return }
            DispatchQueue.main.async {
                self.ttsRestartCount += 1
                if self.ttsRestartCount > self.ttsMaxRestarts {
                    logger.error("TTS sidecar crashed \(self.ttsRestartCount) times — giving up")
                    return
                }
                let delay = self.ttsBackoffBase * pow(2, Double(self.ttsRestartCount - 1))
                logger.info("TTS restart \(self.ttsRestartCount)/\(self.ttsMaxRestarts) in \(String(format: "%.0f", delay))s")
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    guard !self.isShuttingDown, !self.ttsIdleShutdown else { return }
                    self.launchTTSSidecar()
                }
            }
        }

        do {
            try process.run()
            ttsProcess = process
            logger.info("TTS sidecar PID: \(process.processIdentifier)")
            waitForPort(52946, attempts: 30, interval: 0.5) { [weak self] in
                logger.info("TTS sidecar healthy on port 52946")
                self?.ttsRestartCount = 0
            }
        } catch {
            logger.error("Failed to launch TTS sidecar: \(error)")
        }
    }

    private func killTTSSidecar() {
        try? ttsStdinPipe?.fileHandleForWriting.close()
        ttsStdinPipe = nil
        if let proc = ttsProcess, proc.isRunning {
            proc.terminationHandler = nil
            let pid = proc.processIdentifier
            kill(pid, SIGTERM)
            logger.info("TTS sidecar SIGTERM (PID \(pid))")
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
                if kill(pid, 0) == 0 {
                    kill(pid, SIGKILL)
                    logger.warning("TTS sidecar SIGKILL (PID \(pid)) — didn't respond to SIGTERM")
                }
            }
        }
        ttsProcess = nil
    }

    private func killProcessOnPort(_ port: UInt16) {
        let pids = findPids(lsofPort: port)
        terminatePids(pids, label: "port \(port)")
    }

    private func killProcessesByName(_ name: String) {
        let pids = findPids(pgrepPattern: name)
        terminatePids(pids, label: name)
    }

    private func findPids(lsofPort: UInt16) -> [Int32] {
        let pipe = Pipe()
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        proc.arguments = ["-ti", ":\(lsofPort)"]
        proc.standardOutput = pipe
        proc.standardError = Pipe()
        try? proc.run()
        proc.waitUntilExit()
        return parsePids(from: pipe)
    }

    private func findPids(pgrepPattern: String) -> [Int32] {
        let pipe = Pipe()
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        proc.arguments = ["-f", pgrepPattern]
        proc.standardOutput = pipe
        proc.standardError = Pipe()
        try? proc.run()
        proc.waitUntilExit()
        return parsePids(from: pipe)
    }

    private func parsePids(from pipe: Pipe) -> [Int32] {
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        guard let output = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !output.isEmpty else { return [] }
        let myPid = ProcessInfo.processInfo.processIdentifier
        return output.split(separator: "\n").compactMap { Int32($0) }.filter { $0 != myPid }
    }

    private func terminatePids(_ pids: [Int32], label: String) {
        guard !pids.isEmpty else { return }
        for pid in pids {
            kill(pid, SIGTERM)
            logger.info("SIGTERM → \(label) PID \(pid)")
        }
        Thread.sleep(forTimeInterval: 0.5)
        for pid in pids {
            if kill(pid, 0) == 0 {
                kill(pid, SIGKILL)
                logger.warning("SIGKILL → \(label) PID \(pid) (didn't respond to SIGTERM)")
            }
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
        // Prefer the copy bundled inside the .app (zero external dependencies)
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("bun").path,
           FileManager.default.fileExists(atPath: bundled) {
            return bundled
        }
        // Dev fallback: system-installed bun
        let paths = [
            "\(NSHomeDirectory())/.bun/bin/bun",
            "/usr/local/bin/bun",
            "/opt/homebrew/bin/bun",
        ]
        return paths.first { FileManager.default.fileExists(atPath: $0) }
    }

    // MARK: - Hotkey

    /// Track hotkey hold state for push-to-talk
    private var controlDownTime: Date?
    private var isVoiceRecording = false
    /// Pending commit-to-recording work item — scheduled on keyDown, fires at
    /// `minimumKeyTime` if the key is still held. Cancelled on keyUp so a tap
    /// never actually starts the mic (no engine.start, no orange dot).
    private var recordingCommitWorkItem: DispatchWorkItem?
    /// Minimum hold duration before we commit to a voice recording. Below this
    /// the press is treated as a tap → toggle the notch, no mic ever runs.
    /// 150ms is the sweet spot: feels instant, long enough that Ctrl+A / Ctrl+E
    /// combos (80-120ms typical inter-key delay) don't false-positive as holds.
    private static let minimumKeyTime: TimeInterval = 0.15
    /// Whether the hotkey is being held (not as a modifier for Ctrl+C etc.)
    /// Accessed only from the event tap's runloop thread, so no synchronization needed.
    nonisolated(unsafe) private static var controlActive = false
    /// Set to true if combo detected within threshold — dirty state.
    /// All input ignored until full release, preventing accidental re-triggering.
    nonisolated(unsafe) private static var controlCancelled = false
    /// Timestamp when hotkey was pressed — accessible from event tap callback
    /// to decide whether combo keys should cancel (early) or be ignored (established recording).
    nonisolated(unsafe) private static var hotkeyDownTimestamp: Date?
    /// Track physical Fn key state separately — maskSecondaryFn is also set by arrow keys,
    /// so we check keyCode == kVK_Function (0x3F) to distinguish real Fn presses.

    private func requestAccessibilityIfNeeded() {
        let trusted = AXIsProcessTrustedWithOptions(
            [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary
        )
        logger.info("Accessibility trusted: \(trusted)")
    }

    /// Set of modifier keyCodes currently physically held — tracked by the event tap.
    nonisolated(unsafe) private static var heldModifierKeyCodes: Set<Int> = []

    /// Whether ALL required modifier keyCodes are currently held, and no extras.
    private static func hotkeyModifiersMatch() -> Bool {
        let required = HotkeyStore.modifierKeyCodes
        // All required must be held
        guard required.isSubset(of: heldModifierKeyCodes) else { return false }
        // No extra modifiers held
        let extras = heldModifierKeyCodes.subtracting(required)
        return extras.isEmpty
    }

    /// Whether any required modifier keyCode is no longer held.
    private static func hotkeyModifiersReleased() -> Bool {
        let required = HotkeyStore.modifierKeyCodes
        return !required.isSubset(of: heldModifierKeyCodes)
    }

    /// Whether extra (non-required) modifier keyCodes are held.
    private static func hasExtraModifiers() -> Bool {
        let required = HotkeyStore.modifierKeyCodes
        let extras = heldModifierKeyCodes.subtracting(required)
        return !extras.isEmpty
    }

    /// Whether the configured hotkey includes a regular key (not just modifiers).
    private static func hotkeyHasKey() -> Bool {
        HotkeyStore.keyCode >= 0
    }

    private func setupEventTap() {
        // Active tap: can consume hotkey events (prevents emoji picker for Fn, etc.)
        // Also listen for keyUp to properly detect key+modifier hotkey release
        let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)
            | (1 << CGEventType.flagsChanged.rawValue)

        let callback: CGEventTapCallBack = { proxy, type, event, refcon in
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let refcon = refcon {
                    let delegate = Unmanaged<AppDelegate>.fromOpaque(refcon).takeUnretainedValue()
                    if let tap = delegate.eventTap {
                        CGEvent.tapEnable(tap: tap, enable: true)
                        logger.info("Event tap re-enabled after \(type == .tapDisabledByTimeout ? "timeout" : "user input")")
                    }
                }
                return Unmanaged.passUnretained(event)
            }

            var consumed = false

            // Track held modifier keyCodes on every flagsChanged
            if type == .flagsChanged {
                let kc = Int(event.getIntegerValueField(.keyboardEventKeycode))
                if HotkeyStore.isModifier(kc) {
                    // Check device-specific flag to determine press vs release
                    let devFlag = HotkeyStore.deviceFlag(for: kc)
                    let genFlag = HotkeyStore.genericFlag(for: kc)
                    let isDown: Bool
                    if devFlag != 0 {
                        isDown = (event.flags.rawValue & devFlag) != 0
                    } else {
                        // fn key — use generic flag
                        isDown = event.flags.contains(genFlag)
                    }
                    if isDown {
                        AppDelegate.heldModifierKeyCodes.insert(kc)
                    } else {
                        AppDelegate.heldModifierKeyCodes.remove(kc)
                    }
                }
            }

            // Skip all hotkey processing while the settings recorder is active
            if HotkeyStore.isRecording {
                return Unmanaged.passUnretained(event)
            }

            // --- Modifier-only hotkeys (no key code) ---
            if !AppDelegate.hotkeyHasKey() {
                if type == .flagsChanged {
                    let allMatch = AppDelegate.hotkeyModifiersMatch()
                    let extras = AppDelegate.hasExtraModifiers()

                    if allMatch && !extras && !AppDelegate.controlActive {
                        // All required keyCodes held, nothing extra — activate
                        AppDelegate.controlActive = true
                        AppDelegate.controlCancelled = false
                        AppDelegate.hotkeyDownTimestamp = Date()
                        consumed = true
                        DispatchQueue.main.async {
                            AppDelegate.shared?.handleControlDown()
                        }
                    } else if AppDelegate.controlActive && !AppDelegate.controlCancelled && extras {
                        // Extra modifier added while active
                        if let downTime = AppDelegate.hotkeyDownTimestamp,
                           Date().timeIntervalSince(downTime) < AppDelegate.minimumKeyTime {
                            AppDelegate.controlCancelled = true
                            DispatchQueue.main.async {
                                if AppDelegate.shared?.isVoiceRecording == true {
                                    AppDelegate.shared?.cancelVoiceRecording()
                                }
                            }
                        }
                    } else if AppDelegate.controlActive && AppDelegate.hotkeyModifiersReleased() {
                        // Required modifier(s) released — deactivate
                        let wasCancelled = AppDelegate.controlCancelled
                        AppDelegate.controlActive = false
                        AppDelegate.controlCancelled = false
                        AppDelegate.hotkeyDownTimestamp = nil
                        consumed = true
                        if !wasCancelled {
                            DispatchQueue.main.async {
                                AppDelegate.shared?.handleControlUp()
                            }
                        }
                    }
                }

                // Key pressed while modifier-only hotkey held
                if type == .keyDown && AppDelegate.controlActive && !AppDelegate.controlCancelled {
                    if let downTime = AppDelegate.hotkeyDownTimestamp,
                       Date().timeIntervalSince(downTime) < AppDelegate.minimumKeyTime {
                        AppDelegate.controlCancelled = true
                        DispatchQueue.main.async {
                            if AppDelegate.shared?.isVoiceRecording == true {
                                AppDelegate.shared?.cancelVoiceRecording()
                            }
                        }
                    }
                }
            }
            // --- Key+modifier hotkeys ---
            else {
                let requiredKey = HotkeyStore.keyCode

                if type == .keyDown {
                    let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
                    let allModsHeld = HotkeyStore.modifierKeyCodes.isSubset(of: AppDelegate.heldModifierKeyCodes)

                    if keyCode == requiredKey && allModsHeld && !AppDelegate.controlActive {
                        AppDelegate.controlActive = true
                        AppDelegate.controlCancelled = false
                        AppDelegate.hotkeyDownTimestamp = Date()
                        consumed = true
                        DispatchQueue.main.async {
                            AppDelegate.shared?.handleControlDown()
                        }
                    }
                }

                if type == .keyUp && AppDelegate.controlActive {
                    let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
                    if keyCode == requiredKey {
                        let wasCancelled = AppDelegate.controlCancelled
                        AppDelegate.controlActive = false
                        AppDelegate.controlCancelled = false
                        AppDelegate.hotkeyDownTimestamp = nil
                        consumed = true
                        if !wasCancelled {
                            DispatchQueue.main.async {
                                AppDelegate.shared?.handleControlUp()
                            }
                        }
                    }
                }

                if type == .flagsChanged && AppDelegate.controlActive {
                    if AppDelegate.hotkeyModifiersReleased() {
                        let wasCancelled = AppDelegate.controlCancelled
                        AppDelegate.controlActive = false
                        AppDelegate.controlCancelled = false
                        AppDelegate.hotkeyDownTimestamp = nil
                        if !wasCancelled {
                            DispatchQueue.main.async {
                                AppDelegate.shared?.handleControlUp()
                            }
                        }
                    }
                }
            }

            // Consume handled hotkey events; pass everything else through to apps
            return consumed ? nil : Unmanaged.passUnretained(event)
        }

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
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
        NotchManager.shared.showPassive()

        // Schedule a commit: if still held at +minimumKeyTime, start the mic
        // and flip the recording UI. Cancelled on keyUp if the user releases
        // first — so taps never open the mic (no orange dot, no red flash).
        let commit = DispatchWorkItem { [weak self] in
            guard let self, self.controlDownTime != nil else { return }
            logger.info("Committing to voice recording after \(Int(Self.minimumKeyTime * 1000))ms hold")
            SidecarService.shared.interrupt()
            TTSService.shared.cancel()
            NotchState.shared.clearStreaming()
            let started = VoiceManager.shared.startRecording()
            if started {
                self.isVoiceRecording = true
            }
            self.recordingCommitWorkItem = nil
        }
        recordingCommitWorkItem = commit
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.minimumKeyTime, execute: commit)
    }

    func handleControlUp() {
        let downTime = controlDownTime
        controlDownTime = nil

        // Cancel the pending commit. If it hasn't fired yet, the mic never
        // started — this was a tap, and we fall through to `toggle()`.
        recordingCommitWorkItem?.cancel()
        recordingCommitWorkItem = nil
        VoiceManager.shared.isVoiceLoading = false

        if isVoiceRecording {
            // Past the commit threshold — we're actually recording. Transcribe.
            isVoiceRecording = false
            NotchState.shared.isRecording = false
            // Flip isTranscribing synchronously with isRecording so the pill's
            // currentMode goes straight from .recording to .thinking with no
            // .idle gap. Cleared after submit() fires (or returns nil) so the
            // next @Published change is isStreaming=true, keeping currentMode
            // continuous as .thinking through the whole release→answer window.
            VoiceManager.shared.isTranscribing = true
            let elapsed = downTime.map { Date().timeIntervalSince($0) } ?? 0
            logger.info("Released after \(Int(elapsed * 1000))ms — stopping recording, transcribing")
            Task { @MainActor in
                if let text = await VoiceManager.shared.stopAndTranscribe() {
                    logger.info("Voice transcribed — setting lastInputWasVoice=true")
                    NotchState.shared.lastInputWasVoice = true
                    NotchState.shared.inputText = text
                    NotchState.shared.submit()
                }
                VoiceManager.shared.isTranscribing = false
            }
        } else {
            // Tap — mic was never started, just toggle the notch.
            let elapsed = downTime.map { Date().timeIntervalSince($0) } ?? 0
            logger.info("Tap (\(Int(elapsed * 1000))ms) — toggling notch")
            NotchManager.shared.toggle()
        }
    }

    func cancelVoiceRecording() {
        // Kill the pending commit first — a combo during the 150ms ambiguity
        // window should never promote to recording.
        recordingCommitWorkItem?.cancel()
        recordingCommitWorkItem = nil
        controlDownTime = nil

        guard isVoiceRecording else { return }
        isVoiceRecording = false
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

    private var settingsWindow: NSWindow?

    @objc func openSettings() {
        if let existing = settingsWindow, existing.isVisible {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 360),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "ivi Settings"
        window.contentView = NSHostingView(rootView: SettingsView())
        window.center()
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow = window
    }

    @objc func quitApp() {
        isShuttingDown = true
        ttsIdleTimer?.cancel()
        killSidecar()
        killTTSSidecar()
        killProcessesByName("tts-sidecar-holler.py")
        NSApplication.shared.terminate(nil)
    }
}
