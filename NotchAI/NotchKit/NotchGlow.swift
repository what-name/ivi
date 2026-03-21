//
//  NotchGlow.swift
//  NotchKit — Siri-style ambient glow around the notch
//
//  Colored shadow that follows the NotchShape mask.
//  Color cycles through ARC palette. Multiple shadow layers for depth.
//

import SwiftUI

struct NotchGlowModifier: ViewModifier {
    let isVisible: Bool

    // ARC palette for cycling
    private let colors: [(r: Double, g: Double, b: Double)] = [
        (0.00, 0.78, 0.78),  // cyan    #00C8C8
        (0.10, 0.56, 0.89),  // blue    #1A8FE3
        (0.96, 0.54, 0.12),  // orange  #F58A1F
        (0.96, 0.83, 0.10),  // yellow  #F5D31A
        (0.00, 0.78, 0.78),  // cyan    wrap
    ]

    func body(content: Content) -> some View {
        if isVisible {
            TimelineView(.animation) { timeline in
                let t = timeline.date.timeIntervalSinceReferenceDate
                let color = glowColor(at: t)

                content
                    .shadow(color: color.opacity(0.7), radius: 30)
                    .shadow(color: color.opacity(0.5), radius: 14)
                    .shadow(color: color.opacity(0.3), radius: 5)
            }
        } else {
            content
        }
    }

    /// Smoothly interpolate through the ARC palette
    private func glowColor(at t: Double) -> Color {
        let cycleDuration: Double = 20 // seconds per full cycle (was 10)
        let progress = (t.truncatingRemainder(dividingBy: cycleDuration)) / cycleDuration
        let totalSegments = Double(colors.count - 1)
        let segment = progress * totalSegments
        let index = Int(segment)
        let frac = segment - Double(index)

        let c0 = colors[min(index, colors.count - 1)]
        let c1 = colors[min(index + 1, colors.count - 1)]

        return Color(
            .sRGB,
            red: c0.r + (c1.r - c0.r) * frac,
            green: c0.g + (c1.g - c0.g) * frac,
            blue: c0.b + (c1.b - c0.b) * frac
        )
    }
}

extension View {
    func notchGlow(isVisible: Bool) -> some View {
        modifier(NotchGlowModifier(isVisible: isVisible))
    }
}
