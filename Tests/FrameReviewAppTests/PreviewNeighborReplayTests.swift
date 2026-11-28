import AppKit
import FrameReviewCore
import ImageIO
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewApp

@MainActor
@Suite(.serialized)
struct PreviewNeighborReplayTests {
    @Test(arguments: [ReviewMode.preview, .compare], [1, -1])
    func warmsTheSameArrowTargetThatNavigationSelects(_ mode: ReviewMode, _ direction: Int) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "preview-neighbors-" + UUID().uuidString)
        let photos = root.appending(path: "Photos", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for (index, color) in [NSColor.systemRed, .systemGreen, .systemBlue].enumerated() {
            let url = photos.appending(path: "photo-\(index).jpg")
            let context = try #require(CGContext(
                data: nil, width: 960, height: 640, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ))
            context.setFillColor(color.cgColor)
            context.fill(CGRect(x: 0, y: 0, width: 960, height: 640))
            let destination = try #require(
                CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
            )
            CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
            try #require(CGImageDestinationFinalize(destination))
        }

        let workspace = Workspace(supportDirectory: root.appending(path: "Support", directoryHint: .isDirectory))
        workspace.transferReservations = [:]
        let tab = ReviewTab(lease: FolderLease(photos))
        workspace.tabs = [tab]
        workspace.activeID = tab.id
        tab.isLoading = false
        tab.mode = mode
        defer { workspace.close(tab) }
        for try await batch in PhotoLibrary.scan(photos) where batch.isComplete {
            tab.replaceCaptures(batch.captures, complete: true, marks: [:], ratings: [:])
        }
        try #require(tab.visible.count == 3)
        let current = tab.visible[direction > 0 ? 0 : 2]
        let pin = tab.visible[1]
        let target = mode == .compare ? tab.visible[direction > 0 ? 2 : 0] : pin
        tab.reference = pin.id
        workspace.select(current.id, surfaceMode: mode)
        await workspace.focusedMetadataTask?.value

        let frame = NSRect(x: 0, y: 0, width: 900, height: 640)
        let host = NSHostingView(rootView: PreviewWindowView(workspace: workspace))
        host.frame = frame
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: true)
        defer { window.contentView = nil }

        func cachedFit(for capture: PhotoCapture, at bucket: Int) -> CGImage? {
            let request = reviewRequest(capture, representation: .fit, pixels: bucket,
                                        pairedJPEG: workspace.preferences.preferPairedJPEG)
            return workspace.media.peekCachedImage(for: request)?.image
        }

        // Preview rounds the physical viewport to a 256-pixel bucket, capped at 4,800.
        // Match the candidate's real cache image so a thumbnail or the reference cannot pass.
        let fitBuckets = Array(stride(from: 768, to: 4_800, by: 256)) + [4_800]
        #expect(fitBuckets.allSatisfy { cachedFit(for: target, at: $0) == nil })
        window.contentView = host
        try #require(!window.isVisible)
        let clock = ContinuousClock()
        func waitFor<Value>(_ read: () -> Value?) async throws -> Value? {
            let deadline = clock.now + .seconds(2)
            repeat {
                host.layoutSubtreeIfNeeded()
                if let result = read() { return result }
                try await Task.sleep(for: .milliseconds(5))
            } while clock.now < deadline
            return nil
        }

        let ready = try await waitFor { () -> (viewer: PreviewScroll, bucket: Int)? in
            for viewer in viewers(in: host) {
                let contents = viewer.documentView?.subviews.first?.layer?.contents as AnyObject?
                if let bucket = fitBuckets.first(where: {
                    guard let image = cachedFit(for: current, at: $0) else { return false }
                    return contents === image
                }) {
                    return (viewer, bucket)
                }
            }
            return nil
        }
        let (viewer, bucket) = try #require(ready)
        let prefetched = try await waitFor { cachedFit(for: target, at: bucket) }
        #expect(prefetched != nil, "Expected the actual arrow target in the Fit cache before stepping.")
        #expect(tab.focus == current.id)
        #expect(tab.pinned?.id == pin.id)
        let command: ShortcutCommand = direction > 0 ? .nextFrame : .previousFrame
        let opposite: ShortcutCommand = direction > 0 ? .previousFrame : .nextFrame
        #expect(!workspace.reviewCommandAction(opposite, surfaceMode: mode).isEnabled)
        let action = workspace.reviewCommandAction(command, surfaceMode: mode)
        try #require(action.isEnabled)
        action.perform()
        #expect(tab.focus == target.id)
        let displayed = try await waitFor { () -> CGImage? in
            let contents = viewer.documentView?.subviews.first?.layer?.contents as AnyObject?
            guard let image = cachedFit(for: target, at: bucket), contents === image else { return nil }
            return image
        }
        try #require(displayed != nil)
        if mode == .compare {
            let referenceViewer = try #require(viewers(in: host).first { !$0.prefersInitialFocus })
            func shows(_ viewer: PreviewScroll, _ capture: PhotoCapture) -> Bool {
                guard let contents = viewer.documentView?.subviews.first?.layer?.contents as AnyObject? else { return false }
                return fitBuckets.contains { cachedFit(for: capture, at: $0) === contents }
            }
            workspace.select(pin.id, surfaceMode: .grid)
            try #require(await waitFor {
                let other = referenceViewer.documentView?.subviews.first?.layer?.contents
                return shows(viewer, pin) && other == nil ? true : nil
            } == true)
            #expect(tab.mode == .compare)
            workspace.moveFocus(by: direction, surfaceMode: .compare)
            try #require(await waitFor {
                shows(viewer, target) && shows(referenceViewer, pin) ? true : nil
            } == true)
        }
        #expect(!window.isVisible)
    }

    private func viewers(in view: NSView) -> [PreviewScroll] {
        if let viewer = view as? PreviewScroll { return [viewer] }
        return view.subviews.flatMap { viewers(in: $0) }
    }
}
