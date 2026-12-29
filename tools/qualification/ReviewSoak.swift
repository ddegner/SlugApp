import AppKit
import ApplicationServices
import Foundation

func ax(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
    var value: CFTypeRef?
    AXUIElementCopyAttributeValue(element, key as CFString, &value)
    return value
}
func elements(_ root: AXUIElement, depth: Int = 0) -> [AXUIElement] {
    guard depth < 18 else { return [] }
    return [root] + (ax(root, kAXChildrenAttribute) as? [AXUIElement] ?? []).flatMap { elements($0, depth: depth + 1) }
}
func label(_ e: AXUIElement) -> String {
    [kAXTitleAttribute, kAXDescriptionAttribute].compactMap { ax(e, $0) as? String }.joined(separator: " | ")
}
func rect(_ e: AXUIElement) -> CGRect {
    var p = CGPoint.zero, s = CGSize.zero
    if let v = ax(e, kAXPositionAttribute) { AXValueGetValue(v as! AXValue, .cgPoint, &p) }
    if let v = ax(e, kAXSizeAttribute) { AXValueGetValue(v as! AXValue, .cgSize, &s) }
    return CGRect(origin: p, size: s)
}
func key(_ pid: Int32, _ code: CGKeyCode, flags: CGEventFlags = [], repeating: Bool = false) {
    for down in [true, false] {
        let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)!
        e.flags = flags
        if repeating && down { e.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
        e.postToPid(pid)
    }
}
func type(_ pid: Int32, _ value: String) {
    let units = Array(value.utf16)
    var start = 0
    while start < units.count {
        var end = min(start + 16, units.count)
        if end < units.count, (0xD800...0xDBFF).contains(units[end - 1]) { end -= 1 }
        let chunk = Array(units[start..<end])
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down)!
            event.flags = []
            event.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
            event.postToPid(pid)
        }
        start = end
    }
}

