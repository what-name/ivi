import AVFoundation
import SwiftUI

// MARK: - ARC Raiders Palette

enum ARC {
    static let black = Color(hex: 0x0D0B1A)
    static let cream = Color(hex: 0xE8E0D0)
    static let red = Color(hex: 0xE63228)
    static let orange = Color(hex: 0xF58A1F)
    static let yellow = Color(hex: 0xF5D31A)
    static let green = Color(hex: 0x2DB84A)
    static let cyan = Color(hex: 0x00C8C8)
    static let blue = Color(hex: 0x1A8FE3)
}

extension Color {
    init(hex: UInt, alpha: Double = 1.0) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: alpha
        )
    }
}

// MARK: - Card surface color

private let cardFill: Color = Color(hex: 0x141217)

// MARK: - NotchExpandedView

struct NotchExpandedView: View {
    @ObservedObject private var state = NotchState.shared
    @ObservedObject private var voice = VoiceManager.shared
    @ObservedObject private var models = ModelManager.shared
    @FocusState private var isInputFocused: Bool

    private let viewWidth: CGFloat = 410
    private let maxAnswerHeight: CGFloat = 320

    // Apple's concentric-radii rule: innerRadius = outerRadius - inset.
    // Outer notch bottom corner is 22pt; with 6pt inset the inner radius
    // is 16pt so the inner and outer curves stay parallel.
    private static let horizontalInset: CGFloat = 6
    fileprivate static let innerCornerRadius: CGFloat = 16

    var body: some View {
        VStack(spacing: 0) {
            InputCard(
                text: $state.inputText,
                isFocused: $isInputFocused,
                isLoading: state.isLoading,
                onSubmit: state.submit
            )
            .padding(.horizontal, Self.horizontalInset)
            .padding(.top, 6)

            belowContent
        }
        .frame(width: viewWidth)
        .background(Color.black)
        .onChange(of: state.shouldFocusInput) { _, should in
            guard should else { return }
            // Toggle-then-reset forces FocusState to re-resolve even if the
            // field is already nominally focused — NSPanels are flaky about
            // propagating first-responder state on re-show.
            isInputFocused = false
            DispatchQueue.main.async {
                isInputFocused = true
            }
            state.shouldFocusInput = false
        }
        .onChange(of: state.inputText) { oldValue, newValue in
            if oldValue.isEmpty && !newValue.isEmpty {
                state.startScreenCapture()
            }
        }
    }

    @ViewBuilder
    private var belowContent: some View {
        if voice.isVoiceLoading {
            ThinkingTicker(line: voiceStatusLine)
                .padding(.horizontal, Self.horizontalInset + 4)
                .padding(.top, 6)
                .padding(.bottom, 6)
        } else if showThinking {
            ThinkingTicker(line: currentActivityLine)
                .padding(.horizontal, Self.horizontalInset + 4)
                .padding(.top, 6)
                .padding(.bottom, 6)
        } else if let answer = currentAnswer {
            AnswerCard(text: answer)
                .frame(maxHeight: maxAnswerHeight)
                .padding(.horizontal, Self.horizontalInset)
                .padding(.top, 6)
                .padding(.bottom, 6)
        } else {
            Color.clear.frame(height: 6)
        }
    }

    private var voiceStatusLine: String {
        if AVCaptureDevice.authorizationStatus(for: .audio) != .authorized {
            return "microphone off — grant in Settings → Permissions"
        }
        switch models.sttState {
        case .downloading(let progress):
            return "downloading voice model (\(Int(progress * 100))%)…"
        case .downloaded:
            return "loading voice model…"
        case .notDownloaded, .failed:
            return "voice not downloaded — Settings → Models"
        }
    }

    /// True while ivi is processing a turn but no response text has started.
    /// During this window the mascot wobbles and the ticker shows the active verb.
    private var showThinking: Bool {
        state.isStreaming && state.streamingText.isEmpty
    }

    private var currentActivityLine: String {
        state.activeTool ?? "thinking…"
    }

    private var currentAnswer: String? {
        if !state.streamingText.isEmpty { return state.streamingText }
        return state.messages.reversed().first { $0.role == "assistant" }?.content
    }
}

// MARK: - Input Card

/// Which content the pill is showing right now. Derived from NotchState, not
/// stored. Drives cross-fade transitions between input field, thinking eyes,
/// and voice-recording eyes.
private enum PillContentMode: Equatable {
    case idle          // text field, "Ask anything…"
    case thinking      // mascot in alive thought-arc, cyan tint
    case tool          // mascot in aliveBusy, amber tint — active tool call mid-turn
    case recording     // mascot in aliveListening + amp-reactive voice overlay
    case voiceLoading  // mascot in alertPulse, orange — models not ready
}

