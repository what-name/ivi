//
//  NotchPanel.swift
//  NotchKit — ivi's fork of DynamicNotchKit
//
//  Original by Huy D. (DynamicNotchKit), 2024-11-01
//

import AppKit

final class NotchPanel: NSPanel {
    /// When true, panel can become key window (for typing). When false, acts as passive overlay.
    var allowsKeyStatus = true

    override init(
        contentRect: NSRect,
        styleMask style: NSWindow.StyleMask,
        backing backingStoreType: NSWindow.BackingStoreType,
        defer flag: Bool
    ) {
        super.init(
            contentRect: contentRect,
            styleMask: style,
            backing: backingStoreType,
            defer: flag
        )
        self.hasShadow = false
        self.backgroundColor = .clear
        self.level = .screenSaver
        self.hidesOnDeactivate = false
        self.isReleasedWhenClosed = false
        self.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
    }

    override var canBecomeKey: Bool {
        allowsKeyStatus
    }

    override var canBecomeMain: Bool { false }
}
