import AppKit
import ArgumentParser
import CoreGraphics

struct Window: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Window management across displays.",
        subcommands: [List.self, Move.self, Tile.self, Fullscreen.self, Resize.self, Focus.self, Minimize.self, Close.self]
    )
}

// MARK: - Shared types

private struct DisplayInfo {
    let id: CGDirectDisplayID
    let tag: String  // d1, d2, ...
    let name: String
    let width: Int
    let height: Int
    let isBuiltin: Bool
    let frame: CGRect          // Full frame (AppKit coords)
    let visibleFrame: CGRect   // Usable area minus menu bar + dock (AppKit coords)
}

// Coordinate system conversion: AppKit (bottom-left origin) ↔ Quartz/AX (top-left origin)
// From Rectangle (rxhanson/Rectangle) — battle-tested in millions of installs.
private func primaryScreenMaxY() -> CGFloat {
    NSScreen.screens.first?.frame.maxY ?? 0
}

private extension CGPoint {
    var screenFlipped: CGPoint { CGPoint(x: x, y: primaryScreenMaxY() - y) }
}

private extension CGRect {
    var screenFlipped: CGRect {
        CGRect(origin: CGPoint(x: origin.x, y: primaryScreenMaxY() - maxY), size: size)
    }
}

private struct WindowInfo {
    var tag: String  // w1, w2, ... — assigned after stable sort
    let appName: String
    let title: String
    let pid: pid_t
    let windowID: CGWindowID
    let displayTag: String
    let bounds: CGRect
    let isFullscreen: Bool
}

// MARK: - List

extension Window {

    struct List: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List all displays and visible windows.")

        mutating func run() throws {
            let displays = getDisplays()
            let windows = getWindows(displays: displays)

            if displays.isEmpty {
                throw ExitError("No displays found.")
            }

            for d in displays {
                let kind = d.isBuiltin ? "built-in" : connectionType(d.id)
                print("\(d.tag) \(d.name) \(kind) \(d.width)x\(d.height)")
            }

            if !windows.isEmpty {
                print("")
                for w in windows {
                    let title = (w.title.isEmpty || w.title == w.appName) ? "" : " \(w.title)"
                    print("\(w.displayTag) \(w.tag) \(w.appName)\(title)")
                }
            }
        }
    }
}

// MARK: - Move

extension Window {

    struct Move: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Move a window to a display or specific position.")

        @Argument(help: "App name or window ID (e.g. vlc or w2).")
        var target: String

        @Argument(help: "Target display (e.g. d1) or X coordinate.")
        var displayOrX: String

        @Argument(help: "Y coordinate (when positioning by x,y).")
        var y: Int?

        mutating func run() throws {
            let displays = getDisplays()
            let windows = getWindows(displays: displays)

            let matched = resolveWindow(target: target, windows: windows)
            guard let win = matched.window else {
                throw ExitError(matched.error ?? "No window found for \"\(target)\".")
            }

            let app = AXUIElementCreateApplication(win.pid)
            guard let axWindow = findAXWindow(app: app, windowID: win.windowID) else {
                throw ExitError("Cannot access \(win.appName) window. Check Accessibility permission.")
            }

            var point: CGPoint
            var label: String

            if let targetDisplay = displays.first(where: { $0.tag == displayOrX.lowercased() }) {
                // Move to usable top-left of target display (below menu bar, beside dock)
                // visibleFrame is AppKit coords → flip to Quartz for AX
                let usable = targetDisplay.visibleFrame.screenFlipped
                point = usable.origin
                label = targetDisplay.tag
            } else if let x = Int(displayOrX), let yVal = y {
                // Position at specific Quartz coordinates (AX native)
                point = CGPoint(x: CGFloat(x), y: CGFloat(yVal))
                label = "\(x),\(yVal)"
            } else {
                let available = displays.map(\.tag).joined(separator: ", ")
                throw ExitError("Unknown display \"\(displayOrX)\". Available: \(available). Or use: move <target> <x> <y>")
            }

            setAXPosition(axWindow, point: point)
            print("Moved \(win.appName) to \(label)")
        }
    }
}

// MARK: - Tile

extension Window {

    struct Tile: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Tile a window to a screen region (left, right, top, bottom, maximize).")

