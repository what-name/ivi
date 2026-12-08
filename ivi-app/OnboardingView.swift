import SwiftUI
import AVFoundation
import PermissionFlow

// MARK: - Onboarding State

enum OnboardingStep: String, CaseIterable {
    case welcome
    case permissions
    case downloads
    case tryHotkey
    case done

    static var current: OnboardingStep {
        get {
            OnboardingStep(rawValue: UserDefaults.standard.string(forKey: "onboardingStep") ?? "") ?? .welcome
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: "onboardingStep")
        }
    }

    static var isComplete: Bool { current == .done }

    static func reset() {
        UserDefaults.standard.removeObject(forKey: "onboardingStep")
    }

    var index: Int {
        switch self {
        case .welcome: return 0
        case .permissions: return 1
        case .downloads: return 2
        case .tryHotkey, .done: return 3
        }
    }

    var progress: Double {
        Double(index) / 3.0
    }
}

// MARK: - Onboarding Window

struct OnboardingView: View {
    @State private var step: OnboardingStep = OnboardingStep.current
    var onComplete: () -> Void

    private let rainbowGradient = LinearGradient(
        colors: [
            Color(red: 0.38, green: 0.42, blue: 0.95),  // blue
            Color(red: 0.58, green: 0.36, blue: 0.92),  // purple
            Color(red: 0.85, green: 0.32, blue: 0.58),  // magenta
            Color(red: 0.95, green: 0.45, blue: 0.30),  // orange
            Color(red: 0.95, green: 0.75, blue: 0.30),  // yellow
        ],
        startPoint: .leading,
        endPoint: .trailing
    )

    var body: some View {
        VStack(spacing: 0) {
            // Rainbow progress bar — flush to top, under traffic lights
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Rectangle()
                        .fill(Color.white.opacity(0.06))
                    Rectangle()
                        .fill(rainbowGradient)
                        .frame(width: geo.size.width * step.progress)
                        .animation(.easeInOut(duration: 0.5), value: step)
                }
            }
            .frame(height: 3)

            // Content
            Group {
                switch step {
                case .welcome:
                    WelcomeStep(onContinue: { advance(to: .permissions) })
                case .permissions:
                    PermissionsStep(onContinue: {
                        AppDelegate.shared?.setupEventTap()
                        AppDelegate.shared?.launchSidecar()
                        advance(to: .downloads)
                    })
                case .downloads:
                    DownloadsStep(onContinue: { advance(to: .tryHotkey) })
                case .tryHotkey, .done:
                    DoneStep(onFinish: {
                        OnboardingStep.current = .done
                        onComplete()
                    })
                }
            }
            .transition(.asymmetric(
                insertion: .move(edge: .trailing).combined(with: .opacity),
                removal: .move(edge: .leading).combined(with: .opacity)
            ))
        }
        .frame(width: 680, height: 480)
        .background(Color(white: 0.08))
        .ignoresSafeArea()
        .preferredColorScheme(.dark)
    }

    private func advance(to next: OnboardingStep) {
        OnboardingStep.current = next
        withAnimation(.easeInOut(duration: 0.35)) {
            step = next
        }
    }
}

// MARK: - Pill Button

private struct PillButton: View {
    let title: String
    var icon: String? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 13, weight: .semibold))
                }
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 28)
            .padding(.vertical, 12)
            .background(
                Capsule()
                    .fill(Color.white.opacity(0.12))
            )
            .overlay(
                Capsule()
                    .stroke(Color.white.opacity(0.15), lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
    }
}

// MARK: - Step 1: Welcome

private struct WelcomeStep: View {
    let onContinue: () -> Void
    @State private var appeared = false

