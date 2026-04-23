import SwiftUI
import AppKit

/// The "- -" mascot. A single persistent view: one SwiftUI identity for the
/// whole app lifetime, whose motion + color + voice overlay smoothly
/// *interpolate* between previous and current values during mode transitions.
///
/// Callers pass:
///   - `behavior`: the current `EyeBehavior` (keyframe loop)
///   - `previousBehavior`: the behavior we're transitioning out of, or `nil`
///   - `tintColor` / `previousTint`: bar base color (cream/cyan/amber/etc.)
///   - `voice` / `previousVoice`: optional `VoiceOverlay` for amp-reactive glow
///   - `transitionProgress`: 0...1, 1 = transition complete (all "previous" ignored)
///
/// Each behavior maintains its own phase clock — they don't sync. During a
/// transition we sample *both* behaviors at their respective phases and lerp
/// the resulting `EyeState` component-wise. Behavior duration is irrelevant
/// to transition timing: the eye is already alive in both clocks, the
/// transition just fades how much each one drives the visible state.
///
/// Rendered inside `.screenSaver` NSPanel context where `withAnimation`
/// silently fails — all motion is frame-driven via `TimelineView(.animation)`.
struct DashMascot: View {
    var behavior: EyeBehavior = .idle
    var previousBehavior: EyeBehavior? = nil
    var tintColor: Color = ARC.cream
    var previousTint: Color? = nil
    var voice: VoiceOverlay? = nil
    var previousVoice: VoiceOverlay? = nil
    /// 0...1, how far along the transition from previous → current. 1 = done.
    var transitionProgress: Double = 1.0

    // Base geometry. Unified across all modes so the mascot reads as one
    // being across state changes — no width/height jump when voice overlay
    // fades in or out.
    private let barWidth: CGFloat = 16
    private let barHeight: CGFloat = 3
    private let barGap: CGFloat = 7