        @Argument(help: "Region: left, right, top, bottom, maximize.")
        var region: String

        @Argument(help: "App name or window ID.")
        var target: String

        @Argument(help: "Target display (optional, defaults to window's current display).")
        var display: String?

        mutating func run() throws {
            let displays = getDisplays()
            let windows = getWindows(displays: displays)

            let matched = resolveWindow(target: target, windows: windows)
            guard let win = matched.window else {
                throw ExitError(matched.error ?? "No window found for \"\(target)\".")
            }

            // Determine target display
            let targetDisplay: DisplayInfo
            if let d = display, let found = displays.first(where: { $0.tag == d.lowercased() }) {
                targetDisplay = found
            } else if let current = displays.first(where: { $0.tag == win.displayTag }) {
                targetDisplay = current
            } else {
                targetDisplay = displays[0]
            }

            // Usable area in Quartz coords (below menu bar, beside dock)
            let usable = targetDisplay.visibleFrame.screenFlipped

            let halfW = floor(usable.width / 2)
            let halfH = floor(usable.height / 2)

            let frame: CGRect
            switch region.lowercased() {
            case "left":
                frame = CGRect(x: usable.minX, y: usable.minY, width: halfW, height: usable.height)
            case "right":
                frame = CGRect(x: usable.minX + halfW, y: usable.minY, width: usable.width - halfW, height: usable.height)
            case "top":
                frame = CGRect(x: usable.minX, y: usable.minY, width: usable.width, height: halfH)
            case "bottom":
                frame = CGRect(x: usable.minX, y: usable.minY + halfH, width: usable.width, height: usable.height - halfH)
            case "top-left", "topleft":
                frame = CGRect(x: usable.minX, y: usable.minY, width: halfW, height: halfH)
            case "top-right", "topright":
                frame = CGRect(x: usable.minX + halfW, y: usable.minY, width: usable.width - halfW, height: halfH)
            case "bottom-left", "bottomleft":
                frame = CGRect(x: usable.minX, y: usable.minY + halfH, width: halfW, height: usable.height - halfH)
            case "bottom-right", "bottomright":
                frame = CGRect(x: usable.minX + halfW, y: usable.minY + halfH, width: usable.width - halfW, height: usable.height - halfH)
            case "maximize", "max":
                frame = usable
            case "center":
                let w = usable.width * 0.6
                let h = usable.height * 0.7
                frame = CGRect(x: usable.minX + (usable.width - w) / 2, y: usable.minY + (usable.height - h) / 2, width: w, height: h)
            default:
                throw ExitError("Unknown region \"\(region)\". Options: left, right, top, bottom, top-left, top-right, bottom-left, bottom-right, maximize, center")
            }

            let app = AXUIElementCreateApplication(win.pid)
            guard let axWindow = findAXWindow(app: app, windowID: win.windowID) else {
                throw ExitError("Cannot access \(win.appName) window. Check Accessibility permission.")
            }

            setAXFrame(axWindow, origin: frame.origin, size: frame.size, pid: win.pid)
            print("Tiled \(win.appName) \(region) on \(targetDisplay.tag)")
        }
    }
}

// MARK: - Fullscreen

extension Window {

    struct Fullscreen: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Toggle fullscreen on a window.")

        @Argument(help: "App name or window ID (e.g. vlc or w2).")
        var target: String

        mutating func run() throws {
            let displays = getDisplays()
            let windows = getWindows(displays: displays)

            let matched = resolveWindow(target: target, windows: windows)
            guard let win = matched.window else {
                throw ExitError(matched.error ?? "No window found for \"\(target)\".")
            }

            let app = AXUIElementCreateApplication(win.pid)
            guard let axWindow = findAXWindow(app: app, windowID: win.windowID) else {
                throw ExitError("Cannot access \(win.appName) window. Check Accessibility permission.")
            }

            // Try AX fullscreen attribute first
            var currentValue: AnyObject?
            let getResult = AXUIElementCopyAttributeValue(axWindow, "AXFullScreen" as CFString, &currentValue)

            if getResult == .success, let current = currentValue as? Bool {
                let newValue = !current
                let setResult = AXUIElementSetAttributeValue(axWindow, "AXFullScreen" as CFString, newValue as CFBoolean)
                if setResult == .success {
                    print("\(win.appName) is now \(newValue ? "fullscreen" : "windowed")")
                    return
                }
            }

            // Fallback: send Ctrl+Cmd+F via CGEvent to the app's PID
            let keyF: CGKeyCode = 3
            guard let down = CGEvent(keyboardEventSource: nil, virtualKey: keyF, keyDown: true),
                  let up = CGEvent(keyboardEventSource: nil, virtualKey: keyF, keyDown: false) else {
                throw ExitError("Failed to create keyboard event.")
            }
            down.flags = [.maskControl, .maskCommand]
            up.flags = [.maskControl, .maskCommand]
            down.postToPid(win.pid)
            up.postToPid(win.pid)

            print("Sent fullscreen toggle to \(win.appName)")
        }
    }
}

