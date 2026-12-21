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
    @Test func wideSinglePreviewUsesTheBrowsingTierAndSettlesToFullFit() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "preview-fit-tiers-" + UUID().uuidString)
        let photos = root.appending(path: "Photos", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let context = try #require(CGContext(
            data: nil, width: 5120, height: 1600, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let initialIndex = 6
        let lastAheadIndex = initialIndex + 36
        let photoCount = lastAheadIndex + 2
        for index in 0..<photoCount {
            context.setFillColor(CGColor(red: CGFloat(index) / CGFloat(photoCount), green: 0.4, blue: 0.6, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 5120, height: 1600))
            let url = photos.appending(path: String(format: "photo-%02d.jpg", index))
            let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
            try #require(CGImageDestinationFinalize(destination))
        }

        let workspace = testWorkspace(supportDirectory: root.appending(path: "Support", directoryHint: .isDirectory))
        workspace.defaults.set(false, forKey: "reviewPreviewShowsDetails")
        let tab = ReviewTab(lease: FolderLease(photos))
        workspace.folderTabs.append(tab)
        workspace.folderTabs.activate(tab.id)
        tab.isLoading = false
        tab.mode = .preview
        defer { workspace.close(tab) }
        for try await batch in PhotoLibrary.scan(photos) where batch.isComplete {
            tab.replaceCaptures(batch.captures, complete: true, marks: [:], ratings: [:])
        }
        try #require(tab.visible.count == photoCount)
        let initial = tab.visible[initialIndex]
        workspace.select(initial.id, surfaceMode: .preview)

        let frame = NSRect(x: 0, y: 0, width: 2600, height: 1100)
        let host = NSHostingView(rootView: PreviewWindowView(workspace: workspace).environment(\.displayScale, 2))
        host.frame = frame
        let window = PreviewReplayWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: true)
        defer { window.orderOut(nil); window.contentView = nil }
        window.contentView = host
        workspace.windowRouter.register(window, as: .preview)

        func waitFor(_ resolved: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            repeat {
                host.layoutSubtreeIfNeeded()
                if resolved() { return }
                try await Task.sleep(for: .milliseconds(5))
            } while ContinuousClock.now < deadline
            try #require(resolved())
        }

        let viewer = workspace.previewPresentation
        let browsingPixels = ReviewImageRequest.browsingFallbackPixels
        let fullPixels = 4800
        func cachedFit(_ capture: PhotoCapture, pixels: Int) -> CGImage? {
            let request = reviewRequest(capture, representation: .fit, pixels: fullPixels,
                                        pairedJPEG: workspace.preferences.preferPairedJPEG)
            let key = pixels == browsingPixels ? PreviewRequestPlan.browsingFit(for: request) : request
            return workspace.media.peekCachedImage(for: key)?.image
        }
        let nearby = Array(tab.visible[(initialIndex - 5)..<initialIndex]) + tab.visible[(initialIndex + 1)...lastAheadIndex]
        try await waitFor {
            guard let full = cachedFit(initial, pixels: fullPixels), viewer.image === full else { return false }
            return nearby.allSatisfy { cachedFit($0, pixels: browsingPixels) != nil }
        }
        #expect(cachedFit(tab.visible[0], pixels: browsingPixels) == nil)
        #expect(cachedFit(tab.visible[lastAheadIndex + 1], pixels: browsingPixels) == nil)

        for capture in tab.visible[7...8] {
            let browsing = try #require(cachedFit(capture, pixels: browsingPixels))
            #expect(cachedFit(capture, pixels: fullPixels) == nil)
            workspace.moveFocus(by: 1, surfaceMode: .preview)
            #expect(viewer.target == PreviewMarkTarget(tab: tab, capture: capture))
            #expect(viewer.image === browsing)
            #expect(viewer.image?.width == browsingPixels)
            #expect(workspace.previewSession?.isSteppingFit == true)
        }
        let settled = tab.visible[8]
        try await waitFor {
            guard let full = cachedFit(settled, pixels: fullPixels), viewer.image === full,
                  viewer.target == PreviewMarkTarget(tab: tab, capture: settled) else { return false }
            return (viewer.surface?.layer?.sublayers?.first?.contents as AnyObject?) === full
        }
        #expect(viewer.image?.width == fullPixels)
        #expect(workspace.previewSession?.isSteppingFit == false)
        try await waitFor { workspace.previewSession?.eyeFocus.prepared?.key.captureID == settled.id }
        #expect(workspace.previewSession?.eyeFocus.prepared?.key.request.maximumPixelSize == fullPixels)

        try await waitFor { cachedFit(initial, pixels: browsingPixels) != nil }
        let firstFull = try #require(cachedFit(initial, pixels: fullPixels))
        workspace.moveFocus(by: -1, surfaceMode: .preview)
        workspace.moveFocus(by: -1, surfaceMode: .preview)
        #expect(viewer.target == PreviewMarkTarget(tab: tab, capture: initial))
        // Reversing through both cached sizes must not flash the smaller preview.
        #expect(viewer.image === firstFull)
        #expect(viewer.image?.width == fullPixels)
    }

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

        let workspace = testWorkspace(supportDirectory: root.appending(path: "Support", directoryHint: .isDirectory))
        workspace.transferWorkflow.reservations = [:]
        let tab = ReviewTab(lease: FolderLease(photos))
        workspace.folderTabs.append(tab)
        workspace.folderTabs.activate(tab.id)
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
        let window = PreviewReplayWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: true)
        defer { window.orderOut(nil); window.contentView = nil }

        func fitRequest(for capture: PhotoCapture, at bucket: Int) -> ReviewImageRequest {
            reviewRequest(capture, representation: .fit, pixels: bucket,
                          pairedJPEG: workspace.preferences.preferPairedJPEG)
        }

        func cachedFit(for capture: PhotoCapture, at bucket: Int) -> CGImage? {
            workspace.media.peekCachedImage(for: fitRequest(for: capture, at: bucket))?.image
        }

        // Preview rounds the physical viewport to a 256-pixel bucket, capped at 4,800.
        // Match the candidate's real cache image so a thumbnail or the reference cannot pass.
        let fitBuckets = Array(stride(from: 768, to: 4_800, by: 256)) + [4_800]
        func displayedFit(_ capture: PhotoCapture, in viewer: PreviewPresentation) -> (bucket: Int, image: CGImage)? {
            let contents = viewer.image
            guard viewer.target == PreviewMarkTarget(tab: tab, capture: capture) else { return nil }
            for bucket in fitBuckets {
                if let image = cachedFit(for: capture, at: bucket), contents === image {
                    return (bucket, image)
                }
            }
            return nil
        }
        #expect(fitBuckets.allSatisfy { cachedFit(for: target, at: $0) == nil })
        window.contentView = host
        workspace.windowRouter.register(window, as: .preview)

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

        let viewer = workspace.previewPresentation
        try #require(await waitFor { displayedFit(current, in: viewer) } != nil, "Active \(viewer.isActive), image \(String(describing: viewer.image)), target \(String(describing: viewer.target)), frame \(host.frame), session \(workspace.previewSession != nil)")
        let prefetched = try await waitFor { () -> CGImage? in
            // Initial split-pane layout can settle after the first Fit image arrives.
            guard let current = displayedFit(current, in: viewer) else { return nil }
            let fit = fitRequest(for: target, at: current.bucket)
            let request = mode == .preview ? PreviewRequestPlan.browsingFit(for: fit) : fit
            return workspace.media.peekCachedImage(for: request)?.image
        }
        #expect(prefetched != nil, "Expected the actual arrow target in the Fit cache before stepping.")
        let eye = try #require(await waitFor { workspace.previewSession?.eyeFocus.prepared })
        #expect(eye.key.captureID == current.id)
        #expect(eye.key.request.representation == .fit)
        #expect(workspace.previewSession?.magnification == .fit)
        #expect(workspace.previewSession?.eyeZoomStatus == nil)
        #expect(tab.focus == current.id)
        #expect(tab.pinned?.id == pin.id)
        let command: ShortcutCommand = direction > 0 ? .nextFrame : .previousFrame
        let opposite: ShortcutCommand = direction > 0 ? .previousFrame : .nextFrame
        #expect(!workspace.reviewCommandAction(opposite, surfaceMode: mode).isEnabled)
        let action = workspace.reviewCommandAction(command, surfaceMode: mode)
        try #require(action.isEnabled)
        action.perform()
        #expect(tab.focus == target.id)
        if mode == .preview {
            // A reversal in a single turn must replace both the requested pixels and the mark generation.
            let owner = try #require(viewer.owner)
            let generation = viewer.generation
            let surface = try #require(viewer.surface)
            #expect(viewer.image === prefetched)
            #expect(viewer.readyTarget == nil)
            workspace.moveFocus(by: -direction, surfaceMode: .preview)
            #expect(displayedFit(current, in: viewer) != nil)
            #expect(viewer.acknowledge(owner: owner, generation: generation, at: CACurrentMediaTime()) == nil)
            workspace.moveFocus(by: direction, surfaceMode: .preview)
            #expect(viewer.image === prefetched)
            #expect(viewer.generation != generation)
            #expect(viewer.readyTarget == nil)
            try #require(await waitFor {
                (surface.layer?.sublayers?.first?.contents as AnyObject?) === prefetched ? true : nil
            } == true)
        }
        let displayed = try await waitFor { displayedFit(target, in: viewer) }
        try #require(displayed != nil)
        workspace.windowRouter.register(window, as: .preview)
        if let owner = viewer.owner, let presented = viewer.acknowledge(owner: owner, generation: viewer.generation, at: CACurrentMediaTime()) {
            workspace.lastPresentedPreviewTarget = presented
        }
        #expect(workspace.permitsPreviewMark(in: mode, for: target))
        #expect(!workspace.permitsPreviewMark(in: mode, for: current))
        if mode == .compare {
            let referenceAnchor = workspace.previewSession?.reference.anchor
            workspace.select(pin.id, surfaceMode: .grid)
            try #require(await waitFor { displayedFit(pin, in: viewer) } != nil)
            #expect(tab.mode == .compare)
            #expect(workspace.previewSession?.reference.anchor == referenceAnchor)
            workspace.moveFocus(by: direction, surfaceMode: .compare)
            try #require(await waitFor { displayedFit(target, in: viewer) } != nil)
            try #require(await waitFor {
                fitBuckets.lazy.compactMap { cachedFit(for: pin, at: $0) }.first
            } != nil)
        }

        let actualSize = workspace.reviewCommandAction(.actualSize, surfaceMode: mode)
        try #require(actualSize.isEnabled)
        actualSize.perform()
        let inspection = await reviewRequest(target, representation: .detail, pixels: 8192, pairedJPEG: false).inspectionRequest()
        try #require(await waitFor {
            guard let image = workspace.media.peekCachedImage(for: inspection), image.isNativeResolution else { return nil as Bool? }
            return viewer.image === image.image && workspace.previewSession?.magnification == .pixels ? true : nil
        } == true)
        try #require(await waitFor { viewer.surface?.layer?.sublayers?.first?.contents == nil ? true : nil } == true)
        #expect(workspace.previewSession?.eyeFocus.prepared == nil)
        window.reportVisible(false)
        try #require(await waitFor { viewer.isActive ? nil : true } == true)
        for _ in 0..<4 { await Task.yield() }
        await workspace.media.discardDecodedImages()
        let distantIndex = currentIndex + direction * (mode == .compare ? 4 : 3)
        let distant = tab.visible[distantIndex]
        let thumbnail = reviewRequest(distant, representation: .thumbnail, pixels: 384,
                                      pairedJPEG: workspace.preferences.preferPairedJPEG)
        #expect(workspace.media.peekCachedImage(for: thumbnail) == nil)
        workspace.select(current.id, surfaceMode: mode)
        #expect(workspace.media.peekCachedImage(for: thumbnail) == nil)
        window.reportVisible(true)
        try #require(await waitFor { workspace.media.peekCachedImage(for: thumbnail) } != nil,
                     "The third navigation target should warm even when Preview is inspecting source pixels.")
        #expect(window.isVisible)
    }

}

@MainActor
private final class PreviewReplayWindow: NSWindow {
    private var visibleForReplay = true
    override var isVisible: Bool { visibleForReplay }
    func reportVisible(_ visible: Bool) {
        visibleForReplay = visible
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: self)
    }
}
