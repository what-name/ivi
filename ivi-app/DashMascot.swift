import SwiftUI
import AppKit

/// The "- -" mascot. Two short bars that breathe, wobble, or pulse based on mode.
///
/// Rendered inside an `.screenSaver` NSPanel context, where `withAnimation`
/// silently fails — so all motion is frame-driven via `TimelineView(.animation)`.
///
/// Voice amplitude follows the Hex pattern (kitlangton/Hex): live mic RMS
/// drives scale, glow, and color-brightness. Parent supplies `amp` and `peak`
/// in 0...1; the bar is fully passive and re-renders on each tick.
struct DashMascot: View {
    enum Mode: Equatable {
        case idle                                // gently breathing
        case thinking                            // wobble + scale
        case voice(amp: Double, peak: Double)    // red, amplitude-driven
    }

    var mode: Mode = .idle

    // Base geometry matches the HTML prototype.
    private let barWidth: CGFloat = 14
    private let barHeight: CGFloat = 2.5
    private let idleGap: CGFloat = 6
    private let voiceGap: CGFloat = 8

    var body: some View {
        TimelineView(.animation) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            HStack(spacing: gap) {
                bar(phase: 0,   t: t)
                bar(phase: 0.4, t: t)
            }
        }
    }

    private var gap: CGFloat {
        if case .voice = mode { return voiceGap }
        return idleGap
    }

    @ViewBuilder
    private func bar(phase: Double, t: TimeInterval) -> some View {
        switch mode {
        case .idle:
            // 3.2s breathing cycle, 0.4s stagger between bars.
            let osc = 0.5 + 0.5 * sin((t + phase) * 2 * .pi / 3.2)
            let opacity = 0.85 - 0.30 * osc
            RoundedRectangle(cornerRadius: 2)
                .fill(ARC.cream)
                .frame(width: barWidth, height: barHeight)
                .opacity(opacity)

        case .thinking:
            // Wobble: vertical drift + horizontal squish + opacity flicker.
            let tp = t + phase * 0.5
            let yWobble = sin(tp * 4.5) * 1.5
            let scaleX  = 1.0 + sin(tp * 3.2 + 0.7) * 0.35
            let opacity = 0.80 - 0.20 * (0.5 + 0.5 * sin(tp * 2.8))
            RoundedRectangle(cornerRadius: 2)
                .fill(ARC.cream)
                .frame(width: barWidth, height: barHeight)
                .scaleEffect(x: scaleX, y: 1, anchor: .center)
                .offset(y: yWobble)
                .opacity(opacity)

        case .voice(let amp, let peak):
            let a = max(0, min(1, amp))
            let p = max(0, min(1, peak))
            // Per-bar desync: small sinusoidal offset gated by amp, so when
            // silent the bars are still, when speaking they ripple out of
            // lockstep like a mouth forming sounds.
            let flutter = sin(t * 16 + phase * 3.6) * a * 0.45
            let scaleY     = max(0.6, 1.0 + a * 2.6 + p * 1.3 + flutter)
            let glowAlpha  = 0.45 + a * 0.55
            let glowRadius = 4.0 + a * 26.0
            let color = Self.mixRGB(
                Color(hex: 0x6A0E0A),
                ARC.red,
                t: a
            )
            RoundedRectangle(cornerRadius: 3)
                .fill(color)
                .frame(width: 16, height: 3)
                .scaleEffect(x: 1, y: scaleY, anchor: .center)
                .shadow(color: ARC.red.opacity(glowAlpha), radius: glowRadius)
                .shadow(color: ARC.red.opacity(glowAlpha * 0.6), radius: glowRadius * 0.4)
        }
    }

    /// Linear RGB mix. Avoids pulling in a broader Color extension in slice 1.
    private static func mixRGB(_ a: Color, _ b: Color, t: Double) -> Color {
        let t = max(0, min(1, t))
        let nsA = NSColor(a).usingColorSpace(.deviceRGB) ?? .black
        let nsB = NSColor(b).usingColorSpace(.deviceRGB) ?? .black
        return Color(
            red:   nsA.redComponent   * (1 - t) + nsB.redComponent   * t,
            green: nsA.greenComponent * (1 - t) + nsB.greenComponent * t,
            blue:  nsA.blueComponent  * (1 - t) + nsB.blueComponent  * t
        )
    }
}

// MARK: - Previews

#Preview("Idle") {
    DashMascot(mode: .idle)
        .padding(40)
        .background(Color.black)
}

#Preview("Thinking") {
    DashMascot(mode: .thinking)
        .padding(40)
        .background(Color.black)
}

/// Simulated amplitude for voice preview — mirrors the HTML random-walk.
private struct VoiceDashDemo: View {
    @State private var amp: Double = 0.1
    @State private var peak: Double = 0.0
    @State private var target: Double = 0.3
    @State private var tick: Int = 0

    var body: some View {
        DashMascot(mode: .voice(amp: amp, peak: peak))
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

#Preview("Voice (simulated amp)") {
    VoiceDashDemo()
}