    var body: some View {
        TimelineView(.animation) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            HStack(spacing: barGap) {
                bar(index: 0, t: t)
                bar(index: 1, t: t)
            }
        }
    }

    /// Everything that has to happen at frame-time for a single bar. Extracted
    /// out of the ViewBuilder because @ViewBuilder won't accept `if-else`
    /// assignment to a `let` — so we compute all numeric state here and hand
    /// the view a flat struct.
    private struct BarFrame {
        var barColor: Color
        var base: EyeState
        var modulatedScaleY: Double
        var shadowColor: Color
        var tightAlpha: Double
        var tightRadius: Double
        var midAlpha: Double
        var midRadius: Double
    }

    private func computeBarFrame(index: Int, t: TimeInterval) -> BarFrame {
        let blend = max(0, min(1, transitionProgress))

        // Sample the current behavior at its own phase clock.
        let currState = behavior.state(at: phase(for: behavior, index: index, t: t))

        // If a transition is in flight, sample the previous behavior at its
        // own phase clock and lerp toward the current. Each behavior keeps
        // its own time — we blend the results, not the phases.
        var base: EyeState
        if let prev = previousBehavior, blend < 1.0 {
            let prevState = prev.state(at: phase(for: prev, index: index, t: t))
            base = prevState.lerp(to: currState, t: blend)
        } else {
            base = currState
        }

        // ── CONTINUOUS GAZE MICRO-DRIFT ──
        // Applied BEFORE perspective morph so the drift flows through to
        // bar-asymmetry naturally. Depends only on `t`, not per-bar, so
        // both bars see the same drifted gaze — they morph as a pair.
        // This is the critical "thinking during holds" behavior: the gaze
        // subtly scans around the held target, producing continuous
        // perspective shift that reads as "actively searching/considering."
        let gazeDriftX = sin(t * 0.41) * 0.04 + sin(t * 0.67) * 0.03
        let gazeDriftY = cos(t * 0.53) * 0.035 + sin(t * 0.79) * 0.025
        base.lookX += gazeDriftX
        base.lookY += gazeDriftY

        // ── PER-BAR PERSPECTIVE MORPH ──
        // A no-pupil two-bar character can't convey gaze via pupil rotation,
        // so we fake perspective foreshortening: looking right → right bar
        // grows taller + narrower, left bar grows shorter + wider.
        //
        // Magnitudes dialed to read as directional without making the two
        // bars feel visually disconnected — "pair of eyes in one skull,"
        // not "two independent entities."
        let isLeftBar = (index == 0)
        let lookXSign: Double = isLeftBar ? -1.0 : 1.0
        let perspectiveScaleY = 1.0 + base.lookX * lookXSign * 0.11
        let perspectiveScaleX = 1.0 - base.lookX * lookXSign * 0.05
        let eyelidScaleY = 1.0 - max(-0.08, min(0.14, base.lookY * 0.14))

        base.scaleX *= perspectiveScaleX
        base.scaleY *= perspectiveScaleY * eyelidScaleY
        base.rotation += base.lookX * 0.8

        // ── POSITIONAL + BREATH MICRO-DRIFT ──
        // Translate wander (~1px) + scaleY breath-like flutter (~3%).
        // Per-bar phase offset desyncs the two bars organically.
        let barPhaseOffset = Double(index) * 0.7
        let driftX = sin(t * 0.83 + barPhaseOffset) * 0.60 + sin(t * 1.31 + barPhaseOffset * 1.6) * 0.40
        let driftY = cos(t * 0.71 + barPhaseOffset * 1.3) * 0.55 + sin(t * 1.17 + barPhaseOffset * 0.8) * 0.35
        let driftScaleY = 1.0 + sin(t * 0.93 + barPhaseOffset * 2.1) * 0.032
        base.translateX += driftX
        base.translateY += driftY
        base.scaleY *= driftScaleY

        // Tint: interpolate RGB components. Cream → cyan / amber / red without
        // a pop at the transition boundary.
        let color: Color
        if let prevC = previousTint, blend < 1.0 {
            color = Self.lerpColor(prevC, tintColor, t: blend)
        } else {
            color = tintColor
        }

        // Voice overlay: blend strength (and numeric fields) between previous
        // and current so the red glow fades out/in smoothly instead of
        // snapping. Either side can be `nil`, treated as strength=0.
        let overlay: VoiceOverlay? = Self.blendOverlay(
            prev: previousVoice,
            curr: voice,
            t: blend
        )

        // Apply the overlay's scaleY/flutter modulation on top of the base
        // keyframe scaleY (already lerp'd across behaviors). Strength gates
        // both the amp/peak contribution and the shadow glow.
        let modulatedScaleY: Double
        let shadowColor: Color
        let tightAlpha: Double
        let tightRadius: Double
        let midAlpha: Double
        let midRadius: Double

        if let v = overlay, v.strength > 0.001 {
            let amp = max(0, min(1, v.amp))
            let peak = max(0, min(1, v.peak))
            let flutter = sin(t * 16 + Double(index) * 3.6) * amp * 0.45 * v.strength
            modulatedScaleY = max(
                0.5,
                base.scaleY * (1.0 + (amp * v.ampScaleY + peak * v.peakScaleY + flutter) * v.strength)
            )
            tightAlpha  = (0.45 + amp * 0.55) * v.strength
            tightRadius = 4.0 + amp * 26.0
            midAlpha    = (0.45 + amp * 0.55) * 0.6 * v.strength
            midRadius   = (4.0 + amp * 26.0) * 0.4
            shadowColor = v.color
        } else {
            modulatedScaleY = base.scaleY
            tightAlpha = 0
            tightRadius = 0
            midAlpha = 0
            midRadius = 0
            shadowColor = .clear
        }

        // Final bar color: blend the base tint with the voice overlay's
        // color via `dimWithAmp`, weighted by strength so voice-off gives
        // pure tint, voice-on gives the dimWithAmp-modulated overlay color.
        let barColor: Color
        if let v = overlay, v.strength > 0.001 {
            let amp = max(0, min(1, v.amp))
            let voiceColor = Self.dimWithAmp(v.color, amp: amp, dimFloor: v.silenceDim)
            barColor = Self.lerpColor(color, voiceColor, t: v.strength)
        } else {
            barColor = color
        }

        return BarFrame(
            barColor: barColor,
            base: base,
            modulatedScaleY: modulatedScaleY,
            shadowColor: shadowColor,
            tightAlpha: tightAlpha,
            tightRadius: tightRadius,
            midAlpha: midAlpha,
            midRadius: midRadius
        )
    }

    @ViewBuilder
    private func bar(index: Int, t: TimeInterval) -> some View {
        let f = computeBarFrame(index: index, t: t)

        RoundedRectangle(cornerRadius: 3)
            .fill(f.barColor)
            .frame(width: barWidth, height: barHeight)
            .scaleEffect(x: f.base.scaleX, y: f.modulatedScaleY, anchor: .center)
            .rotationEffect(.degrees(f.base.rotation))
            .offset(x: f.base.translateX, y: f.base.translateY)
            .opacity(f.base.opacity)
            .shadow(color: f.shadowColor.opacity(f.tightAlpha), radius: f.tightRadius)
            .shadow(color: f.shadowColor.opacity(f.midAlpha), radius: f.midRadius)
    }

    private func phase(for behavior: EyeBehavior, index: Int, t: TimeInterval) -> Double {
        let offsetSec = Double(index) * behavior.perBarPhaseOffsetSec
        let raw = (t + offsetSec) / behavior.duration
        return raw.truncatingRemainder(dividingBy: 1.0)
    }

    /// Blend two optional overlays. Either side nil = strength 0 (no contribution)
    /// but keeping the other side's color/amp so the fade is directional.
    private static func blendOverlay(
        prev: VoiceOverlay?,
        curr: VoiceOverlay?,
        t: Double
    ) -> VoiceOverlay? {
        let t = max(0, min(1, t))
        switch (prev, curr) {
        case (nil, nil):
            return nil
        case (nil, .some(let c)):
            var o = c
            o.strength = c.strength * t
            return o
        case (.some(let p), nil):
            var o = p
            o.strength = p.strength * (1 - t)
            return o
        case (.some(let p), .some(let c)):
            // Interpolate numeric fields and strength. Color lerp too so a
            // cross-state voice overlay (e.g. red → amber, if we ever have
            // one) blends rather than pops.
            var o = c
            o.amp = p.amp + (c.amp - p.amp) * t
            o.peak = p.peak + (c.peak - p.peak) * t
            o.ampScaleY = p.ampScaleY + (c.ampScaleY - p.ampScaleY) * t
            o.peakScaleY = p.peakScaleY + (c.peakScaleY - p.peakScaleY) * t
            o.silenceDim = p.silenceDim + (c.silenceDim - p.silenceDim) * t
            o.strength = p.strength + (c.strength - p.strength) * t
            o.color = lerpColor(p.color, c.color, t: t)
            return o
        }
    }

    private static func lerpColor(_ a: Color, _ b: Color, t: Double) -> Color {
        let t = max(0, min(1, t))
        let na = NSColor(a).usingColorSpace(.deviceRGB) ?? .black
        let nb = NSColor(b).usingColorSpace(.deviceRGB) ?? .black
        return Color(
            red:   Double(na.redComponent)   + (Double(nb.redComponent)   - Double(na.redComponent))   * t,
            green: Double(na.greenComponent) + (Double(nb.greenComponent) - Double(na.greenComponent)) * t,
            blue:  Double(na.blueComponent)  + (Double(nb.blueComponent)  - Double(na.blueComponent))  * t
        )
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
