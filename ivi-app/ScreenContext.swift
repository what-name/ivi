// Screen context extraction — captures what the user is looking at
// Runs on a background thread via Task.detached, returns structured result

import Foundation
import AppKit
import ApplicationServices

// MARK: - Result type

struct ScreenCaptureResult {
    let context: String       // Full formatted output for LLM (without cursor)
    let fingerprint: String   // For change detection (app + url/title + content hash)
    let cursorContext: String? // Cursor position — sent separately, changes independently
    let systemState: String?           // Running apps + displays
    let systemStateFingerprint: String? // For change detection (app list + display count)
}

// MARK: - AXUIElement helpers

extension AXUIElement: @retroactive Hashable {
    public func hash(into hasher: inout Hasher) { hasher.combine(CFHash(self)) }
    public static func == (lhs: AXUIElement, rhs: AXUIElement) -> Bool { CFEqual(lhs, rhs) }
}

extension AXUIElement {
    func scAttr(_ a: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(self, a as CFString, &v) == .success ? v : nil
    }
    func scPattr(_ a: String, _ p: CFTypeRef) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyParameterizedAttributeValue(self, a as CFString, p, &v) == .success ? v : nil
    }
    func scParamNames() -> [String] {
        var n: CFArray?
        AXUIElementCopyParameterizedAttributeNames(self, &n)
        return (n as? [String]) ?? []
    }
    var scRole: String? { scAttr(kAXRoleAttribute as String) as? String }
    var scTitle: String? { scAttr(kAXTitleAttribute as String) as? String }
    var scValue: String? { scAttr(kAXValueAttribute as String) as? String }
    var scDesc: String? { scAttr(kAXDescriptionAttribute as String) as? String }
    var scChildren: [AXUIElement] { scAttr(kAXChildrenAttribute as String) as? [AXUIElement] ?? [] }
    var scBestText: String? {
        if let s = scValue, !s.isEmpty { return s }
        if let s = scTitle, !s.isEmpty { return s }
        if let s = scDesc, !s.isEmpty { return s }
        return nil
    }
}

// MARK: - Main-thread AppKit snapshot

/// Captures AppKit state (`NSScreen`, `NSEvent`) on the main actor so
/// `ScreenContext.capture()` never touches AppKit from a background thread.
struct MainThreadDisplaySnapshot: Sendable {
    struct DisplayInfo: Sendable {
        let tag: String
        let localizedName: String
        let isBuiltin: Bool
        let width: Int
        let height: Int
        let quartzFrame: CGRect
    }

    let mouseLocation: CGPoint
    let primaryScreenHeight: CGFloat
    let displays: [DisplayInfo]

    @MainActor
    static func capture() -> MainThreadDisplaySnapshot {
        let screens = NSScreen.screens
        let primaryMaxY = screens.first?.frame.maxY ?? 0
        let primaryHeight = screens.first?.frame.height ?? 0
        var displays: [DisplayInfo] = []
        for (i, screen) in screens.enumerated() {
            let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID ?? 0
            let isBuiltin = CGDisplayIsBuiltin(id) != 0
            let f = screen.frame
            displays.append(DisplayInfo(
                tag: "d\(i + 1)",
                localizedName: screen.localizedName,
                isBuiltin: isBuiltin,
                width: Int(f.width),
                height: Int(f.height),
                quartzFrame: CGRect(x: f.minX, y: primaryMaxY - f.maxY, width: f.width, height: f.height)
            ))
        }
        return MainThreadDisplaySnapshot(
            mouseLocation: NSEvent.mouseLocation,
            primaryScreenHeight: primaryHeight,
            displays: displays
        )
    }
}

// MARK: - Main entry point

enum ScreenContext {

    /// Capture the current screen context. Safe to call from a background thread
    /// when given a `MainThreadDisplaySnapshot` captured on `@MainActor`.
    static func capture(snapshot: MainThreadDisplaySnapshot) -> ScreenCaptureResult? {
        guard AXIsProcessTrusted() else { return nil }

        let start = CFAbsoluteTimeGetCurrent()

        guard let target = findTargetApp() else { return nil }
        let otherApps = listVisibleApps(excluding: target.name)

        let app = AXUIElementCreateApplication(target.pid)
        // Activate AX tree (no sleep — apps are already warm in practice)
        let _ = app.scRole
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)

