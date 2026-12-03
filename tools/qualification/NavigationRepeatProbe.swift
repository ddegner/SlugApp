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
    for down in [true, false] {
        let e = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down)!
        e.flags = []
        e.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
        e.post(tap:.cghidEventTap)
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
func waitUntil(_ label: String, _ predicate: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(12)
    while !predicate() {
        guard ContinuousClock.now < deadline else {
            throw NSError(domain: "RepeatProbe", code: 1, userInfo: [NSLocalizedDescriptionKey: "Timed out: " + label])
        }
        try await Task.sleep(for: .milliseconds(10))
    }
}

@main struct HoldProbe {
    @MainActor static func main() async throws {
        let a = CommandLine.arguments
        guard a.count >= 4, AXIsProcessTrusted(), CGPreflightPostEventAccess() else {
            throw NSError(domain: "RepeatProbe", code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Usage: repeat-probe APP FIXTURES OUTPUT [compare]; trusted input required"])
        }
        let receipts = URL(filePath: a[2]).appending(path: ".repeat-events-" + UUID().uuidString + ".json")
        try Data().write(to: receipts)
        defer { try? FileManager.default.removeItem(at: receipts) }
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.arguments = ["-ApplePersistenceIgnoreState", "YES"]
        config.environment = ["FRAME_REVIEW_UI_INPUT_LOG": receipts.path]
        let app = try await NSWorkspace.shared.open([URL(filePath: a[2])],
            withApplicationAt: URL(filePath: a[1]), configuration: config)
        defer { app.terminate() }
        app.activate()
        let pid = app.processIdentifier, ui = AXUIElementCreateApplication(pid)
        func title() -> String {
            (ax(ui, kAXWindowsAttribute) as? [AXUIElement] ?? []).compactMap {
                ax($0, kAXTitleAttribute) as? String
            }.first { $0.hasPrefix("Frame_") } ?? ""
        }
        func events(_ code: String) -> [[String: String]] {
            return inputRecords(at: receipts).filter { $0["type"] == "10" && $0["key"] == code }
        }
        try await waitUntil("first photo") {
            elements(ui).contains { (ax($0, kAXDescriptionAttribute) as? String)?.hasPrefix("Frame_000001.jpg") == true }
        }
        let first = elements(ui).first { (ax($0, kAXDescriptionAttribute) as? String)?.hasPrefix("Frame_000001.jpg") == true }!
        click(first)
        try await waitUntil("first photo selected") { (ax(first, kAXValueAttribute) as? String)?.hasPrefix("Selected") == true }
        key(pid, 15, flags: .maskCommand)
        try await waitUntil("Preview") { title() == "Frame_000001" }
        let compare = a.count > 4 && a[4] == "compare"
        if compare { key(pid, 4); try await waitUntil("Compare candidate") { title() == "Frame_000002" } }
        let start = compare ? 2 : 1
        var trials: [[String: Any]] = []
        for (code, direction) in [(CGKeyCode(124), 1), (CGKeyCode(123), -1)] {
            let countBefore = events(String(code)).count
            for index in 0..<20 {
                let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true)!
                event.flags = []
                event.setIntegerValueField(.keyboardEventAutorepeat, value: index == 0 ? 0 : 1)
                event.post(tap: .cghidEventTap)
                // Explicit hold cadence is the test input, not readiness synchronization.
                try await Task.sleep(for: .milliseconds(index == 0 ? 550 : 35))
            }
            let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false)!
            up.flags = []; up.post(tap: .cghidEventTap)
            let expected = String(format: "Frame_%06d", direction == 1 ? start + 20 : start)
            let deadline = ContinuousClock.now + .seconds(4)
            while ContinuousClock.now < deadline && (events(String(code)).count - countBefore < 20 || title() != expected) {
                try await Task.sleep(for: .milliseconds(10))
            }
            let delivered = events(String(code)).count - countBefore
            let valid = delivered == 20
            let trial: [String: Any] = ["direction": direction, "delivered": delivered, "valid": valid,
                "correct": valid && title() == expected, "expected": expected, "actual": title(), "compare": compare]
            trials.append(trial); print(trial)
        }
        try JSONSerialization.data(withJSONObject: trials, options: [.prettyPrinted, .sortedKeys])
            .write(to: URL(filePath: a[3]))
        try Data(contentsOf: receipts).write(to: URL(filePath: a[3] + ".receipts.ndjson"))
        guard trials.allSatisfy({ $0["correct"] as? Bool == true }) else {
            throw NSError(domain: "RepeatProbe", code: 3, userInfo: [NSLocalizedDescriptionKey:
                "See result: incomplete delivery is invalid; twenty delivered events with a wrong target is a failure"])
        }
    }
}
