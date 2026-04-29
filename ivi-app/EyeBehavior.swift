import SwiftUI

// MARK: - Keyframe data

/// One moment in an eye animation. `phase` is 0...1 within the behavior's
/// duration. Most fields apply to both bars equally, but `lookX`/`lookY`
/// drive asymmetric per-bar morph (perspective foreshortening) — the primary
/// tool a no-pupil character has to convey direction of gaze.
///
/// Animator Island: "To give the eyes a very clear direction it can help to
/// make the pupils oval. This method is vital for characters with no
/// eyeballs." Without morph, our two bars can only translate — which reads
/// as "bars being pulled around" instead of "a being looking."
struct EyeKeyframe {
    var phase: Double
    var translateX: Double = 0
    var translateY: Double = 0
    /// Direction of gaze, horizontal. -1 far left, 0 center, +1 far right.
    /// Drives asymmetric morph: right-ward look → right bar grows taller +
    /// narrower, left bar shorter + wider. Can go beyond [-1,+1] for
    /// exaggerated looks, but 1.0 is "far side glance."
    var lookX: Double = 0
    /// Direction of gaze, vertical. -1 far up, 0 center, +1 far down.
    /// Drives eyelid-follow: looking down drops lids (bars compress
    /// vertically), looking up widens slightly.
    var lookY: Double = 0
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
    var lookX: Double = 0
    var lookY: Double = 0

    /// Component-wise linear interpolation to another state. Used during
    /// behavior transitions so the mascot morphs from its current motion
    /// (running under `previousBehavior`) to the new motion (running under
    /// `behavior`) without snapping. `t` is 0...1.
    func lerp(to other: EyeState, t: Double) -> EyeState {
        let t = max(0, min(1, t))
        return EyeState(
            translateX: translateX + (other.translateX - translateX) * t,
            translateY: translateY + (other.translateY - translateY) * t,
            rotation:   rotation   + (other.rotation   - rotation)   * t,
            scaleX:     scaleX     + (other.scaleX     - scaleX)     * t,
            scaleY:     scaleY     + (other.scaleY     - scaleY)     * t,
            opacity:    opacity    + (other.opacity    - opacity)    * t,
            lookX:      lookX      + (other.lookX      - lookX)      * t,
            lookY:      lookY      + (other.lookY      - lookY)      * t
        )
    }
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
        self.lookX      = k.lookX
        self.lookY      = k.lookY
    }

    init(lerp a: EyeKeyframe, to b: EyeKeyframe, t: Double) {
        self.translateX = a.translateX + (b.translateX - a.translateX) * t
        self.translateY = a.translateY + (b.translateY - a.translateY) * t
        self.rotation   = a.rotation   + (b.rotation   - a.rotation)   * t
        self.scaleX     = a.scaleX     + (b.scaleX     - a.scaleX)     * t
        self.scaleY     = a.scaleY     + (b.scaleY     - a.scaleY)     * t
        self.opacity    = a.opacity    + (b.opacity    - a.opacity)    * t
        self.lookX      = a.lookX      + (b.lookX      - a.lookX)      * t
        self.lookY      = a.lookY      + (b.lookY      - a.lookY)      * t
    }
}

// MARK: - Voice overlay

/// Stacks amp-reactive scaleY + color + glow on top of a behavior's base motion.
/// `nil` for non-voice states (idle, future thinking, future tool use).
///
/// `strength` is the overlay's overall presence — multiplies the amp/peak/glow
/// contributions so we can fade the voice layer in/out during a mode transition
/// without yanking the shadow off. At strength=0 the overlay contributes
/// nothing (equivalent to `voice: nil`); at 1.0 it's fully live.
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
    /// Overall overlay presence, 0...1. Used to fade the voice layer during
    /// mode transitions. 0 = no contribution, 1 = fully active.
    var strength: Double = 1.0
}

// MARK: - Behavior library

extension EyeBehavior {
    /// Calm idle: two bars slowly breathing over 4s with 0.5s stagger.
    /// Longer cycle and a tiny eye-lid settle so idle feels at rest, not
    /// pulsing. The stagger sells "two eyes of a being" rather than
    /// "synchronised LEDs".
    static let idle: EyeBehavior = EyeBehavior(
        duration: 4.0,
        keyframes: [
            EyeKeyframe(phase: 0.00, opacity: 0.55),
            EyeKeyframe(phase: 0.50, scaleY: 0.95, opacity: 0.88),
            EyeKeyframe(phase: 1.00, opacity: 0.55),
        ],
        perBarPhaseOffsetSec: 0.3
    )

