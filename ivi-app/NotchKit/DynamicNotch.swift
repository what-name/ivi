//
//  DynamicNotch.swift
//  NotchKit — ivi's fork of DynamicNotchKit
//
//  Original by Kai Azim (DynamicNotchKit), 2023-08-24
//  Modified: Always notch-style (no floating), uses NotchPanel
//

import SwiftUI

// MARK: - DynamicNotch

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
        Task {
            let sequence = NotificationCenter.default.notifications(named: NSApplication.didChangeScreenParametersNotification)
            for await _ in sequence.map(\.name) {
                if let screen = NSScreen.screens.first {
                    initializeWindow(screen: screen)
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

        let needsNewWindow = state == .hidden || windowController?.window?.screen != screen

        if needsNewWindow {
            // Create window but don't show it yet
            initializeWindow(screen: screen, orderFront: false)

            // Start animation BEFORE showing window — hides initial misaligned frames
            withAnimation(style.openingAnimation) {
                self.state = .expanded
            }

            // Now show window with animation already in progress
            showWindow()
        } else {
            Task { @MainActor in
                if !skipHide {
                    withAnimation(style.closingAnimation) {
                        self.state = .hidden
                    }

                    guard self.state == .hidden else { return }

                    try? await Task.sleep(for: .seconds(0.25))
                }

                withAnimation(style.conversionAnimation) {
                    self.state = .expanded
                }
            }
        }

        try? await Task.sleep(for: .seconds(0.35))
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

        let needsNewWindow = state == .hidden || windowController?.window?.screen != screen

        if needsNewWindow {
            // Create window but don't show it yet
            initializeWindow(screen: screen, orderFront: false)

            // Start animation BEFORE showing window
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

                    try? await Task.sleep(for: .seconds(0.25))

                    guard self.state == .hidden else { return }
                }

                withAnimation(style.conversionAnimation) {
                    self.state = .compact
                }
            }
        }

        try? await Task.sleep(for: .seconds(0.35))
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
            try? await Task.sleep(for: .seconds(0.20)) // Wait for most of 0.25s close animation

            // Brief fade to hide closing alignment glitch
            await fadeOutWindow(duration: 0.05)

            guard Task.isCancelled != true else { return }
            deinitializeWindow()
            completion?()
        }
    }

    /// Fades out the window smoothly before closing.
    @MainActor
    private func fadeOutWindow(duration: Double = 0.1) async {
        guard let window = windowController?.window else { return }

        await withCheckedContinuation { continuation in
            NSAnimationContext.runAnimationGroup { context in
                context.duration = duration
                context.timingFunction = CAMediaTimingFunction(name: .easeIn)
                window.animator().alphaValue = 0
            } completionHandler: {
                continuation.resume()
            }
        }
    }
}

// MARK: - Window Management

private extension DynamicNotch {
    /// Always returns .notch style — ivi uses notch-style popdown on all screens
    func effectiveStyle(for screen: NSScreen) -> DynamicNotchStyle {
        if style == .auto {
            return .notch
        }
        return style
    }

    func initializeWindow(screen: NSScreen, orderFront: Bool = true) {
        deinitializeWindow()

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

        let size = NSSize(
            width: screen.frame.width / 2,
            height: screen.frame.height * 0.75
        )
        let origin = NSPoint(
            x: screen.frame.midX - (size.width / 2),
            y: screen.frame.maxY - size.height
        )

        panel.setFrame(
            NSRect(
                origin: origin,
                size: size
            ),
            display: false
        )

        panel.layoutIfNeeded()

        if orderFront {
            panel.orderFrontRegardless()
        }

        windowController = .init(window: panel)
    }

    /// Shows the window with a fade-in, after animation has already started.
    func showWindow() {
        guard let window = windowController?.window else { return }

        window.alphaValue = 0
        window.orderFrontRegardless()

        // Brief fade-in hides first misaligned frames of the opening animation
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.08
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            window.animator().alphaValue = 1
        }
    }

    func deinitializeWindow() {
        guard let windowController else { return }
        windowController.close()
        self.windowController = nil
    }
}
