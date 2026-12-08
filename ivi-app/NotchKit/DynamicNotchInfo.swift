//
//  DynamicNotchInfo.swift
//  NotchKit — ivi's fork of DynamicNotchKit
//
//  Original by Kai Azim (DynamicNotchKit), 2023-08-25
//

import SwiftUI

// MARK: DynamicNotchInfo

@MainActor
final class DynamicNotchInfo: ObservableObject, DynamicNotchControllable {
    var internalDynamicNotch: DynamicNotch<InfoView, CompactLeadingView, CompactTrailingView>!

    @Published var icon: DynamicNotchInfo.Label?
    @Published var title: LocalizedStringKey
    @Published var description: LocalizedStringKey?
    @Published var textColor: Color?
    @Published var compactLeading: DynamicNotchInfo.Label? {
        didSet { internalDynamicNotch.disableCompactLeading = compactLeading == nil }
    }

    @Published var compactTrailing: DynamicNotchInfo.Label? {
        didSet { internalDynamicNotch.disableCompactTrailing = compactTrailing == nil }
    }

    @Published var shouldSkipHideWhenConverting: Bool = false

    init(
        icon: DynamicNotchInfo.Label?,
        title: LocalizedStringKey,
        description: LocalizedStringKey? = nil,
        compactLeading: DynamicNotchInfo.Label? = nil,
        compactTrailing: DynamicNotchInfo.Label? = nil,
        hoverBehavior: DynamicNotchHoverBehavior = .all,
        style: DynamicNotchStyle = .auto
    ) {
        self.icon = icon
        self.title = title
        self.description = description
        self.internalDynamicNotch = DynamicNotch(
            hoverBehavior: hoverBehavior,
            style: style
        ) {
            InfoView(dynamicNotch: self)
        } compactLeading: {
            CompactLeadingView(dynamicNotch: self)
        } compactTrailing: {
            CompactTrailingView(dynamicNotch: self)
        }
        if let compactLeading {
            self.compactLeading = compactLeading
        } else {
            self.compactLeading = icon
            self.shouldSkipHideWhenConverting = true
        }
        self.compactTrailing = compactTrailing
    }

    func expand(
        on screen: NSScreen = NSScreen.screens[0]
    ) async {
        await internalDynamicNotch._expand(
            on: screen,
            skipHide: shouldSkipHideWhenConverting
        )
    }

    func compact(
        on screen: NSScreen = NSScreen.screens[0]
    ) async {
        await internalDynamicNotch._compact(
            on: screen,
            skipHide: shouldSkipHideWhenConverting
        )
    }

    func hide() async {
        await internalDynamicNotch.hide()
    }
}