    /// Legacy thinking wobble (kept as data, unused). The `.alive` behavior
    /// below replaces it for the thinking state.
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

    /// 9s thought arc for thinking state. Denser than the previous 12s
    /// version — more moments, shorter holds, visibly active cognition.
    /// Structure (7 beats, ~55% motion / 45% short holds):
    ///   [brief rest]  [glance UP-RIGHT + blink + short hold]
    ///   [flick to UP-LEFT + hold]  [glance DOWN + quick blink]
    ///   [anticipation + IDEA POP + recovery]
    ///   [glance DOWN-LEFT + hold + blink]
    ///   [drift right + settle back to rest]
    static let alive: EyeBehavior = EyeBehavior(
        duration: 9.0,
        keyframes: [
            // 0.00–0.06 (0.54s) — Brief rest.
            EyeKeyframe(phase: 0.000, opacity: 0.85),
            EyeKeyframe(phase: 0.060, translateY: -0.3, opacity: 0.88),

            // 0.06–0.10 — Anticipation for UP-RIGHT glance.
            EyeKeyframe(phase: 0.090, lookX: -0.15, scaleY: 1.05, opacity: 0.92),

            // 0.10–0.16 — Gaze UP-RIGHT (short-term memory).
            EyeKeyframe(phase: 0.130, translateX: 1.8, translateY: -1.5, lookX: 0.85, lookY: -0.60, rotation: -3, opacity: 0.95),
            EyeKeyframe(phase: 0.160, translateX: 1.8, translateY: -1.5, lookX: 0.85, lookY: -0.60, rotation: -3, scaleX: 0.92, opacity: 0.93),

            // 0.16–0.20 — Blink windup + blink + open.
            EyeKeyframe(phase: 0.175, translateX: 1.8, translateY: -1.5, lookX: 0.85, lookY: -0.60, scaleY: 1.08, opacity: 1.00),
            EyeKeyframe(phase: 0.190, translateX: 1.8, translateY: -1.5, lookX: 0.85, lookY: -0.60, scaleY: 0.15, opacity: 1.00),
            EyeKeyframe(phase: 0.205, translateX: 1.8, translateY: -1.5, lookX: 0.85, lookY: -0.60, scaleY: 1.00, opacity: 0.95),

            // 0.20–0.28 (0.72s) — Hold + squint up-right.
            EyeKeyframe(phase: 0.250, translateX: 1.6, translateY: -1.3, lookX: 0.80, lookY: -0.50, rotation: -3, scaleX: 0.85, opacity: 0.92),
            EyeKeyframe(phase: 0.280, translateX: 1.4, translateY: -1.1, lookX: 0.75, lookY: -0.45, rotation: -2, scaleX: 0.88, opacity: 0.92),

            // 0.28–0.33 — Flick to UP-LEFT (different thought). Counter-drift first.
            EyeKeyframe(phase: 0.295, translateX: 0.8, translateY: -0.8, lookX: 0.30, lookY: -0.30, opacity: 0.94),
            EyeKeyframe(phase: 0.325, translateX: -1.6, translateY: -1.3, lookX: -0.75, lookY: -0.50, rotation: 3, opacity: 0.95),

            // 0.33–0.40 (0.63s) — Hold up-left, tilt.
            EyeKeyframe(phase: 0.360, translateX: -1.6, translateY: -1.3, lookX: -0.75, lookY: -0.50, rotation: 3, scaleX: 0.88, opacity: 0.93),
            EyeKeyframe(phase: 0.395, translateX: -1.4, translateY: -1.1, lookX: -0.70, lookY: -0.45, rotation: 2, scaleX: 0.90, opacity: 0.92),

            // 0.40–0.44 — Glance DOWN (inward thought).
            EyeKeyframe(phase: 0.430, translateX: -0.4, translateY: 1.0, lookX: -0.15, lookY: 0.55, opacity: 0.88),

            // 0.44–0.50 (0.54s) — Hold down + quick blink.
            EyeKeyframe(phase: 0.460, translateX: -0.2, translateY: 1.2, lookX: -0.05, lookY: 0.60, scaleX: 0.95, opacity: 0.88),
            EyeKeyframe(phase: 0.475, translateX: -0.2, translateY: 1.2, lookX: -0.05, lookY: 0.60, scaleY: 0.15, opacity: 1.00),
            EyeKeyframe(phase: 0.490, translateX: -0.2, translateY: 1.2, lookX: -0.05, lookY: 0.60, scaleY: 1.00, opacity: 0.90),

            // 0.50–0.54 — Anticipation squash for the idea pop.
            EyeKeyframe(phase: 0.525, translateY: 0.5, lookX: 0.0, lookY: 0.20, scaleX: 1.05, scaleY: 0.80, opacity: 0.95),

            // 0.54–0.58 — IDEA POP.
            EyeKeyframe(phase: 0.560, translateY: -1.5, lookX: 0.0, lookY: -0.15, scaleX: 1.08, scaleY: 2.55, opacity: 1.00),

            // 0.58–0.63 — Recovery, satisfied droop.
            EyeKeyframe(phase: 0.595, translateY: -0.5, scaleY: 1.15, opacity: 0.95),
            EyeKeyframe(phase: 0.625, translateY: 0.0, scaleY: 1.00, opacity: 0.92),

            // 0.63–0.69 — Glance DOWN-LEFT (deep memory).
            EyeKeyframe(phase: 0.665, translateX: -1.4, translateY: 1.1, lookX: -0.65, lookY: 0.45, rotation: 2, opacity: 0.88),

            // 0.69–0.76 (0.63s) — Hold + squint down-left.
            EyeKeyframe(phase: 0.705, translateX: -1.4, translateY: 1.1, lookX: -0.65, lookY: 0.45, rotation: 3, scaleX: 0.86, opacity: 0.90),
            EyeKeyframe(phase: 0.745, translateX: -1.2, translateY: 0.9, lookX: -0.60, lookY: 0.40, rotation: 2, scaleX: 0.90, opacity: 0.90),

            // 0.76–0.80 — Blink.
            EyeKeyframe(phase: 0.770, translateX: -1.2, translateY: 0.9, lookX: -0.60, lookY: 0.40, scaleY: 1.05, opacity: 0.95),
            EyeKeyframe(phase: 0.785, translateX: -1.2, translateY: 0.9, lookX: -0.60, lookY: 0.40, scaleY: 0.15, opacity: 1.00),
            EyeKeyframe(phase: 0.800, translateX: -1.2, translateY: 0.9, lookX: -0.60, lookY: 0.40, scaleY: 1.00, opacity: 0.90),

            // 0.80–0.87 — Drift right, re-fixating (scanning back).
            EyeKeyframe(phase: 0.835, translateX: 0.5, translateY: 0.3, lookX: 0.25, lookY: 0.10, opacity: 0.90),
            EyeKeyframe(phase: 0.870, translateX: 0.8, translateY: -0.2, lookX: 0.40, lookY: -0.10, rotation: -1, opacity: 0.90),

            // 0.87–0.93 — Brief hold + tilt settle.
            EyeKeyframe(phase: 0.905, translateX: 0.4, translateY: -0.1, lookX: 0.20, lookY: -0.05, opacity: 0.88),

            // 0.93–1.00 — Return to rest.
            EyeKeyframe(phase: 0.970, translateX: 0.1, lookX: 0.05, opacity: 0.86),
            EyeKeyframe(phase: 1.000, opacity: 0.85),
        ],
        perBarPhaseOffsetSec: 0.10
    )

