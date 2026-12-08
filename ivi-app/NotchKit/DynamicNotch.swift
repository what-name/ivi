//
//  DynamicNotch.swift
//  NotchKit — ivi's fork of DynamicNotchKit
//
//  Original by Kai Azim (DynamicNotchKit), 2023-08-24
//  Modified: Always notch-style (no floating), uses NotchPanel.
//  Persistent window — created once, shown/hidden via orderFront/orderOut.
//

import SwiftUI

// MARK: - DynamicNotch

@MainActor
final class DynamicNotch<Expanded, CompactLeading, CompactTrailing>: ObservableObject, DynamicNotchControllable where Expanded: View, CompactLeading: View, CompactTrailing: View {
    var windowController: NSWindowController?

    let style: DynamicNotchStyle
    let hoverBehavior: DynamicNotchHoverBehavior

    @Published internal(set) var namespace: Namespace.ID?

    let expandedContent: Expanded
    let compactLeadingContent: CompactLeading
    let compactTrailingContent: CompactTrailing
    @Published var disableCompactLeading: Bool = false
    @Published var disableCompactTrailing: Bool = false

    @Published private(set) var state: DynamicNotchState = .hidden
    @Published private(set) var notchSize: CGSize = .zero
    @Published private(set) var menubarHeight: CGFloat = 0
    @Published private(set) var isHovering: Bool = false

    private var closePanelTask: Task<(), Never>?

    /// Direct reference to the panel — avoids searching NSApp.windows.
    var panel: NotchPanel? {
        windowController?.window as? NotchPanel
    }

    init(
        hoverBehavior: DynamicNotchHoverBehavior = .all,
        style: DynamicNotchStyle = .auto,
        @ViewBuilder expanded: @escaping () -> Expanded,
        @ViewBuilder compactLeading: @escaping () -> CompactLeading = { EmptyView() },
        @ViewBuilder compactTrailing: @escaping () -> CompactTrailing = { EmptyView() }
    ) {
        self.hoverBehavior = hoverBehavior
        self.style = style

        self.expandedContent = expanded()
        self.compactLeadingContent = compactLeading()
        self.compactTrailingContent = compactTrailing()

        observeScreenParameters()
    }

    convenience init(
        hoverBehavior: DynamicNotchHoverBehavior = [.keepVisible],
        style: DynamicNotchStyle = .auto,
        @ViewBuilder expanded: @escaping () -> Expanded
    ) where CompactLeading == EmptyView, CompactTrailing == EmptyView {
        self.init(
            hoverBehavior: hoverBehavior,
            style: style,
            expanded: expanded,
            compactLeading: { EmptyView() },
            compactTrailing: { EmptyView() }
        )
        self.disableCompactLeading = true
        self.disableCompactTrailing = true
    }

    private func observeScreenParameters() {
        Task { @MainActor in
            let sequence = NotificationCenter.default.notifications(named: NSApplication.didChangeScreenParametersNotification)
            for await _ in sequence.map(\.name) {
                if let screen = NSScreen.screens.first {
                    repositionWindow(for: screen)
                }
            }
        }
    }

    func updateHoverState(_ hovering: Bool) {
        guard state != .hidden, hovering != isHovering else { return }

        isHovering = hovering

        if hoverBehavior.contains(.hapticFeedback) {
            let performer = NSHapticFeedbackManager.defaultPerformer
            performer.perform(.alignment, performanceTime: .default)
        }
    }
}

// MARK: - Public

extension DynamicNotch {
    func expand(on screen: NSScreen = NSScreen.screens[0]) async {
        await _expand(on: screen, skipHide: false)
    }

    func _expand(on screen: NSScreen = NSScreen.screens[0], skipHide: Bool) async {
        guard state != .expanded else { return }

        closePanelTask?.cancel()

        let needsShow = windowController == nil || panel?.isVisible != true

        ensureWindow(for: screen)

        if needsShow {
            withAnimation(style.openingAnimation) {
                self.state = .expanded
            }
            showWindow()
        } else {
            Task { @MainActor in
                if !skipHide {
                    withAnimation(style.closingAnimation) {
                        self.state = .hidden
                    }

                    guard self.state == .hidden else { return }

                    try? await Task.sleep(for: .seconds(0.18))
                }

                withAnimation(style.conversionAnimation) {
                    self.state = .expanded
                }
            }
        }

        try? await Task.sleep(for: .seconds(0.25))
    }

