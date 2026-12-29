import AppKit
import ImageIO
import UniformTypeIdentifiers
import XCTest

/// Owns every resource used by a desktop test. The shipping application has no test hooks.
@MainActor
final class ReviewUIFixture {
    // A different build of the host can be open on the same desktop. Send Finder
    // events to the exact app next to this runner.
    private static let hostURL = Bundle.main.bundleURL.deletingLastPathComponent()
        .appending(path: "FrameReviewUITestHost.app", directoryHint: .isDirectory)
    let app = XCUIApplication(url: ReviewUIFixture.hostURL)
    let root: URL
    private let temporaryDirectory: URL
    private var pid: pid_t = 0

    static var scratchDirectory: URL {
        let temporary = FileManager.default.temporaryDirectory
        guard let run = ProcessInfo.processInfo.environment["SLUG_UI_RUN"].flatMap(UUID.init(uuidString:)) else {
            return temporary
        }
        return temporary.appending(path: "Slug-UI-\(run)", directoryHint: .isDirectory)
    }

    init(showsFolders: Bool = false, portraitFirst: Bool = false, folderName: String? = nil) throws {
        let directory = Self.scratchDirectory.appending(path: "FrameReview-UI-" + UUID().uuidString)
        temporaryDirectory = directory
        root = folderName.map { directory.appending(component: $0) } ?? directory
        var ready = false
        defer { if !ready { try? FileManager.default.removeItem(at: directory) } }
        try FileManager.default.createDirectory(at: root.appending(path: "Child"), withIntermediateDirectories: true)
        for index in 1...32 {
            let width = portraitFirst && index == 1 ? 200 : 320
            let height = portraitFirst && index == 1 ? 320 : 240
            let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                    bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            context.setFillColor(CGColor(red: CGFloat(index % 7) / 7, green: CGFloat(index % 11) / 11,
                                         blue: CGFloat(index % 5) / 5, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            let url = root.appending(path: Self.filename(index))
            let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
            CGImageDestinationAddImage(destination, context.makeImage()!, nil)
            guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
        }
        app.launchEnvironment["FRAME_REVIEW_UI_SESSION"] = UUID().uuidString
        app.launchEnvironment["SLUG_UI_RUN"] = ProcessInfo.processInfo.environment["SLUG_UI_RUN"]
        app.launchEnvironment["FRAME_REVIEW_UI_SIDECAR"] = "YES"
        app.launchEnvironment["FRAME_REVIEW_UI_INPUT_LOG"] = root.appending(path: "input-events.json").path
        if showsFolders { app.launchEnvironment["FRAME_REVIEW_UI_FOLDERS"] = "YES" }
        app.launchArguments = ["-ApplePersistenceIgnoreState", "YES"]
        ready = true
    }

    static func filename(_ index: Int) -> String { String(format: "Frame_%06d.jpg", index) }

    func sidecar(for index: Int) -> URL {
        root.appending(path: Self.filename(index)).appendingPathExtension("xmp")
    }

    func gridPhoto(_ index: Int) -> XCUIElement {
        gridPhoto(named: Self.filename(index))
    }

    func gridPhoto(named filename: String) -> XCUIElement {
        // The accessible label starts with the file summary and lists each member below it.
        app.scrollViews["contact-sheet-scroll"].descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "\n" + filename)).firstMatch
    }

    func filmstripPhoto(_ index: Int) -> XCUIElement {
        preview.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", Self.filename(index))).firstMatch
    }

    func openWith(_ urls: [URL]) async throws {
        let running = try XCTUnwrap(NSRunningApplication(processIdentifier: pid))
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = false
        let opened = try await NSWorkspace.shared.open(urls, withApplicationAt: XCTUnwrap(running.bundleURL), configuration: configuration)
        XCTAssertEqual(opened.processIdentifier, pid)
    }