    var body: some View {
        VStack(spacing: 0) {
            Spacer()

            // Animated welcome eyes — gentle breathing + blink + look
            // TODO: swap for a custom welcome EyeBehavior if this needs more personality
            WelcomeEyes()
                .scaleEffect(appeared ? 1.0 : 0.6)
                .opacity(appeared ? 1.0 : 0)

            Text("Welcome to ivi")
                .font(.system(size: 38, weight: .bold, design: .default))
                .foregroundStyle(.white)
                .padding(.top, 28)

            Text("Your AI assistant, right in the notch.\nTap to summon, hold to speak.")
                .font(.system(size: 15))
                .foregroundStyle(Color.white.opacity(0.5))
                .multilineTextAlignment(.center)
                .lineSpacing(5)
                .padding(.top, 12)

            Spacer()

            PillButton(title: "Get Started", icon: "arrow.right", action: onContinue)
                .padding(.bottom, 48)
        }
        .onAppear {
            withAnimation(.spring(response: 0.8, dampingFraction: 0.7)) {
                appeared = true
            }
        }
    }
}

/// Animated welcome eyes. 5-second excited loop:
/// "oh hi!" perk → head tilt → bounce → eye-grow delight → settle.
/// Snappy transitions, forward-facing, friendly puppy energy.
private struct WelcomeEyes: View {
    private let barW: CGFloat = 80
    private let barH: CGFloat = 22
    private let gap: CGFloat = 14
    private let cornerR: CGFloat = 6
    private let duration: TimeInterval = 5.0
    private let barOffset: TimeInterval = 0.07
    @State private var startTime: Date?

    var body: some View {
        TimelineView(.animation) { timeline in
            let t = startTime.map { timeline.date.timeIntervalSince($0) } ?? 0

            let left = barState(t: t, isRight: false)
            let right = barState(t: t, isRight: true)

            HStack(spacing: gap) {
                bar(left)
                bar(right)
            }
            .frame(height: barH * 3)
        }
        .onAppear { startTime = Date() }
    }

    private func bar(_ s: BarState) -> some View {
        RoundedRectangle(cornerRadius: cornerR)
            .fill(Color.white)
            .frame(width: barW * s.scaleX, height: barH * s.scaleY)
            .rotationEffect(.degrees(s.rotation))
            .offset(x: s.offsetX, y: s.offsetY)
            .opacity(s.opacity)
    }

    private struct BarState {
        var scaleX: CGFloat = 1; var scaleY: CGFloat = 1
        var offsetX: CGFloat = 0; var offsetY: CGFloat = 0
        var rotation: Double = 0
        var opacity: Double = 0.92
    }

