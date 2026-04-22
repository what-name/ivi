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
        if showThinking {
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
    case idle       // text field, "Ask anything…"
    case thinking   // mascot in alive thought-arc, no voice overlay
    case recording  // mascot in aliveListening + amp-reactive voice overlay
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
    /// Mirror of `text` kept in sync on every keystroke. Used to render the
    /// outgoing `.idle` pill during a cross-fade — submit() clears `inputText`
    /// synchronously with flipping `isStreaming`, so by the time the fade
    /// starts the live binding is already empty and would flash the
    /// placeholder. Snapshotting here preserves the user's typed text through
    /// the 220ms fade-out.
    @State private var frozenOutgoingText: String = ""

    private let transitionDuration: Double = 0.22

    /// Thinking = turn submitted, no answer text yet. Flips to .idle as soon
    /// as the first streaming token arrives. `voice.isTranscribing` covers
    /// the gap between hotkey release and submit() firing — without it the
    /// pill would briefly flash .idle for the ~300-500ms transcription window.
    private var currentMode: PillContentMode {
        if state.isRecording { return .recording }
        if voice.isTranscribing { return .thinking }
        if state.isStreaming && state.streamingText.isEmpty { return .thinking }
        return .idle
    }

    var body: some View {
        TimelineView(.animation) { timeline in
            let elapsed = timeline.date.timeIntervalSince(transitionStart)
            let progress = min(1.0, elapsed / transitionDuration)
            // easeOutCubic — snappier than linear, softer than spring
            let eased = 1 - pow(1 - progress, 3)
            let mode = currentMode
            let inFlight = progress < 1.0 && previousMode != mode

            ZStack {
                if inFlight {
                    pill(mode: previousMode, frozenText: frozenOutgoingText)
                        .opacity(1 - eased)
                        .scaleEffect(1 - 0.03 * eased)
                }
                pill(mode: mode)
                    .opacity(inFlight ? eased : 1.0)
                    .scaleEffect(inFlight ? (0.97 + 0.03 * eased) : 1.0)
            }
        }
        .onChange(of: text) { _, newValue in
            // Mirror non-empty values only. submit() clears inputText
            // synchronously with flipping isStreaming; if we mirrored that
            // empty value, the outgoing .idle pill would flash the
            // placeholder during the cross-fade.
            if !newValue.isEmpty {
                frozenOutgoingText = newValue
            }
        }
        .onChange(of: currentMode) { oldValue, _ in
            previousMode = oldValue
            transitionStart = Date()
        }
    }

    /// The full pill rendered for one specific mode. All modes share the same
    /// fill + corner radius so the background reads as stable; only the
    /// content and border cross-fade.
    ///
    /// `frozenText` is used when rendering the *outgoing* `.idle` pill during
    /// a cross-fade — it shows the user's typed text instead of the live
    /// (now-cleared) binding. `nil` for the incoming pill, which uses the
    /// live TextField binding.
    @ViewBuilder
    private func pill(mode: PillContentMode, frozenText: String? = nil) -> some View {
        pillContent(mode: mode, frozenText: frozenText)
            .frame(maxWidth: .infinity, minHeight: 22)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(
                ZStack {
                    RoundedRectangle(cornerRadius: NotchExpandedView.innerCornerRadius)
                        .fill(cardFill)
                    if mode == .recording {
                        innerRedWash
                    }
                }
            )
            .overlay(pillBorder(mode: mode))
            .shadow(color: Color.black.opacity(0.5), radius: 12, x: 0, y: 2)
    }

    /// Soft radial red wash inside the pill — breathes even in silence,
    /// intensifies with amplitude + peak so loud moments feel hot.
    private var innerRedWash: some View {
        TimelineView(.animation) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            let breath = 0.5 + 0.5 * sin(t * 2 * .pi / 1.2)  // ~0.83Hz
            let amp = Double(voice.audioLevel)
            let peak = Double(voice.audioPeak)
            let wash = 0.05 + amp * 0.40 + peak * 0.15 + breath * 0.05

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

    @ViewBuilder
    private func pillContent(mode: PillContentMode, frozenText: String? = nil) -> some View {
        switch mode {
        case .recording:
            HStack {
                Spacer(minLength: 0)
                DashMascot(
                    behavior: .aliveListening,
                    voice: VoiceOverlay(
                        amp: Double(voice.audioLevel),
                        peak: Double(voice.audioPeak),
                        color: ARC.red
                    )
                )
                .frame(height: 18)
                Spacer(minLength: 0)
            }
        case .thinking:
            HStack {
                Spacer(minLength: 0)
                DashMascot(behavior: .alive)
                    .frame(height: 18)
                Spacer(minLength: 0)
            }
        case .idle:
            if let frozen = frozenText {
                // Outgoing pill during cross-fade — show the typed text as a
                // static Text view so submit() clearing inputText doesn't
                // flash the placeholder.
                HStack(spacing: 10) {
                    Text(frozen.isEmpty ? "Ask anything…" : frozen)
                        .font(.system(size: 15, weight: .regular))
                        .foregroundColor(frozen.isEmpty ? ARC.cream.opacity(0.5) : ARC.cream)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .allowsHitTesting(false)
                }
            } else {
                HStack(spacing: 10) {
                    TextField("Ask anything…", text: $text)
                        .textFieldStyle(.plain)
                        .font(.system(size: 15, weight: .regular))
                        .foregroundColor(ARC.cream)
                        .focused($isFocused)
                        .onSubmit(onSubmit)
                }
            }
        }
    }

    @ViewBuilder
    private func pillBorder(mode: PillContentMode) -> some View {
        if mode == .recording {
            recordingBorder
        } else {
            auroraBorderView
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
