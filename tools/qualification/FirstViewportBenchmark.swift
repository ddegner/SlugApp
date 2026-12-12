import AppKit
import ApplicationServices
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

struct ViewportFrame: Codable {
    let time: UInt64
    let pixels: [UInt8]
}

final class ViewportRecorder: NSObject, SCStreamOutput, @unchecked Sendable {
    static let width = 128, height = 88
    private let lock = NSLock()
    private var frames: [ViewportFrame] = []
    private let base: mach_timebase_info_data_t
    override init() {
        var value = mach_timebase_info_data_t(); mach_timebase_info(&value); base = value
        super.init()
    }
    var samples: [ViewportFrame] { lock.withLock { frames } }
    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let entries = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let entry = entries.first, (entry[.status] as? Int) == SCFrameStatus.complete.rawValue,
              let time = entry[.displayTime] as? NSNumber, let buffer = sample.imageBuffer else { return }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let address = CVPixelBufferGetBaseAddress(buffer) else { return }
        let bytes = address.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        var pixels: [UInt8] = []
        pixels.reserveCapacity(Self.width * Self.height * 3)
        for row in 0..<Self.height { for column in 0..<Self.width {
            let x = (column * 2 + 1) * width / (Self.width * 2)
            let y = (row * 2 + 1) * height / (Self.height * 2)
            let offset = y * stride + x * 4
            pixels.append(bytes[offset]); pixels.append(bytes[offset + 1]); pixels.append(bytes[offset + 2])
        } }
        let frame = ViewportFrame(time: time.uint64Value * UInt64(base.numer) / UInt64(base.denom), pixels: pixels)
        lock.withLock { frames.append(frame) }
    }
}
func ax(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
    var result: CFTypeRef?; AXUIElementCopyAttributeValue(element, key as CFString, &result); return result
}
func firstPhoto(_ element: AXUIElement, depth: Int = 0) -> AXUIElement? {
    guard depth < 14 else { return nil }
    if (ax(element, kAXDescriptionAttribute) as? String)?.hasPrefix("Frame_000001.jpg") == true { return element }
    for child in ax(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
        if let result = firstPhoto(child, depth: depth + 1) { return result }
    }
    return nil
}
func rect(_ element: AXUIElement) -> CGRect {
    var point = CGPoint.zero, size = CGSize.zero
    if let value = ax(element, kAXPositionAttribute) { AXValueGetValue(value as! AXValue, .cgPoint, &point) }
    if let value = ax(element, kAXSizeAttribute) { AXValueGetValue(value as! AXValue, .cgSize, &size) }
    return CGRect(origin: point, size: size)
}
@MainActor func waitUntil(_ step: String, _ predicate: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(20)
    while !predicate() {
        guard ContinuousClock.now < deadline else {
            throw NSError(domain: "FirstViewport", code: 1, userInfo: [NSLocalizedDescriptionKey: "Timed out: " + step])
        }
        try await Task.sleep(for: .milliseconds(10))
    }
}