    private func barState(t: TimeInterval, isRight: Bool) -> BarState {
        let offset = isRight ? barOffset : 0
        let phase = (t + offset).truncatingRemainder(dividingBy: duration) / duration
        let sign: Double = isRight ? 1 : -1

        var s = BarState()

        // --- Subtle micro-drift (just enough life, no jitter) ---
        let dX = sin(t * 0.31 + offset * 3) * 0.012
        let dY = cos(t * 0.37 + offset * 4) * 0.010
        let breathScale = 1.0 + sin(t * 0.7 + offset * 6) * 0.015

        // Base gaze from keyframe sequence
        var lookX: Double = 0
        var lookY: Double = 0

        // --- 5-second excited welcome with corner peeks ---
        // Snappy glances that snap back to center = curious, not sus.

        if phase < 0.05 {
            // 0.00–0.05: Brief warm rest
            s.scaleX = 1.04
        } else if phase < 0.09 {
            // 0.05–0.09: Anticipation squash
            let p = ease((phase - 0.05) / 0.04)
            s.scaleY = 1.0 - 0.15 * p
            s.scaleX = 1.04 + 0.06 * p
            s.offsetY = 1.0 * p
        } else if phase < 0.14 {
            // 0.09–0.14: "OH HI!" — eyes grow tall
            let p = ease((phase - 0.09) / 0.05)
            s.scaleY = 0.85 + 1.35 * p
            s.scaleX = 1.10 - 0.08 * p
            s.offsetY = 1.0 - 4.5 * p
        } else if phase < 0.20 {
            // 0.14–0.20: Recovery settle, wide-eyed
            let p = ease((phase - 0.14) / 0.06)
            s.scaleY = 2.20 - 1.05 * p
            s.scaleX = 1.02 + 0.05 * p
            s.offsetY = -3.5 + 2.5 * p
        } else if phase < 0.24 {
            // 0.20–0.24: Quick peek UP-RIGHT — "oh what's over there!"
            let p = ease((phase - 0.20) / 0.04)
            lookX = 0.55 * p
            lookY = -0.40 * p
            s.offsetX = 3.0 * p
            s.offsetY = -1.0 - 1.5 * p
            s.scaleY = 1.15
            s.scaleX = 1.07
        } else if phase < 0.30 {
            // 0.24–0.30: Hold up-right briefly
            lookX = 0.55; lookY = -0.40
            s.offsetX = 3.0; s.offsetY = -2.5
            s.scaleY = 1.15; s.scaleX = 1.07
        } else if phase < 0.34 {
            // 0.30–0.34: Snap back to center
            let p = ease((phase - 0.30) / 0.04)
            lookX = 0.55 * (1 - p)
            lookY = -0.40 * (1 - p)
            s.offsetX = 3.0 * (1 - p)
            s.offsetY = -2.5 + 1.5 * p
            s.scaleY = 1.15; s.scaleX = 1.07
        } else if phase < 0.38 {
            // 0.34–0.38: Quick blink
            s.scaleX = 1.07; s.offsetY = -1.0
            let bp = (phase - 0.34) / 0.04
            if bp < 0.20 {
                s.scaleY = 1.15 + 0.06 * ease(bp / 0.20)
            } else if bp < 0.45 {
                s.scaleY = 1.21 - 1.07 * ease((bp - 0.20) / 0.25)
            } else {
                s.scaleY = 0.14 + 1.01 * ease((bp - 0.45) / 0.55)
            }
        } else if phase < 0.42 {
            // 0.38–0.42: Quick peek DOWN-LEFT — "hmm interesting"
            let p = ease((phase - 0.38) / 0.04)
            lookX = -0.45 * p
            lookY = 0.30 * p
            s.offsetX = -2.5 * p
            s.offsetY = -1.0 + 1.8 * p
            s.scaleY = 1.15; s.scaleX = 1.05
        } else if phase < 0.47 {
            // 0.42–0.47: Hold down-left
            lookX = -0.45; lookY = 0.30
            s.offsetX = -2.5; s.offsetY = 0.8
            s.scaleY = 1.10; s.scaleX = 1.05
        } else if phase < 0.51 {
            // 0.47–0.51: Snap back + head tilt — curious puppy
            let p = ease((phase - 0.47) / 0.04)
            lookX = -0.45 * (1 - p)
            lookY = 0.30 * (1 - p)
            s.offsetX = -2.5 * (1 - p)
            s.offsetY = 0.8 * (1 - p)
            s.rotation = -3.5 * p
            s.scaleY = 1.10; s.scaleX = 1.06
        } else if phase < 0.57 {
            // 0.51–0.57: Hold tilted — "you're interesting!"
            s.rotation = -3.5
            lookX = 0.12
            s.scaleY = 1.12; s.scaleX = 1.06
        } else if phase < 0.61 {
            // 0.57–0.61: Snap upright + squash anticipation
            let p = ease((phase - 0.57) / 0.04)
            s.rotation = -3.5 * (1 - p)
            lookX = 0.12 * (1 - p)
            s.scaleY = 1.12 - 0.25 * p
            s.scaleX = 1.06 + 0.06 * p
            s.offsetY = 0.8 * p
        } else if phase < 0.66 {
            // 0.61–0.66: Second eye-grow — "yay!" delight
            let p = ease((phase - 0.61) / 0.05)
            s.scaleY = 0.87 + 0.93 * p         // → 1.80
            s.scaleX = 1.12 - 0.10 * p
            s.offsetY = 0.8 - 3.3 * p
        } else if phase < 0.73 {
            // 0.66–0.73: Settle from grow, excited bounce
            let p = ease((phase - 0.66) / 0.07)
            s.scaleY = 1.80 - 0.65 * p
            s.scaleX = 1.02 + 0.05 * p
            s.offsetY = -2.5 + 2.0 * p
            let bounce = sin(p * .pi * 2) * 1.5
            s.offsetY += bounce
        } else if phase < 0.77 {
            // 0.73–0.77: Quick peek UP-LEFT — last curious glance
            let p = ease((phase - 0.73) / 0.04)
            lookX = -0.50 * p
            lookY = -0.35 * p
            s.offsetX = -2.5 * p
            s.offsetY = -0.5 - 1.5 * p
            s.scaleY = 1.15; s.scaleX = 1.06
        } else if phase < 0.82 {
            // 0.77–0.82: Hold up-left briefly
            lookX = -0.50; lookY = -0.35
            s.offsetX = -2.5; s.offsetY = -2.0
            s.scaleY = 1.12; s.scaleX = 1.06
        } else if phase < 0.86 {
            // 0.82–0.86: Snap back to center
            let p = ease((phase - 0.82) / 0.04)
            lookX = -0.50 * (1 - p)
            lookY = -0.35 * (1 - p)
            s.offsetX = -2.5 * (1 - p)
            s.offsetY = -2.0 + 1.5 * p
            s.scaleY = 1.12 - 0.07 * p
            s.scaleX = 1.06 - 0.02 * p
        } else if phase < 0.92 {
            // 0.86–0.92: Happy blink
            s.scaleX = 1.04; s.offsetY = -0.5
            let bp = (phase - 0.86) / 0.06
            if bp < 0.20 {
                s.scaleY = 1.05 + 0.05 * ease(bp / 0.20)
            } else if bp < 0.45 {
                s.scaleY = 1.10 - 0.96 * ease((bp - 0.20) / 0.25)
            } else {
                s.scaleY = 0.14 + 0.91 * ease((bp - 0.45) / 0.55)
            }
        } else {
            // 0.92–1.00: Warm settle to rest
            let p = ease((phase - 0.92) / 0.08)
            s.scaleY = 1.05 - 0.02 * p
            s.scaleX = 1.04
            s.offsetY = -0.5 * (1 - p)
        }

        // Add micro-drift
        lookX += dX
        lookY += dY
        s.scaleY *= breathScale

        // Perspective morph — the key directional cue
        let perspY = 1.0 + lookX * sign * 0.11
        let perspX = 1.0 - lookX * sign * 0.05
        let eyelid = 1.0 - max(-0.08, min(0.14, lookY * 0.14))

        s.scaleY *= perspY * eyelid
        s.scaleX *= perspX

        // Rotation coupling from lookX
        s.rotation += lookX * 0.8

        // Micro position drift (per-bar desync, subtle)
        s.offsetX += sin(t * 0.6 + offset * 10) * 0.15
        s.offsetY += cos(t * 0.5 + offset * 8) * 0.12

        return s
    }

