import SwiftUI
import AppKit

/// The "- -" mascot. Two short bars driven by an `EyeBehavior` — a data-driven
/// keyframe loop. Pass a `VoiceOverlay` for voice recording to stack
/// amp-reactive scaleY + color + glow on top of the behavior's base motion;
/// pass `nil` for everything else (idle, future thinking/tool states).
///
/// Rendered inside `.screenSaver` NSPanel context where `withAnimation`
/// silently fails — all motion is frame-driven via `TimelineView(.animation)`.
struct DashMascot: View {
    var behavior: EyeBehavior = .idle
    var voice: VoiceOverlay? = nil

    // Base geometry matches the legacy DashMascot + the HTML prototype.
    private let barWidth: CGFloat = 14
    private let barHeight: CGFloat = 2.5
    private let idleGap: CGFloat = 6
    private let voiceGap: CGFloat = 8

    var body: some View {
        TimelineView(.animation) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            HStack(spacing: voice != nil ? voiceGap : idleGap) {
                bar(index: 0, t: t)
                bar(index: 1, t: t)
            }
        }
    }

    @ViewBuilder
    private func bar(index: Int, t: TimeInterval) -> some View {
        let phase = phaseValue(forBarAt: index, t: t)
        let base = behavior.state(at: phase)

        if let v = voice {
            let amp = max(0, min(1, v.amp))
            let peak = max(0, min(1, v.peak))
            // Per-bar flutter — small high-frequency desync so bars ripple
            // slightly out of lockstep when she speaks.
            let flutter = sin(t * 16 + Double(index) * 3.6) * amp * 0.45
            let modulatedScaleY = max(
                0.5,
                base.scaleY * (1.0 + amp * v.ampScaleY + peak * v.peakScaleY + flutter)
            )
            let glowAlpha = 0.45 + amp * 0.55
            let glowRadius = 4.0 + amp * 26.0
            let color = Self.dimWithAmp(v.color, amp: amp, dimFloor: v.silenceDim)

            RoundedRectangle(cornerRadius: 3)
                .fill(color)
                .frame(width: 16, height: 3)
                .scaleEffect(x: base.scaleX, y: modulatedScaleY, anchor: .center)
                .rotationEffect(.degrees(base.rotation))
                .offset(x: base.translateX, y: base.translateY)
                .opacity(base.opacity)
                .shadow(color: v.color.opacity(glowAlpha), radius: glowRadius)
                .shadow(color: v.color.opacity(glowAlpha * 0.6), radius: glowRadius * 0.4)
        } else {
            RoundedRectangle(cornerRadius: 2)
                .fill(ARC.cream)
                .frame(width: barWidth, height: barHeight)
                .scaleEffect(x: base.scaleX, y: base.scaleY, anchor: .center)
                .rotationEffect(.degrees(base.rotation))
                .offset(x: base.translateX, y: base.translateY)
                .opacity(base.opacity)
        }
    }

    private func phaseValue(forBarAt index: Int, t: TimeInterval) -> Double {
        let offsetSec = Double(index) * behavior.perBarPhaseOffsetSec
        let raw = (t + offsetSec) / behavior.duration
        return raw.truncatingRemainder(dividingBy: 1.0)
    }

    /// Interpolates between a dimmed version of `color` (at silence) and the
    /// full color (at full amp). Generalizes the legacy red→dark-red mix.
    private static func dimWithAmp(_ color: Color, amp: Double, dimFloor: Double) -> Color {
        let ns = NSColor(color).usingColorSpace(.deviceRGB) ?? .black
        let floor = max(0, min(1, dimFloor))
        let factor = floor + (1 - floor) * max(0, min(1, amp))
        return Color(
            red:   ns.redComponent   * factor,
            green: ns.greenComponent * factor,
            blue:  ns.blueComponent  * factor
        )
    }
}

// MARK: - Previews

#Preview("Idle") {
    DashMascot(behavior: .idle)
        .padding(40)
        .background(Color.black)
}

#Preview("Alive-listening (silent)") {
    DashMascot(
        behavior: .aliveListening,
        voice: VoiceOverlay(amp: 0.0, peak: 0.0, color: ARC.red)
    )
    .padding(40)
    .background(Color.black)
}

/// Simulated amplitude for voice preview — mirrors the HTML random-walk so
/// you can eyeball the listening behavior + amp overlay without miking in.
private struct VoiceDashDemo: View {
    @State private var amp: Double = 0.1
    @State private var peak: Double = 0.0
    @State private var target: Double = 0.3
    @State private var tick: Int = 0

    var body: some View {
        DashMascot(
            behavior: .aliveListening,
            voice: VoiceOverlay(amp: amp, peak: peak, color: ARC.red)
        )
        .padding(60)
        .background(Color.black)
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 80_000_000)
                await MainActor.run {
                    tick += 1
                    if tick % 4 == 0 {
                        target = 0.15 + Double.random(in: 0..<0.7)
                    }
                    amp += (target - amp) * 0.25
                    peak *= 0.7
                    if Double.random(in: 0..<1) < 0.18 {
                        peak = min(1.0, amp * (0.5 + Double.random(in: 0..<0.6)))
                    }
                }
            }
        }
    }
}

#Preview("Alive-listening (simulated amp)") {
    VoiceDashDemo()
}
