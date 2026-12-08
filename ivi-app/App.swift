import AppKit
import Carbon
import os
import SwiftUI

private let logger = Logger(subsystem: "com.cortex.ivi", category: "App")

@main
struct iviApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        // Hijack the system Settings scene so Cmd+, opens our custom window
        // instead of the SwiftUI one (which inherits a window level that gets
        // tangled with the notch panel's NSApp.hide() dismissal).
        Settings {
            SettingsRedirector()
        }
    }
}

/// Empty SwiftUI view that, when the system tries to show the Settings scene,
/// closes its window and opens our custom NSWindow instead.
struct SettingsRedirector: View {
    var body: some View {
        Color.clear
            .frame(width: 1, height: 1)
            .onAppear {
                DispatchQueue.main.async {
                    // Find and close the SwiftUI-created Settings window
                    for window in NSApp.windows where window.identifier?.rawValue.contains("Settings") == true || window.title == "Settings" {
                        window.close()
                    }
                    AppDelegate.shared?.openSettings()
                }
            }
    }
}

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private var eventTap: CFMachPort?
    private var eventTapRetries = 0
    private var sidecarProcess: Process?
    private var isLaunchingSidecar = false
    private nonisolated(unsafe) var isShuttingDown = false

    private var onboardingWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppDelegate.shared = self

        // Register defaults so non-@AppStorage callers see the right value before first toggle.
        UserDefaults.standard.register(defaults: ["speakAloud": true])

        let step = OnboardingStep.current
        logger.info("applicationDidFinishLaunching — onboarding step: \(step.rawValue), isComplete: \(OnboardingStep.isComplete)")

        if !OnboardingStep.isComplete {
            showOnboarding()
            return
        }

        launchAfterOnboarding()
    }

    /// Full app launch — called after onboarding completes or if already done.
    func launchAfterOnboarding() {
        // Load speech models if downloaded
        if ModelManager.shared.sttState == .downloaded {
            VoiceManager.shared.loadModels()
            VoiceManager.shared.warmUp()
        }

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

        // Don't prompt for accessibility here — onboarding handles it.
        // Just check silently so the event tap knows the state.
        setupEventTap()

        // Launch main sidecar (TTS launched on demand by TTSService)
        launchSidecar()
    }

    private func showOnboarding() {
        logger.info("showOnboarding() called — showing dock icon and creating window")

        // If already showing, just bring to front
        if let existing = onboardingWindow, existing.isVisible {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 480),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.titlebarSeparatorStyle = .none
        window.backgroundColor = NSColor(white: 0.08, alpha: 1.0)
        window.contentView = NSHostingView(rootView: OnboardingView(onComplete: { [weak self] in
            window.close()
            self?.onboardingWindow = nil
            NSApp.setActivationPolicy(.accessory)
            self?.launchAfterOnboarding()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                NotchManager.shared.toggle()
            }
        }))
        window.center()
        window.isReleasedWhenClosed = false
        window.isMovableByWindowBackground = true
        onboardingWindow = window

        // Show dock icon + activate AFTER window exists (LSUIElement relaunch fix)
        NSApp.setActivationPolicy(.regular)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationWillTerminate(_ notification: Notification) {
        isShuttingDown = true
        killSidecar()
    }

    /// Called when the app is "reopened" — e.g. after FDA quit-and-reopen, or clicking
    /// the dock icon. If onboarding isn't done and no window is visible, recreate it.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows && !OnboardingStep.isComplete {
            showOnboarding()
        }
        return true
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

    func launchSidecar() {
        if sidecarProcess?.isRunning == true || isLaunchingSidecar {
            return
        }
        isLaunchingSidecar = true

        // Clean up any stale process on port 52945 off the main thread so we
        // never stall the UI with lsof + sleep.
        Task.detached(priority: .userInitiated) {
            Self.killExistingOnPort()
            await MainActor.run { [weak self] in
                self?.startSidecarProcess()
            }
        }
    }

    private func startSidecarProcess() {
        defer { isLaunchingSidecar = false }
        guard !isShuttingDown, sidecarProcess?.isRunning != true else { return }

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

    private nonisolated static func killExistingOnPort() {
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

    /// The sidecar runs from the source checkout. Its location is baked into
    /// Info.plist at build time (IVISourceRoot = $(PROJECT_DIR)), so the app
    /// works wherever the repo lives. IVI_SIDECAR_DIR overrides it.
    private func findSidecarDir() -> URL? {
        var candidates: [URL] = []
        if let override = ProcessInfo.processInfo.environment["IVI_SIDECAR_DIR"], !override.isEmpty {
            candidates.append(URL(fileURLWithPath: override))
        }
        if let root = Bundle.main.object(forInfoDictionaryKey: "IVISourceRoot") as? String, !root.isEmpty {
            candidates.append(URL(fileURLWithPath: root).appendingPathComponent("sidecar"))
        }
        if let dir = candidates.first(where: {
            FileManager.default.fileExists(atPath: $0.appendingPathComponent("server.ts").path)
        }) {
            return dir
        }
        let searched = candidates.map(\.path).joined(separator: ", ")
        logger.error("Sidecar not found (looked in: \(searched, privacy: .public)). Rebuild ivi from the repo or set IVI_SIDECAR_DIR.")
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

    func setupEventTap() {
        guard eventTap == nil else { return }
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
            // AX permission may not have propagated yet (just granted in onboarding).
            // Retry a few times before falling back to NSEvent monitors.
            if eventTapRetries < 5 {
                eventTapRetries += 1
                logger.info("CGEventTap failed — retrying in 1s (attempt \(self.eventTapRetries)/5)")
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    self.setupEventTap()
                }
            } else {
                logger.warning("CGEventTap failed after 5 retries — falling back to NSEvent monitors (tap only, no hold)")
                setupFallbackMonitors()
            }
            return
        }
        eventTapRetries = 0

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
        if UserDefaults.standard.bool(forKey: "speakAloud"),
           ModelManager.shared.ttsState == .downloaded {
            TTSService.shared.preload()
            TTSPlayer.shared.warmUp()
        }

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
            NSApp.activate()
            return
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 420),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "ivi Settings"
        window.contentView = NSHostingView(rootView: SettingsView())
        window.center()
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.canHide = false  // Notch dismissal calls NSApp.hide() — keep settings independent
        window.level = .normal
        window.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        settingsWindow = window
    }

    @objc func quitApp() {
        isShuttingDown = true
        killSidecar()
        NSApplication.shared.terminate(nil)
    }
}