func click(_ e: AXUIElement, vertical: Double = 0.4) {
    let r = rect(e), p = CGPoint(x: r.midX, y: r.minY + r.height * vertical)
    for kind in [CGEventType.leftMouseDown, .leftMouseUp] {
        CGEvent(mouseEventSource: nil, mouseType: kind, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
    }
}

func inputRecords(at url: URL) -> [[String: String]] {
    guard let data = try? Data(contentsOf: url) else { return [] }
    if let records = try? JSONSerialization.jsonObject(with: data) as? [[String: String]] { return records }
    return data.split(separator: 0x0A).compactMap { try? JSONSerialization.jsonObject(with: Data($0)) as? [String: String] }
}

@MainActor
func waitUntil(_ name: String, _ predicate: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(12)
    while !predicate() {
        guard ContinuousClock.now < deadline else {
            throw NSError(domain: "ReviewSoak", code: 1, userInfo: [NSLocalizedDescriptionKey: "Timed out: " + name])
        }
        try await Task.sleep(for: .milliseconds(10))
    }
}

/// Run against disposable copies only. Keyboard events are delivered to the isolated app PID.
@main struct ReviewSoak {
    @MainActor static func main() async throws {
        let args = CommandLine.arguments
        guard args.count == 5, AXIsProcessTrusted(), CGPreflightPostEventAccess(),
              let seconds = Double(args[4]), seconds > 0 else {
            fatalError("Usage: review-soak APP DISPOSABLE_PHOTOS OUTPUT ACTIVE_SECONDS; trusted input required")
        }
        let fixture = URL(filePath: args[2]), output = URL(filePath: args[3])
        let inputLog = fixture.appending(path: ".soak-input.json")
        let pauseFile = URL(filePath: args[3] + ".pause")
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.arguments = ["-ApplePersistenceIgnoreState", "YES", "-reviewPreviewShowsFolders", "NO"]
        config.environment = ["FRAME_REVIEW_UI_SIDECAR": "YES", "FRAME_REVIEW_UI_INPUT_LOG": inputLog.path]
        let app = try await NSWorkspace.shared.open([fixture], withApplicationAt: URL(filePath: args[1]), configuration: config)
        defer { app.terminate() }
        app.activate()
        let pid = app.processIdentifier, ui = AXUIElementCreateApplication(pid)
        func title() -> String {
            (ax(ui, kAXWindowsAttribute) as? [AXUIElement] ?? []).compactMap { ax($0, kAXTitleAttribute) as? String }
                .first { $0.hasPrefix("Frame_") } ?? ""
        }
        func focusedValue() -> String? {
            guard let focused = ax(ui, kAXFocusedUIElementAttribute) else { return nil }
            return ax(focused as! AXUIElement, kAXValueAttribute) as? String
        }
        func fieldFocused() -> Bool {
            guard let focused = ax(ui, kAXFocusedUIElementAttribute) else { return false }
            return (ax(focused as! AXUIElement, kAXRoleAttribute) as? String) == "AXTextArea"
        }
        func readCaption(_ name: String) -> String? {
            let url = fixture.appending(path: name + ".xmp")
            guard let document = try? XMLDocument(contentsOf: url),
                  let nodes = try? document.nodes(forXPath: "//*[local-name()='description']/*[local-name()='Alt']/*[local-name()='li']") else { return nil }
            return nodes.first?.stringValue
        }
        func viewerValue() -> String {
            guard let viewer = elements(ui).first(where: { ["Photo viewer", "Candidate photo viewer"].contains(ax($0, kAXDescriptionAttribute) as? String ?? "") }) else { return "" }
            return ax(viewer, kAXValueAttribute) as? String ?? ""
        }
        func delivered(_ since: Double, key code: String) -> Int {
            return inputRecords(at: inputLog).filter { $0["type"] == "10" && $0["key"] == code && (Double($0["time"] ?? "0") ?? 0) >= since }.count
        }
        try await waitUntil("initial Contact Sheet") {
            elements(ui).contains { (ax($0, kAXDescriptionAttribute) as? String)?.hasPrefix("Frame_000001.jpg") == true }
        }
        let tile = elements(ui).first { (ax($0, kAXDescriptionAttribute) as? String)?.hasPrefix("Frame_000001.jpg") == true }!
        click(tile)
        key(pid, 49) // Space selects the focused photo.
        try await waitUntil("initial selection") { (ax(tile, kAXValueAttribute) as? String)?.hasPrefix("Selected") == true }
        key(pid, 15)
        try await waitUntil("Preview") { title() == "Frame_000001" }
        var rows: [[String: Any]] = [], active: Double = 0, cycles = 0, events = 0, compareChecks = 0
        var paused = false
        let start = Date()
        let runID = String(UUID().uuidString.prefix(6))
        while active < seconds {
            if FileManager.default.fileExists(atPath: pauseFile.path) {
                if !paused {
                    app.hide()
                    let state: [String: Any] = ["paused": true, "activeSeconds": active, "pid": pid, "cycles": rows]
                    try JSONSerialization.data(withJSONObject: state, options: [.sortedKeys])
                        .write(to: output, options: .atomic)
                }
                paused = true
                try await Task.sleep(for: .milliseconds(100))
                continue
            }
            if paused { app.unhide(); app.activate(); paused = false }
            // Leave another foreground app alone. Paused time does not count toward the soak.
            if NSWorkspace.shared.frontmostApplication?.processIdentifier != pid {
                try await Task.sleep(for: .milliseconds(250)); continue
            }
            let cycleStart = ProcessInfo.processInfo.systemUptime
            let before = title()
            let current = Int(before.dropFirst(6))!
            key(pid, 34) // Caption
            try await waitUntil("caption focus") { fieldFocused() }
            key(pid, 0, flags: .maskCommand)
            let caption = "Soak \(runID) caption \(cycles + 1): café"
            type(pid, caption)
            try await waitUntil("caption input") { focusedValue() == caption }
            key(pid, 1, flags: .maskCommand)
            try await waitUntil("independent sidecar readback") { readCaption(before) == caption }
            guard fieldFocused(), focusedValue() == caption else {
                throw NSError(domain: "ReviewSoak", code: 2, userInfo: [NSLocalizedDescriptionKey: "Save lost caption focus"])
            }
            key(pid, 53)
            let direction = current >= 40 ? -1 : 1, code: CGKeyCode = direction > 0 ? 124 : 123
            let receiptStart = ProcessInfo.processInfo.systemUptime
            for _ in 0..<20 {
                key(pid, code)
                try await Task.sleep(for: .milliseconds(35))
            }
            let expected = String(format: "Frame_%06d", current + direction * 20)
            try await waitUntil("twenty delivered navigation events") { delivered(receiptStart, key: String(code)) >= 20 }
            let receiptCount = delivered(receiptStart, key: String(code))
            guard receiptCount == 20 else {
                throw NSError(domain: "ReviewSoak", code: 3, userInfo: [NSLocalizedDescriptionKey: "Invalid trial: unexpected delivered event count"])
            }
            try await waitUntil("final accepted photo pixels submitted") {
                title() == expected && viewerValue().hasPrefix(expected + ".jpg") && viewerValue().contains("pixels")
            }
            events += receiptCount
            if cycles % 12 == 0 {
                key(pid, 4) // Compare
                try await waitUntil("Compare reference") {
                    elements(ui).contains { (ax($0, kAXDescriptionAttribute) as? String) == "Reference photo viewer" }
                }
                key(pid, 6) // 100%
                do {
                    try await waitUntil("Compare at 100 percent") { viewerValue().contains("100 percent") }
                } catch {
                    let values = elements(ui).filter { element in
                        let role = ax(element, kAXRoleAttribute) as? String ?? ""
                        return ["AXSlider", "AXTextField", "AXTextArea", "AXScrollArea"].contains(role)
                    }.map { ["label": label($0), "value": ax($0, kAXValueAttribute) as? String ?? ""] }
                    let diagnostic: [String: Any] = ["title": title(), "viewer": viewerValue(),
                        "focusedValue": focusedValue() ?? "<none>", "controls": values]
                    try JSONSerialization.data(withJSONObject: diagnostic, options: [.prettyPrinted, .sortedKeys])
                        .write(to: URL(filePath: args[3] + ".failure.json"))
                    throw error
                }
                key(pid, 6) // Fit
                key(pid, 31) // 1-Up
                try await waitUntil("return from Compare") {
                    !elements(ui).contains { (ax($0, kAXDescriptionAttribute) as? String) == "Reference photo viewer" }
                }
                compareChecks += 1
            }
            cycles += 1
            let spent = ProcessInfo.processInfo.systemUptime - cycleStart
            active += spent
            let row: [String: Any] = ["cycle": cycles, "activeSeconds": active, "elapsedSeconds": Date().timeIntervalSince(start),
                "captionPhoto": before, "caption": caption, "deliveredNavigationEvents": events,
                "finalPhoto": title(), "compareAt100Checks": compareChecks]
            rows.append(row)
            let report: [String: Any] = ["completed": active >= seconds, "requestedActiveSeconds": seconds, "cycles": rows]
            try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: output, options: .atomic)
            if cycles % 10 == 0 { print(row) }
            let rest = max(0, 5 - spent)
            if rest > 0 {
                try await Task.sleep(for: .seconds(rest))
                if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid { active += rest }
            }
        }
        let final: [String: Any] = ["completed": true, "requestedActiveSeconds": seconds,
            "activeSeconds": active, "elapsedSeconds": Date().timeIntervalSince(start), "cycles": rows]
        try JSONSerialization.data(withJSONObject: final, options: [.prettyPrinted, .sortedKeys])
            .write(to: output, options: .atomic)
        print("Soak finished: \(cycles) exact caption saves, \(events) independently delivered navigation events, \(compareChecks) Compare checks")
    }
}
