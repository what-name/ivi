import SwiftUI

/// Single-line rolling text ticker. When `line` changes, the old text slides
/// up and fades out, the new text rises from below and fades in.
///
/// Screensaver-safe: driven by TimelineView, no `withAnimation`.
struct ThinkingTicker: View {
    let line: String

    @State private var currentLine: String = ""
    @State private var outgoingLine: String = ""
    @State private var changeTime: Date = .distantPast

    private let transitionDuration: Double = 0.45
    private let slideDistance: CGFloat = 14

    var body: some View {
        TimelineView(.animation) { timeline in
            let elapsed = timeline.date.timeIntervalSince(changeTime)
            let progress = min(1.0, elapsed / transitionDuration)
            let eased = easeOutQuart(progress)

            ZStack {
                if !outgoingLine.isEmpty && progress < 1.0 {
                    Text(outgoingLine)
                        .lineLimit(1)
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundColor(ARC.cream.opacity(0.62))
                        .offset(y: -slideDistance * eased)
                        .opacity(1.0 - eased)
                }
                Text(currentLine)
                    .lineLimit(1)
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundColor(ARC.cream.opacity(0.62))
                    .offset(y: slideDistance * (1.0 - eased))
                    .opacity(eased)
            }
        }
        .frame(height: 22)
        .clipped()
        .onAppear {
            if currentLine.isEmpty { currentLine = line }
        }
        .onChange(of: line) { _, newValue in
            guard newValue != currentLine else { return }
            outgoingLine = currentLine
            currentLine = newValue
            changeTime = Date()
        }
    }

    private func easeOutQuart(_ t: Double) -> Double {
        1 - pow(1 - t, 4)
    }
}

// MARK: - Preview

private struct TickerDemo: View {
    @State private var line: String = "thinking…"
    private let lines = ["thinking…", "reading screen", "checking calendar", "writing"]

    var body: some View {
        ThinkingTicker(line: line)
            .frame(width: 300)
            .padding(40)
            .background(Color.black)
            .task {
                var i = 0
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_400_000_000)
                    i = (i + 1) % lines.count
                    await MainActor.run { line = lines[i] }
                }
            }
    }
}

#Preview("Rolling ticker") {
    TickerDemo()
}
