import SwiftUI
import Combine

struct Message: Identifiable, Equatable {
    let id = UUID()
    let role: String // "user" or "assistant"
    let content: String
    var activities: [String] = []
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
    @Published var activitySummaries: [String] = []
    @Published var isRecording: Bool = false
    /// True when the current turn was triggered by voice input — enables TTS for the response.
    var lastInputWasVoice: Bool = false

    /// Screen capture task — started on first keystroke or Control press, awaited at submit
    private var screenCaptureTask: Task<ScreenCaptureResult?, Never>?
    private var hasStartedCapture: Bool = false

    /// Last time the user or assistant interacted — used for inactivity auto-reset
    private(set) var lastInteractionTime: Date = Date()

    /// Seconds of inactivity before a fresh session starts on next open
    private let inactivityTimeout: TimeInterval = 10 * 60 // 10 minutes

    /// True when the conversation is stale and should be reset
    var isStale: Bool {
        !messages.isEmpty && Date().timeIntervalSince(lastInteractionTime) > inactivityTimeout
    }

    /// Activities buffered while tool is running — promoted to activitySummaries when text arrived
    private var pendingActivities: [String] = []

    var hasMessages: Bool { !messages.isEmpty || isStreaming }

    private var sidecar: SidecarService { SidecarService.shared }

    private init() {
        setupSidecarCallbacks()
    }

    private func setupSidecarCallbacks() {
        sidecar.onToken = { [weak self] token in
            Task { @MainActor in
                guard let self else { return }
                // Text arriving means any running tool just finished
                let toolJustFinished = self.flushPendingActivities()
                self.activeTool = nil
                // Inject paragraph break when text resumes after a tool call
                if toolJustFinished && !self.streamingText.isEmpty && !self.streamingText.hasSuffix("\n") {
                    self.streamingText += "\n\n"
                }
                self.streamingText += token
                if self.lastInputWasVoice,
                   UserDefaults.standard.bool(forKey: "speakAloud"),
                   ModelManager.shared.ttsState == .downloaded {
                    TTSService.shared.feedToken(token)
                }
            }
        }

        sidecar.onDone = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.flushPendingActivities()
                let finalText = self.streamingText
                if !finalText.isEmpty {
                    self.messages.append(Message(
                        role: "assistant",
                        content: finalText,
                        activities: self.activitySummaries
                    ))
                }
                if self.lastInputWasVoice {
                    if UserDefaults.standard.bool(forKey: "speakAloud"),
                       ModelManager.shared.ttsState == .downloaded {
                        TTSService.shared.flush()
                    }
                    self.lastInputWasVoice = false
                }
                self.streamingText = ""
                self.activitySummaries = []
                self.isLoading = false
                self.isStreaming = false
                self.activeTool = nil
                self.shouldFocusInput = true
                self.lastInteractionTime = Date()
            }
        }

        sidecar.onError = { [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                self.messages.append(Message(role: "assistant", content: "Error: \(error)"))
                self.streamingText = ""
                self.isLoading = false
                self.isStreaming = false
                self.activeTool = nil
            }
        }

        sidecar.onTool = { [weak self] name, status in
            Task { @MainActor in
                if status == "start" {
                    self?.activeTool = name
                } else {
                    self?.activeTool = nil
                }
            }
        }

        sidecar.onActivity = { [weak self] summary in
            Task { @MainActor in
                guard let self else { return }
                // Show the rich summary as the live cyan indicator
                self.activeTool = summary
                // Buffer — will move to grey list once the tool finishes
                self.pendingActivities.append(summary)
            }
        }

        // NOTE: Do NOT connect here — AppDelegate connects after sidecar is running
    }

    /// Move buffered activities into the visible list.
    /// Returns true if activities were actually flushed (a tool just finished).
    @discardableResult
    private func flushPendingActivities() -> Bool {
        if !pendingActivities.isEmpty {
            activitySummaries.append(contentsOf: pendingActivities)
            pendingActivities.removeAll()
            return true
        }
        return false
    }

    func reset() {
        inputText = ""
        messages = []
        streamingText = ""
        isLoading = false
        isStreaming = false
        shouldFocusInput = false
        activeTool = nil
        activitySummaries = []
        pendingActivities = []
        screenCaptureTask?.cancel()
        screenCaptureTask = nil
        hasStartedCapture = false
    }

    /// Stops streaming state without wiping conversation history
    func clearStreaming() {
        flushPendingActivities()
        let hasText = !streamingText.isEmpty
        let hasActivity = !activitySummaries.isEmpty

        if hasText || hasActivity {
            messages.append(Message(
                role: "assistant",
                content: hasText ? streamingText + "\n\n*(interrupted)*" : "*(interrupted)*",
                activities: activitySummaries
            ))
        }
        streamingText = ""
        activitySummaries = []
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
        activitySummaries = []
        pendingActivities = []
        screenCaptureTask?.cancel()
        screenCaptureTask = nil
        hasStartedCapture = false
        sidecar.newConversation()
    }

    /// Start (or restart) screen context capture in background.
    /// Called on hotkey press and first keystroke — always captures fresh.
    func startScreenCapture() {
        screenCaptureTask?.cancel()
        hasStartedCapture = true
        let snapshot = MainThreadDisplaySnapshot.capture()
        screenCaptureTask = Task.detached(priority: .userInitiated) {
            return ScreenContext.capture(snapshot: snapshot)
        }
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
        lastInteractionTime = Date()
        messages.append(Message(role: "user", content: query))
        inputText = ""
        isLoading = true
        isStreaming = true
        streamingText = ""

        // Start capture if not already running (paste+enter edge case)
        if !hasStartedCapture { startScreenCapture() }
        let captureTask = self.screenCaptureTask
        self.screenCaptureTask = nil
        self.hasStartedCapture = false

        // Await capture result then send via sidecar
        Task { @MainActor in
            let result = await captureTask?.value
            sidecar.sendMessage(query,
                screenContext: result?.context,
                screenFingerprint: result?.fingerprint,
                cursorContext: result?.cursorContext,
                systemState: result?.systemState,
                systemStateFingerprint: result?.systemStateFingerprint)
        }
    }
}