// MARK: - Resize

extension Window {

    struct Resize: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Resize a window.")

        @Argument(help: "App name or window ID.")
        var target: String

        @Argument(help: "Width in points.")
        var width: Int

        @Argument(help: "Height in points.")
        var height: Int

        mutating func run() throws {
            let displays = getDisplays()
            let windows = getWindows(displays: displays)

            let matched = resolveWindow(target: target, windows: windows)
            guard let win = matched.window else {
                throw ExitError(matched.error ?? "No window found for \"\(target)\".")
            }

            let app = AXUIElementCreateApplication(win.pid)
            guard let axWindow = findAXWindow(app: app, windowID: win.windowID) else {
                throw ExitError("Cannot access \(win.appName) window. Check Accessibility permission.")
            }

            setAXSize(axWindow, size: CGSize(width: CGFloat(width), height: CGFloat(height)))
            print("Resized \(win.appName) to \(width)x\(height)")
        }
    }
}

// MARK: - Focus

extension Window {

    struct Focus: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Bring a window to front.")

        @Argument(help: "App name or window ID.")
        var target: String

        mutating func run() throws {
            let displays = getDisplays()
            let windows = getWindows(displays: displays)

            let matched = resolveWindow(target: target, windows: windows)
            guard let win = matched.window else {
                throw ExitError(matched.error ?? "No window found for \"\(target)\".")
            }

            let app = AXUIElementCreateApplication(win.pid)
            guard let axWindow = findAXWindow(app: app, windowID: win.windowID) else {
                throw ExitError("Cannot access \(win.appName) window. Check Accessibility permission.")
            }

            AXUIElementPerformAction(axWindow, kAXRaiseAction as CFString)

            if let runningApp = NSRunningApplication(processIdentifier: win.pid) {
                runningApp.activate()
            }

            print("Focused \(win.appName)")
        }
    }
}

// MARK: - Minimize

extension Window {

    struct Minimize: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Minimize a window.")

        @Argument(help: "App name or window ID.")
        var target: String

        mutating func run() throws {
            let displays = getDisplays()
            let windows = getWindows(displays: displays)

            let matched = resolveWindow(target: target, windows: windows)
            guard let win = matched.window else {
                throw ExitError(matched.error ?? "No window found for \"\(target)\".")
            }

            let app = AXUIElementCreateApplication(win.pid)
            guard let axWindow = findAXWindow(app: app, windowID: win.windowID) else {
                throw ExitError("Cannot access \(win.appName) window. Check Accessibility permission.")
            }

            let result = AXUIElementSetAttributeValue(axWindow, kAXMinimizedAttribute as CFString, true as CFBoolean)
            guard result == .success else {
                throw ExitError("Failed to minimize \(win.appName): AX error \(result.rawValue)")
            }

            print("Minimized \(win.appName)")
        }
    }
}

// MARK: - Close

extension Window {

    struct Close: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Close a window.")

        @Argument(help: "App name or window ID.")
        var target: String

