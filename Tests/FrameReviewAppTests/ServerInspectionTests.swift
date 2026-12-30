import AppKit
import FrameReviewCore
import ImageIO
import SwiftUI
import Testing
@testable import FrameReviewApp

/// Track a focus transfer even if the next star immediately loses focus too.
@MainActor private final class MarkFocusWindow: NSWindow {
    override var isVisible: Bool { true }
    weak var nextMark: NSView?
    var passedFocusToNextMark = false

    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        if let nextMark, responder === nextMark { passedFocusToNextMark = true }
        return super.makeFirstResponder(responder)
    }
}

extension ServerSessionTests {
    @Test func closingRemotePreviewDoesNotPassFocusToAnotherUnavailableMark() async throws {
        _ = NSApplication.shared
        try await fixture(count: 4) { _, workspace, session, server in
            workspace.defaults.set(false, forKey: "reviewPreviewShowsDetails")
            await session.renderPreviews(using: workspace.media)
            let tab = server.tab, photo = tab.visible[0]
            tab.mode = .preview
            workspace.select(photo.id, surfaceMode: .preview)
            let frame = NSRect(x: 0, y: 0, width: 1210, height: 760)
            let host = NSHostingView(rootView: PreviewWindowView(workspace: workspace))
            let window = MarkFocusWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: true)
            defer { workspace.windowRouter.register(nil, as: .preview); window.contentView = nil }
            host.frame = frame
            window.contentView = host
            workspace.windowRouter.register(window, as: .preview)
            @MainActor func canMark() -> Bool {
                workspace.markButtonAction(.toggleTag, for: photo, in: .preview).isEnabled
            }
            #expect(!canMark())
            let display = workspace.previewPresentation
            try await eventually { host.layoutSubtreeIfNeeded(); return display.image != nil }
            let owner = try #require(display.owner)
            display.isActive = true
            display.acknowledge(owner: owner, generation: display.generation, at: CACurrentMediaTime())
            try await eventually { host.layoutSubtreeIfNeeded(); return canMark() }
            // From the canvas, the overlay's first stops are Tag, Color and the first star.
            window.recalculateKeyViewLoop()
            for _ in 0..<3 { window.selectNextKeyView(nil) }
            let firstStar = try #require(window.firstResponder as? NSView)
            window.nextMark = firstStar.nextValidKeyView
            workspace.reviewWindowDidClose(.preview)
            host.layoutSubtreeIfNeeded()
            #expect(!canMark())
            #expect(!window.passedFocusToNextMark)
            #expect(await session.saveCount == 0)
        }
    }

    func portrait(at url: URL) throws {
        let context = try #require(CGContext(data: nil, width: 3200, height: 1440, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(NSColor.systemBlue.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: 3200, height: 1440))
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()),
                                   [kCGImagePropertyOrientation: 6] as CFDictionary)
        try #require(CGImageDestinationFinalize(destination))
    }

    @Test(arguments: [ReviewMode.preview, .compare])
    func remoteActualSizePresentsOriginalPixelsAndFitRestoresThePreparedImage(mode: ReviewMode) async throws {
        try await fixture(count: 3) { root, workspace, session, server in
            try portrait(at: root.appending(path: "A0.jpg"))
            let media = workspace.media
            await session.renderPreviews(using: media)
            server.open([])
            try await eventually { !server.loading && server.connected }
            server.writable = false
            workspace.defaults.set(false, forKey: "reviewPreviewShowsDetails")
            let tab = server.tab
            let photo = tab.visible[0], reference = tab.visible[1], selected = tab.visible[2]
            tab.mode = mode
            if mode == .compare { tab.reference = reference.id }
            workspace.select(photo.id, surfaceMode: mode)
            tab.selection = [selected.id]
            let frame = NSRect(x: 0, y: 0, width: 1080, height: 720)
            // Fix the scale so the two modes exercise both wire sizes even on a headless Mac.
            let fitSize = mode == .compare ? 1280 : 2048
            let images = FilmstripImages()
            let host = NSHostingView(rootView: PreviewWindowView(workspace: workspace)
                .environment(\.displayScale, mode == .compare ? 1 : 2)
                .environment(\.filmstripImages, images))
            host.frame = frame
            let window = PreviewReplayWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: true)
            defer { window.orderOut(nil); window.contentView = nil }
            window.contentView = host
            workspace.windowRouter.register(window, as: .preview)
            @MainActor func waitForImage(_ ready: @MainActor () -> Bool) async throws {
                try await eventually {
                    host.layoutSubtreeIfNeeded()
                    return ready()
                }
            }
            let viewer = workspace.previewPresentation
            let fit = reviewRequest(photo, representation: .fit, pixels: fitSize, pairedJPEG: true)
            let base = PreviewRequestPlan.detailRequest(for: photo)
            let original = await base.inspectionRequest()
            try await waitForImage {
                guard let image = media.peekCachedImage(for: fit) else { return false }
                return viewer.image === image.image
            }
            try await waitForImage { images.current[photo.id]?.height == 384 }
            let preview = try #require(viewer.image)
            #expect(preview.height == fitSize && preview.width < preview.height)
            #expect(await session.downloads.isEmpty)
            #expect(media.peekCachedImage(for: original) == nil)
            let command = workspace.reviewCommandAction(.actualSize, surfaceMode: mode)
            try #require(command.isEnabled)
            command.perform()
            try await waitForImage {
                guard let image = media.peekCachedImage(for: original) else { return false }
                return image.isNativeResolution && viewer.image === image.image && workspace.previewSession?.magnification == .pixels
            }
            #expect(viewer.image?.height == 3200 && viewer.image?.width == 1440)
            #expect(media.peekCachedInspectionRequest(for: base) == original)
            #expect(media.peekCachedImage(for: fit)?.image === preview)
            if mode == .compare {
                let pin = await PreviewRequestPlan.detailRequest(for: reference).inspectionRequest()
                try await waitForImage { media.peekCachedImage(for: pin)?.isNativeResolution == true }
                #expect(tab.pinned?.id == reference.id)
            }
            let names = await session.downloadedFiles.flatMap { $0.map(\.name) }.sorted()
            #expect(names == (mode == .compare ? ["A0.jpg", "A1.jpg"] : ["A0.jpg"]))
            workspace.reviewCommandAction(.fit, surfaceMode: mode).perform()
            try await waitForImage { viewer.image === preview && workspace.previewSession?.magnification == .fit }
            #expect(images.current[photo.id]?.height == 384)
            #expect(tab.selection == [selected.id] && tab.previewFocused?.id == photo.id)
            #expect(await session.saveCount == 0)
            for folder in await session.downloadFolders { #expect(!FileManager.default.fileExists(atPath: folder.path)) }
        }
    }

    @Test func remoteInspectionSharesOneReadAndReleasesPixelsOnRefresh() async throws {
        try await fixture(seed: .init(caption: .set("Saved"))) { _, workspace, session, server in
            let photo = try #require(server.tab.visible.first)
            let media = workspace.media
            await session.renderPreviews(using: media)
            let fit = reviewRequest(photo, representation: .fit, pixels: 4096, pairedJPEG: true)
            let base = PreviewRequestPlan.detailRequest(for: photo)
            let detail = await base.inspectionRequest()
            let bounded = PreviewRequestPlan.detailRequest(for: photo, pixels: 2560)
            #expect(detail.requestsRemoteOriginal && !bounded.requestsRemoteOriginal)
            #expect(await bounded.inspectionRequest() == detail)
            #expect(await fit.inspectionRequest() == fit)
            let image = try await media.image(for: fit, priority: .previewFitLookahead)
            #expect(media.peekCachedImage(for: bounded)?.image === image.image)
            #expect(media.peekCachedImage(for: detail) == nil)
            for priority in [ReviewImagePriority.prefetch, .previewFitLookahead, .previewLookahead] {
                await #expect(throws: CancellationError.self) { try await media.image(for: detail, priority: priority) }
            }
            #expect(await session.downloads.isEmpty)
            await session.holdDownloads(true)
            let first = Task { try await media.image(for: detail, priority: .visible) }
            let other = Task { try await media.image(for: detail, priority: .preview) }
            try await waitForTransfer(session)
            await session.holdDownloads(false)
            let a = try await first.value
            let b = try await other.value
            #expect(a.image === b.image && a.isNativeResolution && a.image !== image.image)
            let repeated = try await media.image(for: detail, priority: .preview)
            #expect(repeated.image === a.image)
            #expect(await session.downloadedFiles.map { $0.map(\.name) } == [["A0.jpg"]])
            #expect(media.peekCachedImage(for: fit)?.image === image.image)
            server.open([])
            #expect(media.peekCachedInspectionRequest(for: base) == nil)
            #expect(media.peekCachedImage(for: detail) == nil)
            try await eventually { !server.loading && server.connected }
            let fresh = try #require(server.tab.visible.first)
            let updated = await PreviewRequestPlan.detailRequest(for: fresh).inspectionRequest()
            let refreshed = try await media.image(for: updated, priority: .preview)
            #expect(refreshed.isNativeResolution)
            #expect(await session.downloads.count == 2)
            #expect(workspace.leaveSlugServer())
            #expect(media.peekCachedImage(for: updated) == nil)
            await #expect(throws: RemoteError.self) { try await media.image(for: updated, priority: .preview) }
        }
    }

    func waitForTransfer(_ session: InProcessServer) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while await session.downloadFolders.isEmpty && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(await !session.downloadFolders.isEmpty)
    }

    @Test(arguments: [false, true])
    func cancelledRemoteInspectionRemovesItsPrivateCopyAndNeverReplacesFit(disconnect: Bool) async throws {
        try await fixture { _, workspace, session, server in
            let photo = try #require(server.tab.visible.first)
            let media = workspace.media
            await session.renderPreviews(using: media)
            let detail = await PreviewRequestPlan.detailRequest(for: photo).inspectionRequest()
            await session.holdDownloads(true)
            let read = Task { try await media.image(for: detail, priority: .preview) }
            try await waitForTransfer(session)
            let folder = try #require(await session.downloadFolders.first)
            if disconnect { #expect(workspace.leaveSlugServer()) }
            else {
                // The requested preview must not wait on a large original.
                let fit = reviewRequest(photo, representation: .fit, pixels: 2048, pairedJPEG: true)
                let preview = try await media.image(for: fit, priority: .preview)
                #expect(!preview.isNativeResolution)
                read.cancel()
            }
            await #expect(throws: CancellationError.self) { try await read.value }
            try await eventually { !FileManager.default.fileExists(atPath: folder.path) }
            #expect(media.peekCachedImage(for: detail) == nil)
            #expect(await session.saveCount == 0)
        }
    }

    @Test(arguments: [MetadataWritePolicy.sidecar, .jpeg])
    func ratingDuringRemoteInspectionKeepsOnlyAStillCurrentPrimary(policy: MetadataWritePolicy) async throws {
        try await fixture { _, workspace, session, server in
            let tab = server.tab
            let photo = try #require(tab.visible.first)
            try await eventually { server.fields[photo.id] != nil }
            let before = try #require(server.rows[photo.id])
            let media = workspace.media
            let detail = await PreviewRequestPlan.detailRequest(for: photo).inspectionRequest()
            await session.holdDownloads(true)
            let transfer = Task { try await media.image(for: detail, priority: .preview) }
            try await waitForTransfer(session)
            server.policy = policy
            await workspace.registerReviewMark(.rating(4), for: [photo], in: tab, mode: .grid)?.value
            let latest = try #require(server.rows[photo.id])
            try #require(latest.revision != before.revision)
            #expect(try await session.value(latest.id).values.rating == 4)
            await session.holdDownloads(false)
            if policy == .sidecar {
                let image = try await transfer.value
                #expect(image.isNativeResolution && latest.id == before.id)
                #expect(media.peekCachedImage(for: detail)?.image === image.image)
            } else {
                await #expect(throws: CancellationError.self) { try await transfer.value }
                #expect(latest.id != before.id && media.peekCachedImage(for: detail) == nil)
                let updated = try #require(tab.byID[photo.id])
                let fresh = await PreviewRequestPlan.detailRequest(for: updated).inspectionRequest()
                #expect(try await media.image(for: fresh, priority: .preview).isNativeResolution)
            }
            #expect(server.connected && server.undo.count == 1)
        }
    }

    @Test func remoteInspectionRejectsAnOversizedSourceBeforeStartingAnyTransfer() async throws {
        try await fixture { _, workspace, session, _ in
            let file = RemoteFile(name: "Large.NEF", kind: .raw, revision: "one",
                                  bytes: Int64(SlugWire.maximumPreviewSourceBytes) + 1, modified: .distantPast)
            let row = RemotePhoto(id: "large", files: [file], ambiguous: false)
            let queue = ServerPreviewQueue(client: session, inspectingWith: workspace.media)
            await #expect(throws: ReviewMediaError.imageUnavailable) {
                try await queue.image(row, size: 8192, priority: .preview)
            }
            #expect(await session.downloadFolders.isEmpty)
        }
    }

    @Test func remoteUnsupportedRAWKeepsPreviewOnlyAndDoesNotCacheItAsAnOriginal() async throws {
        try await fixture { root, workspace, session, server in
            try Data("Unsupported".utf8).write(to: root.appending(path: "A0.ARW"))
            server.open([])
            try await eventually { !server.loading && server.connected }
            let photo = try #require(server.tab.visible.first)
            let media = workspace.media
            await session.renderPreviews(using: media)
            let detail = await PreviewRequestPlan.detailRequest(for: photo).inspectionRequest()
            let result = try await media.image(for: detail, priority: .preview)
            #expect(!result.isNativeResolution && result.pixelWidth == 32)
            #expect(media.peekCachedImage(for: detail) == nil && media.peekCachedInspectionRequest(for: detail) == nil)
            #expect(await session.downloadedFiles.map { $0.map(\.name) } == [["A0.ARW"]])
            let folder = try #require(await session.downloadFolders.first)
            #expect(!FileManager.default.fileExists(atPath: folder.path))
            #expect(server.connected)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_SONY_ARW"] != nil))
    func remoteInspectionDecodesTheOriginalSonyRAWEvenWhenFitPrefersTheJPEG() async throws {
        try await fixture { root, workspace, session, server in
            let path = try #require(ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_SONY_ARW"])
            let raw = root.appending(path: "A0.ARW")
            try FileManager.default.copyItem(at: URL(filePath: path), to: raw)
            server.open([])
            try await eventually { !server.loading && server.connected }
            let photo = try #require(server.tab.visible.first)
            let media = workspace.media
            await session.renderPreviews(using: media)
            let fit = reviewRequest(photo, representation: .fit, pixels: 2048, pairedJPEG: true)
            let paired = try await media.image(for: fit, priority: .previewFitLookahead)
            #expect(paired.pixelWidth == 32 && paired.pixelHeight == 24)
            #expect(await session.downloads.isEmpty)
            let detail = await PreviewRequestPlan.detailRequest(for: photo).inspectionRequest()
            let result = try await media.image(for: detail, priority: .preview)
            #expect(result.isNativeResolution && result.source == .renderedRAW)
            #expect(result.pixelWidth >= 6000 && result.pixelHeight >= 4000)
            #expect(media.peekCachedImage(for: fit)?.image === paired.image)
            #expect(await session.downloadedFiles.map { $0.map(\.name) } == [["A0.ARW"]])
            let folder = try #require(await session.downloadFolders.first)
            #expect(!FileManager.default.fileExists(atPath: folder.path))

            // Dimensions can look right while deferred rendering has lost
            // its temporary source. First touch the pixels after cleanup.
            let localRequest = await ReviewImageRequest(url: raw, revision: "local", isRAW: true,
                representation: .detail, maximumPixelSize: 8192).inspectionRequest()
            let local = try await media.image(for: localRequest, priority: .preview, cacheResult: false)
            let received = try #require(result.image.dataProvider?.data)
            let expected = try #require(local.image.dataProvider?.data)
            #expect(CFEqual(received, expected))
        }
    }
}
