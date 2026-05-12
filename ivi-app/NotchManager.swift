import AppKit
import Combine
import SwiftUI

private let notchLogFile = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Logs/ivi/swift.log")

private func notchLog(_ message: String) {
    let df = DateFormatter()
    df.dateFormat = "HH:mm:ss.SSS"
    let line = "[\(df.string(from: Date()))] [notch] \(message)\n"
    guard let data = line.data(using: .utf8),
          let fp = fopen(notchLogFile.path, "a") else { return }
    fwrite((data as NSData).bytes, 1, data.count, fp)
    fclose(fp)
}

// MARK: - Compact Indicator Views

struct CompactLeadingView: View {
    @ObservedObject var state = NotchState.shared

    var body: some View {
        if state.isLoading || state.isStreaming {
            // Working — animated sparkle
            Image(systemName: "sparkle")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(ARC.orange)
                .symbolEffect(.variableColor.iterative, options: .repeating)
        } else if state.hasMessages {
            // Done — green checkmark
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(ARC.green)
        }
    }
}

struct CompactTrailingView: View {
    var body: some View {
        EmptyView()
    }
}

// MARK: - Notch Manager

@MainActor
final class NotchManager: ObservableObject {
    static let shared = NotchManager()

    @Published var isVisible = false
    /// True when the notch was shown passively (visual-only, no keyboard focus).
    /// A subsequent toggle() promotes to active instead of hiding.
    private var isPassive = false
    /// The app that had focus before ivi activated. Restored on hide.
    private var previousApp: NSRunningApplication?
    /// True when notch is in compact mode (showing indicator in notch ears)
    @Published var isCompact = false

    private var notch: DynamicNotch<NotchExpandedView, CompactLeadingView, CompactTrailingView>?
    private weak var cachedTextField: NSTextField?
    private var escapeMonitor: Any?
    private var localEscapeMonitor: Any?
    private var isTransitioning = false
    private var doneObserver: AnyCancellable?
    /// Timestamp of last Escape press — for double-Escape detection
    private var lastEscapeTime: Date?
    private static let doubleEscapeThreshold: TimeInterval = 0.4

    private init() {
        setupEscapeMonitor()
        setupDoneObserver()
    }

    /// When ivi finishes a turn, reclaim focus only if the panel is still
    /// key — i.e. the user hasn't clicked away to another app.
    private func setupDoneObserver() {
        doneObserver = NotchState.shared.$isStreaming
            .combineLatest(NotchState.shared.$isLoading)
            .sink { [weak self] isStreaming, isLoading in
                guard let self, !isStreaming, !isLoading else { return }
                if self.isVisible && !self.isCompact && !self.isPassive,
                   self.notch?.panel?.isKeyWindow == true {
                    self.focusInput()
                }
            }
    }

