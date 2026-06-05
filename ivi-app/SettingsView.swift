import SwiftUI
import ServiceManagement

// MARK: - Settings Root

struct SettingsView: View {
    enum Tab: String, CaseIterable, Identifiable {
        case general, models, permissions, about
        var id: String { rawValue }
        var label: String {
            switch self {
            case .general: return "General"
            case .models: return "Models"
            case .permissions: return "Permissions"
            case .about: return "About"
            }
        }
        var icon: String {
            switch self {
            case .general: return "gearshape"
            case .models: return "arrow.down.circle"
            case .permissions: return "lock.shield"
            case .about: return "info.circle"
            }
        }
    }

    @State private var selected: Tab = .general

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 2) {
                ForEach(Tab.allCases) { tab in
                    TabButton(tab: tab, isSelected: selected == tab) {
                        selected = tab
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .background(.bar)

            Divider()

            Group {
                switch selected {
                case .general: GeneralSettingsTab()
                case .models: ModelsSettingsTab()
                case .permissions: PermissionsSettingsTab()
                case .about: AboutSettingsTab()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: 520, height: 420)
    }
}

private struct TabButton: View {
    let tab: SettingsView.Tab
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: tab.icon)
                    .font(.system(size: 20, weight: .regular))
                Text(tab.label)
                    .font(.system(size: 11))
            }
            .frame(width: 72, height: 52)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isSelected ? Color.primary.opacity(0.12) : Color.clear)
            )
        }
        .buttonStyle(.plain)
    }
}

// MARK: - General

struct GeneralSettingsTab: View {
    @AppStorage("launchAtLogin") private var launchAtLogin = false
    @AppStorage("speakAloud") private var speakAloud = true

    var body: some View {
        Form {
            Section {
                HotkeyRecorderRow()
            } header: {
                Text("Hotkey")
            }

            Section {
                Toggle("Speak responses aloud", isOn: $speakAloud)
            } header: {
                Text("Voice Output")
            } footer: {
                Text("When off, voice prompts still work — ivi just won't talk back.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Toggle("Launch ivi at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, newValue in
                        setLaunchAtLogin(newValue)
                    }
            } header: {
                Text("Startup")
            }
        }
        .formStyle(.grouped)
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            // If registration fails, revert the toggle
            launchAtLogin = !enabled
        }
    }
}

// MARK: - Models

struct ModelsSettingsTab: View {
    @ObservedObject private var models = ModelManager.shared