    /// 5s outward-looking loop for tool use. She's SEARCHING — sending her
    /// attention into the world (web, filesystem, APIs). Opposite energy
    /// from .alive's introspective thought: open eyes (no deep squint),
    /// wider gaze range, upward and outward directions, slightly faster.
    ///
    /// Structure (5 beats):
    ///   [open baseline, alert]
    ///   [look UP-RIGHT wide (scanning the horizon)]
    ///   [flick to LEFT (checking another direction) + blink]
    ///   [anticipation + "found it!" reaction pop]
    ///   [drift up-right again, settle back]
    static let aliveBusy: EyeBehavior = EyeBehavior(
        duration: 5.0,
        keyframes: [
            // 0.00–0.08 — Alert open baseline. No squint — she's scanning, not reading.
            EyeKeyframe(phase: 0.000, opacity: 0.92),
            EyeKeyframe(phase: 0.060, translateY: -0.4, lookY: -0.10, opacity: 0.94),

            // 0.08–0.12 — Anticipation for outward scan.
            EyeKeyframe(phase: 0.100, lookX: -0.12, scaleY: 1.06, opacity: 0.95),

            // 0.12–0.20 — Gaze UP-RIGHT, wide and open. "Scanning the horizon."
            EyeKeyframe(phase: 0.155, translateX: 2.0, translateY: -1.8, lookX: 0.90, lookY: -0.65, rotation: -2, opacity: 0.98),
            EyeKeyframe(phase: 0.200, translateX: 2.0, translateY: -1.8, lookX: 0.90, lookY: -0.65, rotation: -2, opacity: 0.96),

            // 0.20–0.30 (0.5s) — Hold up-right, eyes open and alert.
            // She's looking at something she found. Slight progressive tilt.
            EyeKeyframe(phase: 0.260, translateX: 1.8, translateY: -1.5, lookX: 0.85, lookY: -0.55, rotation: -3, scaleX: 0.95, opacity: 0.95),
            EyeKeyframe(phase: 0.300, translateX: 1.5, translateY: -1.2, lookX: 0.78, lookY: -0.48, rotation: -2, scaleX: 0.97, opacity: 0.94),

            // 0.30–0.36 — Flick to LEFT (checking another direction).
            // Counter-drift through center first.
            EyeKeyframe(phase: 0.320, translateX: 0.5, translateY: -0.6, lookX: 0.20, lookY: -0.20, opacity: 0.95),
            EyeKeyframe(phase: 0.360, translateX: -1.6, translateY: -1.0, lookX: -0.80, lookY: -0.40, rotation: 3, opacity: 0.96),

            // 0.36–0.44 (0.4s) — Hold left, eyes open.
            EyeKeyframe(phase: 0.400, translateX: -1.6, translateY: -1.0, lookX: -0.80, lookY: -0.40, rotation: 3, scaleX: 0.95, opacity: 0.95),
            EyeKeyframe(phase: 0.435, translateX: -1.4, translateY: -0.8, lookX: -0.75, lookY: -0.35, rotation: 2, opacity: 0.94),

            // 0.44–0.50 — Blink (on the left gaze).
            EyeKeyframe(phase: 0.455, translateX: -1.4, translateY: -0.8, lookX: -0.75, lookY: -0.35, scaleY: 1.06, opacity: 1.00),
            EyeKeyframe(phase: 0.470, translateX: -1.4, translateY: -0.8, lookX: -0.75, lookY: -0.35, scaleY: 0.15, opacity: 1.00),
            EyeKeyframe(phase: 0.490, translateX: -1.4, translateY: -0.8, lookX: -0.75, lookY: -0.35, scaleY: 1.00, opacity: 0.95),

            // 0.50–0.55 — Gaze shifts forward, slight droop (processing).
            EyeKeyframe(phase: 0.535, translateX: -0.3, translateY: 0.3, lookX: -0.10, lookY: 0.20, opacity: 0.92),

            // 0.55–0.60 — Anticipation squash for "found it."
            EyeKeyframe(phase: 0.580, translateY: 0.2, lookX: 0.0, lookY: 0.10, scaleX: 1.04, scaleY: 0.82, opacity: 0.95),

            // 0.60–0.64 — "FOUND IT!" reaction pop. Eyes wide.
            EyeKeyframe(phase: 0.625, translateY: -1.2, lookX: 0.0, lookY: -0.12, scaleX: 1.06, scaleY: 2.20, opacity: 1.00),

            // 0.64–0.70 — Recovery.
            EyeKeyframe(phase: 0.665, translateY: -0.4, scaleY: 1.12, opacity: 0.96),
            EyeKeyframe(phase: 0.700, scaleY: 1.00, opacity: 0.94),

            // 0.70–0.80 — Drift UP-RIGHT again (back to scanning).
            EyeKeyframe(phase: 0.750, translateX: 1.0, translateY: -0.8, lookX: 0.50, lookY: -0.35, opacity: 0.93),
            EyeKeyframe(phase: 0.800, translateX: 1.2, translateY: -0.6, lookX: 0.55, lookY: -0.30, rotation: -1, opacity: 0.93),

            // 0.80–0.88 — Brief blink.
            EyeKeyframe(phase: 0.825, translateX: 1.2, translateY: -0.6, lookX: 0.55, lookY: -0.30, scaleY: 1.05, opacity: 0.98),
            EyeKeyframe(phase: 0.840, translateX: 1.2, translateY: -0.6, lookX: 0.55, lookY: -0.30, scaleY: 0.15, opacity: 1.00),
            EyeKeyframe(phase: 0.860, translateX: 1.2, translateY: -0.6, lookX: 0.55, lookY: -0.30, scaleY: 1.00, opacity: 0.94),

            // 0.88–1.00 — Settle back to alert rest.
            EyeKeyframe(phase: 0.930, translateX: 0.4, translateY: -0.2, lookX: 0.15, lookY: -0.10, opacity: 0.92),
            EyeKeyframe(phase: 1.000, opacity: 0.92),
        ],
        perBarPhaseOffsetSec: 0.08
    )

