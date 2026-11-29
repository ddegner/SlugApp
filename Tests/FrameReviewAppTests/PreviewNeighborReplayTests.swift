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
        for (index, color) in [NSColor.systemRed, .systemGreen, .systemBlue, .systemPurple,
                               .systemOrange, .systemTeal, .systemYellow].enumerated() {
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
        try #require(tab.visible.count == 7)
        let currentIndex = direction > 0 ? 0 : tab.visible.count - 1
        let current = tab.visible[currentIndex]
        let pin = tab.visible[currentIndex + direction]
        let target = mode == .compare ? tab.visible[currentIndex + direction * 2] : pin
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
        func displayedFit(_ capture: PhotoCapture, in viewer: PreviewScroll) -> (bucket: Int, image: CGImage)? {
            let contents = viewer.documentView?.subviews.first?.layer?.contents as AnyObject?
            for bucket in fitBuckets {
                if let image = cachedFit(for: capture, at: bucket), contents === image {
                    return (bucket, image)
                }
            }
            return nil
        }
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

        let ready = try await waitFor { () -> PreviewScroll? in
            for viewer in viewers(in: host) where viewer.prefersInitialFocus {
                if displayedFit(current, in: viewer) != nil { return viewer }
            }
            return nil
        }
        let viewer = try #require(ready)
        let prefetched = try await waitFor { () -> CGImage? in
            // Initial split-pane layout can settle after the first Fit image arrives.
            guard let current = displayedFit(current, in: viewer) else { return nil }
            return cachedFit(for: target, at: current.bucket)
        }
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
        let displayed = try await waitFor { displayedFit(target, in: viewer) }
        try #require(displayed != nil)
        workspace.previewWindow = window
        #expect(workspace.previewCandidateView === viewer)
        viewer.recordMarkDisplay(at: CACurrentMediaTime())
        #expect(workspace.permitsPreviewMark(in: mode, for: target))
        #expect(!workspace.permitsPreviewMark(in: mode, for: current))
        if mode == .compare {
            let referenceViewer = try #require(viewers(in: host).first { !$0.prefersInitialFocus })
            #expect(referenceViewer.readyMarkTarget == nil)
            workspace.select(pin.id, surfaceMode: .grid)
            try #require(await waitFor {
                let other = referenceViewer.documentView?.subviews.first?.layer?.contents
                return displayedFit(pin, in: viewer) != nil && other == nil ? true : nil
            } == true)
            #expect(tab.mode == .compare)
            workspace.moveFocus(by: direction, surfaceMode: .compare)
            try #require(await waitFor {
                displayedFit(target, in: viewer) != nil && displayedFit(pin, in: referenceViewer) != nil ? true : nil
            } == true)
        }

        let actualSize = workspace.reviewCommandAction(.actualSize, surfaceMode: mode)
        try #require(actualSize.isEnabled)
        actualSize.perform()
        try #require(await waitFor {
            (viewer.accessibilityValue() as? String)?.hasSuffix("100 percent") == true ? true : nil
        } == true)
        await workspace.media.discardDecodedImages()
        let distantIndex = currentIndex + direction * (mode == .compare ? 4 : 3)
        let distant = tab.visible[distantIndex]
        let thumbnail = reviewRequest(distant, representation: .thumbnail, pixels: 384,
                                      pairedJPEG: workspace.preferences.preferPairedJPEG)
        #expect(workspace.media.peekCachedImage(for: thumbnail) == nil)
        workspace.select(current.id, surfaceMode: mode)
        try #require(await waitFor { workspace.media.peekCachedImage(for: thumbnail) } != nil,
                     "The third navigation target should warm even when Preview is inspecting source pixels.")
        #expect(!window.isVisible)
    }

    private func viewers(in view: NSView) -> [PreviewScroll] {
        if let viewer = view as? PreviewScroll { return [viewer] }
        return view.subviews.flatMap { viewers(in: $0) }
    }
}