        // Get window
        let axWin: AXUIElement?
        if let w = app.scAttr(kAXFocusedWindowAttribute as String) { axWin = (w as! AXUIElement) }
        else if let w = app.scAttr(kAXMainWindowAttribute as String) { axWin = (w as! AXUIElement) }
        else { axWin = (app.scAttr(kAXWindowsAttribute as String) as? [AXUIElement])?.first }
        guard let window = axWin else { return nil }

        let windowTitle = window.scTitle ?? target.title

        // Selected text
        var selectedText: String? = nil
        if let focused = app.scAttr(kAXFocusedUIElementAttribute as String) {
            let el = focused as! AXUIElement
            if let sel = el.scAttr("AXSelectedText") as? String, !sel.isEmpty {
                selectedText = sel
            }
        }

        // Cursor context
        let cursorContext = getCursorContext(snapshot: snapshot)

        // Find web area
        let webArea = findFirst(root: window, role: "AXWebArea")

        // URL
        var url: String? = nil
        if let wa = webArea, let u = wa.scAttr("AXURL") {
            url = "\(u)".replacingOccurrences(of: ".*string = ", with: "", options: .regularExpression)
                .replacingOccurrences(of: ",.*", with: "", options: .regularExpression)
        }
        if url == nil, let doc = window.scAttr("AXDocument") as? String, !doc.isEmpty {
            url = doc
        }

        // Tabs
        let tabs = extractTabs(window: window, appName: target.name)

        // Headings
        var headings: [String] = []
        if let wa = webArea {
            let pNames = wa.scParamNames()
            if pNames.contains("AXUIElementsForSearchPredicate") {
                let pred: NSDictionary = [
                    "AXSearchKey" as NSString: "AXHeadingSearchKey" as NSString,
                    "AXDirection" as NSString: "AXDirectionNext" as NSString,
                    "AXResultsLimit" as NSString: NSNumber(value: 15),
                    "AXStartElement" as NSString: wa,
                    "AXImmediateDescendantsOnly" as NSString: NSNumber(value: false)
                ]
                if let els = wa.scPattr("AXUIElementsForSearchPredicate", pred) as? [AXUIElement] {
                    for el in els {
                        if let t = el.scBestText, !t.isEmpty {
                            let clean = t.trimmingCharacters(in: .whitespacesAndNewlines)
                            if clean.count < 200 && !headings.contains(clean) {
                                headings.append(clean)
                            }
                        }
                    }
                }
            }
        }

        // Page content via text markers (browser path)
        var pageContent = ""
        if let wa = webArea {
            let pNames = wa.scParamNames()
            if pNames.contains("AXTextMarkerRangeForUIElement") && pNames.contains("AXStringForTextMarkerRange") {
                if let range = wa.scPattr("AXTextMarkerRangeForUIElement", wa),
                   let text = wa.scPattr("AXStringForTextMarkerRange", range) as? String {
                    pageContent = cleanTextMarkers(text)
                }
            }
        }

        // Native app paths (structural matching + flat fallback)
        if pageContent.isEmpty {
            pageContent = extractNativeContent(window: window)
        }

        // Format output (cursor excluded — sent separately for independent dedup)
        let context = formatScreenContext(
            appName: target.name,
            windowTitle: windowTitle,
            url: url,
            selectedText: selectedText,
            cursorContext: nil,
            tabs: tabs,
            headings: headings,
            pageContent: pageContent,
            otherApps: otherApps
        )

        // Fingerprint: app + url/title + hash of content (detects page change, not cursor)
        let contentHash = pageContent.isEmpty ? "" : String(pageContent.hashValue)
        let fingerprint = "\(target.name)|\(url ?? windowTitle)|\(contentHash)"

        let elapsed = (CFAbsoluteTimeGetCurrent() - start) * 1000
        iviSwiftLog("Screen capture: \(context.count) chars, ~\(context.count / 4) tokens, app=\(target.name) (\(String(format: "%.0f", elapsed))ms)")