    private func ease(_ x: Double) -> Double {
        let t = max(0, min(1, x))
        return t * t * (3 - 2 * t)
    }
}

// MARK: - Step 2: Permissions

private struct PermissionsStep: View {
    @State private var accessibilityGranted = false
    @State private var microphoneGranted = false
    @State private var fullDiskAccessGranted = false
    @StateObject private var permissionController = PermissionFlow.makeController()
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()
    let onContinue: () -> Void

    private var requiredGranted: Bool {
        accessibilityGranted
    }

    var body: some View {
        VStack(spacing: 0) {
            Spacer()

            Text("Permissions")
                .font(.system(size: 32, weight: .bold))
                .foregroundStyle(.white)

            Text("ivi needs these to work properly.")
                .font(.system(size: 15))
                .foregroundStyle(Color.white.opacity(0.5))
                .padding(.top, 8)

            VStack(spacing: 0) {
                OnboardingPermissionRow(
                    icon: "hand.raised.fill",
                    name: "Accessibility",
                    description: "Global hotkey and reading screen content",
                    granted: accessibilityGranted,
                    action: {
                        permissionController.authorize(
                            pane: .accessibility,
                            suggestedAppURLs: [Bundle.main.bundleURL]
                        )
                    }
                )

                Divider()
                    .background(Color.white.opacity(0.08))
                    .padding(.horizontal, 16)

                OnboardingPermissionRow(
                    icon: "mic.fill",
                    name: "Microphone",
                    description: "Optional — for push-to-talk voice input",
                    granted: microphoneGranted,
                    badge: "optional",
                    action: {
                        let status = AVCaptureDevice.authorizationStatus(for: .audio)
                        if status == .notDetermined {
                            AVCaptureDevice.requestAccess(for: .audio) { _ in
                                Task { @MainActor in checkPermissions() }
                            }
                        } else {
                            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Microphone")!)
                        }
                    }
                )

                Divider()
                    .background(Color.white.opacity(0.08))
                    .padding(.horizontal, 16)

                // FDA last — granting it may force app restart.
                // On restart, onboarding resumes here with AX+Mic already green.
                OnboardingPermissionRow(
                    icon: "folder.fill",
                    name: "Full Disk Access",
                    description: "Read files and help with your documents",
                    granted: fullDiskAccessGranted,
                    badge: "recommended",
                    action: {
                        permissionController.authorize(
                            pane: .fullDiskAccess,
                            suggestedAppURLs: [Bundle.main.bundleURL]
                        )
                    }
                )
            }
            .background(
                RoundedRectangle(cornerRadius: 14)
                    .fill(Color.white.opacity(0.04))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .stroke(Color.white.opacity(0.06), lineWidth: 0.5)
            )
            .padding(.horizontal, 60)
            .padding(.top, 32)

            Spacer()

            PillButton(title: "Continue", action: onContinue)
                .opacity(requiredGranted ? 1.0 : 0.3)
                .disabled(!requiredGranted)
                .animation(.easeInOut(duration: 0.2), value: requiredGranted)
                .padding(.bottom, 48)
        }
        .onAppear { checkPermissions() }
        .onDisappear { permissionController.closePanel() }
        .onReceive(timer) { _ in checkPermissions() }
    }