@main struct FirstViewportBenchmark {
    @MainActor static func main() async throws {
        let args = CommandLine.arguments
        guard args.count == 4, AXIsProcessTrusted(), CGPreflightScreenCaptureAccess() else {
            fatalError("Usage: first-viewport APP FIXTURES OUTPUT; Accessibility and Screen Recording required")
        }
        let bundle = URL(filePath: args[1]).standardizedFileURL
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.arguments = ["-ApplePersistenceIgnoreState", "YES", "-reviewContactSheetShowsSources", "NO"]
        let app = try await NSWorkspace.shared.openApplication(at: bundle, configuration: config)
        defer { app.terminate() }
        app.activate()
        let ui = AXUIElementCreateApplication(app.processIdentifier)
        func contactWindow() -> AXUIElement? {
            (ax(ui, kAXWindowsAttribute) as? [AXUIElement])?.first { rect($0).width >= 680 }
        }
        try await waitUntil("empty contact sheet") { contactWindow() != nil }
        guard let contact = contactWindow() else { throw CancellationError() }
        guard firstPhoto(contact) == nil else { fatalError("Use a fresh isolated application identity; restored folders invalidate startup trials") }
        var size = CGSize(width: 1160, height: 800), origin = CGPoint(x: 60, y: 80)
        AXUIElementSetAttributeValue(contact, kAXSizeAttribute as CFString, AXValueCreate(.cgSize, &size)!)
        AXUIElementSetAttributeValue(contact, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &origin)!)
        try await waitUntil("contact sheet geometry") { rect(contact).size == size }
        // WindowServer can publish the new frame after Accessibility reports the resize.
        var target: SCWindow?
        let deadline = ContinuousClock.now + .seconds(5)
        while target == nil && ContinuousClock.now < deadline {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            target = content.windows.first {
                $0.owningApplication?.processID == app.processIdentifier && $0.frame.size == size
            }
            if target == nil { try await Task.sleep(for: .milliseconds(50)) }
        }
        guard let window = target else {
            throw NSError(domain: "FirstViewport", code: 2, userInfo: [NSLocalizedDescriptionKey: "Contact Sheet capture window missing"])
        }
        let settings = SCStreamConfiguration()
        settings.width = Int(size.width); settings.height = Int(size.height)
        settings.minimumFrameInterval = CMTime(value: 1, timescale: 120)
        settings.pixelFormat = kCVPixelFormatType_32BGRA; settings.showsCursor = false
        settings.ignoreShadowsSingleWindow = true; settings.queueDepth = 6
        let recorder = ViewportRecorder()
        let stream = SCStream(filter: SCContentFilter(desktopIndependentWindow: window), configuration: settings, delegate: nil)
        try stream.addStreamOutput(recorder, type: .screen, sampleHandlerQueue: DispatchQueue(label: "first-viewport-capture"))
        try await stream.startCapture()
        try await waitUntil("pre-open reference frame") { !recorder.samples.isEmpty }
        let open = NSWorkspace.OpenConfiguration(); open.createsNewApplicationInstance = false
        let started = DispatchTime.now().uptimeNanoseconds
        let opened = try await NSWorkspace.shared.open([URL(filePath: args[2])], withApplicationAt: bundle, configuration: open)
        guard opened.processIdentifier == app.processIdentifier else { fatalError("Folder was delivered to another process") }
        try await waitUntil("first tile accessibility") { firstPhoto(ui) != nil }
        let accessibleAt = DispatchTime.now().uptimeNanoseconds
        // A static window can stop emitting frames. Use its settled template only to
        // score frames already captured since the opening event.
        try await Task.sleep(for: .seconds(1))
        guard let photo = firstPhoto(ui) else { throw CancellationError() }
        let photoRect = rect(photo), windowRect = window.frame
        let frames = recorder.samples
        try await stream.stopCapture()
        let columns = (0..<ViewportRecorder.width).filter { column in
            let x = windowRect.minX + (Double(column) + 0.5) * windowRect.width / Double(ViewportRecorder.width)
            return x > photoRect.minX + photoRect.width * 0.15 && x < photoRect.maxX - photoRect.width * 0.15
        }
        let rows = (0..<ViewportRecorder.height).filter { row in
            let y = windowRect.minY + (Double(row) + 0.5) * windowRect.height / Double(ViewportRecorder.height)
            return y > photoRect.minY + photoRect.height * 0.20 && y < photoRect.minY + photoRect.height * 0.65
        }
        let offsets = rows.flatMap { row in columns.flatMap { column in
            (0..<3).map { (row * ViewportRecorder.width + column) * 3 + $0 }
        } }
        guard offsets.count >= 36, let template = frames.last else { fatalError("Insufficient first-photo pixel sample") }
        let pixels = offsets.map { template.pixels[$0] }
        guard Int(pixels.max()!) - Int(pixels.min()!) > 60 else { fatalError("Settled tile is not a colorful fixture photo") }
        let matching = frames.first { frame in
            frame.time >= started && offsets.reduce(0) { $0 + abs(Int(template.pixels[$1]) - Int(frame.pixels[$1])) } <= offsets.count * 4
        }
        let gaps = zip(frames, frames.dropFirst()).map { Double($1.time - $0.time) / 1e6 }.sorted()
        let result: [String: Any] = ["app": args[1], "pid": app.processIdentifier,
            "firstViewportPixelsMS": matching.map { Double($0.time - started) / 1e6 } ?? -1,
            "firstViewportAXMS": Double(accessibleAt - started) / 1e6,
            "captureGapMedianMS": gaps[gaps.count / 2], "captureGapMaximumMS": gaps.max() ?? 0,
            "sampledPixels": offsets.count / 3, "windowSize": [Int(size.width), Int(size.height)],
            "correct": matching != nil]
        try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
            .write(to: URL(filePath: args[3]))
        print(result)
    }
}
