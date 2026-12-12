import AppKit
import ImageIO
import UniformTypeIdentifiers
import XCTest

/// Owns every resource used by a desktop test. The shipping application has no test hooks.
@MainActor
final class ReviewUIFixture {
    let app = XCUIApplication(bundleIdentifier: "com.degner.framereview.uitesthost")
    let root: URL
    private let temporaryDirectory: URL
    private var pid: pid_t = 0

    init(showsFolders: Bool = false, portraitFirst: Bool = false, folderName: String? = nil) throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "FrameReview-UI-" + UUID().uuidString)
        temporaryDirectory = directory
        root = folderName.map { directory.appending(component: $0) } ?? directory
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
        app.launchEnvironment["FRAME_REVIEW_UI_SIDECAR"] = "YES"
        app.launchEnvironment["FRAME_REVIEW_UI_INPUT_LOG"] = root.appending(path: "input-events.json").path
        if showsFolders { app.launchEnvironment["FRAME_REVIEW_UI_FOLDERS"] = "YES" }
        app.launchArguments = ["-ApplePersistenceIgnoreState", "YES"]
    }

    static func filename(_ index: Int) -> String { String(format: "Frame_%06d.jpg", index) }

    func start(openPreview: Bool = true) async throws {
        app.launch()
        let running = try XCTUnwrap(NSWorkspace.shared.runningApplications.first {
            $0.bundleIdentifier == "com.degner.framereview.uitesthost"
        })
        pid = running.processIdentifier
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = false
        _ = try await NSWorkspace.shared.open([root], withApplicationAt: running.bundleURL!, configuration: configuration)
        try await wait { self.app.descendants(matching: .any).matching(
            NSPredicate(format: "label BEGINSWITH %@", Self.filename(1))).firstMatch.exists }
        app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", Self.filename(1)))
            .firstMatch.click()
        guard openPreview else { return }
        app.typeKey("r", modifierFlags: .command)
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
        try await wait { self.preview.title.hasPrefix(String(Self.filename(index).dropLast(4))) }
    }

    var focusedText: (value: String, selection: String?)? {
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid), kAXFocusedUIElementAttribute as CFString,
                                            &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
        let element = focused as! AXUIElement
        var value: CFTypeRef?
        var selection: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value) == .success,
              let string = value as? String else { return nil }
        AXUIElementCopyAttributeValue(element, kAXSelectedTextAttribute as CFString, &selection)
        return (string, selection as? String)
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
        try? FileManager.default.removeItem(at: temporaryDirectory)
    }

    func wait(timeout: Duration = .seconds(8), _ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !predicate() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for UI condition\n" + app.debugDescription)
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