    private func checkPermissions() {
        accessibilityGranted = AXIsProcessTrusted()
        microphoneGranted = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        fullDiskAccessGranted = FileManager.default.isReadableFile(
            atPath: "\(NSHomeDirectory())/Library/Safari/Bookmarks.plist"
        )
        if (permissionController.currentPane == .accessibility && accessibilityGranted)
            || (permissionController.currentPane == .fullDiskAccess && fullDiskAccessGranted) {
            permissionController.closePanel(returnToPreviousApp: true)
        }
    }
}

private struct OnboardingPermissionRow: View {
    let icon: String
    let name: String
    let description: String
    let granted: Bool
    var badge: String? = nil
    let action: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 16))
                .foregroundStyle(granted ? .green : Color.white.opacity(0.5))
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(name)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.white)
                    if let badge {
                        Text(badge)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(Color.white.opacity(0.3))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                Capsule().fill(Color.white.opacity(0.06))
                            )
                    }
                }
                Text(description)
                    .font(.system(size: 12))
                    .foregroundStyle(Color.white.opacity(0.4))
            }

            Spacer()

            if granted {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(.green)
            } else {
                Button("Grant") {
                    action()
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(
                    Capsule().fill(Color.white.opacity(0.1))
                )
                .buttonStyle(.plain)
                .focusEffectDisabled()
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .animation(.easeInOut(duration: 0.2), value: granted)
    }
}

// MARK: - Step 3: Downloads

private struct DownloadsStep: View {
    @ObservedObject private var models = ModelManager.shared
    @State private var diskError: String?
    let onContinue: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Spacer()

            Text("Voice Mode")
                .font(.system(size: 32, weight: .bold))
                .foregroundStyle(.white)

            Text("Optional local speech models (~2.1 GB) to talk with ivi.\nTyping works without them — you can download later in Settings.")
                .font(.system(size: 15))
                .foregroundStyle(Color.white.opacity(0.5))
                .multilineTextAlignment(.center)
                .lineSpacing(5)
                .padding(.top, 8)

