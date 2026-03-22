//
//  DynamicNotchHoverBehavior.swift
//  NotchKit — ivi's fork of DynamicNotchKit
//
//  Original by Kai Azim (DynamicNotchKit), 2025-04-19
//

import Foundation

struct DynamicNotchHoverBehavior: OptionSet, Sendable {
    let rawValue: Int

    init(rawValue: Int) {
        self.rawValue = rawValue
    }

    static let all: DynamicNotchHoverBehavior = [.keepVisible, .hapticFeedback, .increaseShadow]
    static let keepVisible: DynamicNotchHoverBehavior = .init(rawValue: 1 << 0)
    static let hapticFeedback: DynamicNotchHoverBehavior = .init(rawValue: 1 << 1)
    static let increaseShadow: DynamicNotchHoverBehavior = .init(rawValue: 1 << 2)
}