private struct InputCard: View {
    @Binding var text: String
    @FocusState.Binding var isFocused: Bool
    var isLoading: Bool
    var onSubmit: () -> Void

    /// Amplitude values — drive the dash + recording border.
    @ObservedObject private var voice = VoiceManager.shared
    /// `state.isRecording` is gated by the 150ms commit work item in App.swift,
    /// so it only flips true once the press has committed to "this is a hold".
    @ObservedObject private var state = NotchState.shared

    /// Tracks the previous pill content mode so we can cross-fade on flip.
    /// Screensaver-level panels don't respect `withAnimation`, so the morph
    /// is driven by a TimelineView reading elapsed-since-flip.
    @State private var previousMode: PillContentMode = .idle
    @State private var transitionStart: Date = .distantPast

    /// What the pill is *actually displaying*. Derived from `currentMode`
    /// through a debounce: idle↔anything and recording↔anything commit
    /// immediately, but mid-turn thinking↔tool oscillations (the common case
    /// where `activeTool` briefly nil's between consecutive tool calls) have
    /// to be stable for `toolModeDebounce` before they flip. Kills the
    /// amber→cyan→amber "whammy" flash between tool calls.
    @State private var displayedMode: PillContentMode = .idle
    @State private var pendingModeWork: DispatchWorkItem?

    /// Cross-fade length. Transitions are *event*-driven (state flips whenever
    /// ivi's state actually changes — a tool call finishing, thinking starting,
    /// release-to-transcribe, etc.). This is only the morph duration *once* a
    /// flip happens, not any assumption about how long states last.
    /// Slower than you'd guess (0.45s) so color family shifts feel liquid —
    /// any flash that slips past the debounce has almost no visible travel.
    private let transitionDuration: Double = 0.45

    /// Minimum dwell time for mid-turn thinking↔tool flips before they show.
    /// NotchState nil's `activeTool` on every text token, so multi-tool turns
    /// produce brief .thinking windows between tools — we hide those.
    private let toolModeDebounce: Double = 0.20

    /// The pill is never .idle while a turn is in flight. During `isStreaming`:
    /// .tool if a tool is active, else .thinking. This covers the full
    /// turn — text-streaming, silent-thinking, tool calls — so the pill
    /// keeps visibly working even when ivi outputs some text then kicks off
    /// a tool (previously the pill went dead-idle between those).
    /// `voice.isTranscribing` covers the gap between hotkey release and
    /// submit() firing so the pill doesn't flash .idle during transcription.
    private var currentMode: PillContentMode {
        if state.isRecording { return .recording }
        if voice.isTranscribing { return .thinking }
        if voice.isVoiceLoading { return .voiceLoading }
        guard state.isStreaming else { return .idle }
        if state.activeTool != nil { return .tool }
        return .thinking
    }

