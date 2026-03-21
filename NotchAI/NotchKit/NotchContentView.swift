//
//  NotchContentView.swift
//  NotchKit — ivi's fork of DynamicNotchKit
//
//  Original by Kai Azim (DynamicNotchKit), 2025-04-19
//  Modified: Always uses NotchView (no floating NotchlessView)
//

import SwiftUI

struct NotchContentView<Expanded, CompactLeading, CompactTrailing>: View where Expanded: View, CompactLeading: View, CompactTrailing: View {
    @ObservedObject private var dynamicNotch: DynamicNotch<Expanded, CompactLeading, CompactTrailing>
    @Namespace private var namespace
    private let style: DynamicNotchStyle

    init(dynamicNotch: DynamicNotch<Expanded, CompactLeading, CompactTrailing>, style: DynamicNotchStyle) {
        self.dynamicNotch = dynamicNotch
        self.style = style
    }

    var body: some View {
        NotchView(dynamicNotch: dynamicNotch)
            .foregroundStyle(.white)
            .notchGlow(isVisible: dynamicNotch.state == .expanded)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .environment(\.notchStyle, style)
            .animation(.snappy(duration: 0.35), value: dynamicNotch.isHovering)
            .onAppear {
                if dynamicNotch.namespace == nil {
                    dynamicNotch.namespace = namespace
                }
            }
    }
}