    /// 5s voice-listening loop. The voice overlay layers amp-reactive scaleY
    /// on top — this keyframe data is the base posture. Designed around
    /// "attentive listener" — eyes mostly forward, small affirming nods,
    /// occasional thoughtful drift. Nothing flashy; the voice overlay is
    /// what draws the eye.
    ///
    /// Structure:
    ///   [centered forward-facing attention 0-22%]
    ///   [soft nod up (affirming) 22-40%]
    ///   [blink 40-45%]
    ///   [slight down drift (processing what's said) 45-66%]
    ///   [glance right, brief (considering) 66-80%]
    ///   [return to forward attention 80-100%]
    static let aliveListening: EyeBehavior = EyeBehavior(
        duration: 5.0,
        keyframes: [
            // 0.00–0.22 — Centered forward attention.
            EyeKeyframe(phase: 0.00, opacity: 0.92),
            EyeKeyframe(phase: 0.220, opacity: 0.92),

            // 0.22–0.30 — Gentle upward nod ("mm-hmm, I'm with you").
            EyeKeyframe(phase: 0.300, translateY: -1.2, lookY: -0.20, opacity: 0.92),

            // 0.30–0.40 — Settle back down gently.
            EyeKeyframe(phase: 0.400, translateY: -0.3, lookY: -0.05, opacity: 0.92),

            // 0.40–0.45 — Blink windup + blink + open.
            EyeKeyframe(phase: 0.415, translateY: -0.3, lookY: -0.05, scaleY: 1.06, opacity: 0.96),
            EyeKeyframe(phase: 0.430, translateY: -0.3, lookY: -0.05, scaleY: 0.15, opacity: 1.00),
            EyeKeyframe(phase: 0.450, translateY: -0.3, lookY: -0.05, scaleY: 1.00, opacity: 0.92),

            // 0.45–0.66 — Small drift downward (processing direction).
            EyeKeyframe(phase: 0.550, translateY: 0.7, lookY: 0.20, opacity: 0.90),
            EyeKeyframe(phase: 0.660, translateY: 0.5, lookY: 0.15, opacity: 0.90),

            // 0.66–0.80 — Brief glance right (considering). Morph > translate.
            EyeKeyframe(phase: 0.720, translateX: 0.8, translateY: 0.2, lookX: 0.45, lookY: 0.05, opacity: 0.92),
            EyeKeyframe(phase: 0.800, translateX: 0.6, lookX: 0.35, opacity: 0.92),

            // 0.80–1.00 — Return to forward attention.
            EyeKeyframe(phase: 0.900, lookX: 0.10, opacity: 0.92),
            EyeKeyframe(phase: 1.000, opacity: 0.92),
        ],
        // Moderate per-bar lag for voice. Combined with the amp-reactive
        // flutter in the voice overlay (which has its own per-bar desync),
        // we don't need a big base offset.
        perBarPhaseOffsetSec: 0.14
    )

    /// Fast double-blink pulse for "voice not ready." 1.2s loop:
    /// two quick blinks with a brief pause, then repeat. Reads as
    /// "trying to wake up" — distinct from the slow listening nod.
    static let alertPulse: EyeBehavior = EyeBehavior(
        duration: 1.2,
        keyframes: [
            EyeKeyframe(phase: 0.000, scaleY: 1.0, opacity: 0.90),
            // First blink
            EyeKeyframe(phase: 0.080, scaleY: 0.10, opacity: 1.0),
            EyeKeyframe(phase: 0.170, scaleY: 1.0, opacity: 0.90),
            // Second blink
            EyeKeyframe(phase: 0.250, scaleY: 0.10, opacity: 1.0),
            EyeKeyframe(phase: 0.340, scaleY: 1.0, opacity: 0.90),
            // Hold — breathing room before next loop
            EyeKeyframe(phase: 1.000, scaleY: 1.0, opacity: 0.70),
        ],
        perBarPhaseOffsetSec: 0.06
    )
}