            if let diskError {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.yellow)
                    Text(diskError)
                        .font(.system(size: 13))
                        .foregroundStyle(Color.white.opacity(0.6))
                }
                .padding(16)
                .background(
                    RoundedRectangle(cornerRadius: 12)
                        .fill(Color.yellow.opacity(0.08))
                )
                .padding(.horizontal, 60)
                .padding(.top, 28)
            } else {
                VStack(spacing: 0) {
                    OnboardingModelRow(
                        icon: "waveform",
                        name: "Speech Recognition",
                        size: ModelManager.sttSizeLabel,
                        state: models.sttState,
                        onRetry: { models.retrySTT() }
                    )

                    Divider()
                        .background(Color.white.opacity(0.08))
                        .padding(.horizontal, 16)

                    OnboardingModelRow(
                        icon: "speaker.wave.2.fill",
                        name: "Text to Speech",
                        size: ModelManager.ttsSizeLabel,
                        state: models.ttsState,
                        onRetry: { models.retryTTS() }
                    )
                }
                .background(
                    RoundedRectangle(cornerRadius: 14)
                        .fill(Color.white.opacity(0.04))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 14)
                        .stroke(Color.white.opacity(0.06), lineWidth: 0.5)
                )
                .padding(.horizontal, 60)
                .padding(.top, 28)
            }

            Spacer()

            if diskError != nil {
                VStack(spacing: 10) {
                    PillButton(title: "Check Again", action: {
                        diskError = nil
                        startDownloadsIfNeeded()
                    })

                    Button("Skip for now", action: onContinue)
                        .font(.system(size: 13))
                        .foregroundStyle(Color.white.opacity(0.45))
                        .buttonStyle(.plain)
                        .focusEffectDisabled()
                }
                .padding(.bottom, 36)
            } else if models.allDownloaded || models.isDownloading {
                VStack(spacing: 10) {
                    PillButton(title: "Continue", action: onContinue)

                    if models.isDownloading {
                        Text("Downloads will continue in the background")
                            .font(.system(size: 12))
                            .foregroundStyle(Color.white.opacity(0.3))
                    }
                }
                .padding(.bottom, 40)
            } else {
                VStack(spacing: 12) {
                    PillButton(title: "Download Voice Models", icon: "arrow.down.circle", action: startDownloadsIfNeeded)

                    Button("Skip for now", action: onContinue)
                        .font(.system(size: 13))
                        .foregroundStyle(Color.white.opacity(0.45))
                        .buttonStyle(.plain)
                        .focusEffectDisabled()
                }
                .padding(.bottom, 36)
            }
        }
    }

    private func startDownloadsIfNeeded() {
        if let err = ModelManager.checkDiskSpace() {
            diskError = err
            return
        }
        models.startDownloads()
    }
}

private struct OnboardingModelRow: View {
    let icon: String
    let name: String
    let size: String
    let state: ModelManager.ModelState
    let onRetry: () -> Void

    @State private var shimmerOffset: CGFloat = -1

    private var isDownloading: Bool {
        if case .downloading = state { return true }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 14))
                    .foregroundStyle(statusColor)
                    .frame(width: 24)

                VStack(alignment: .leading, spacing: 1) {
                    Text(name)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.white)
                    Text(statusText)
                        .font(.system(size: 11))
                        .foregroundStyle(statusColor.opacity(0.8))
                        .contentTransition(.numericText())
                }

                Spacer()

                switch state {
                case .downloaded:
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(.green)
                case .failed:
                    Button("Retry") { onRetry() }
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(Color.white.opacity(0.1)))
                        .buttonStyle(.plain)
                        .focusEffectDisabled()
                default:
                    EmptyView()
                }
            }

            if case .downloading(let progress) = state {
                GeometryReader { geo in
                    let fillWidth = max(2, geo.size.width * progress)
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 2)
                            .fill(Color.white.opacity(0.08))
                        RoundedRectangle(cornerRadius: 2)
                            .fill(Color.white.opacity(0.35))
                            .frame(width: fillWidth)
                            .overlay(
                                LinearGradient(
                                    colors: [.clear, Color.white.opacity(0.4), .clear],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                                .frame(width: 40)
                                .offset(x: fillWidth * shimmerOffset)
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 2))
                            .animation(.linear(duration: 0.3), value: progress)
                    }
                }
                .frame(height: 3)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .animation(.easeInOut(duration: 0.25), value: state)
        .onAppear { startShimmer() }
        .onChange(of: isDownloading) { if isDownloading { startShimmer() } }
    }

    private func startShimmer() {
        guard isDownloading else { return }
        shimmerOffset = -0.3
        withAnimation(.linear(duration: 1.2).repeatForever(autoreverses: false)) {
            shimmerOffset = 1.3
        }
    }

    private var statusColor: Color {
        switch state {
        case .notDownloaded: return Color.white.opacity(0.5)
        case .downloading: return Color.white.opacity(0.6)
        case .downloaded: return .green
        case .failed: return Color(red: 1.0, green: 0.4, blue: 0.4)
        }
    }

    private var statusText: String {
        switch state {
        case .notDownloaded: return size
        case .downloading(let p): return "\(Int(p * 100))% of \(size)"
        case .downloaded: return "Downloaded"
        case .failed(let msg): return msg
        }
    }
}


