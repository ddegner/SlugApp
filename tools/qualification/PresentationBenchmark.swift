import AppKit
import ApplicationServices
import CoreMedia
import CoreVideo
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers
import ScreenCaptureKit

struct Sample: Codable { let time: UInt64; let pixels: [UInt8] }
struct Input: Codable { let time: UInt64; let target: Int; let phase: String }
final class Recorder: NSObject, SCStreamOutput, @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [Sample] = []
    private let numer: UInt64
    private let denom: UInt64
    override init() {
        var base = mach_timebase_info_data_t(); mach_timebase_info(&base)
        numer = UInt64(base.numer); denom = UInt64(base.denom)
        super.init()
    }
    var samples: [Sample] { lock.withLock { frames } }
    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid,
              let entries = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let entry = entries.first, let status = entry[.status] as? Int, status == SCFrameStatus.complete.rawValue,
              let displayTime = entry[.displayTime] as? NSNumber, let buffer = sample.imageBuffer else { return }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let address = CVPixelBufferGetBaseAddress(buffer) else { return }
        let bytes = address.assumingMemoryBound(to: UInt8.self)
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        var pixels: [UInt8] = []; pixels.reserveCapacity(432)
        // Central photo region, excluding the inspector, footer, filmstrip, and toolbar.
        for row in 0..<12 { for column in 0..<12 {
            let x = Int(Double(width) * (0.12 + Double(column) * 0.032))
            let y = Int(Double(height) * (0.20 + Double(row) * 0.031))
            let offset = y * stride + x * 4
            pixels.append(bytes[offset]); pixels.append(bytes[offset + 1]); pixels.append(bytes[offset + 2])
        } }
        let time = displayTime.uint64Value * numer / denom
        lock.withLock { frames.append(Sample(time: time, pixels: pixels)) }
    }
}
struct Result: Codable {
    let app: String
    let pid: Int32
    let window: UInt32
    let windowSize: [Int]
    let frames: [Sample]
    let inputs: [Input]
    let templates: [Int: [UInt8]]
    let calibrationStarted: UInt64
    let firstViewportAXMS: Double
    let residentSamples: [UInt64]
    let accessibility: [String]
}
func ax(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
    var result: CFTypeRef?; AXUIElementCopyAttributeValue(element, key as CFString, &result); return result
}
func texts(_ element: AXUIElement, depth: Int = 0) -> [String] {
    guard depth < 12 else { return [] }
    var result = [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute].compactMap { ax(element, $0) as? String }
    for child in ax(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] { result += texts(child, depth: depth + 1) }
    return result
}
func firstPhoto(_ element: AXUIElement, depth: Int = 0) -> AXUIElement? {
    guard depth < 14 else { return nil }
    if (ax(element, kAXDescriptionAttribute) as? String)?.hasPrefix("Frame_000001.jpg") == true { return element }
    for child in ax(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
        if let result = firstPhoto(child, depth: depth + 1) { return result }
    }
    return nil
}
func key(_ pid: Int32, _ code: CGKeyCode, repeating: Bool = false, flags: CGEventFlags = []) {
    for down in [true, false] {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)!
        event.flags = flags
        if repeating && down { event.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
        event.postToPid(pid)
    }
}
func resident(_ pid: Int32) -> UInt64 {
    var info = proc_taskinfo()
    let size = Int32(MemoryLayout<proc_taskinfo>.size)
    return proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size) == size ? info.pti_resident_size : 0
}
@MainActor
func waitUntil(_ description: String, timeout: Duration = .seconds(12), _ predicate: () -> Bool) async throws {
    let clock = ContinuousClock(), deadline = ContinuousClock.now + timeout
    while !predicate() {
        guard clock.now < deadline else {
            throw NSError(domain: "PreviewBenchmark", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "Timed out: " + description])
        }
        try await Task.sleep(for: .milliseconds(10))
    }
}

