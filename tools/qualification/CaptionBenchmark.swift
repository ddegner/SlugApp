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
func type(_ pid: Int32, _ value: String) {
    let units = Array(value.utf16)
    var start = 0
    while start < units.count {
        var end = min(start + 16, units.count)
        if end < units.count, (0xD800...0xDBFF).contains(units[end - 1]) { end -= 1 }
        let chunk = Array(units[start..<end])
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down)!
            e.flags = []
            e.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
            e.postToPid(pid)
        }
        start = end
    }
}
@main struct CaptionBenchmark {
    @MainActor static func main() async {
        do {
            try await run()
        } catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(1)
        }
    }

    @MainActor static func run() async throws {
        let a = CommandLine.arguments
        guard (4...5).contains(a.count), AXIsProcessTrusted(), CGPreflightPostEventAccess() else {
            throw failure("Usage: caption-benchmark UI_HOST DISPOSABLE_FIXTURES OUTPUT [MODE]. Allow Accessibility and input events.")
        }
        guard Bundle(url: URL(filePath: a[1]))?.bundleIdentifier == "com.degner.framereview.uitesthost" else {
            throw failure("Select the Release UI test host")
        }
        let mode = a.count == 5 ? a[4] : "sidecar"
        let policies: [String: (sidecar: Bool, jpeg: Bool, raw: Bool)] = [
            "sidecar": (true, false, false), "sidecarAndJPEG": (true, true, false),
            "sidecarAndRAW": (true, false, true),
            "sidecarRAWAndJPEG": (true, true, true), "jpeg": (false, true, false), "raw": (false, false, true),
            "rawAndJPEG": (false, true, true),
        ]
        guard let policy = policies[mode] else { throw failure("Unknown save mode") }
        let folder = URL(filePath: a[2], directoryHint: .isDirectory).standardizedFileURL
        let receipts = folder.appending(path: ".caption-check-" + UUID().uuidString)
        try Data().write(to: receipts, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: receipts) }
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        let names = Dictionary(grouping: files) { $0.deletingPathExtension().lastPathComponent }
        func stem(_ n: Int) -> String { String(format: "Frame_%06d", n) }
        let sources = try (1...21).map { index -> [URL] in
            let inputs = names[stem(index)] ?? []
            guard !inputs.isEmpty,
                inputs.allSatisfy({ ["jpg", "arw", "nef", "cr3", "dng"].contains($0.pathExtension.lowercased()) })
            else {
                throw failure("Expected fresh, numbered JPEG or RAW fixtures at " + stem(index))
            }
            return inputs
        }
        for (index, inputs) in sources.enumerated() {
            let jpegCount = inputs.filter { $0.pathExtension.lowercased() == "jpg" }.count
            let rawCount = inputs.count - jpegCount
            guard jpegCount <= 1, rawCount <= 1, !policy.jpeg || jpegCount == 1, !policy.raw || rawCount == 1 else {
                throw failure("Missing expected fixture for " + stem(index + 1))
            }
        }
        let firstName = sources[0].first { $0.pathExtension.lowercased() != "jpg" } ?? sources[0][0]
        let firstLabel = firstName.lastPathComponent
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.createsNewApplicationInstance = true
        cfg.arguments = ["-ApplePersistenceIgnoreState", "YES"]
        cfg.environment = ["FRAME_REVIEW_UI_METADATA_MODE": mode, "FRAME_REVIEW_UI_SAVE_LOG": receipts.path]
        if ProcessInfo.processInfo.environment["FRAME_REVIEW_TRACE"] == "YES" {
            cfg.environment["FRAME_REVIEW_TRACE"] = "YES"
        }
        let app = try await NSWorkspace.shared.open(
            [URL(filePath: a[2])], withApplicationAt: URL(filePath: a[1]), configuration: cfg)
        defer { app.terminate() }
        app.activate()
        let pid = app.processIdentifier
        let ui = AXUIElementCreateApplication(app.processIdentifier)
        var rows: [[String: Any]] = []
        func pause(_ ms: Int = 10) async { try? await Task.sleep(for: .milliseconds(ms)) }
        func wait(_ step: String, _ predicate: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(15)
            while !predicate() {
                guard ContinuousClock.now < deadline else {
                    throw NSError(
                        domain: "CaptionBenchmark", code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "Timed out: " + step + " " + title() + " " + focusValue()]
                    )
                }
                await pause()
            }
        }
        func title() -> String {
            (ax(ui, kAXWindowsAttribute) as? [AXUIElement] ?? []).compactMap { ax($0, kAXTitleAttribute) as? String }
                .first { $0.hasPrefix("Frame_") } ?? ""
        }
        func focusValue() -> String {
            guard let f = ax(ui, kAXFocusedUIElementAttribute) else { return "<none>" }
            let e = f as! AXUIElement
            return (ax(e, kAXRoleAttribute) as? String ?? "") + ":" + (ax(e, kAXValueAttribute) as? String ?? "")
        }
        try await wait("first contact sheet tile") {
            elements(ui).contains { (ax($0, kAXDescriptionAttribute) as? String)?.hasPrefix(firstLabel) == true }
        }
        guard
            let tile = elements(ui).first(where: {
                (ax($0, kAXDescriptionAttribute) as? String)?.hasPrefix(firstLabel) == true
            })
        else { throw failure("Missing first tile") }
        AXUIElementPerformAction(tile, kAXPressAction as CFString)
        key(pid, 49) // Space selects the focused photo.
        try await wait("first photo selection") {
            (ax(tile, kAXValueAttribute) as? String)?.hasPrefix("Selected") == true
        }
        key(pid, 15)
        func previewIsKey() -> Bool {
            guard app.isActive, let window = ax(ui, kAXFocusedWindowAttribute) else { return false }
            return ax(window as! AXUIElement, kAXTitleAttribute) as? String == stem(1)
        }
        try await wait("Preview key window", previewIsKey)
        // Wait for Preview's commands to become available on a cold launch.
        // These setup actions are outside the measurements. Never retry a save.
        await pause(400)
        for _ in 0..<3 {
            guard previewIsKey(), !focusValue().hasPrefix("AXText") else { break }
            key(pid, 34)
            await pause(600)
        }
        try await wait("Caption focus") { focusValue() == "AXTextArea:" }
        let captions = (1...20).map { "Qualification caption " + String($0) + ": café" }
        for index in 1...20 {
            let value = captions[index - 1]
            type(pid, index == 1 ? value : String(value.dropFirst()))
            try await wait("Caption input") { focusValue() == "AXTextArea:" + value }
            let start = DispatchTime.now().uptimeNanoseconds
            key(pid, 30, flags: .maskCommand)
            let wanted = stem(index + 1)
            try await wait("Next photo " + wanted) { title() == wanted }
            let titleNS = DispatchTime.now().uptimeNanoseconds
            try await wait("Empty caption for " + wanted) { focusValue() == "AXTextArea:" }
            let readyNS = DispatchTime.now().uptimeNanoseconds
            var row: [String: Any] = [
                "index": index, "savedCaption": value, "nextTitle": wanted, "mode": mode,
                "issuedNS": start, "titleMS": ms(titleNS - start), "focusMS": ms(readyNS - start),
            ]
            // Start the next real edit before waiting for any background receipt.
            if index < 20 {
                type(pid, "Q")
                try await wait("First character accepted by " + wanted) { focusValue() == "AXTextArea:Q" }
                row["typingMS"] = ms(DispatchTime.now().uptimeNanoseconds - start)
                guard title() == wanted else { throw failure("Photo changed during typing") }
            }
            rows.append(row)
        }
        func completions() -> [Receipt] {
            guard let data = try? Data(contentsOf: receipts) else { return [] }
            return data.split(separator: 10).compactMap { try? JSONDecoder().decode(Receipt.self, from: Data($0)) }
        }
        try await wait("Verified writes") { completions().count >= 20 }
        let finished = completions()
        guard finished.count == 20 else { throw failure("Unexpected number of receipts") }
        var outputs: [URL] = []
        for i in rows.indices {
            let base = stem(i + 1)
            guard let issued = rows[i]["issuedNS"] as? UInt64, let focusMS = rows[i]["focusMS"] as? Double else {
                throw failure("Missing timing sample")
            }
            let matches = finished.filter { URL(filePath: $0.file).deletingPathExtension().lastPathComponent == base }
            guard let done = matches.first, matches.count == 1, done.mode == mode, done.verified,
                done.finishedNS >= issued
            else { throw failure("Unverified save for " + base) }
            let sidecar = folder.appending(path: base + ".xmp")
            guard FileManager.default.fileExists(atPath: sidecar.path) == policy.sidecar else {
                throw failure("Incorrect sidecar destination for " + base)
            }
            if policy.sidecar { outputs.append(sidecar) }
            let images = sources[i].filter { $0.pathExtension.lowercased() == "jpg" ? policy.jpeg : policy.raw }
            outputs.append(contentsOf: images)
            rows[i]["verifiedMS"] = ms(done.finishedNS - issued)
            rows[i]["saveAndNextMS"] = max(focusMS, ms(done.finishedNS - issued))
        }
        let results = try independentCaptions(outputs)
        for item in outputs {
            guard let n = Int(item.deletingPathExtension().lastPathComponent.suffix(6)), (1...20).contains(n),
                let caption = results[item.path], caption == captions[n - 1]
            else { throw failure("Wrong caption in " + item.lastPathComponent) }
            rows[n - 1]["readbackCaption"] = caption
            rows[n - 1]["correct"] = true
        }
        guard title() == stem(21), focusValue() == "AXTextArea:" else { throw failure("Final focus changed") }
        guard rows.allSatisfy({ ($0["correct"] as? Bool) == true }) else {
            throw failure("Incomplete caption readback")
        }
        try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys]).write(
            to: URL(filePath: a[3]))
    }
    struct Receipt: Decodable {
        let file: String
        let mode: String
        let finishedNS: UInt64
        let verified: Bool
    }
    static func ms(_ ns: UInt64) -> Double { Double(ns) / 1e6 }
    static func failure(_ message: String) -> NSError {
        NSError(domain: "CaptionBenchmark", code: 2, userInfo: [NSLocalizedDescriptionKey: message])
    }
    static func independentCaptions(_ files: [URL]) throws -> [String: String] {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(filePath: "/usr/bin/env")
        process.arguments = ["exiftool", "-j", "-XMP-dc:Description"] + files.map(\.path)
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let rows = try JSONDecoder().decode([[String: String]].self, from: data)
        guard process.terminationStatus == 0, rows.count == files.count else {
            throw failure("ExifTool readback failed")
        }
        var result = [String: String]()
        for row in rows {
            guard let path = row["SourceFile"], let caption = row["Description"] else {
                throw failure("No XMP description")
            }
            result[path] = caption
        }
        return result
    }
}