// MARK: - Step 4: Try Your Hotkey

private struct DoneStep: View {
    let onFinish: () -> Void
    @ObservedObject private var notch = NotchManager.shared

    @State private var tapCount = 0
    @State private var showContinue = false

    private var hotkeyLabel: String {
        HotkeyStore.modifierKeyCodes.sorted().map { HotkeyStore.modifierSymbol($0) }.joined()
    }

    var body: some View {
        VStack(spacing: 0) {
            Spacer()

            if tapCount == 0 {
                // First tap prompt
                Text("Try it out")
                    .font(.system(size: 32, weight: .bold))
                    .foregroundStyle(.white)

                Text("Tap \(hotkeyLabel) to open ivi")
                    .font(.system(size: 15))
                    .foregroundStyle(Color.white.opacity(0.5))
                    .padding(.top, 8)

                hotkeyChip
                    .padding(.top, 24)

            } else if tapCount == 1 {
                // Second tap prompt
                Text("Nice!")
                    .font(.system(size: 32, weight: .bold))
                    .foregroundStyle(.white)

                Text("Now tap \(hotkeyLabel) again to close it")
                    .font(.system(size: 15))
                    .foregroundStyle(Color.white.opacity(0.5))
                    .padding(.top, 8)

                hotkeyChip
                    .padding(.top, 24)

            } else {
                // Done
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 48))
                    .foregroundStyle(.green)

                Text("You got it")
                    .font(.system(size: 32, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.top, 16)

                Text("You can change the hotkey anytime in Settings")
                    .font(.system(size: 14))
                    .foregroundStyle(Color.white.opacity(0.4))
                    .padding(.top, 6)
            }

            Spacer()

            if showContinue {
                PillButton(title: "Start Using ivi", action: onFinish)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .padding(.bottom, 48)
            }
        }
        .animation(.easeInOut(duration: 0.4), value: tapCount)
        .animation(.easeInOut(duration: 0.3), value: showContinue)
        .onReceive(NotificationCenter.default.publisher(for: .init("ivi.notch.toggled"))) { _ in
            let newCount = tapCount + 1
            tapCount = newCount
            if newCount >= 2 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    showContinue = true
                }
            }
        }
    }

    @State private var pulseScale: CGFloat = 1.0

    private var hotkeyChip: some View {
        HStack(spacing: 6) {
            ForEach(HotkeyStore.modifierKeyCodes.sorted(), id: \.self) { kc in
                Text(HotkeyStore.modifierSymbol(kc))
                    .font(.system(size: 28, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                    .frame(minWidth: 56, minHeight: 56)
                    .background(Color.white.opacity(0.1))
                    .clipShape(RoundedRectangle(cornerRadius: 13))
                    .overlay(
                        RoundedRectangle(cornerRadius: 13)
                            .stroke(Color.white.opacity(0.15), lineWidth: 1)
                    )
            }
        }
        .scaleEffect(pulseScale)
        .shadow(color: Color.white.opacity(0.06), radius: 12)
        .onAppear {
            withAnimation(.easeInOut(duration: 1.2).repeatForever(autoreverses: true)) {
                pulseScale = 1.06
            }
        }
    }
}

// MARK: - Reusable Download Row (for Settings)

struct ModelDownloadRow: View {
    let name: String
    let size: String
    let state: ModelManager.ModelState
    let onRetry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(name)
                    .font(.body.weight(.medium))
                Spacer()
                switch state {
                case .notDownloaded:
                    Text(size)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                case .downloading(let progress):
                    Text("\(Int(progress * 100))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                case .downloaded:
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                case .failed:
                    Button("Retry", action: onRetry)
                        .font(.caption)
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                }
            }

            switch state {
            case .downloading(let progress):
                ProgressView(value: progress)
                    .progressViewStyle(.linear)
            case .failed(let message):
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(2)
            default:
                EmptyView()
            }
        }
    }
}