@main struct Benchmark {
    @MainActor static func main() async throws {
        let arguments = CommandLine.arguments
        guard arguments.count == 4, AXIsProcessTrusted(), CGPreflightPostEventAccess(), CGPreflightScreenCaptureAccess() else {
            fatalError("Usage: gui-benchmark APP FIXTURES OUTPUT; Accessibility and Screen Recording required")
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        if ProcessInfo.processInfo.environment["FRAME_REVIEW_TRACE"] == "YES" {
            configuration.environment = ["FRAME_REVIEW_TRACE": "YES"]
        }
        configuration.arguments = ["-ApplePersistenceIgnoreState", "YES", "-reviewPreviewShowsFolders", "NO", "-reviewPreviewShowsDetails", "YES", "-reviewLayout.preview.details", "240", "-reviewLayout.preview.filmstripBottom", "112", "-reviewLayout.preview.filmstripPosition", "bottom"]
        let targetURL = URL(filePath: arguments[1]).standardizedFileURL
        for running in NSWorkspace.shared.runningApplications where running.bundleURL?.standardizedFileURL.path == targetURL.path {
            running.terminate()
        }
        try await waitUntil("previous isolated app termination") {
            !NSWorkspace.shared.runningApplications.contains { $0.bundleURL?.standardizedFileURL.path == targetURL.path }
        }
        let launchStarted = DispatchTime.now().uptimeNanoseconds
        let application = try await NSWorkspace.shared.open([URL(filePath: arguments[2])], withApplicationAt: URL(filePath: arguments[1]), configuration: configuration)
        let pid = application.processIdentifier
        try Data(String(pid).utf8).write(to: URL(filePath: arguments[3] + ".pid"))
        guard application.bundleURL?.standardizedFileURL.path == URL(filePath: arguments[1]).standardizedFileURL.path else {
            fatalError("LaunchServices returned an unexpected application: \(String(describing: application.bundleURL))")
        }
        defer { application.terminate() }
        application.activate()
        let app = AXUIElementCreateApplication(pid)
        try await waitUntil("first contact sheet tile") { firstPhoto(app) != nil }
        let firstViewportAXMS = Double(DispatchTime.now().uptimeNanoseconds - launchStarted) / 1e6
        guard let photo = firstPhoto(app) else { fatalError("First fixture photo missing from the grid") }
        AXUIElementPerformAction(photo, kAXPressAction as CFString)
        var point = CGPoint.zero, tileSize = CGSize.zero
        if let value = ax(photo, kAXPositionAttribute), CFGetTypeID(value) == AXValueGetTypeID() {
            AXValueGetValue(value as! AXValue, .cgPoint, &point)
        }
        if let value = ax(photo, kAXSizeAttribute), CFGetTypeID(value) == AXValueGetTypeID() {
            AXValueGetValue(value as! AXValue, .cgSize, &tileSize)
        }
        point.x += tileSize.width / 2; point.y += tileSize.height / 2
        for kind in [CGEventType.leftMouseDown, .leftMouseUp] {
            CGEvent(mouseEventSource: nil, mouseType: kind, mouseCursorPosition: point, mouseButton: .left)?.postToPid(pid)
        }
        key(pid, 49) // Space selects the focused photo.
        try await waitUntil("first photo selection") {
            (ax(photo, kAXValueAttribute) as? String)?.hasPrefix("Selected") == true
        }
        key(pid, 15)
        try await waitUntil("Preview opens on first photo") {
            (ax(app, kAXWindowsAttribute) as? [AXUIElement] ?? []).contains {
                (ax($0, kAXTitleAttribute) as? String) == "Frame_000001"
            }
        }
        let initialTexts = texts(app)
        try Data(initialTexts.joined(separator: "\n").utf8).write(to: URL(filePath: arguments[3] + ".accessibility.txt"))
        let windows = ax(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
        guard let preview = windows.first(where: { (ax($0, kAXTitleAttribute) as? String)?.contains("Frame_") == true }) else {
            throw NSError(domain: "PreviewBenchmark", code: 1, userInfo: [NSLocalizedDescriptionKey: "Preview did not open: \(initialTexts.prefix(30))"])
        }
        var size = CGSize(width: 1160, height: 800), origin = CGPoint(x: 60, y: 80)
        AXUIElementSetAttributeValue(preview, kAXSizeAttribute as CFString, AXValueCreate(.cgSize, &size)!)
        AXUIElementSetAttributeValue(preview, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &origin)!)
        try await waitUntil("Preview dimensions") {
            guard let value = ax(preview, kAXSizeAttribute) else { return false }
            var actual = CGSize.zero
            return AXValueGetValue(value as! AXValue, .cgSize, &actual) && actual == size
        }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let window = content.windows.first(where: { $0.owningApplication?.processID == pid && $0.title?.contains("Frame_") == true }) else { fatalError("Preview window not found for capture") }
        let streamConfiguration = SCStreamConfiguration()
        streamConfiguration.width = Int(window.frame.width); streamConfiguration.height = Int(window.frame.height)
        streamConfiguration.minimumFrameInterval = CMTime(value: 1, timescale: 120)
        streamConfiguration.pixelFormat = kCVPixelFormatType_32BGRA
        streamConfiguration.queueDepth = 6
        streamConfiguration.showsCursor = false
        streamConfiguration.ignoreShadowsSingleWindow = true
        let screenshot = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: window), configuration: streamConfiguration)
        if let destination = CGImageDestinationCreateWithURL(URL(filePath: arguments[3] + ".png") as CFURL, UTType.png.identifier as CFString, 1, nil) {
            CGImageDestinationAddImage(destination, screenshot, nil); CGImageDestinationFinalize(destination)
        }
        let recorder = Recorder()
        let stream = SCStream(filter: SCContentFilter(desktopIndependentWindow: window), configuration: streamConfiguration, delegate: nil)
        try stream.addStreamOutput(recorder, type: .screen, sampleHandlerQueue: DispatchQueue(label: "preview-benchmark-frames", qos: .userInitiated))
        try await stream.startCapture()
        var inputs: [Input] = [], templates: [Int: [UInt8]] = [:], memory: [UInt64] = []
        try await waitUntil("first captured frame") { recorder.samples.count >= 3 }
        if let ready = ProcessInfo.processInfo.environment["FRAME_REVIEW_PROFILE_READY_FILE"] {
            try Data(String(pid).utf8).write(to: URL(filePath: ready))
            try await waitUntil("profiler attached", timeout: .seconds(60)) {
                FileManager.default.fileExists(atPath: ready + ".continue")
            }
        }
        templates[0] = recorder.samples.last?.pixels
        for index in 1...40 {
            inputs.append(Input(time: DispatchTime.now().uptimeNanoseconds, target: index, phase: "cold"))
            key(pid, 124)
            try await Task.sleep(for: .milliseconds(250))
            memory.append(resident(pid))
        }
        // Independent settled-pixel calibration in reverse order after the cold pass.
        try await Task.sleep(for: .milliseconds(400))
        templates[40] = recorder.samples.last?.pixels
        let calibrationStarted = DispatchTime.now().uptimeNanoseconds
        for index in stride(from: 39, through: 0, by: -1) {
            key(pid, 123)
            try await Task.sleep(for: .milliseconds(350))
            templates[index] = recorder.samples.last?.pixels
        }
        for index in 1...40 {
            inputs.append(Input(time: DispatchTime.now().uptimeNanoseconds, target: index, phase: "warm"))
            key(pid, 124)
            try await Task.sleep(for: .milliseconds(250))
            memory.append(resident(pid))
        }
        var target = 40
        for direction in [-1, -1, 1, 1, -1, 1, -1, -1, 1, 1, -1, 1] {
            target += direction
            inputs.append(Input(time: DispatchTime.now().uptimeNanoseconds, target: target, phase: "reversal"))
            key(pid, direction > 0 ? 124 : 123)
            try await Task.sleep(for: .milliseconds(80))
        }
        try await Task.sleep(for: .milliseconds(500))
        // Direct PID posting lost autorepeat events in the test host. Use the same
        // foreground-only path as NavigationRepeatProbe for this phase.
        func hostIsActive() -> Bool {
            application.isActive && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
        }
        guard hostIsActive() else { throw CancellationError() }
        do {
            defer {
                let up = CGEvent(keyboardEventSource: nil, virtualKey: 123, keyDown: false)
                up?.flags = []
                if hostIsActive() { up?.post(tap: .cghidEventTap) } else { up?.postToPid(pid) }
            }
            for index in 1...20 {
                guard hostIsActive() else { throw CancellationError() }
                target -= 1
                inputs.append(Input(time: DispatchTime.now().uptimeNanoseconds, target: target, phase: "repeat"))
                let heldEvent = CGEvent(keyboardEventSource: nil, virtualKey: 123, keyDown: true)!
                heldEvent.flags = []
                heldEvent.setIntegerValueField(.keyboardEventAutorepeat, value: index > 1 ? 1 : 0)
                heldEvent.post(tap: .cghidEventTap)
                try await Task.sleep(for: .milliseconds(index == 1 ? 550 : 35))
                memory.append(resident(pid))
            }
        }
        try await Task.sleep(for: .seconds(1))
        let result = Result(app: arguments[1], pid: pid, window: window.windowID,
                            windowSize: [streamConfiguration.width, streamConfiguration.height], frames: recorder.samples,
                            inputs: inputs, templates: templates, calibrationStarted: calibrationStarted,
                            firstViewportAXMS: firstViewportAXMS, residentSamples: memory, accessibility: texts(app))
        try await stream.stopCapture()
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(result).write(to: URL(filePath: arguments[3]))
        print("Recorded \(result.frames.count) frames, \(inputs.count) inputs, \(templates.count) templates; peak RSS \(memory.max() ?? 0)")
    }
}