    var body: some View {
        Form {
            Section {
                ModelDownloadRow(
                    name: "Speech Recognition (Parakeet)",
                    size: ModelManager.sttSizeLabel,
                    state: models.sttState,
                    onRetry: { models.retrySTT() }
                )

                ModelDownloadRow(
                    name: "Text to Speech (Holler)",
                    size: ModelManager.ttsSizeLabel,
                    state: models.ttsState,
                    onRetry: { models.retryTTS() }
                )
            } header: {
                Text("Speech Models")
            } footer: {
                if models.allDownloaded {
                    Text("All models downloaded. Stored in ~/.ivi/models/")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if let err = ModelManager.checkDiskSpace() {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            if !models.allDownloaded {
                Section {
                    Button("Download All") {
                        models.startDownloads()
                    }
                    .disabled(models.isDownloading)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { models.refreshState() }
    }
}

// MARK: - Hotkey Storage
// Stores physical keyCodes directly — distinguishes left/right modifiers.
// Modifier keyCodes: 54=RCmd, 55=LCmd, 56=LShift, 58=LOpt, 59=LCtrl,
//   60=RShift, 61=ROpt, 62=RCtrl, 63=fn

enum HotkeyStore {
    /// True while the settings hotkey recorder is active.
    /// The event tap skips all hotkey processing when this is set.
    nonisolated(unsafe) static var isRecording = false

    /// Set of modifier keyCodes the user pressed (e.g. [59] for Left Control, [54,58] for RCmd+LOpt)
    static var modifierKeyCodes: Set<Int> {
        get {
            let arr = UserDefaults.standard.array(forKey: "hotkeyModKeyCodes") as? [Int] ?? [63]
            return Set(arr)
        }
        set { UserDefaults.standard.set(Array(newValue).sorted(), forKey: "hotkeyModKeyCodes") }
    }

    /// Regular key code (-1 = modifier-only hotkey)
    static var keyCode: Int {
        get { UserDefaults.standard.object(forKey: "hotkeyKeyCode") as? Int ?? -1 }
        set { UserDefaults.standard.set(newValue, forKey: "hotkeyKeyCode") }
    }

    /// All modifier keyCodes we recognize
    static let allModifierKeyCodes: Set<Int> = [54, 55, 56, 58, 59, 60, 61, 62, 63]

    /// Whether a keyCode is a modifier key
    static func isModifier(_ keyCode: Int) -> Bool {
        allModifierKeyCodes.contains(keyCode)
    }

    /// Keycap symbol for a modifier keyCode
    static func modifierSymbol(_ keyCode: Int) -> String {
        switch keyCode {
        case 55: return "⌘"       // Left Command
        case 54: return "⌘"       // Right Command
        case 58: return "⌥"       // Left Option
        case 61: return "⌥"       // Right Option
        case 59: return "⌃"       // Left Control
        case 62: return "⌃"       // Right Control
        case 56: return "⇧"       // Left Shift
        case 60: return "⇧"       // Right Shift
        case 63: return "fn"      // Globe/Function
        default: return "?"
        }
    }

    /// Side label for a modifier keyCode ("L", "R", or nil for fn)
    static func modifierSide(_ keyCode: Int) -> String? {
        switch keyCode {
        case 55, 58, 59, 56: return "L"
        case 54, 61, 62, 60: return "R"
        default: return nil // fn has no side
        }
    }

    /// Human-readable name for a regular (non-modifier) key code.
    /// Falls back to "Key N" for unknown codes so the keycap always renders.
    static func keyName(for code: Int) -> String? {
        guard code >= 0 else { return nil }
        let names: [Int: String] = [
            0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X",
            8: "C", 9: "V", 10: "§", 11: "B", 12: "Q", 13: "W", 14: "E", 15: "R",
            16: "Y", 17: "T", 18: "1", 19: "2", 20: "3", 21: "4", 22: "6",
            23: "5", 24: "=", 25: "9", 26: "7", 27: "-", 28: "8", 29: "0",
            30: "]", 31: "O", 32: "U", 33: "[", 34: "I", 35: "P", 37: "L",
            38: "J", 39: "'", 40: "K", 41: ";", 42: "\\", 43: ",", 44: "/",
            45: "N", 46: "M", 47: ".", 49: "Space", 50: "`",
            36: "Return", 48: "Tab", 51: "Delete", 53: "Escape",
            96: "F5", 97: "F6", 98: "F7", 99: "F3", 100: "F8",
            101: "F9", 103: "F11", 105: "F13", 107: "F14",
            109: "F10", 111: "F12", 113: "F15", 118: "F4",
            119: "F2", 120: "F1", 122: "F16",
            123: "←", 124: "→", 125: "↓", 126: "↑",
        ]
        return names[code] ?? "Key \(code)"
    }

    /// CGEventFlags mask for checking if the generic modifier is held (regardless of side).
    /// Used by the event tap for quick pre-filtering before checking exact keyCodes.
    static func genericFlag(for keyCode: Int) -> CGEventFlags {
        switch keyCode {
        case 55, 54: return .maskCommand
        case 58, 61: return .maskAlternate
        case 59, 62: return .maskControl
        case 56, 60: return .maskShift
        case 63:     return .maskSecondaryFn
        default:     return []
        }
    }

    /// Device-specific flag bits in CGEventFlags.rawValue for left/right distinction.
    static func deviceFlag(for keyCode: Int) -> UInt64 {
        switch keyCode {
        case 59: return 0x00000001  // Left Control
        case 56: return 0x00000002  // Left Shift
        case 60: return 0x00000004  // Right Shift
        case 55: return 0x00000008  // Left Command
        case 54: return 0x00000010  // Right Command
        case 58: return 0x00000020  // Left Option
        case 61: return 0x00000040  // Right Option
        case 62: return 0x00002000  // Right Control
        case 63: return 0            // fn — no device-specific bit, use maskSecondaryFn
        default: return 0
        }
    }
}

// MARK: - Hotkey Recorder
// Captures physical keyCodes — distinguishes left/right modifiers.
// Accumulates modifiers live, commits on full release or key press.

struct HotkeyRecorderRow: View {
    @State private var storedModKeyCodes: Set<Int> = HotkeyStore.modifierKeyCodes
    @State private var storedKeyCode: Int = HotkeyStore.keyCode
    @State private var isRecording = false
    @State private var eventMonitor: Any?
    @State private var clickOutsideMonitor: Any?
    /// Modifier keyCodes accumulated during recording
    @State private var pendingModKeyCodes: Set<Int> = []

    var body: some View {
        VStack(spacing: 8) {
            if isRecording {
                // Recording mode
                HStack(spacing: 6) {
                    if pendingModKeyCodes.isEmpty {
                        Text("Enter a key combination")
                            .font(.system(.body, weight: .medium))
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(pendingModKeyCodes.sorted(), id: \.self) { kc in
                            ModifierKeycapView(keyCode: kc)
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: 72)
                .background(
                    RoundedRectangle(cornerRadius: 12)
                        .fill(.blue.opacity(0.1))
                        .stroke(.blue.opacity(0.3), lineWidth: 1)
                )
                .animation(.snappy(duration: 0.15), value: pendingModKeyCodes)
                .onAppear { startListening() }
                .onDisappear { cancelRecording() }
            } else {
                // Display mode — entire area clickable
                HStack(spacing: 6) {
                    ForEach(storedModKeyCodes.sorted(), id: \.self) { kc in
                        ModifierKeycapView(keyCode: kc)
                    }
                    if let name = HotkeyStore.keyName(for: storedKeyCode) {
                        KeycapView(text: name, subtitle: nil)
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: 72)
                .contentShape(Rectangle())
                .onTapGesture {
                    pendingModKeyCodes = []
                    isRecording = true
                }
            }
        }

        HStack(spacing: 4) {
            Image(systemName: "info.circle")
                .foregroundStyle(.secondary)
                .font(.caption)
            Text("Tap to toggle the notch. Hold to record voice.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func commit(modKeyCodes: Set<Int>, keyCode: Int) {
        storedModKeyCodes = modKeyCodes
        storedKeyCode = keyCode
        HotkeyStore.modifierKeyCodes = modKeyCodes
        HotkeyStore.keyCode = keyCode
        pendingModKeyCodes = []
        isRecording = false
        stopListening()
    }

    private func cancelRecording() {
        pendingModKeyCodes = []
        isRecording = false
        stopListening()
    }

    private func startListening() {
        HotkeyStore.isRecording = true

        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { event in
            // Escape cancels
            if event.type == .keyDown && event.keyCode == 53 {
                cancelRecording()
                return nil
            }

            // Regular key pressed — capture key + accumulated modifiers
            if event.type == .keyDown {
                // Also grab any modifiers currently held via their keyCodes
                // (they may not have been seen as flagsChanged if pressed before recording started)
                commit(modKeyCodes: pendingModKeyCodes, keyCode: Int(event.keyCode))
                return nil
            }

            // Modifier changed
            if event.type == .flagsChanged {
                let kc = Int(event.keyCode)
                // Ignore caps lock
                if kc == 57 { return nil }
                // Only handle known modifier keyCodes
                guard HotkeyStore.isModifier(kc) else { return nil }

                // Check if this specific modifier is currently held
                let genericFlag = HotkeyStore.genericFlag(for: kc)
                let isDown = UInt64(event.modifierFlags.rawValue) & genericFlag.rawValue != 0

                if isDown {
                    pendingModKeyCodes.insert(kc)
                } else {
                    // This modifier was released — but don't remove from pending,
                    // we accumulate all that were pressed.
                    // Check if ALL modifiers are now released.
                    let anyHeld = event.modifierFlags.intersection(
                        [.control, .option, .command, .shift, .function]
                    )
                    if anyHeld.isEmpty && !pendingModKeyCodes.isEmpty {
                        commit(modKeyCodes: pendingModKeyCodes, keyCode: -1)
                    }
                }
                return nil
            }

            return event
        }

        clickOutsideMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { event in
            cancelRecording()
            return event
        }
    }

    private func stopListening() {
        HotkeyStore.isRecording = false
        if let monitor = eventMonitor {
            NSEvent.removeMonitor(monitor)
            eventMonitor = nil
        }
        if let monitor = clickOutsideMonitor {
            NSEvent.removeMonitor(monitor)
            clickOutsideMonitor = nil
        }
    }
}

/// Keycap for a modifier — shows symbol + L/R side label.
struct ModifierKeycapView: View {
    let keyCode: Int

    var body: some View {
        VStack(spacing: 1) {
            Text(HotkeyStore.modifierSymbol(keyCode))
                .font(.system(size: 16, weight: .semibold, design: .rounded))
            if let side = HotkeyStore.modifierSide(keyCode) {
                Text(side)
                    .font(.system(size: 8, weight: .medium))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(minWidth: 40, minHeight: 40)
        .background(Color(white: 0.15))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
    }
}

/// A single keycap visual for regular keys.
struct KeycapView: View {
    let text: String
    let subtitle: String?

    var body: some View {
        VStack(spacing: 1) {
            Text(text)
                .font(.system(size: 16, weight: .semibold, design: .rounded))
            if let subtitle {
                Text(subtitle)
                    .font(.system(size: 8, weight: .medium))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(minWidth: 40, minHeight: 40)
        .background(Color(white: 0.15))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
    }
}

// MARK: - Permissions

struct PermissionsSettingsTab: View {
    @State private var accessibilityGranted = false
    @State private var microphoneGranted = false
    private let timer = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    var body: some View {
        Form {
            Section {
                PermissionRow(
                    name: "Accessibility",
                    description: "Required for the global hotkey and reading screen content.",
                    granted: accessibilityGranted,
                    action: openAccessibilitySettings
                )

                PermissionRow(
                    name: "Microphone",
                    description: "Required for voice input when you hold the hotkey.",
                    granted: microphoneGranted,
                    action: requestMicrophone
                )
            } header: {
                Text("ivi needs these permissions to work")
            }
        }
        .formStyle(.grouped)
        .onAppear { checkPermissions() }
        .onReceive(timer) { _ in checkPermissions() }
    }

    private func checkPermissions() {
        accessibilityGranted = AXIsProcessTrusted()
        microphoneGranted = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    private func openAccessibilitySettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility")!)
    }

    private func requestMicrophone() {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        if status == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { _ in
                Task { @MainActor in checkPermissions() }
            }
        } else {
            // Already denied — open System Settings
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Microphone")!)
        }
    }
}

struct PermissionRow: View {
    let name: String
    let description: String
    let granted: Bool
    let action: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Circle()
                .fill(granted ? Color.green : Color.red)
                .frame(width: 8, height: 8)

            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .font(.body)
                Text(description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if !granted {
                Button(action: action) {
                    Text("Grant")
                        .font(.caption)
                }
            }
        }
    }
}

// MARK: - About

struct AboutSettingsTab: View {
    private let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.0"
    private let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"

    var body: some View {
        VStack(spacing: 16) {
            Spacer()

            // ivi eyes
            HStack(spacing: 3) {
                RoundedRectangle(cornerRadius: 2)
                    .frame(width: 28, height: 8)
                RoundedRectangle(cornerRadius: 2)
                    .frame(width: 28, height: 8)
            }
            .foregroundStyle(.primary)

            Text("ivi")
                .font(.title2.weight(.semibold))

            Text("Version \(version) (\(build))")
                .font(.caption)
                .foregroundStyle(.secondary)

            Spacer()

            Divider()

            HStack(spacing: 16) {
                Button("Website") {
                    NSWorkspace.shared.open(URL(string: "https://ivi.computer")!)
                }
                .buttonStyle(.link)

                Button("Support") {
                    NSWorkspace.shared.open(URL(string: "https://ivi.computer")!)
                }
                .buttonStyle(.link)

                Button("Licenses") {
                    // TODO: Open licenses window
                }
                .buttonStyle(.link)
            }
            .font(.caption)
            .padding(.bottom, 12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Import for permission checks

import AVFoundation
