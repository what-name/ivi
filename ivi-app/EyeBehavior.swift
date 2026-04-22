import SwiftUI

// MARK: - Keyframe data

/// One moment in an eye animation. All transforms apply per-bar. `phase` is
/// 0...1 within the behavior's duration.
struct EyeKeyframe {
    var phase: Double
    var translateX: Double = 0
    var translateY: Double = 0
    var rotation: Double = 0   // degrees
    var scaleX: Double = 1
    var scaleY: Double = 1
    var opacity: Double = 1
}

/// Interpolated snapshot at a given phase. What the bar looks like *right now*.
struct EyeState {
    var translateX: Double = 0
    var translateY: Double = 0
    var rotation: Double = 0
    var scaleX: Double = 1
    var scaleY: Double = 1
    var opacity: Double = 1
}

/// A full eye behavior: a looping sequence of keyframes. Stateless data —
/// `state(at:)` returns an interpolated EyeState for any phase 0...1.
///
/// To add a new behavior, add a `static let` in the extension below. No view
/// changes needed. This is the whole point of the framework.
struct EyeBehavior {
    let duration: TimeInterval
    let keyframes: [EyeKeyframe]
    /// Phase offset applied to the second bar so the two eyes don't move in
    /// perfect lockstep (sell that she's a being, not a robot). Seconds.
    let perBarPhaseOffsetSec: TimeInterval

    init(
        duration: TimeInterval,
        keyframes: [EyeKeyframe],
        perBarPhaseOffsetSec: TimeInterval = 0
    ) {
        self.duration = duration
        self.keyframes = keyframes.sorted { $0.phase < $1.phase }
        self.perBarPhaseOffsetSec = perBarPhaseOffsetSec
    }

    /// Ease-in-out interpolate between the two keyframes bracketing `phase`.
    /// Behaviors should include keyframes at phase 0 and phase 1 for clean loops.
    func state(at phase: Double) -> EyeState {
        let p = max(0, min(1, phase.truncatingRemainder(dividingBy: 1.0)))
        guard !keyframes.isEmpty else { return EyeState() }
        if keyframes.count == 1 { return EyeState(from: keyframes[0]) }

        for i in 0..<(keyframes.count - 1) {
            let a = keyframes[i]
            let b = keyframes[i + 1]
            if p >= a.phase && p <= b.phase {
                let segLen = b.phase - a.phase
                let t = segLen > 0 ? (p - a.phase) / segLen : 0
                let eased = Self.easeInOut(t)
                return EyeState(lerp: a, to: b, t: eased)
            }
        }
        return EyeState(from: keyframes.last!)
    }

    private static func easeInOut(_ t: Double) -> Double {
        let t = max(0, min(1, t))
        return t < 0.5 ? 2 * t * t : 1 - pow(-2 * t + 2, 2) / 2
    }
}

private extension EyeState {
    init(from k: EyeKeyframe) {
        self.translateX = k.translateX
        self.translateY = k.translateY
        self.rotation   = k.rotation
        self.scaleX     = k.scaleX
        self.scaleY     = k.scaleY
        self.opacity    = k.opacity
    }

    init(lerp a: EyeKeyframe, to b: EyeKeyframe, t: Double) {
        self.translateX = a.translateX + (b.translateX - a.translateX) * t
        self.translateY = a.translateY + (b.translateY - a.translateY) * t
        self.rotation   = a.rotation   + (b.rotation   - a.rotation)   * t
        self.scaleX     = a.scaleX     + (b.scaleX     - a.scaleX)     * t
        self.scaleY     = a.scaleY     + (b.scaleY     - a.scaleY)     * t
        self.opacity    = a.opacity    + (b.opacity    - a.opacity)    * t
    }
}

// MARK: - Voice overlay

/// Stacks amp-reactive scaleY + color + glow on top of a behavior's base motion.
/// `nil` for non-voice states (idle, future thinking, future tool use).
struct VoiceOverlay {
    var amp: Double
    var peak: Double
    var color: Color
    /// Multiplier on scaleY per unit of amp. Legacy voice uses 2.6.
    var ampScaleY: Double = 2.6
    /// Multiplier on scaleY per unit of peak. Legacy voice uses 1.3.
    var peakScaleY: Double = 1.3
    /// Color brightness at silence. 1.0 = always full color; 0.45 matches the
    /// legacy red→dark-red interpolation (0x6A0E0A ≈ 45% of ARC.red).
    var silenceDim: Double = 0.45
}

