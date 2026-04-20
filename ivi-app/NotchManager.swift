import AppKit
import Combine
import SwiftUI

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
    /// True when notch is in compact mode (showing indicator in notch ears)
    @Published var isCompact = false

    private var notch: DynamicNotch<NotchExpandedView, CompactLeadingView, CompactTrailingView>?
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

    /// Watch for ivi finishing while in compact mode → update indicator
    private func setupDoneObserver() {
        doneObserver = NotchState.shared.$isStreaming
            .combineLatest(NotchState.shared.$isLoading)
            .sink { [weak self] isStreaming, isLoading in
                guard let self, self.isCompact, !isStreaming, !isLoading else { return }
                // ivi finished while compact — keep showing the checkmark
                // User dismisses manually via Option+Space or Escape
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
        if isTransitioning { return }

        if isCompact {
            // Compact → expand to full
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

    private func showInternal(passive: Bool) {
        // If already visible, just re-focus (unless passive)
        if isVisible {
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
        self.isVisible = true

        Task {
            await newNotch.expand()
            self.isTransitioning = false
            if !passive {
                self.focusInput()
            }
        }
    }

    func hide() {
        guard isVisible else { return }
        guard !isTransitioning else { return }
        isTransitioning = true
        isVisible = false

        // If ivi is still working, go to compact mode instead of hiding
        if NotchState.shared.isStreaming || NotchState.shared.isLoading {
            isCompact = true
            Task {
                if let notch {
                    await notch.compact()
                }
            }
            // Clear transitioning optimistically — as far as NotchManager is
            // concerned, state is now "compact" and further toggles can run.
            // The compact animation continues in the background.
            isTransitioning = false
            return
        }

        // Nothing in flight — fully hide
        let currentNotch = notch
        self.notch = nil

        Task {
            if let currentNotch {
                await currentNotch.hide()
            }
        }
        // Clear synchronously — a quick re-press during the close animation
        // should be able to immediately schedule a new show(). The closing
        // panel's Task retains itself via the capture, so it completes cleanly.
        isTransitioning = false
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

        let currentNotch = notch
        self.notch = nil

        Task {
            if let currentNotch {
                await currentNotch.hide()
            }
        }
    }

    /// Interrupt ivi and dismiss — for explicit Escape "stop" action
    func interruptAndHide() {
        if isCompact {
            // Escape while compact = interrupt + hide compact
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

        let currentNotch = notch
        self.notch = nil

        Task {
            if let currentNotch {
                await currentNotch.hide()
            }
            self.isTransitioning = false
        }
    }

    private func focusInput() {
        NSApp.activate(ignoringOtherApps: true)

        // NSPanels at floating level are inconsistent about becoming key on first
        // show — sometimes the text field's FocusState doesn't resolve because the
        // window isn't first-responder yet. Retry at three intervals so at least
        // one attempt lands after the panel has finished animating in.
        for delay in [0.08, 0.22, 0.45] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                for window in NSApp.windows where window.isVisible && window.level.rawValue >= NSWindow.Level.floating.rawValue {
                    window.makeKey()
                    break
                }
                NotchState.shared.shouldFocusInput = true
            }
        }
    }
}
