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
                .font(.system(size: 14, weight: .medium, design: .default))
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
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    // MARK: - Messages Area

    private var messagesArea: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: 20) {
                    ForEach(state.messages) { msg in
                        MessageBubble(message: msg)
                            .id(msg.id)
                    }

                    if state.isStreaming && !state.streamingText.isEmpty {
                        Text(markdownAttributed(state.streamingText))
                            .font(.system(size: 13, weight: .regular))
                            .foregroundColor(ARC.cream.opacity(0.8))
                            .lineSpacing(3.5)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id("streaming")
                    }

                    if state.isStreaming && state.streamingText.isEmpty {
                        HStack(spacing: 6) {
                            StreamingDots()
                            if let tool = state.activeTool {
                                Text(tool)
                                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                                    .foregroundColor(ARC.cyan.opacity(0.6))
                            }
                        }
                        .padding(.vertical, 4)
                        .id("dots")
                    }

                    Color.clear.frame(height: 1).id("bottom")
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
                proxy.scrollTo("bottom")
            }
            .onChange(of: state.messages.count) { _, _ in
                proxy.scrollTo("bottom")
            }
            .onAppear {
                // Scroll to bottom when view reappears (notch reopened)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    proxy.scrollTo("bottom")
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
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(ARC.cream)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 14)
                            .fill(Color.white.opacity(0.1))
                    )
            }
        } else {
            Text(markdownAttributed(message.content))
                .font(.system(size: 13, weight: .regular))
                .foregroundColor(ARC.cream.opacity(0.8))
                .lineSpacing(3.5)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Parse markdown string into AttributedString for SwiftUI rendering
/// Uses full markdown (not inline-only) so lists, code blocks, and headers render
private func markdownAttributed(_ string: String) -> AttributedString {
    if let attributed = try? AttributedString(markdown: string, options: .init(interpretedSyntax: .full)) {
        return attributed
    }
    // Fallback: try inline-only if full parsing fails
    if let attributed = try? AttributedString(markdown: string, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
        return attributed
    }
    return AttributedString(string)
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
