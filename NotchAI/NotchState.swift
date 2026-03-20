import SwiftUI
import Combine

struct Message: Identifiable, Equatable {
    let id = UUID()
    let role: String // "user" or "assistant"
    let content: String
}

@MainActor
class NotchState: ObservableObject {
    static let shared = NotchState()

    @Published var inputText: String = ""
    @Published var messages: [Message] = []
    @Published var streamingText: String = ""
    @Published var isLoading: Bool = false
    @Published var isStreaming: Bool = false
    @Published var shouldFocusInput: Bool = false
    @Published var activeTool: String? = nil
    @Published var isRecording: Bool = false

    var hasMessages: Bool { !messages.isEmpty || isStreaming }

    private var claude: ClaudeService { ClaudeService.shared }

    private init() {
        setupClaudeCallbacks()
    }

    private func setupClaudeCallbacks() {
        claude.onToken = { [weak self] token in
            Task { @MainActor in
                self?.streamingText += token
            }
        }

        claude.onDone = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                let finalText = self.streamingText
                if !finalText.isEmpty {
                    self.messages.append(Message(role: "assistant", content: finalText))
                }
                self.streamingText = ""
                self.isLoading = false
                self.isStreaming = false
                self.activeTool = nil
                self.shouldFocusInput = true
            }
        }

        claude.onError = { [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                self.messages.append(Message(role: "assistant", content: "Error: \(error)"))
                self.streamingText = ""
                self.isLoading = false
                self.isStreaming = false
                self.activeTool = nil
            }
        }

        claude.onTool = { [weak self] name, status in
            Task { @MainActor in
                if status == "start" {
                    self?.activeTool = name
                } else {
                    self?.activeTool = nil
                }
            }
        }

        // NOTE: Do NOT connect here — AppDelegate connects after sidecar is running
    }

    func reset() {
        inputText = ""
        messages = []
        streamingText = ""
        isLoading = false
        isStreaming = false
        shouldFocusInput = false
        activeTool = nil
    }

    /// Stops streaming state without wiping conversation history
    func clearStreaming() {
        // If there was partial streaming text, save it as a message
        if !streamingText.isEmpty {
            messages.append(Message(role: "assistant", content: streamingText + "\n\n*(interrupted)*"))
        }
        streamingText = ""
        isLoading = false
        isStreaming = false
        activeTool = nil
    }

    func newConversation() {
        messages = []
        streamingText = ""
        inputText = ""
        isLoading = false
        isStreaming = false
        activeTool = nil
        claude.newConversation()
    }

    func submit() {
        let query = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, !isLoading else { return }

        // Handle /new command
        if query.lowercased() == "/new" {
            newConversation()
            return
        }

        // Add user message
        messages.append(Message(role: "user", content: query))
        inputText = ""
        isLoading = true
        isStreaming = true
        streamingText = ""

        // Send via Claude sidecar
        claude.sendMessage(query)
    }
}