        mutating func run() throws {
            let displays = getDisplays()
            let windows = getWindows(displays: displays)

            let matched = resolveWindow(target: target, windows: windows)
            guard let win = matched.window else {
                throw ExitError(matched.error ?? "No window found for \"\(target)\".")
            }

            let app = AXUIElementCreateApplication(win.pid)
            guard let axWindow = findAXWindow(app: app, windowID: win.windowID) else {
                throw ExitError("Cannot access \(win.appName) window. Check Accessibility permission.")
            }

            var closeButton: AnyObject?
            let getResult = AXUIElementCopyAttributeValue(axWindow, kAXCloseButtonAttribute as CFString, &closeButton)
            guard getResult == .success else {
                throw ExitError("Cannot find close button for \(win.appName).")
            }

            let pressResult = AXUIElementPerformAction(closeButton as! AXUIElement, kAXPressAction as CFString)
            guard pressResult == .success else {
                throw ExitError("Failed to close \(win.appName): AX error \(pressResult.rawValue)")
            }

            print("Closed \(win.appName)")
        }
    }
}

// MARK: - Display helpers

private func getDisplays() -> [DisplayInfo] {
    var result: [DisplayInfo] = []
    for (i, screen) in NSScreen.screens.enumerated() {
        let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID ?? 0
        let isBuiltin = CGDisplayIsBuiltin(id) != 0
        let name = screen.localizedName
        let frame = screen.frame
        result.append(DisplayInfo(
            id: id,
            tag: "d\(i + 1)",
            name: name,
            width: Int(frame.width),
            height: Int(frame.height),
            isBuiltin: isBuiltin,
            frame: frame,
            visibleFrame: screen.visibleFrame
        ))
    }
    return result
}

private func connectionType(_ displayID: CGDirectDisplayID) -> String {
    return "external"
}

// MARK: - Window helpers

private func getWindows(displays: [DisplayInfo], includeOffScreen: Bool = false) -> [WindowInfo] {
    let opts: CGWindowListOption = includeOffScreen
        ? [.optionAll, .excludeDesktopElements]
        : [.optionOnScreenOnly, .excludeDesktopElements]
    guard let list = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else { return [] }

    var result: [WindowInfo] = []

    for entry in list {
        guard let layer = entry[kCGWindowLayer as String] as? Int, layer == 0,
              let pid = entry[kCGWindowOwnerPID as String] as? pid_t,
              let ownerName = entry[kCGWindowOwnerName as String] as? String,
              let windowID = entry[kCGWindowNumber as String] as? CGWindowID,
              let boundsDict = entry[kCGWindowBounds as String] as? [String: CGFloat] else {
            continue
        }

        // Skip ivi itself
        if ownerName == "ivi" { continue }

        let bounds = CGRect(
            x: boundsDict["X"] ?? 0, y: boundsDict["Y"] ?? 0,
            width: boundsDict["Width"] ?? 0, height: boundsDict["Height"] ?? 0
        )

        // Skip tiny windows (menu extras, status items, etc.)
        if bounds.width < 50 || bounds.height < 50 { continue }

        let title = entry[kCGWindowName as String] as? String ?? ""
        let displayTag = displayForPoint(CGPoint(x: bounds.midX, y: bounds.midY), displays: displays)

        // Check fullscreen: window fills entire display
        let isFullscreen: Bool = {
            guard let d = displays.first(where: { $0.tag == displayTag }) else { return false }
            return abs(bounds.width - d.frame.width) < 2 && abs(bounds.height - d.frame.height) < 2
        }()

        result.append(WindowInfo(
            tag: "",  // assigned after sorting
            appName: ownerName,
            title: title,
            pid: pid,
            windowID: windowID,
            displayTag: displayTag,
            bounds: bounds,
            isFullscreen: isFullscreen
        ))
    }

    // Tag = CGWindowID (stable for the window's entire lifetime)
    for i in result.indices {
        result[i].tag = "w\(result[i].windowID)"
    }

    return result
}

private func displayForPoint(_ point: CGPoint, displays: [DisplayInfo]) -> String {
    // CGWindowList bounds are Quartz coords (top-left origin).
    // NSScreen.frame is AppKit coords → flip to Quartz for comparison.
    for d in displays {
        let quartzRect = d.frame.screenFlipped
        if quartzRect.contains(point) {
            return d.tag
        }
    }
    return displays.first?.tag ?? "d1"
}

// MARK: - Window resolution

private struct ResolveResult {
    let window: WindowInfo?
    let error: String?
}

