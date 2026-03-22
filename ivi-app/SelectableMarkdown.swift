import AppKit
import SwiftUI

// MARK: - HeightReportingTextView

/// NSTextView subclass that reports its text-based height to SwiftUI via intrinsicContentSize.
/// Non-editable, selectable. Redirects non-command keystrokes back to the input field.
class HeightReportingTextView: NSTextView {

    override var intrinsicContentSize: NSSize {
        guard let layoutManager, let textContainer else {
            return super.intrinsicContentSize
        }
        // Guard against 0 width — happens during LazyVStack recycling.
        // Return a reasonable default so the view doesn't collapse to 0 height
        // (which causes black gaps when scrolling fast).
        guard textContainer.containerSize.width > 0 else {
            return NSSize(width: NSView.noIntrinsicMetric, height: 20)
        }
        layoutManager.ensureLayout(for: textContainer)
        let usedRect = layoutManager.usedRect(for: textContainer)
        return NSSize(width: NSView.noIntrinsicMetric, height: max(ceil(usedRect.height), 1))
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if let textContainer, newSize.width > 0 {
            textContainer.containerSize = NSSize(width: newSize.width, height: CGFloat.greatestFiniteMagnitude)
        }
        invalidateIntrinsicContentSize()
    }

    // Let Cmd shortcuts (copy, select all) pass through to NSTextView
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.contains(.command) {
            return super.performKeyEquivalent(with: event)
        }
        return false
    }

    // Any non-command keystroke → resign focus, redirect to input field
    override func keyDown(with event: NSEvent) {
        self.window?.makeFirstResponder(nil)
        DispatchQueue.main.async {
            NotchState.shared.shouldFocusInput = true
        }
    }
}

// MARK: - SelectableMarkdown

/// NSViewRepresentable wrapping NSTextView for markdown rendering with full text selection.
/// Replaces the old MarkdownContent view (which split text into N separate SwiftUI Text views).
struct SelectableMarkdown: NSViewRepresentable {
    let text: String

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> HeightReportingTextView {
        let tv = HeightReportingTextView()
        tv.isEditable = false
        tv.isSelectable = true
        tv.isRichText = true
        tv.drawsBackground = false
        tv.backgroundColor = .clear
        tv.appearance = NSAppearance(named: .darkAqua)

        // Text container config — grow vertically, match view width
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.textContainer?.widthTracksTextView = true
        tv.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        tv.textContainer?.lineFragmentPadding = 0
        tv.textContainerInset = .zero
        tv.maxSize = NSSize(width: 1e7, height: 1e7)

        // Disable features we don't need
        tv.isAutomaticLinkDetectionEnabled = false
        tv.isAutomaticDataDetectionEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false

        // Selection highlight — subtle cyan
        tv.selectedTextAttributes = [
            .backgroundColor: NSColor(red: 0/255, green: 200/255, blue: 200/255, alpha: 0.2)
        ]

        // Content hugging
        tv.setContentHuggingPriority(.defaultHigh, for: .vertical)
        tv.setContentCompressionResistancePriority(.defaultHigh, for: .vertical)

        return tv
    }

    func updateNSView(_ tv: HeightReportingTextView, context: Context) {
        let coordinator = context.coordinator

        // Skip redundant updates
        guard text != coordinator.lastText else { return }
        coordinator.lastText = text

        let attributed = MarkdownStyler.style(text)
        tv.textStorage?.setAttributedString(attributed)
        tv.invalidateIntrinsicContentSize()
    }

    class Coordinator {
        var lastText: String = ""
    }
}

// MARK: - MarkdownStyler