    var body: some View {
        TimelineView(.animation) { timeline in
            let elapsed = timeline.date.timeIntervalSince(transitionStart)
            let progress = min(1.0, elapsed / transitionDuration)
            // easeOutCubic — snappier than linear, softer than spring
            let eased: Double = 1 - pow(1 - progress, 3)
            let mode = displayedMode
            let inFlight = progress < 1.0 && previousMode != mode
            let blend: Double = inFlight ? eased : 1.0

            // Style-group strengths. Each is 0...1, interpolated across
            // transitions so border + glow morph together.
            //
            // Border groups:
            //   auroraBorder: .idle + .thinking (ambient presence, always on for either)
            //   toolBorder:   .tool
            //   recBorder:    .recording
            //
            // Glow groups (separate — idle has no inner glow, only border):
            //   auroraGlow: .thinking only (she's reasoning → color spills inward)
            //   toolGlow:   .tool
            //   recGlow:    .recording
            let auroraBorderStrength = groupStrength(mode: mode, previous: previousMode, blend: blend) { $0 == .idle || $0 == .thinking }
            let auroraGlowStrength = groupStrength(mode: mode, previous: previousMode, blend: blend) { $0 == .thinking }
            let toolStrength = groupStrength(mode: mode, previous: previousMode, blend: blend) { $0 == .tool }
            let recStrength = groupStrength(mode: mode, previous: previousMode, blend: blend) { $0 == .recording }
            let voiceLoadStrength = groupStrength(mode: mode, previous: previousMode, blend: blend) { $0 == .voiceLoading }

            pillContent(blend: blend, mode: mode)
                .frame(maxWidth: .infinity, minHeight: 22)
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .background(
                    ZStack {
                        RoundedRectangle(cornerRadius: NotchExpandedView.innerCornerRadius)
                            .fill(cardFill)
                        // Inner glow layers — idle has none (auroraGlowStrength
                        // only activates for .thinking). Tool and recording
                        // glows live on their own groups.
                        if auroraGlowStrength > 0.001 {
                            innerAuroraGlow().opacity(auroraGlowStrength)
                        }
                        if toolStrength > 0.001 {
                            innerToolGlow(color: ARC.cyan).opacity(toolStrength)
                        }
                        if recStrength > 0.001 {
                            innerRedWash(strength: recStrength)
                        }
                        if voiceLoadStrength > 0.001 {
                            innerToolGlow(color: ARC.orange).opacity(voiceLoadStrength * 0.6)
                        }
                    }
                )
                .overlay(
                    ZStack {
                        if auroraBorderStrength > 0.001 {
                            auroraBorderView.opacity(auroraBorderStrength)
                        }
                        if toolStrength > 0.001 {
                            toolBorder(color: ARC.cyan).opacity(toolStrength)
                        }
                        if recStrength > 0.001 {
                            recordingBorder.opacity(recStrength)
                        }
                        if voiceLoadStrength > 0.001 {
                            toolBorder(color: ARC.orange).opacity(voiceLoadStrength)
                        }
                    }
                )
                .shadow(color: Color.black.opacity(0.5), radius: 12, x: 0, y: 2)
        }
        .onAppear {
            // Sync displayedMode on first render so we don't transition from
            // a stale .idle on app boot.
            displayedMode = currentMode
        }
        .onChange(of: currentMode) { _, newMode in
            handleCurrentModeChange(newMode: newMode)
        }
        .onChange(of: displayedMode) { oldValue, _ in
            previousMode = oldValue
            transitionStart = Date()
        }
    }