    private func setupEscapeMonitor() {
        escapeMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                Task { @MainActor in
                    self?.handleEscape()
                }
            }
        }
        localEscapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                Task { @MainActor in
                    self?.handleEscape()
                }
                return nil
            }
            return event
        }
    }

    /// Single Escape = interrupt (stop processing, stay open).
    /// Double Escape = close/dismiss.
    private func handleEscape() {
        let now = Date()
        let isDouble = lastEscapeTime.map { now.timeIntervalSince($0) < Self.doubleEscapeThreshold } ?? false
        lastEscapeTime = now

        if isDouble {
            // Double Escape — dismiss (interrupt + close)
            lastEscapeTime = nil  // Reset so next press starts fresh
            interruptAndHide()
        } else {
            // Single Escape — interrupt only, stay visible
            if NotchState.shared.isStreaming || NotchState.shared.isLoading {
                SidecarService.shared.interrupt()
                NotchState.shared.clearStreaming()
            }
        }
    }

    func toggle() {
        notchLog("toggle: isVisible=\(isVisible) isPassive=\(isPassive) isCompact=\(isCompact) isTransitioning=\(isTransitioning)")
        NotificationCenter.default.post(name: .init("ivi.notch.toggled"), object: nil)
        // Passive → active promotion always allowed, even mid-transition.
        // Just flip the flag — expand's completion checks isPassive and
        // will call focusInput() when the animation finishes.
        if isVisible && isPassive {
            isPassive = false
            if !isTransitioning { focusInput() }
            return
        }

        if isTransitioning { return }

        if isCompact {
            expandFromCompact()
        } else if isVisible {
            hide()
        } else {
            show()
        }
    }

    func show() {
        showInternal(passive: false)
    }

    /// Show the notch without stealing keyboard focus from the frontmost app.
    /// Used during push-to-talk recording — the notch is a visual indicator only.
    func showPassive() {
        showInternal(passive: true)
    }

    private func ensureNotch() -> DynamicNotch<NotchExpandedView, CompactLeadingView, CompactTrailingView> {
        if let notch { return notch }
        let newNotch = DynamicNotch(
            hoverBehavior: [],
            style: .notch(topCornerRadius: 12, bottomCornerRadius: 22)
        ) {
            NotchExpandedView()
        } compactLeading: {
            CompactLeadingView()
        } compactTrailing: {
            CompactTrailingView()
        }
        self.notch = newNotch
        return newNotch
    }

    private func showInternal(passive: Bool) {
        notchLog("show: passive=\(passive) isVisible=\(isVisible) isTransitioning=\(isTransitioning)")
        if isVisible {
            if passive && notch?.panel?.isKeyWindow != true {
                isPassive = true
            }
            if !passive { focusInput() }
            return
        }
        guard !isTransitioning else { return }
        isTransitioning = true

        // If compact, expand from compact state
        if isCompact {
            expandFromCompact()
            return
        }

        // Auto-reset stale conversations so ivi feels fresh
        let elapsed = Date().timeIntervalSince(NotchState.shared.lastInteractionTime)
        let msgCount = NotchState.shared.messages.count
        print("[ivi-swift] Stale check: \(Int(elapsed))s since last interaction, \(msgCount) messages, isStale=\(NotchState.shared.isStale)")
        if NotchState.shared.isStale {
            print("[ivi-swift] Resetting — conversation stale after \(Int(elapsed))s")
            NotchState.shared.newConversation()
        } else {
            NotchState.shared.inputText = ""
        }

        let notch = ensureNotch()
        self.isVisible = true
        self.isPassive = passive

        Task {
            await notch.expand()
            self.isTransitioning = false
            // Check current isPassive, not the original parameter — toggle()
            // may have promoted passive→active while expand was running.
            if !self.isPassive {
                self.focusInput()
            }
        }
    }

    func hide() {
        notchLog("hide: isVisible=\(isVisible) isStreaming=\(NotchState.shared.isStreaming)")
        guard isVisible else { return }
        guard !isTransitioning else { return }
        isTransitioning = true
        isVisible = false
        isPassive = false

        // If ivi is still working, go to compact mode instead of hiding.
        // Still restore focus — compact is just a visual indicator.
        if NotchState.shared.isStreaming || NotchState.shared.isLoading {
            isCompact = true
            restorePreviousApp()
            Task {
                if let notch {
                    await notch.compact()
                }
            }
            isTransitioning = false
            return
        }

        // Hide the window but keep the notch alive for fast re-show
        Task {
            if let notch {
                await notch.hide()
            }
            self.restorePreviousApp()
            self.isTransitioning = false
        }
    }

    /// Expand from compact back to full
    private func expandFromCompact() {
        isTransitioning = true
        isCompact = false
        isVisible = true

        Task {
            if let notch {
                await notch.expand()
            }
            self.isTransitioning = false
            self.focusInput()
        }
    }

    /// Dismiss compact indicator entirely
    private func hideCompact() {
        guard isCompact else { return }
        isCompact = false

        Task {
            if let notch {
                await notch.hide()
            }
            self.restorePreviousApp()
        }
    }

    /// Interrupt ivi and dismiss — for explicit Escape "stop" action
    func interruptAndHide() {
        if isCompact {
            if NotchState.shared.isStreaming || NotchState.shared.isLoading {
                SidecarService.shared.interrupt()
                NotchState.shared.clearStreaming()
            }
            hideCompact()
            return
        }

        if NotchState.shared.isStreaming || NotchState.shared.isLoading {
            SidecarService.shared.interrupt()
            NotchState.shared.clearStreaming()
        }
        guard isVisible else { return }
        guard !isTransitioning else { return }
        isTransitioning = true
        isVisible = false
        isPassive = false

        Task {
            if let notch {
                await notch.hide()
            }
            self.restorePreviousApp()
            self.isTransitioning = false
        }
    }

    private func focusInput() {
        guard let panel = notch?.panel else {
            notchLog("focusInput: panel nil")
            return
        }
        notchLog("focusInput: isKey=\(panel.isKeyWindow) isVisible=\(panel.isVisible) screen=\(panel.screen?.localizedName ?? "none")")

        if let frontApp = NSWorkspace.shared.frontmostApplication,
           frontApp.bundleIdentifier != Bundle.main.bundleIdentifier {
            previousApp = frontApp
        }

        NSRunningApplication.current.activate(options: [.activateIgnoringOtherApps])
        panel.makeKeyAndOrderFront(nil)
        NotchState.shared.shouldFocusInput = true
        makeTextFieldFirstResponder(in: panel)

        for delay in [0.1, 0.3] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let panel = self?.notch?.panel else { return }
                if !panel.isKeyWindow {
                    NSRunningApplication.current.activate(options: [.activateIgnoringOtherApps])
                    panel.makeKeyAndOrderFront(nil)
                }
                NotchState.shared.shouldFocusInput = true
                self?.makeTextFieldFirstResponder(in: panel)
            }
        }
    }

    private func restorePreviousApp() {
        previousApp = nil
        guard NSApp.activationPolicy() == .accessory else { return }
        NSApp.hide(nil)
    }

    private func makeTextFieldFirstResponder(in window: NSWindow) {
        if let cached = cachedTextField, cached.window === window {
            window.makeFirstResponder(cached)
            return
        }
        guard let contentView = window.contentView else { return }
        if let tf = Self.findTextField(in: contentView) {
            cachedTextField = tf
            window.makeFirstResponder(tf)
        }
    }

    private static func findTextField(in view: NSView) -> NSTextField? {
        if let tf = view as? NSTextField, tf.isEditable {
            return tf
        }
        for subview in view.subviews {
            if let found = findTextField(in: subview) {
                return found
            }
        }
        return nil
    }
}