    func compact(on screen: NSScreen = NSScreen.screens[0]) async {
        await _compact(on: screen, skipHide: false)
    }

    func _compact(on screen: NSScreen = NSScreen.screens[0], skipHide: Bool) async {
        guard state != .compact else { return }

        if disableCompactLeading, disableCompactTrailing {
            await hide()
            return
        }

        closePanelTask?.cancel()

        let needsShow = windowController == nil || panel?.isVisible != true

        ensureWindow(for: screen)

        if needsShow {
            withAnimation(style.openingAnimation) {
                self.state = .compact
            }
            showWindow()
        } else {
            Task { @MainActor in
                if !skipHide {
                    withAnimation(style.closingAnimation) {
                        self.state = .hidden
                    }

                    try? await Task.sleep(for: .seconds(0.18))

                    guard self.state == .hidden else { return }
                }

                withAnimation(style.conversionAnimation) {
                    self.state = .compact
                }
            }
        }

        try? await Task.sleep(for: .seconds(0.25))
    }

    func hide() async {
        await withCheckedContinuation { continuation in
            _hide {
                continuation.resume()
            }
        }
    }

    func _hide(completion: (() -> ())? = nil) {
        guard state != .hidden else {
            completion?()
            return
        }

        if hoverBehavior.contains(.keepVisible), isHovering {
            Task {
                try? await Task.sleep(for: .seconds(0.1))
                _hide(completion: completion)
            }
            return
        }

        withAnimation(style.closingAnimation) {
            state = .hidden
            isHovering = false
        }

        closePanelTask?.cancel()
        closePanelTask = Task {
            try? await Task.sleep(for: .seconds(0.14))

            await fadeOutAndHideWindow(duration: 0.04)

            guard Task.isCancelled != true else { return }
            completion?()
        }
    }

    @MainActor
    private func fadeOutAndHideWindow(duration: Double = 0.1) async {
        guard let window = panel else { return }

        await withCheckedContinuation { continuation in
            NSAnimationContext.runAnimationGroup { context in
                context.duration = duration
                context.timingFunction = CAMediaTimingFunction(name: .easeIn)
                window.animator().alphaValue = 0
            } completionHandler: {
                window.orderOut(nil)
                continuation.resume()
            }
        }
    }

}

// MARK: - Window Management

private extension DynamicNotch {
    func effectiveStyle(for screen: NSScreen) -> DynamicNotchStyle {
        if style == .auto {
            return .notch
        }
        return style
    }

    func ensureWindow(for screen: NSScreen) {
        if windowController != nil {
            repositionWindow(for: screen)
            return
        }

        notchSize = screen.notchFrameWithMenubarAsBackup.size
        menubarHeight = screen.menubarHeight

        let style = effectiveStyle(for: screen)
        let view = NSHostingView(rootView: NotchContentView(dynamicNotch: self, style: style))

        let panel = NotchPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.contentView = view

        let frame = windowFrame(for: screen)
        panel.setFrame(frame, display: false)
        panel.layoutIfNeeded()

        windowController = .init(window: panel)
    }

    func repositionWindow(for screen: NSScreen) {
        notchSize = screen.notchFrameWithMenubarAsBackup.size
        menubarHeight = screen.menubarHeight

        guard let panel else { return }
        let frame = windowFrame(for: screen)
        panel.setFrame(frame, display: true)
    }

    func windowFrame(for screen: NSScreen) -> NSRect {
        let size = NSSize(
            width: screen.frame.width / 2,
            height: screen.frame.height * 0.75
        )
        let origin = NSPoint(
            x: screen.frame.midX - (size.width / 2),
            y: screen.frame.maxY - size.height
        )
        return NSRect(origin: origin, size: size)
    }

    func showWindow() {
        guard let window = panel else { return }

        window.alphaValue = 0
        window.orderFrontRegardless()

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.08
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            window.animator().alphaValue = 1
        }
    }
}