    func launch() throws {
        app.launch()
        let running = try XCTUnwrap(NSWorkspace.shared.runningApplications.first {
            $0.bundleURL?.resolvingSymlinksInPath().path == Self.hostURL.resolvingSymlinksInPath().path
        })
        pid = running.processIdentifier
    }

    func start(openPreview: Bool = true, selectFirstPhoto: Bool = true) async throws {
        try launch()
        let running = try XCTUnwrap(NSRunningApplication(processIdentifier: pid))
        try await openWith([root])
        let first = gridPhoto(1)
        try await wait { first.exists }
        if selectFirstPhoto {
            XCUIElement.perform(withKeyModifiers: .command) { first.click() }
            try await wait { first.isSelected }
        }
        guard openPreview else { return }
        app.typeKey("r", modifierFlags: [])
        try await wait { self.preview.exists }
        let application = AXUIElementCreateApplication(running.processIdentifier)
        var value: CFTypeRef?
        AXUIElementCopyAttributeValue(application, kAXWindowsAttribute as CFString, &value)
        for window in value as? [AXUIElement] ?? [] {
            var title: CFTypeRef?
            AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &title)
            guard (title as? String)?.hasPrefix("Frame_") == true else { continue }
            var point = CGPoint(x: 60, y: 100)
            var size = CGSize(width: 1160, height: 800)
            AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &point)!)
            AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, AXValueCreate(.cgSize, &size)!)
        }
    }

    var preview: XCUIElement {
        app.windows.matching(NSPredicate(format: "title BEGINSWITH %@", "Frame_")).firstMatch
    }

    func expectPhoto(_ index: Int) async throws {
        try await wait { self.preview.exists && self.preview.title.hasPrefix(String(Self.filename(index).dropLast(4))) }
    }

    func moveInGrid(_ key: XCUIKeyboardKey, to tile: XCUIElement) async throws {
        let wasSelected = tile.isSelected
        app.typeKey(key, modifierFlags: [])
        XCTAssertEqual(tile.isSelected, wasSelected)
        // Space acts on the current photo. Toggle it back to preserve the selection.
        app.typeKey(" ", modifierFlags: [])
        try await wait { tile.isSelected != wasSelected }
        app.typeKey(" ", modifierFlags: [])
        try await wait { tile.isSelected == wasSelected }
    }

    func selectOnly(_ tile: XCUIElement) async throws {
        tile.click()
        app.typeKey("d", modifierFlags: .command)
        app.typeKey(" ", modifierFlags: [])
        try await wait { tile.isSelected }
    }

    var deliveredInput: [[String: String]] {
        guard let data = try? Data(contentsOf: root.appending(path: "input-events.json")) else { return [] }
        if let records = try? JSONSerialization.jsonObject(with: data) as? [[String: String]] { return records }
        return data.split(separator: 0x0A).compactMap {
            try? JSONSerialization.jsonObject(with: Data($0)) as? [String: String]
        }
    }

    func stop() {
        app.terminate()
        XCTAssertNoThrow(try FileManager.default.removeItem(at: temporaryDirectory))
    }

    func wait(
        timeout: Duration = .seconds(8), file: StaticString = #filePath, line: UInt = #line,
        _ predicate: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !predicate() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for UI condition", file: file, line: line)
                throw CocoaError(.userCancelled)
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Direct HID delivery avoids XCTest's idle wait between click and navigation.
    func click(_ frame: CGRect) {
        let point = CGPoint(x: frame.midX, y: frame.minY + frame.height * 0.4)
        for kind in [CGEventType.leftMouseDown, .leftMouseUp] {
            let event = CGEvent(mouseEventSource: nil, mouseType: kind, mouseCursorPosition: point, mouseButton: .left)!
            event.flags = []
            event.postToPid(pid)
        }
    }

    func key(_ code: CGKeyCode, flags: CGEventFlags = []) {
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)!
            event.flags = flags
            event.postToPid(pid)
        }
    }
}
