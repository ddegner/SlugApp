import AppKit
import FrameReviewCore
import Testing
@testable import FrameReviewApp

@MainActor
struct PhotoToolTipTests {
    @Test func restingOverATileResolvesItsCurrentFilesAndReuseDismissesThePanel() async throws {
        final class HoverWindow: NSWindow {
            override var isKeyWindow: Bool { true }
            override var mouseLocationOutsideOfEventStream: NSPoint { NSPoint(x: 50, y: 50) }
        }
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "Proof.jpg")
        try Data([1]).write(to: url)
        let capture = try #require(try PhotoLibrary.currentCapture(containing: url))
        let window = HoverWindow(contentRect: NSRect(x: 100, y: 100, width: 174, height: 181),
                                 styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let tile = PhotoTile(nibName: nil, bundle: nil)
        let source = try #require(tile.view as? AccessiblePhotoTile)
        window.contentView = source
        var requests = 0
        source.photoHelp = {
            requests += 1
            return PhotoToolTip(capture: capture, canWrite: true)
        }
        let hover = PhotoHoverPresenter.shared
        defer { hover.dismiss() }
        let responder = window.firstResponder
        hover.track(source, at: window.mouseLocationOutsideOfEventStream)
        #expect(window.childWindows?.isEmpty != false)
        #expect(requests == 0)
        let deadline = ContinuousClock.now + .seconds(3)
        while window.childWindows?.isEmpty != false && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let panel = try #require(window.childWindows?.first as? NSPanel)
        #expect(requests >= 1)
        #expect(window.firstResponder === responder && !panel.isKeyWindow)
        tile.prepareForReuse()
        #expect(hover.source == nil && panel.parent == nil && !panel.isVisible)
    }

    @Test func fileSizesAndExceptionsFitThePanel() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let folder = root.appending(path: "Assignment/Camera Raw", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let stem = "20230112_SmithsonianCowGas_0218"
        // Sparse fixtures exercise the actual byte formatter without storing image data.
        func make(_ suffix: String, bytes: UInt64) throws -> URL {
            let url = folder.appending(path: stem + suffix)
            try Data().write(to: url)
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.truncate(atOffset: bytes)
            return url
        }
        let raw = try make(".arw", bytes: 82_941_185)
        _ = try make(".jpg", bytes: 49_526_341)
        _ = try make(".xmp", bytes: 204_180)
        _ = try make(".acr", bytes: 68_721_616)
        let jpeg = try make("_AtEdge_02.jpg", bytes: 44_935_551)
        let tiff = try make("_AtEdge_02.tif", bytes: 330_081_448)
        try Data([1]).write(to: tiff.appendingPathExtension("c2pa"))
        let multi = try #require(try PhotoLibrary.currentCapture(containing: raw))
        let pair = PhotoToolTip(capture: multi, canWrite: true)
        let single = PhotoToolTip(capture: try #require(try PhotoLibrary.currentCapture(containing: jpeg)), canWrite: true)
        let protected = PhotoToolTip(capture: try #require(try PhotoLibrary.currentCapture(containing: tiff)), canWrite: true)
        #expect(pair.files.count == 4)
        #expect(multi.totalBytes == 201_393_322)
        #expect(pair.files.map(\.name) == [".arw", ".jpg", ".xmp", ".acr"].map { stem + $0 })
        #expect(pair.files.map(\.size) == [82_941_185, 49_526_341, 204_180, 68_721_616].map {
            Int64($0).formatted(.byteCount(style: .file, spellsOutZero: false))
        })
        #expect(single.files.count == 1 && single.notes.isEmpty && single.folder == nil)
        #expect(protected.files.count == 1 && protected.notes.first?.destination == tiff.lastPathComponent + ".xmp")
        let recursive = PhotoToolTip(capture: multi, canWrite: true, folderRoot: root.appending(path: "Assignment"))
        #expect(recursive.folder == "Assignment/Camera Raw")
        for (name, info) in [("jpeg", single), ("pair", pair), ("protected", protected)] {
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                let panel = PhotoHoverPresenter.makePanel(
                    info, appearance: try #require(NSAppearance(named: appearance)),
                    pointer: CGPoint(x: 250, y: 500), visible: NSRect(x: 0, y: 0, width: 900, height: 700)
                )
                defer { panel.close() }
                let host = try #require(panel.contentView)
                host.layoutSubtreeIfNeeded()
                #expect(panel.ignoresMouseEvents && !panel.canBecomeKey && !panel.canBecomeMain)
                #expect(host.bounds.width == 416)
                #expect(host.bounds.height >= 50 && host.bounds.height < 210)
                #expect(host.fittingSize.height <= host.bounds.height + 1)
                if let path = ProcessInfo.processInfo.environment["SLUG_TOOLTIP_QA_DIRECTORY"] {
                    await Task.yield()
                    host.layoutSubtreeIfNeeded()
                    host.displayIfNeeded()
                    let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                    let file = URL(filePath: path).appending(path: "\(name)-\(appearance.rawValue).png")
                    try #require(bitmap.representation(using: .png, properties: [:])).write(to: file)
                }
            }
        }
    }

    @Test func hoverStaysOnThePointersDisplayAndFlipsNearTheBottom() {
        let display = NSRect(x: -1440, y: -100, width: 1440, height: 900)
        let size = NSSize(width: 416, height: 144)
        for pointer in [NSPoint(x: -10, y: -95), NSPoint(x: -1420, y: 790), NSPoint(x: -200, y: 100)] {
            let rect = PhotoHoverPresenter.frame(size: size, pointer: pointer, visible: display)
            #expect(display.contains(rect))
            #expect(!rect.contains(pointer))
            #expect(pointer.y < display.minY + size.height ? rect.minY > pointer.y : rect.maxY < pointer.y)
        }
    }
}