        let (sysState, sysFp) = captureSystemState(snapshot: snapshot)
        return ScreenCaptureResult(context: context, fingerprint: fingerprint, cursorContext: cursorContext,
                                   systemState: sysState, systemStateFingerprint: sysFp)
    }

    // MARK: - Find target app

    private static func findTargetApp() -> (name: String, title: String, pid: pid_t)? {
        let opts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else { return nil }

        for w in list {
            guard let layer = w[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
            guard let pid = w[kCGWindowOwnerPID as String] as? pid_t else { continue }
            let name = w[kCGWindowOwnerName as String] as? String ?? "Unknown"

            // Skip ivi
            if name == "ivi" { continue }

            // Skip invisible
            if let alpha = w[kCGWindowAlpha as String] as? CGFloat, alpha == 0 { continue }

            // Skip tiny windows
            if let bounds = w[kCGWindowBounds as String] as? [String: CGFloat],
               let bw = bounds["Width"], let bh = bounds["Height"],
               bw * bh < 10000 { continue }

            let title = w[kCGWindowName as String] as? String ?? ""

            return (name, title, pid)
        }
        return nil
    }

    // MARK: - Visible apps list

    private static func listVisibleApps(excluding targetName: String) -> [String] {
        let opts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else { return [] }

        var seen = Set<String>()
        var apps: [String] = []
        for w in list {
            guard let layer = w[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
            let name = w[kCGWindowOwnerName as String] as? String ?? "Unknown"
            if name == "ivi" || name == targetName || seen.contains(name) { continue }
            if let alpha = w[kCGWindowAlpha as String] as? CGFloat, alpha == 0 { continue }
            if let bounds = w[kCGWindowBounds as String] as? [String: CGFloat],
               let bw = bounds["Width"], let bh = bounds["Height"],
               bw * bh < 10000 { continue }
            seen.insert(name)
            apps.append(name)
        }
        return apps
    }

    // MARK: - System state (displays + running apps)

    private static func captureSystemState(snapshot: MainThreadDisplaySnapshot) -> (state: String, fingerprint: String) {
        var lines: [String] = []

        // Displays (pre-captured on main thread)
        let displays = snapshot.displays
        for d in displays {
            let kind = d.isBuiltin ? "built-in" : "external"
            lines.append("\(d.tag) \(d.localizedName) \(kind) \(d.width)x\(d.height)")
        }

        // Windows via CGWindowList (same source as ivi-system window list)
        var windowAppNames: Set<String> = []
        var windowLines: [String] = []
        if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            for entry in list {
                guard let layer = entry[kCGWindowLayer as String] as? Int, layer == 0,
                      let ownerName = entry[kCGWindowOwnerName as String] as? String,
                      let windowID = entry[kCGWindowNumber as String] as? CGWindowID,
                      let bounds = entry[kCGWindowBounds as String] as? [String: CGFloat] else { continue }
                if ownerName == "ivi" { continue }
                let w = bounds["Width"] ?? 0, h = bounds["Height"] ?? 0
                if w < 50 || h < 50 { continue }

                windowAppNames.insert(ownerName)
                let mid = CGPoint(x: (bounds["X"] ?? 0) + w / 2, y: (bounds["Y"] ?? 0) + h / 2)
                let dTag = displays.first(where: { $0.quartzFrame.contains(mid) })?.tag ?? displays.first?.tag ?? "d1"
                let title = entry[kCGWindowName as String] as? String ?? ""
                let suffix = (!title.isEmpty && title != ownerName) ? " \(title)" : ""
                windowLines.append("\(dTag) w\(windowID) \(ownerName)\(suffix)")
            }
        }

        if !windowLines.isEmpty {
            lines.append("")
            lines.append(contentsOf: windowLines)
        }

        // Apps running but without visible windows
        let allApps = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.localizedName != nil && $0.localizedName != "ivi" }
            .compactMap { $0.localizedName }
            .sorted()
        let backgroundApps = allApps.filter { !windowAppNames.contains($0) }
        if !backgroundApps.isEmpty {
            lines.append("")
            lines.append("Apps without windows: \(backgroundApps.joined(separator: ", "))")
        }

        let state = lines.joined(separator: "\n")
        let fingerprint = "\(windowLines.joined(separator: "|"))|\(allApps.joined(separator: ","))|\(displays.count)"
        return (state, fingerprint)
    }

    // MARK: - BFS helpers

    private static func findFirst(root: AXUIElement, role target: String, maxScan: Int = 5000) -> AXUIElement? {
        var queue: [AXUIElement] = [root]
        var visited = Set<AXUIElement>()
        var n = 0
        while !queue.isEmpty && n < maxScan {
            let el = queue.removeFirst()
            guard !visited.contains(el) else { continue }
            visited.insert(el); n += 1
            if el.scRole == target { return el }
            for k in el.scChildren.prefix(300) { queue.append(k) }
        }
        return nil
    }

    private static func findAll(root: AXUIElement, role target: String, limit: Int = 5, maxScan: Int = 5000) -> [AXUIElement] {
        var queue: [AXUIElement] = [root]
        var visited = Set<AXUIElement>()
        var found: [AXUIElement] = []
        var n = 0
        while !queue.isEmpty && found.count < limit && n < maxScan {
            let el = queue.removeFirst()
            guard !visited.contains(el) else { continue }
            visited.insert(el); n += 1
            if el.scRole == target { found.append(el) }
            for k in el.scChildren.prefix(300) { queue.append(k) }
        }
        return found
    }

    private static func collectByRole(root: AXUIElement, roles: Set<String>, maxScan: Int = 5000) -> [(role: String, text: String, depth: Int)] {
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var visited = Set<AXUIElement>()
        var results: [(String, String, Int)] = []
        var n = 0
        while !queue.isEmpty && n < maxScan {
            let (el, d) = queue.removeFirst()
            guard !visited.contains(el) else { continue }
            visited.insert(el); n += 1
            let role = el.scRole ?? ""
            if roles.contains(role), let t = el.scBestText, !t.isEmpty {
                results.append((role, t, d))
            }
            for k in el.scChildren.prefix(300) { queue.append((k, d + 1)) }
        }
        return results
    }

    // MARK: - Text cleanup

    private static func cleanTextMarkers(_ raw: String) -> String {
        var s = raw
        s = s.replacingOccurrences(of: "\u{FFFC}", with: " ")
        let lines = s.components(separatedBy: "\n").map { line in
            line.replacingOccurrences(of: "  +", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        }
        var cleaned: [String] = []
        var lastEmpty = false
        for line in lines {
            if line.isEmpty {
                if !lastEmpty { cleaned.append("") }
                lastEmpty = true
            } else {
                cleaned.append(line)
                lastEmpty = false
            }
        }
        return cleaned.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Browser tab extraction

    private static func extractTabs(window: AXUIElement, appName: String) -> [String] {
        var tabs: [String] = []
        var queue: [(AXUIElement, Int)] = [(window, 0)]
        var visited = Set<AXUIElement>()
        var n = 0
        while !queue.isEmpty && n < 3000 {
            let (el, d) = queue.removeFirst()
            guard !visited.contains(el) else { continue }
            visited.insert(el); n += 1
            let role = el.scRole ?? ""
            if role == "AXWebArea" { continue }

            if role == "AXRadioButton" || (role == "AXButton" && appName == "Arc") {
                if let t = el.scTitle ?? el.scDesc, !t.isEmpty,
                   !["Hide sidebar", "Go back", "Go forward", "Reload", "Close", "New Tab",
                     "Home", "Gift Arc", "More", "Share", "show sidebar", "Tab Overview",
                     "new tab", "add", "Page Menu", "Tab Group picker", "Add page to Reading List",
                     "Translation Available", "Reload this page",
                     "Back", "Forward", "Reload", "Ask Google", "Bookmark this tab",
                     "Chris", "Tab groups", "Search tabs", "New Tab"].contains(t),
                   !t.hasPrefix("More actions"),
                   !t.hasPrefix("this button"),
                   !t.contains("Has access to this site"),
                   t.count > 3 {
                    if !tabs.contains(t) {
                        tabs.append(t)
                    }
                }
            }
            for k in el.scChildren.prefix(200) { queue.append((k, d + 1)) }
        }
        return tabs
    }

    // MARK: - Cursor context

    /// True if the topmost visible window at the given Quartz point belongs to ivi itself.
    /// Checking this BEFORE calling `AXUIElementCopyElementAtPosition` prevents macOS
    /// Accessibility from hitting ivi's own SwiftUI/AppKit windows on a background thread
    /// (which throws `NSWindow geometry should only be modified on the main thread` and
    /// can deadlock SwiftUI's `UpdateGroup` lock).
    private static func isCursorOverOwnWindow(axPoint: CGPoint, ownPID: pid_t) -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        for w in list {
            if let alpha = w[kCGWindowAlpha as String] as? CGFloat, alpha == 0 { continue }
            guard let bounds = w[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = bounds["X"], let y = bounds["Y"],
                  let width = bounds["Width"], let height = bounds["Height"],
                  width > 1, height > 1 else { continue }
            let rect = CGRect(x: x, y: y, width: width, height: height)
            if rect.contains(axPoint) {
                let pid = w[kCGWindowOwnerPID as String] as? pid_t ?? -1
                return pid == ownPID
            }
        }
        return false
    }

    private static func getCursorContext(snapshot: MainThreadDisplaySnapshot) -> String? {
        guard snapshot.primaryScreenHeight > 0 else { return nil }
        let mouse = snapshot.mouseLocation
        // AX uses top-left origin; NSEvent uses bottom-left. Flip Y using primary screen height.
        let axX = Float(mouse.x)
        let axY = Float(snapshot.primaryScreenHeight - mouse.y)

        let iviPID = ProcessInfo.processInfo.processIdentifier
        if isCursorOverOwnWindow(axPoint: CGPoint(x: CGFloat(axX), y: CGFloat(axY)), ownPID: iviPID) {
            return nil
        }

        let systemWide = AXUIElementCreateSystemWide()
        var element: AXUIElement?
        let result = AXUIElementCopyElementAtPosition(systemWide, axX, axY, &element)
        guard result == .success, let el = element else { return nil }

        // Walk up to find the app this element belongs to
        var cursorAppName: String? = nil
        var checkEl: AXUIElement? = el
        for _ in 0..<50 {
            guard let c = checkEl else { break }
            if c.scRole == "AXApplication" {
                var elPID: pid_t = 0
                AXUIElementGetPid(c, &elPID)
                if elPID == iviPID { return nil }
                cursorAppName = c.scTitle
                break
            }
            if let p = c.scAttr(kAXParentAttribute as String) {
                checkEl = (p as! AXUIElement)
            } else { break }
        }

        // Direct element text
        let directText = el.scBestText ?? ""

        // Walk up to find semantic container
        var bestContext = directText
        var current: AXUIElement? = el
        for _ in 1...25 {
            guard let c = current, let p = c.scAttr(kAXParentAttribute as String) else { break }
            let parent = p as! AXUIElement
            let pRole = parent.scRole ?? ""
            let pSubrole = parent.scAttr(kAXSubroleAttribute as String) as? String ?? ""
            let pTitle = parent.scTitle ?? ""

            if ["AXWebArea", "AXWindow", "AXApplication"].contains(pRole) { break }

            let isContainer = ["AXDocumentArticle", "AXOutlineRow"].contains(pSubrole) ||
                              ["AXRow", "AXCell"].contains(pRole) ||
                              (pTitle.count > 20 && pRole == "AXGroup")

            if isContainer {
                let children = collectByRole(root: parent, roles: [
                    "AXStaticText", "AXHeading", "AXLink", "AXImage"
                ], maxScan: 100)
                var seen = Set<String>()
                var texts: [String] = []
                if !pTitle.isEmpty { texts.append(pTitle); seen.insert(pTitle) }
                for (_, text, _) in children {
                    let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if clean.count >= 2 && !seen.contains(clean) {
                        seen.insert(clean)
                        texts.append(String(clean.prefix(200)))
                    }
                }
                if !texts.isEmpty {
                    bestContext = texts.joined(separator: " — ")
                }
                break
            }

            if bestContext.isEmpty && !pTitle.isEmpty {
                bestContext = pTitle
            }

            current = parent
        }

        if bestContext.isEmpty { return nil }
        // Prepend app name if cursor is over a different app than the active one
        let text = String(bestContext.prefix(500))
        if let appName = cursorAppName {
            return "(\(appName)) \(text)"
        }
        return text
    }

    // MARK: - Native app content extraction

    private static func extractNativeContent(window: AXUIElement) -> String {
        // BEST-EFFORT STRUCTURAL MATCHING
        var sidebarItems: [String] = []
        var contentItems: [String] = []
        var structuralMatch = false

        let splitGroups = findAll(root: window, role: "AXSplitGroup", limit: 3, maxScan: 500)
        for sg in splitGroups {
            let kids = sg.scChildren
            var sidebarEl: AXUIElement? = nil
            var contentEl: AXUIElement? = nil

            for kid in kids {
                let kidRole = kid.scRole ?? ""
                let kidIdent = kid.scAttr("AXIdentifier") as? String ?? ""

                if sidebarEl == nil {
                    if kidRole == "AXOutline" || kidIdent.lowercased().contains("sidebar") {
                        sidebarEl = kid
                        continue
                    }
                    if kidRole == "AXScrollArea" {
                        let innerSidebar = findFirst(root: kid, role: "AXOutline", maxScan: 50)
                        if innerSidebar != nil {
                            sidebarEl = kid
                            continue
                        }
                    }
                }

                if contentEl == nil && kid !== sidebarEl {
                    if kidRole == "AXSplitGroup" {
                        let innerScroll = findFirst(root: kid, role: "AXScrollArea", maxScan: 20)
                        if innerScroll != nil { contentEl = innerScroll }
                        else { contentEl = kid }
                    } else if kidRole == "AXScrollArea" || kidRole == "AXList" {
                        contentEl = kid
                    }
                }
            }

            if sidebarEl != nil || contentEl != nil {
                structuralMatch = true

                if let sb = sidebarEl {
                    let sbElements = collectByRole(root: sb, roles: ["AXStaticText", "AXImage"], maxScan: 200)
                    let skipSidebar: Set<String> = [
                        "clock", "trash", "document", "move", "home", "iCloud",
                        "Arrow Down Circle", "Shared Folder", "Tags",
                        "Red", "Orange", "Yellow", "Green", "Blue", "Purple", "Gray", "Grey"
                    ]
                    var seen = Set<String>()
                    for (_, text, _) in sbElements {
                        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if clean.count < 2 || seen.contains(clean) || skipSidebar.contains(clean) { continue }
                        if ["Favorites", "Locations", "Recents", "Shared"].contains(clean) { continue }
                        seen.insert(clean)
                        sidebarItems.append(clean)
                    }
                }

                if let ct = contentEl {
                    let ctElements = collectByRole(root: ct, roles: [
                        "AXStaticText", "AXImage", "AXHeading", "AXLink", "AXButton"
                    ], maxScan: 2000)
                    var seen = Set<String>()
                    for (_, text, _) in ctElements {
                        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if clean.count < 2 || seen.contains(clean) { continue }
                        seen.insert(clean)
                        contentItems.append(clean)
                    }
                }
                break
            }
        }

        // AXIdentifier-based sidebar detection (e.g. WhatsApp)
        if !structuralMatch {
            var queue: [AXUIElement] = [window]
            var visited = Set<AXUIElement>()
            var n = 0
            while !queue.isEmpty && n < 500 {
                let el = queue.removeFirst()
                guard !visited.contains(el) else { continue }
                visited.insert(el); n += 1
                let ident = el.scAttr("AXIdentifier") as? String ?? ""
                if ident.lowercased().contains("sidebar") {
                    structuralMatch = true
                    let sbElements = collectByRole(root: el, roles: ["AXStaticText", "AXButton"], maxScan: 200)
                    var seen = Set<String>()
                    for (_, text, _) in sbElements {
                        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if clean.count >= 2 && !seen.contains(clean) {
                            seen.insert(clean)
                            sidebarItems.append(clean)
                        }
                    }
                    break
                }
                if el.scRole == "AXWebArea" { continue }
                for k in el.scChildren.prefix(100) { queue.append(k) }
            }

            if structuralMatch {
                let allElements = collectByRole(root: window, roles: [
                    "AXStaticText", "AXImage", "AXHeading", "AXLink", "AXButton", "AXTextArea"
                ])
                let sidebarSet = Set(sidebarItems)
                var seen = Set<String>()
                for (_, text, _) in allElements {
                    let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if clean.count < 2 || seen.contains(clean) || sidebarSet.contains(clean) { continue }
                    seen.insert(clean)
                    contentItems.append(clean)
                }
            }
        }

        if structuralMatch && !contentItems.isEmpty {
            var lines: [String] = []
            if !sidebarItems.isEmpty {
                lines.append("Navigation: \(sidebarItems.joined(separator: ", "))")
                lines.append("")
            }
            for item in contentItems {
                lines.append(item)
            }
            return lines.joined(separator: "\n")
        }

        // FLAT FALLBACK
        let elements = collectByRole(root: window, roles: [
            "AXStaticText", "AXHeading", "AXLink", "AXButton", "AXTextField", "AXTextArea", "AXImage"
        ])
        var seen = Set<String>()
        var lines: [String] = []
        for (role, text, _) in elements {
            let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if clean.count < 2 || seen.contains(clean) { continue }
            seen.insert(clean)
            switch role {
            case "AXHeading": lines.append("## \(clean)")
            case "AXLink": lines.append("[\(clean)]")
            case "AXButton": lines.append("(\(clean))")
            case "AXImage":
                let skipIcons: Set<String> = ["clock", "trash", "document", "move", "home", "iCloud", "Arrow Down Circle", "Shared Folder"]
                if !skipIcons.contains(clean) { lines.append(clean) }
            case "AXTextArea":
                let display = clean.count > 5000 ? String(clean.suffix(5000)) : clean
                lines.append(display)
            default: lines.append(clean)
            }
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Format output

    private static func formatScreenContext(
        appName: String,
        windowTitle: String,
        url: String?,
        selectedText: String?,
        cursorContext: String?,
        tabs: [String],
        headings: [String],
        pageContent: String,
        otherApps: [String] = []
    ) -> String {
        var out = ""

        out += "App: \(appName)\n"
        if !windowTitle.isEmpty { out += "Window: \(windowTitle)\n" }
        if !otherApps.isEmpty { out += "Also open: \(otherApps.joined(separator: ", "))\n" }
        if let url = url { out += "URL: \(url)\n" }
        if let sel = selectedText, !sel.isEmpty {
            out += "Selected: \(sel)\n"
        }
        if let cursor = cursorContext, !cursor.isEmpty {
            out += "Cursor on: \(cursor)\n"
        }

        if !tabs.isEmpty {
            let tabList = tabs.joined(separator: " | ")
            out += "Tabs: \(tabList)\n"
        }

        if !headings.isEmpty {
            out += "\nPage structure:\n"
            for h in headings {
                out += "- \(h)\n"
            }
        }

        if !pageContent.isEmpty {
            out += "\nContent:\n"
            out += pageContent
            out += "\n"
        }

        return out
    }
}

// MARK: - Logging helper (matches SidecarService pattern)

private func iviSwiftLog(_ message: String) {
    let logDir = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Logs/ivi")
    try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
    let logFile = logDir.appendingPathComponent("swift.log")
    let df = DateFormatter()
    df.dateFormat = "HH:mm:ss.SSS"
    let line = "[\(df.string(from: Date()))] \(message)\n"
    guard let data = line.data(using: .utf8) else { return }
    if let fp = fopen(logFile.path, "a") {
        fwrite((data as NSData).bytes, 1, data.count, fp)
        fclose(fp)
    }
}
