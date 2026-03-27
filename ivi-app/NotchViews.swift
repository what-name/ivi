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

// MARK: - Main Expanded View

struct NotchExpandedView: View {
    @ObservedObject private var state = NotchState.shared
    @FocusState private var isInputFocused: Bool

    private let maxResponseHeight: CGFloat = 420
    private let viewWidth: CGFloat = 580

    var body: some View {
        VStack(spacing: 0) {
            inputArea
                .zIndex(1)

            if state.hasMessages {
                // Thin accent line
                Rectangle()
                    .fill(
                        LinearGradient(
                            colors: [
                                ARC.cyan.opacity(0.0),
                                ARC.cyan.opacity(0.25),
                                ARC.orange.opacity(0.2),
                                ARC.cyan.opacity(0.0),
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(height: 0.5)

                messagesArea
                    .frame(maxHeight: maxResponseHeight)
            }
        }
        .frame(width: viewWidth)
        .background(Color.black)
        .onChange(of: state.shouldFocusInput) { _, shouldFocus in
            if shouldFocus {
                isInputFocused = true
                state.shouldFocusInput = false
            }
        }
    }

    // MARK: - Input Area

    private var inputArea: some View {
        HStack(spacing: 10) {
            if state.isRecording {
                // Recording indicator — pulsing red dot
                RecordingIndicator()
                    .frame(width: 16, height: 16)

                Text("Listening...")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundColor(ARC.red.opacity(0.9))

                Spacer()

                Image(systemName: "mic.fill")
                    .font(.system(size: 14))
                    .foregroundColor(ARC.red.opacity(0.7))
            } else {
                // Accent mark — small vertical stripe
                RoundedRectangle(cornerRadius: 1)
                    .fill(
                        LinearGradient(
                            colors: [ARC.orange, ARC.yellow],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .frame(width: 2, height: 16)

                TextField("Ask anything...", text: $state.inputText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 15, weight: .medium, design: .default))
                    .foregroundColor(ARC.cream)
                    .focused($isInputFocused)
                    .onAppear {
                        // Grab focus when view appears (new mount or reopen)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                            isInputFocused = true
                        }
                    }
                    .onSubmit {
                        state.submit()
                    }
                    .onChange(of: state.inputText) { oldValue, newValue in
                        if oldValue.isEmpty && !newValue.isEmpty {
                            state.startScreenCapture()
                        }
                    }

                if state.isLoading {
                    LoadingSpinner()
                        .frame(width: 16, height: 16)
                } else if !state.inputText.isEmpty {
                    Button(action: { state.submit() }) {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 17))
                            .foregroundStyle(ARC.cream.opacity(0.4))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    // MARK: - Messages Area

    private var messagesArea: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 20) {
                    ForEach(state.messages) { msg in
                        MessageBubble(message: msg)
                            .id(msg.id)
                    }

                    if state.isStreaming {
                        VStack(alignment: .leading, spacing: 6) {
                            // Activity summaries (tool use feedback)
                            ForEach(Array(state.activitySummaries.enumerated()), id: \.offset) { _, summary in
                                ActivityLine(summary: summary)
                            }

                            if !state.streamingText.isEmpty {
                                SelectableMarkdown(text: state.streamingText)
                            } else {
                                // Still waiting for text — show dots
                                HStack(spacing: 6) {
                                    StreamingDots()
                                    if let tool = state.activeTool {
                                        Text(tool)
                                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                                            .foregroundColor(ARC.cyan.opacity(0.6))
                                    }
                                }
                                .padding(.vertical, 4)
                            }
                        }
                        .id("streaming")
                    }

                    Color.clear.frame(height: 8).id("bottom")
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
            }
            .mask(
                VStack(spacing: 0) {
                    Color.black
                    LinearGradient(colors: [.black, .black.opacity(0)], startPoint: .top, endPoint: .bottom)
                        .frame(height: 16)
                }
            )
            .onChange(of: state.streamingText) { _, _ in
                proxy.scrollTo("bottom", anchor: .bottom)
            }
            .onChange(of: state.messages.count) { _, _ in
                proxy.scrollTo("bottom", anchor: .bottom)
            }
            .onAppear {
                // Scroll to bottom without animation — both immediately and after layout settles
                proxy.scrollTo("bottom", anchor: .bottom)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
            }
        }
    }
}

// MARK: - Message Bubble

struct MessageBubble: View {
    let message: Message

    var body: some View {
        if message.role == "user" {
            HStack {
                Spacer(minLength: 60)
                Text(message.content)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(ARC.cream)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 14)
                            .fill(Color.white.opacity(0.1))
                    )
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                if !message.activities.isEmpty {
                    ForEach(Array(message.activities.enumerated()), id: \.offset) { _, summary in
                        ActivityLine(summary: summary)
                    }
                }
                SelectableMarkdown(text: message.content)
            }
        }
    }
}

// MARK: - Activity Line

struct ActivityLine: View {
    let summary: String

    var body: some View {
        Text(summary)
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .foregroundColor(ARC.cream.opacity(0.35))
            .lineLimit(1)
    }
}

// MARK: - Loading Spinner
// Uses TimelineView for frame-driven animation — withAnimation silently fails
// inside DynamicNotchKit's .screenSaver NSPanel context

struct LoadingSpinner: View {
    var body: some View {
        TimelineView(.animation) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            let angle = (t.truncatingRemainder(dividingBy: 0.8)) / 0.8 * 360

            Circle()
                .trim(from: 0, to: 0.65)
                .stroke(
                    AngularGradient(
                        colors: [ARC.orange, ARC.cyan, ARC.orange.opacity(0.1)],
                        center: .center
                    ),
                    style: StrokeStyle(lineWidth: 1.5, lineCap: .round)
                )
                .rotationEffect(.degrees(angle))
        }
    }
}

// MARK: - Recording Indicator

struct RecordingIndicator: View {
    var body: some View {
        TimelineView(.animation) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            let pulse = 0.5 + 0.5 * sin(t * 3) // ~0.5Hz pulse

            Circle()
                .fill(ARC.red)
                .frame(width: 8, height: 8)
                .scaleEffect(0.8 + 0.3 * pulse)
                .opacity(0.6 + 0.4 * pulse)
        }
    }
}

// MARK: - Streaming Dots

struct StreamingDots: View {
    private let colors: [Color] = [ARC.orange, ARC.yellow, ARC.cyan]

    var body: some View {
        TimelineView(.animation) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            let phase = CGFloat(t.truncatingRemainder(dividingBy: 1.2) / 1.2)

            HStack(spacing: 4) {
                ForEach(0..<3, id: \.self) { i in
                    let offset = CGFloat(i) / 3.0
                    let adjusted = (phase + offset).truncatingRemainder(dividingBy: 1.0)
                    let scale = 0.6 + 0.4 * sin(adjusted * .pi)
                    let opacity = 0.4 + 0.6 * sin(adjusted * .pi)

                    Circle()
                        .fill(colors[i])
                        .frame(width: 5, height: 5)
                        .scaleEffect(scale)
                        .opacity(opacity)
                }
            }
        }
    }
}
