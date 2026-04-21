//
//  DynamicNotchStyle.swift
//  NotchKit — ivi's fork of DynamicNotchKit
//
//  Original by Kai Azim (DynamicNotchKit), 2025-04-18
//

import SwiftUI

enum DynamicNotchStyle: Sendable {
    case notch(
        topCornerRadius: CGFloat,
        bottomCornerRadius: CGFloat
    )

    case auto

    static let notch: DynamicNotchStyle = .notch(topCornerRadius: 15, bottomCornerRadius: 20)

    var isNotch: Bool {
        if case .notch = self {
            true
        } else {
            // .auto also treated as notch — ivi always uses notch style
            true
        }
    }

    var openingAnimation: Animation {
        .snappy(duration: 0.25)
    }

    var closingAnimation: Animation {
        .smooth(duration: 0.18)
    }

    var conversionAnimation: Animation {
        .snappy(duration: 0.25)
    }
}

extension DynamicNotchStyle: Equatable {
    static func == (lhs: DynamicNotchStyle, rhs: DynamicNotchStyle) -> Bool {
        switch (lhs, rhs) {
        case let (.notch(lhsTop, lhsBottom), .notch(rhsTop, rhsBottom)):
            lhsTop == rhsTop && lhsBottom == rhsBottom
        case (.auto, .auto):
            true
        default:
            false
        }
    }
}