// MARK: - Behavior library

extension EyeBehavior {
    /// Calm idle: two bars breathing over 3.2s with 0.4s stagger.
    /// Ported from the legacy DashMascot.idle breath math.
    static let idle: EyeBehavior = EyeBehavior(
        duration: 3.2,
        keyframes: [
            EyeKeyframe(phase: 0.00, opacity: 0.55),
            EyeKeyframe(phase: 0.50, opacity: 0.85),
            EyeKeyframe(phase: 1.00, opacity: 0.55),
        ],
        perBarPhaseOffsetSec: 0.4
    )

    /// Preserved from the legacy DashMascot.thinking wobble math. Not wired up
    /// yet — reserved for phase 2 (pill state machine) so it exists as data.
    static let thinking: EyeBehavior = EyeBehavior(
        duration: 1.2,
        keyframes: [
            EyeKeyframe(phase: 0.00, translateY:  0.0, scaleX: 1.00, opacity: 0.70),
            EyeKeyframe(phase: 0.25, translateY: -1.5, scaleX: 1.30, opacity: 0.85),
            EyeKeyframe(phase: 0.50, translateY:  0.5, scaleX: 0.85, opacity: 0.95),
            EyeKeyframe(phase: 0.75, translateY: -0.8, scaleX: 1.20, opacity: 0.85),
            EyeKeyframe(phase: 1.00, translateY:  0.0, scaleX: 1.00, opacity: 0.70),
        ],
        perBarPhaseOffsetSec: 0.6
    )

    /// 5s listening loop for voice recording. Gentle vertical nod cycle, one
    /// blink at 34%, glance right at 60%, horizontal squint at 78%, small
    /// return drift at 85%. Ported verbatim from the CSS `alive-listening`
    /// keyframes in design/pill-state-machine.html.
    static let aliveListening: EyeBehavior = EyeBehavior(
        duration: 5.0,
        keyframes: [
            EyeKeyframe(phase: 0.00, translateX:  0, translateY:  0.0, scaleX: 1.0, scaleY: 1.00, opacity: 0.90),
            EyeKeyframe(phase: 0.20, translateX:  0, translateY: -1.5, scaleX: 1.0, scaleY: 1.00, opacity: 0.90),
            EyeKeyframe(phase: 0.30, translateX:  0, translateY:  0.0, scaleX: 1.0, scaleY: 1.00, opacity: 0.90),
            EyeKeyframe(phase: 0.34, translateX:  0, translateY:  0.0, scaleX: 1.0, scaleY: 0.15, opacity: 1.00),
            EyeKeyframe(phase: 0.36, translateX:  0, translateY:  0.0, scaleX: 1.0, scaleY: 1.00, opacity: 0.90),
            EyeKeyframe(phase: 0.40, translateX:  0, translateY:  1.5, scaleX: 1.0, scaleY: 1.00, opacity: 0.90),
            EyeKeyframe(phase: 0.50, translateX:  0, translateY:  0.0, scaleX: 1.0, scaleY: 1.00, opacity: 0.90),
            EyeKeyframe(phase: 0.60, translateX:  3, translateY:  0.0, scaleX: 1.0, scaleY: 1.00, opacity: 0.90),
            EyeKeyframe(phase: 0.70, translateX:  0, translateY:  0.0, scaleX: 1.0, scaleY: 1.00, opacity: 0.90),
            EyeKeyframe(phase: 0.78, translateX:  0, translateY:  0.0, scaleX: 0.8, scaleY: 1.00, opacity: 1.00),
            EyeKeyframe(phase: 0.84, translateX:  0, translateY:  0.0, scaleX: 1.0, scaleY: 1.00, opacity: 0.90),
            EyeKeyframe(phase: 0.85, translateX: -2, translateY: -1.0, scaleX: 1.0, scaleY: 1.00, opacity: 0.90),
            EyeKeyframe(phase: 1.00, translateX:  0, translateY:  0.0, scaleX: 1.0, scaleY: 1.00, opacity: 0.90),
        ]
    )
}