private func resolveWindow(target: String, windows: [WindowInfo]) -> ResolveResult {
    let t = target.lowercased()

    // Match by tag (w1, w2, ...)
    if t.hasPrefix("w"), let _ = Int(t.dropFirst()) {
        if let win = windows.first(where: { $0.tag == t }) {
            return ResolveResult(window: win, error: nil)
        }
        return ResolveResult(window: nil, error: "No window with ID \"\(target)\". Use `window list` to see current IDs.")
    }

    // Fuzzy match by app name
    let matches = windows.filter { $0.appName.lowercased().contains(t) }

    if matches.count == 1 {
        return ResolveResult(window: matches[0], error: nil)
    } else if matches.count > 1 {
        let options = matches.map { "\($0.tag) \($0.appName) \($0.title)" }.joined(separator: ", ")
        return ResolveResult(window: nil, error: "Multiple windows match \"\(target)\": \(options)")
    }

    return ResolveResult(window: nil, error: "No window found for \"\(target)\".")
}

// MARK: - AX helpers

private func findAXWindow(app: AXUIElement, windowID: CGWindowID) -> AXUIElement? {
    // kAXChildrenAttribute filtered to AXWindow role — more reliable than kAXWindowsAttribute
    // which can return non-window elements on some macOS versions.
    var childrenRef: AnyObject?
    guard AXUIElementCopyAttributeValue(app, kAXChildrenAttribute as CFString, &childrenRef) == .success,
          let children = childrenRef as? [AXUIElement] else {
        return nil
    }

    let axWindows = children.filter { child in
        var roleRef: AnyObject?
        AXUIElementCopyAttributeValue(child, kAXRoleAttribute as CFString, &roleRef)
        return (roleRef as? String) == (kAXWindowRole as String)
    }

    guard !axWindows.isEmpty else { return nil }

    // Try matching by CGWindowID via private _AXUIElementGetWindow
    if let sym = dlsym(dlopen(nil, RTLD_LAZY), "_AXUIElementGetWindow") {
        typealias GetWindowFunc = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
        let fn = unsafeBitCast(sym, to: GetWindowFunc.self)
        for axWindow in axWindows {
            var wid: CGWindowID = 0
            if fn(axWindow, &wid) == .success && wid == windowID {
                return axWindow
            }
        }
    }

    return axWindows.first
}

private func setAXFrame(_ axWindow: AXUIElement, origin: CGPoint, size: CGSize, pid: pid_t) {
    // Disable AXEnhancedUserInterface on the APPLICATION element (not window).
    // When enabled (by Chrome, Electron, screen readers), macOS animates AX changes
    // which breaks timing of the multi-step S-P-S resize pattern.
    let appElement = AXUIElementCreateApplication(pid)
    var enhancedRef: AnyObject?
    AXUIElementCopyAttributeValue(appElement, "AXEnhancedUserInterface" as CFString, &enhancedRef)
    let wasEnhanced = (enhancedRef as? Bool) == true
    if wasEnhanced {
        AXUIElementSetAttributeValue(appElement, "AXEnhancedUserInterface" as CFString, false as CFBoolean)
    }

    var s = size; var p = origin
    if let sv = AXValueCreate(.cgSize, &s) { AXUIElementSetAttributeValue(axWindow, kAXSizeAttribute as CFString, sv) }
    if let pv = AXValueCreate(.cgPoint, &p) { AXUIElementSetAttributeValue(axWindow, kAXPositionAttribute as CFString, pv) }
    if let sv = AXValueCreate(.cgSize, &s) { AXUIElementSetAttributeValue(axWindow, kAXSizeAttribute as CFString, sv) }

    if wasEnhanced {
        AXUIElementSetAttributeValue(appElement, "AXEnhancedUserInterface" as CFString, true as CFBoolean)
    }
}

private func setAXPosition(_ axWindow: AXUIElement, point: CGPoint) {
    var p = point
    if let pv = AXValueCreate(.cgPoint, &p) { AXUIElementSetAttributeValue(axWindow, kAXPositionAttribute as CFString, pv) }
}

private func setAXSize(_ axWindow: AXUIElement, size: CGSize) {
    var s = size
    if let sv = AXValueCreate(.cgSize, &s) { AXUIElementSetAttributeValue(axWindow, kAXSizeAttribute as CFString, sv) }
}