/// Converts markdown text to a styled NSAttributedString matching the ARC palette.
enum MarkdownStyler {
    // ARC palette colors
    private static let creamColor = NSColor(red: 232/255, green: 224/255, blue: 208/255, alpha: 0.8)
    private static let cyanColor = NSColor(red: 0/255, green: 200/255, blue: 200/255, alpha: 0.8)
    private static let codeBgColor = NSColor.white.withAlphaComponent(0.08)
    private static let baseFont = NSFont.systemFont(ofSize: 15, weight: .regular)
    private static let codeFont = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)

    static func style(_ markdown: String) -> NSAttributedString {
        // Split by ``` — even segments are regular text, odd segments are code blocks.
        // Parse each segment separately: inline markdown for text, plain monospace for code.
        let segments = markdown.components(separatedBy: "```")
        let result = NSMutableAttributedString()

        for (i, segment) in segments.enumerated() {
            if i % 2 == 1 {
                // Code block — strip optional language tag on first line, render as monospace
                result.append(styledCodeBlock(segment))
            } else {
                // Regular text — parse inline markdown
                let cleaned = segment.replacingOccurrences(of: "\\n{2,}", with: "\n", options: .regularExpression)
                result.append(styledText(cleaned))
            }
        }

        return result
    }

    /// Style a regular text segment with inline markdown (bold, italic, code, links).
    private static func styledText(_ text: String) -> NSAttributedString {
        // Handle headers: strip # markers, track which lines are headers
        let (processedText, headerLines) = extractHeaders(text)

        let swiftAttr: AttributedString
        if let parsed = try? AttributedString(markdown: processedText, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
            swiftAttr = parsed
        } else {
            swiftAttr = AttributedString(processedText)
        }

        let ns = NSMutableAttributedString(swiftAttr)
        let fullRange = NSRange(location: 0, length: ns.length)
        guard ns.length > 0 else { return ns }

        let paraStyle = NSMutableParagraphStyle()
        paraStyle.lineSpacing = 4
        paraStyle.paragraphSpacing = 10

        ns.addAttribute(.foregroundColor, value: creamColor, range: fullRange)
        ns.addAttribute(.paragraphStyle, value: paraStyle, range: fullRange)

        // Apply header fonts to header lines
        for header in headerLines {
            let size: CGFloat = header.level == 1 ? 22 : header.level == 2 ? 18 : 16
            if let range = findLineRange(in: ns.string, containing: header.text) {
                ns.addAttribute(.font, value: NSFont.systemFont(ofSize: size, weight: .bold), range: range)
            }
        }

        // Walk fonts — preserve bold/italic/mono traits, apply our sizes
        ns.enumerateAttribute(.font, in: fullRange, options: []) { value, range, _ in
            guard let existingFont = value as? NSFont else {
                ns.addAttribute(.font, value: baseFont, range: range)
                return
            }

            let traits = existingFont.fontDescriptor.symbolicTraits

            if traits.contains(.monoSpace) {
                ns.addAttribute(.font, value: codeFont, range: range)
                ns.addAttribute(.backgroundColor, value: codeBgColor, range: range)
                return
            }

            if traits.contains(.bold) && traits.contains(.italic) {
                let boldFont = NSFont.systemFont(ofSize: 15, weight: .bold)
                let desc = boldFont.fontDescriptor.withSymbolicTraits(boldFont.fontDescriptor.symbolicTraits.union(.italic))
                let font = NSFont(descriptor: desc, size: 15) ?? boldFont
                ns.addAttribute(.font, value: font, range: range)
            } else if traits.contains(.bold) {
                ns.addAttribute(.font, value: NSFont.systemFont(ofSize: 15, weight: .bold), range: range)
            } else if traits.contains(.italic) {
                let desc = baseFont.fontDescriptor.withSymbolicTraits(baseFont.fontDescriptor.symbolicTraits.union(.italic))
                let font = NSFont(descriptor: desc, size: 15) ?? baseFont
                ns.addAttribute(.font, value: font, range: range)
            } else {
                ns.addAttribute(.font, value: baseFont, range: range)
            }
        }

        // Links — cyan + underline
        ns.enumerateAttribute(.link, in: fullRange, options: []) { value, range, _ in
            guard value != nil else { return }
            ns.addAttribute(.foregroundColor, value: cyanColor, range: range)
            ns.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: range)
        }

        return ns
    }

    /// Style a fenced code block — monospace font, subtle background, preserve newlines.
    private static func styledCodeBlock(_ raw: String) -> NSAttributedString {
        // Strip optional language tag from first line (e.g. "javascript\n...")
        var code = raw
        if code.hasPrefix("\n") { code = String(code.dropFirst()) }
        if let firstNewline = code.firstIndex(of: "\n"),
           !code[code.startIndex..<firstNewline].contains(" ") {
            // First line is a language tag (no spaces) — strip it
            code = String(code[code.index(after: firstNewline)...])
        }
        if code.hasSuffix("\n") { code = String(code.dropLast()) }

        let codeParaStyle = NSMutableParagraphStyle()
        codeParaStyle.lineSpacing = 2
        codeParaStyle.paragraphSpacingBefore = 8
        codeParaStyle.paragraphSpacing = 8

        let attrs: [NSAttributedString.Key: Any] = [
            .font: codeFont,
            .foregroundColor: creamColor,
            .backgroundColor: codeBgColor,
            .paragraphStyle: codeParaStyle,
        ]

        // Add trailing \n so NSTextView extends the background to the full line
        // width on the last line (without it, background only covers the glyphs).
        let result = NSMutableAttributedString(string: code + "\n", attributes: attrs)

        // Make the trailing \n use tiny font so it doesn't add visible space
        let nlRange = NSRange(location: result.length - 1, length: 1)
        result.addAttribute(.font, value: NSFont.systemFont(ofSize: 1), range: nlRange)

        return result
    }

    // MARK: - Header helpers

    private struct HeaderInfo {
        let level: Int    // 1, 2, or 3
        let text: String  // header text with # stripped
    }

    /// Extract header lines (# / ## / ###), strip markers, return processed text + header info.
    private static func extractHeaders(_ text: String) -> (String, [HeaderInfo]) {
        var headers: [HeaderInfo] = []
        let lines = text.components(separatedBy: "\n")
        let processed = lines.map { line -> String in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("### ") {
                let content = String(trimmed.dropFirst(4))
                headers.append(HeaderInfo(level: 3, text: content))
                return content
            } else if trimmed.hasPrefix("## ") {
                let content = String(trimmed.dropFirst(3))
                headers.append(HeaderInfo(level: 2, text: content))
                return content
            } else if trimmed.hasPrefix("# ") {
                let content = String(trimmed.dropFirst(2))
                headers.append(HeaderInfo(level: 1, text: content))
                return content
            }
            return line
        }.joined(separator: "\n")
        return (processed, headers)
    }

    /// Find the NSRange of a line in the string that contains the given text.
    private static func findLineRange(in string: String, containing text: String) -> NSRange? {
        guard let range = string.range(of: text) else { return nil }
        // Extend to full line
        let lineRange = string.lineRange(for: range)
        return NSRange(lineRange, in: string)
    }
}