    /// Commit `newMode` to `displayedMode`, either immediately (for structural
    /// transitions) or after `toolModeDebounce` (for mid-turn thinking↔tool
    /// oscillations). If `newMode` comes back to the already-displayed value
    /// before the debounce fires, the scheduled work is cancelled and no
    /// visual transition ever happens.
    private func handleCurrentModeChange(newMode: PillContentMode) {
        pendingModeWork?.cancel()
        pendingModeWork = nil

        // No-op if we're already showing this mode (e.g. rapid flip back).
        if newMode == displayedMode { return }

        // Structural transitions commit immediately — idle boundaries + any
        // flip to/from recording are user-intended and should feel instant.
        let isStructural = displayedMode == .idle
            || displayedMode == .recording
            || displayedMode == .voiceLoading
            || newMode == .idle
            || newMode == .recording
            || newMode == .voiceLoading

        if isStructural {
            displayedMode = newMode
            return
        }

        // Mid-turn thinking↔tool: debounce.
        let work = DispatchWorkItem {
            // Re-check at fire time — the state may have moved again since
            // we were scheduled. Always commit the current truth.
            displayedMode = currentMode
        }
        pendingModeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + toolModeDebounce, execute: work)
    }

    /// Generic strength computation: 1.0 if the current mode matches the
    /// predicate, 0.0 if it doesn't, lerping between the previous and current
    /// membership across a transition. Used to drive the aurora/tool/recording
    /// layer opacities so style groups crossfade smoothly.
    private func groupStrength(mode: PillContentMode, previous: PillContentMode, blend: Double, is pred: (PillContentMode) -> Bool) -> Double {
        let curr = pred(mode) ? 1.0 : 0.0
        let prev = pred(previous) ? 1.0 : 0.0
        return prev + (curr - prev) * blend
    }

    /// Aurora inner glow — the same palette as the aurora border radiating
    /// inward. Rotates in sync with the border (6s cycle), softly blurred so
    /// it reads as ambient glow rather than a sharp wedge. Slow breath (2.4s)
    /// keeps it alive without being distracting. Plus-lighter blend so it
    /// builds on cardFill instead of overwriting it.
    private func innerAuroraGlow() -> some View {
        TimelineView(.animation) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            let phase = (t.truncatingRemainder(dividingBy: 6.0)) / 6.0
            let breath = 0.5 + 0.5 * sin(t * 2 * .pi / 2.4)
            let intensity = 0.14 + breath * 0.10

            RoundedRectangle(cornerRadius: NotchExpandedView.innerCornerRadius)
                .fill(
                    AngularGradient(
                        gradient: Gradient(colors: [
                            ARC.cyan.opacity(intensity),
                            ARC.blue.opacity(intensity),
                            ARC.orange.opacity(intensity),
                            ARC.yellow.opacity(intensity),
                            ARC.red.opacity(intensity),
                            ARC.cyan.opacity(intensity),
                        ]),
                        center: .center,
                        angle: .degrees(phase * 360)
                    )
                )
                .blur(radius: 10)
                .blendMode(.plusLighter)
        }
    }

    /// Single-color inner glow — radial gradient for .tool (cyan). Breathes
    /// slightly faster than aurora (1.8s) to feel more "active."
    private func innerToolGlow(color: Color) -> some View {
        TimelineView(.animation) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            let breath = 0.5 + 0.5 * sin(t * 2 * .pi / 1.8)
            let intensity = 0.10 + breath * 0.14

            RoundedRectangle(cornerRadius: NotchExpandedView.innerCornerRadius)
                .fill(
                    RadialGradient(
                        colors: [
                            color.opacity(intensity),
                            color.opacity(intensity * 0.45),
                            .clear
                        ],
                        center: .center,
                        startRadius: 0,
                        endRadius: 260
                    )
                )
                .blendMode(.plusLighter)
        }
    }

    /// Soft radial red wash inside the pill — breathes even in silence,
    /// intensifies with amplitude + peak so loud moments feel hot. `strength`
    /// gates the whole wash so we can fade it in/out during a transition.
    private func innerRedWash(strength: Double) -> some View {
        TimelineView(.animation) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            let breath = 0.5 + 0.5 * sin(t * 2 * .pi / 1.2)  // ~0.83Hz
            let amp = Double(voice.audioLevel)
            let peak = Double(voice.audioPeak)
            let wash = (0.05 + amp * 0.40 + peak * 0.15 + breath * 0.05) * strength

            RoundedRectangle(cornerRadius: NotchExpandedView.innerCornerRadius)
                .fill(
                    RadialGradient(
                        colors: [
                            ARC.red.opacity(wash),
                            ARC.red.opacity(wash * 0.5),
                            .clear
                        ],
                        center: .center,
                        startRadius: 0,
                        endRadius: 260
                    )
                )
                .blendMode(.plusLighter)
        }
    }

    /// Maps a PillContentMode to the mascot's behavior+tint+voice inputs.
    /// Centralizes per-state styling so transitions interpolate cleanly
    /// between two (behavior, tint, voice) triples.
    private func mascotInputs(for mode: PillContentMode) -> (EyeBehavior, Color, VoiceOverlay?) {
        switch mode {
        case .idle:
            return (.idle, ARC.cream, nil)
        case .thinking:
            // Cream — calm "she's outputting / settled" color. Most visible
            // during the answering phase (text streaming, no tool active).
            return (.alive, ARC.cream, nil)
        case .tool:
            // Cyan — dominant mid-turn color since tool use is most turns.
            return (.aliveBusy, ARC.cyan, nil)
        case .recording:
            let v = VoiceOverlay(
                amp: Double(voice.audioLevel),
                peak: Double(voice.audioPeak),
                color: ARC.red
            )
            return (.aliveListening, ARC.cream, v)
        case .voiceLoading:
            return (.alertPulse, ARC.orange, nil)
        }
    }

    /// Visibility of the mascot (0...1): visible in any non-idle state,
    /// interpolates during a transition that involves .idle.
    private func mascotStrength(mode: PillContentMode, previous: PillContentMode, blend: Double) -> Double {
        let curr = (mode == .idle) ? 0.0 : 1.0
        let prev = (previous == .idle) ? 0.0 : 1.0
        return prev + (curr - prev) * blend
    }

    /// The pill's content. The mascot is a single persistent view — it
    /// *always* exists in the hierarchy once non-idle (or when transitioning
    /// in/out of idle) so its SwiftUI identity is stable across state flips.
    /// The TextField fades opposite to the mascot: 1 when .idle, 0 otherwise.
    @ViewBuilder
    private func pillContent(blend: Double, mode: PillContentMode) -> some View {
        let mascotAlpha = mascotStrength(mode: mode, previous: previousMode, blend: blend)
        let textAlpha = 1.0 - mascotAlpha

        let (currBehavior, currTint, currVoice) = mascotInputs(for: mode)
        let (prevBehavior, prevTint, prevVoice) = mascotInputs(for: previousMode)

        ZStack {
            // Text field — always rendered, opacity fades with mode.
            // allowsHitTesting gated on alpha so the field only takes keys
            // when actually visible (prevents typing while thinking).
            HStack(spacing: 10) {
                TextField("Ask anything…", text: $text)
                    .textFieldStyle(.plain)
                    .font(.system(size: 15, weight: .regular))
                    .foregroundColor(ARC.cream)
                    .focused($isFocused)
                    .onSubmit(onSubmit)
            }
            .opacity(textAlpha)
            .allowsHitTesting(textAlpha > 0.5)

            // Mascot — single persistent view. `previous*` props only matter
            // during a transition; when settled, blend is 1.0 so they're
            // ignored. Opacity fades in/out on .idle <-> non-idle flips.
            HStack {
                Spacer(minLength: 0)
                DashMascot(
                    behavior: currBehavior,
                    previousBehavior: blend < 1.0 ? prevBehavior : nil,
                    tintColor: currTint,
                    previousTint: blend < 1.0 ? prevTint : nil,
                    voice: currVoice,
                    previousVoice: blend < 1.0 ? prevVoice : nil,
                    transitionProgress: blend
                )
                .frame(height: 18)
                Spacer(minLength: 0)
            }
            .opacity(mascotAlpha)
            .allowsHitTesting(false)
        }
    }

    /// Single-color stroke for .tool — cyan breath-modulated halo, no amp.
    /// Lives in the same visual family as `recordingBorder` but stable
    /// (no mic input driving it). Stroke width locked; intensity lives in
    /// the shadow halos.
    private func toolBorder(color: Color) -> some View {
        TimelineView(.animation) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            let breath = 0.5 + 0.5 * sin(t * 2 * .pi / 1.8)
            let energy = 0.35 + breath * 0.35

            RoundedRectangle(cornerRadius: NotchExpandedView.innerCornerRadius)
                .strokeBorder(
                    color.opacity(0.55 + breath * 0.30),
                    lineWidth: 1.5
                )
                .shadow(
                    color: color.opacity(0.30 + energy * 0.30),
                    radius: 5 + CGFloat(breath) * 8
                )
                .shadow(
                    color: color.opacity(0.18 + energy * 0.22),
                    radius: 14 + CGFloat(breath) * 10
                )
        }
    }

    /// Red stroke with a three-layer halo that breathes + reacts hard to mic.
    /// Baseline breath keeps it alive in silence; amp drives thickness and mid
    /// halo; peak snaps the outer aura wide on loud syllables.
    private var recordingBorder: some View {
        TimelineView(.animation) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            let breath = 0.5 + 0.5 * sin(t * 2 * .pi / 1.2)   // ~0.83Hz
            let amp = Double(voice.audioLevel)
            let peak = Double(voice.audioPeak)
            let energy = max(amp, breath * 0.30)

            // Stroke width is locked — varying it makes the pill edge shimmy
            // because strokeBorder draws inward. Amplitude lives in the glow.
            RoundedRectangle(cornerRadius: NotchExpandedView.innerCornerRadius)
                .strokeBorder(
                    ARC.red.opacity(0.55 + energy * 0.45),
                    lineWidth: 1.5
                )
                // Tight inner glow — sharpest, tracks amp closely
                .shadow(
                    color: ARC.red.opacity(0.45 + amp * 0.55),
                    radius: 4 + CGFloat(amp) * 20
                )
                // Mid halo — broader falloff, amp + breath
                .shadow(
                    color: ARC.red.opacity(0.25 + energy * 0.40),
                    radius: 10 + CGFloat(amp) * 28
                )
                // Outer aura — snaps wide on peaks
                .shadow(
                    color: ARC.red.opacity(0.15 + energy * 0.28 + peak * 0.35),
                    radius: 20 + CGFloat(amp) * 18 + CGFloat(peak) * 32
                )
        }
    }

    private var auroraBorderView: some View {
        TimelineView(.animation) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            let phase = (t.truncatingRemainder(dividingBy: 6.0)) / 6.0
            RoundedRectangle(cornerRadius: NotchExpandedView.innerCornerRadius)
                .strokeBorder(
                    AngularGradient(
                        gradient: Gradient(colors: [
                            ARC.cyan, ARC.blue, ARC.orange, ARC.yellow, ARC.red, ARC.cyan
                        ]),
                        center: .center,
                        angle: .degrees(phase * 360)
                    ),
                    lineWidth: 1.5
                )
        }
    }
}

// MARK: - Answer Card

private struct AnswerCard: View {
    let text: String

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                SelectableMarkdown(text: text)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                Color.clear.frame(height: 1).id("bottom")
            }
            .onChange(of: text) { _, _ in
                proxy.scrollTo("bottom", anchor: .bottom)
            }
            .onAppear {
                proxy.scrollTo("bottom", anchor: .bottom)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: NotchExpandedView.innerCornerRadius)
                .fill(cardFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: NotchExpandedView.innerCornerRadius)
                .strokeBorder(Color.white.opacity(0.06), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.5), radius: 12, x: 0, y: 2)
    }
}
