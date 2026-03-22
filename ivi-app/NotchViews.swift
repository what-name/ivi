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
                LazyVStack(alignment: .leading, spacing: 20) {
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
                                MarkdownContent(text: state.streamingText)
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
                MarkdownContent(text: message.content)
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

// MARK: - Markdown Content (paragraph-aware rendering)

/// Splits text into blocks at every `\n` boundary (respecting code blocks)
/// and renders each as a separate Text view. Double-newline gaps get more
/// spacing than single-newline gaps.
struct MarkdownContent: View {
    let text: String

    var body: some View {
        let blocks = splitBlocks(text)
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                if block.isGap {
                    // Paragraph gap (from \n\n) — extra vertical space
                    Spacer().frame(height: 12)
                } else {
                    Text(markdownAttributed(block.content))
                        .font(.system(size: 15, weight: .regular))
                        .foregroundColor(ARC.cream.opacity(0.8))
                        .lineSpacing(4)
                        .textSelection(.enabled)
                        .padding(.top, 4)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct TextBlock {
    let content: String
    let isGap: Bool // true = paragraph gap spacer
}

/// Split text into individual lines, emitting gap markers for paragraph breaks.
/// Code blocks are kept intact as a single block.
private func splitBlocks(_ text: String) -> [TextBlock] {
    let segments = text.components(separatedBy: "```")
    var result: [TextBlock] = []

    for (i, segment) in segments.enumerated() {
        if i % 2 == 1 {
            // Inside code fence — keep as one block, re-wrap
            result.append(TextBlock(content: "```\(segment)```", isGap: false))
        } else {
            // Split on \n\n first (paragraph breaks), then split each paragraph on \n (line breaks)
            let paragraphs = segment.components(separatedBy: "\n\n")
            for (pi, para) in paragraphs.enumerated() {
                if pi > 0 {
                    // Insert paragraph gap between paragraphs
                    result.append(TextBlock(content: "", isGap: true))
                }
                let lines = para.components(separatedBy: "\n")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                for line in lines {
                    result.append(TextBlock(content: line, isGap: false))
                }
            }
        }
    }

    return result.isEmpty ? [TextBlock(content: text, isGap: false)] : result
}

/// Preserve single newlines that standard markdown would collapse.
/// Adds two trailing spaces (hard line break) to each non-empty line
/// outside fenced code blocks. Leaves code blocks untouched.
private func preserveLineBreaks(_ text: String) -> String {
    let segments = text.components(separatedBy: "```")
    return segments.enumerated().map { i, segment in
        if i % 2 == 1 { return segment } // inside code fence — preserve as-is
        return segment
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line in
                let s = String(line)
                // Empty lines = paragraph breaks, keep them. Lines already
                // ending with two+ spaces don't need more.
                if s.isEmpty || s.hasSuffix("  ") { return s }
                return s + "  "
            }
            .joined(separator: "\n")
    }.joined(separator: "```")
}

/// Parse markdown string into AttributedString for SwiftUI rendering.
/// Preprocesses to preserve line breaks, then uses full markdown so
/// lists, code blocks, and headers render properly.
private func markdownAttributed(_ string: String) -> AttributedString {
    let processed = preserveLineBreaks(string)
    if let attributed = try? AttributedString(markdown: processed, options: .init(interpretedSyntax: .full)) {
        return attributed
    }
    // Fallback: try inline-only if full parsing fails
    if let attributed = try? AttributedString(markdown: processed, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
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
