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
func key(_ pid: Int32, _ code: CGKeyCode, flags: CGEventFlags = []) {
    for down in [true, false] {
        let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)!
        e.flags = flags
        e.postToPid(pid)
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
    @MainActor static func main() async {
        do { try await measure() }
        catch {
            let error = error as NSError
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(error.domain == "RepeatProbe" ? Int32(error.code) : 1)
        }
    }

    @MainActor private static func measure() async throws {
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
        AXUIElementPerformAction(first, kAXPressAction as CFString)
        key(pid, 49) // Space selects the focused photo.
        try await waitUntil("first photo selected") { (ax(first, kAXValueAttribute) as? String)?.hasPrefix("Selected") == true }
        key(pid, 15)
        try await waitUntil("Preview") { title() == "Frame_000001" }
        let compare = a.count > 4 && a[4] == "compare"
        if compare { key(pid, 4); try await waitUntil("Compare candidate") { title() == "Frame_000002" } }
        // Start one frame inside the eligible range. A short forward trial must
        // never let the return trip saturate at the first frame and appear correct.
        let start = compare ? 3 : 2
        func frame(_ index: Int) -> String { String(format: "Frame_%06d", index) }
        key(pid, 124)
        try await waitUntil("interior frame") { title() == frame(start) }
        var trials: [[String: Any]] = []
        for (code, direction) in [(CGKeyCode(124), 1), (CGKeyCode(123), -1)] {
            let origin = direction == 1 ? start : start + 20
            // Reposition with individual keys outside the measurement if earlier
            // events were lost. Keep that earlier trial invalid in the report.
            if direction == -1, let current = Int(title().dropFirst("Frame_".count)), current < origin {
                for index in (current + 1)...origin {
                    key(pid, 124)
                    try await waitUntil("return origin") { title() == frame(index) }
                }
            }
            let ready = title() == frame(origin)
            let countBefore = events(String(code)).count
            func hostIsActive() -> Bool {
                NSWorkspace.shared.frontmostApplication?.processIdentifier == pid && app.isActive
            }
            guard hostIsActive() else { throw CancellationError() }
            do {
                defer {
                    let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false)
                    up?.flags = []
                    if hostIsActive() { up?.post(tap: .cghidEventTap) } else { up?.postToPid(pid) }
                }
                for index in 0..<20 {
                    guard hostIsActive() else { throw CancellationError() }
                    let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true)!
                    event.flags = []
                    event.setIntegerValueField(.keyboardEventAutorepeat, value: index == 0 ? 0 : 1)
                    event.post(tap: .cghidEventTap)
                    // Explicit hold cadence is the test input, not readiness synchronization.
                    try await Task.sleep(for: .milliseconds(index == 0 ? 550 : 35))
                }
            }
            let expected = frame(origin + direction * 20)
            let deadline = ContinuousClock.now + .seconds(4)
            while ContinuousClock.now < deadline && (events(String(code)).count - countBefore < 20 || title() != expected) {
                try await Task.sleep(for: .milliseconds(10))
            }
            let delivered = events(String(code)).count - countBefore
            let valid = ready && delivered == 20
            let actual = title()
            let trial: [String: Any] = ["direction": direction, "origin": origin, "ready": ready, "delivered": delivered, "valid": valid,
                "correct": valid && actual == expected, "expected": expected, "actual": actual, "compare": compare,
                "expectedForDelivered": frame(origin + direction * delivered)]
            trials.append(trial); print(trial)
        }
        try JSONSerialization.data(withJSONObject: trials, options: [.prettyPrinted, .sortedKeys])
            .write(to: URL(filePath: a[3]))
        try Data(contentsOf: receipts).write(to: URL(filePath: a[3] + ".receipts.ndjson"))
        if trials.contains(where: { $0["valid"] as? Bool == true && $0["correct"] as? Bool == false }) {
            throw NSError(domain: "RepeatProbe", code: 4, userInfo: [NSLocalizedDescriptionKey:
                "Wrong target after 20 delivered events. See the recorded trial."])
        }
        guard trials.allSatisfy({ $0["valid"] as? Bool == true }) else {
            throw NSError(domain: "RepeatProbe", code: 3, userInfo: [NSLocalizedDescriptionKey:
                "Incomplete input or wrong starting position. See the recorded trial."])
        }
    }
}
