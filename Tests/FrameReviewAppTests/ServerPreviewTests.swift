import Foundation
import FrameReviewCore
import Testing
@testable import FrameReviewApp

extension ServerSessionTests {
    @Test func pickerReusesOneConnectionAndRevalidatesAnAcceptedPath() async throws {
        try await withServerFolders(count: 1) { root, state in
            let session = try InProcessServer(root: root, state: state)
            let browser = ServerFolderBrowser(client: session)
            let child = root.appendingPathComponent("Empty")
            try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
            let peer = session.peerID
            let (identity, parent) = try await browser.list([], peer: peer)
            #expect(parent.children == ["Empty"])
            let (second, folder) = try await browser.list(["Empty"], peer: peer)
            #expect(identity == second && folder.photos.isEmpty)
            try FileManager.default.removeItem(at: child)
            await #expect(throws: (any Error).self) { try await browser.list(["Empty"], peer: peer) }
            await #expect(throws: (any Error).self) { try await browser.list([], peer: "other") }
            #expect(await session.connections == 1)
            await session.disconnect()
        }
    }

    @Test func focusedTileLeadsAndFitCanOvertakeWaitingNeighbors() async throws {
        try await fixture(count: 12) { _, workspace, session, server in
            let photos = server.tab.visible
            let focus = try #require(server.tab.focused)
            let id = try #require(server.rows[focus.id]?.id)
            let fit = reviewRequest(focus, representation: .fit, pixels: 1280, pairedJPEG: true)
            let large = reviewRequest(focus, representation: .fit, pixels: 1281, pairedJPEG: true)
            #expect(fit.serverPreviewSize == 1280 && large.serverPreviewSize == 2048)
            let original = await PreviewRequestPlan.detailRequest(for: focus).inspectionRequest()
            #expect(PreviewRequestPlan.coversFailedFit(original, for: fit, nativePixels: true))
            #expect(!PreviewRequestPlan.coversFailedFit(original, for: fit, nativePixels: false))
            let other = reviewRequest(photos[1], representation: .fit, pixels: 1280, pairedJPEG: true)
            #expect(!PreviewRequestPlan.coversFailedFit(original, for: other, nativePixels: true))
            await session.renderPreviews(using: workspace.media)
            let tasks = photos.map { photo in Task { await server.image(photo.id, size: 512) } }
            let deadline = ContinuousClock.now + .seconds(2)
            while await session.previewGroups.isEmpty, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(1))
            }
            _ = await server.image(focus.id, size: 1280, priority: .preview)
            for task in tasks { _ = await task.value }
            let groups = await session.previewGroups
            #expect(groups.first == [id])
            #expect(groups.allSatisfy { $0.count <= 4 })
            #expect(await session.previews.prefix(2) == [512, 1280])
            #expect(groups.flatMap { $0 }.count == 13)
        }
    }

    @Test(arguments: [ReviewImagePriority.visible, .prefetch])
    func pendingPreviewsSeparateRevisionsOfTheSamePrimary(firstPriority: ReviewImagePriority) async throws {
        try await fixture { root, workspace, session, server in
            let key = try #require(server.tab.focus)
            let original = try #require(server.rows[key])
            try Data().write(to: root.appending(path: "A0.jpg.xmp"))
            await server.checkFolder()
            let revised = try #require(server.rows[key])
            try #require(original.id == revised.id && original.revision != revised.revision)
            await session.renderPreviews(using: workspace.media)
            let queue = ServerPreviewQueue(client: session)
            let old = Task { try await queue.image(original, size: 384, priority: .visible) }
            let current = Task { try await queue.image(revised, size: 384, priority: firstPriority) }
            let shared = Task { try await queue.image(revised, size: 384, priority: .visible) }
            let stale = try await old.value
            let fresh = try await current.value
            let other = try await shared.value
            #expect(stale == nil)
            #expect(fresh != nil && fresh?.image === other?.image)
            #expect(await session.previews == [384, 384])
        }
    }

    @Test func prefetchedRemoteThumbnailsAndFitAreReadyBeforeTheVisibleRequest() async throws {
        try await fixture(count: 24) { _, workspace, session, server in
            let media = workspace.media
            await session.renderPreviews(using: media)
            try await eventually { server.fields.count == 12 }
            let photo = server.tab.visible[18]
            let tile = reviewRequest(photo, representation: .thumbnail, pixels: 192, pairedJPEG: true)
            let fit = reviewRequest(photo, representation: .fit, pixels: 2048, pairedJPEG: true)
            let biggerTile = reviewRequest(photo, representation: .thumbnail, pixels: 512, pairedJPEG: true)
            _ = try await media.image(for: tile, priority: .prefetch)
            _ = try await media.image(for: fit, priority: .previewFitLookahead)
            #expect(server.fields[photo.id] == nil)
            #expect(media.peekCachedGridThumbnail(for: tile) != nil)
            #expect(media.peekCachedGridThumbnail(for: biggerTile) == nil)
            #expect(media.peekCachedThumbnail(for: biggerTile) != nil)
            #expect(media.peekCachedImage(for: fit) != nil)
            await workspace.loadViewportReviewMarks([photo], in: server.tab)
            try await eventually { server.fields[photo.id] != nil }
            _ = try await media.image(for: tile, priority: .visible)
            _ = try await media.image(for: fit, priority: .preview)
            #expect(await session.previews == [384, 2048])
            await media.discardDecodedImages()
            #expect(media.peekCachedGridThumbnail(for: tile) == nil && media.peekCachedImage(for: fit) == nil)
            _ = try await media.image(for: tile, priority: .visible)
            #expect(await session.previews.count == 3)
            server.open([])
            #expect(media.peekCachedThumbnail(for: tile) == nil)
            try await eventually { !server.loading && server.connected }
        }
    }

    @Test func remoteEyeDetectionClaimsThePreparedFrameAndRejectsAResultAfterRefresh() async throws {
        try await fixture { _, workspace, session, server in
            let tab = server.tab
            try await eventually { server.fields.count == 1 }
            let photo = try #require(tab.visible.first)
            await session.renderPreviews(using: workspace.media)
            let request = reviewRequest(photo, representation: .fit, pixels: 2048, pairedJPEG: false)
            let image = try await workspace.media.image(for: request, priority: .preview)
            let frame = PreviewLoadedFrame(captureID: photo.id, request: request, image: image, leaseID: ObjectIdentifier(tab.lease))
            let input = EyeFocusInput(capture: photo, lease: tab.lease, rendered: frame, serverGeneration: server.generation)
            let point = CGPoint(x: 0.4, y: 0.3)
            let detector = EyeFocusPreparation { pixels in
                #expect(pixels === image.image)
                return point
            }
            detector.prepare(input, using: workspace.media)
            let answer = try await detector.locate(input, using: workspace.media, server: server)
            #expect(answer == point && detector.prepared == nil)
            #expect(await session.previews == [2048])

            detector.prepare(input, using: workspace.media)
            server.open([])
            try await eventually { server.connected && !server.loading }
            await #expect(throws: ReviewMediaError.imageUnavailable) {
                try await detector.locate(input, using: workspace.media, server: server)
            }
        }
    }

    @Test func pairedFitAndPrimaryPreviewsUseDifferentQueuedRequestsAndCacheEntries() async throws {
        try await fixture { folder, workspace, session, server in
            let raw = folder.appendingPathComponent("A0.ARW")
            let sample = ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_SONY_ARW"]
            if let sample { try FileManager.default.copyItem(at: URL(fileURLWithPath: sample), to: raw) }
            else { try Data("Unsupported RAW".utf8).write(to: raw) }
            server.open([])
            try await eventually { !server.loading && server.connected }
            let photo = try #require(server.tab.visible.first)
            try #require(photo.primary.kind == .raw && photo.raster != nil)
            let media = workspace.media
            await session.renderPreviews(using: media)
            let developed = reviewRequest(photo, representation: .fit, pixels: 2048, pairedJPEG: true)
            let primary = reviewRequest(photo, representation: .fit, pixels: 2048, pairedJPEG: false)
            let detail = PreviewRequestPlan.detailRequest(for: photo)
            let ahead = Task { try await media.image(for: developed, priority: .previewFitLookahead) }
            let current = Task { try await media.image(for: primary, priority: .preview) }
            let paired = try await ahead.value
            let original = try await current.value
            #expect(paired.pixelWidth == 32 && paired.pixelHeight == 24)
            if sample != nil { #expect(original.pixelWidth > 32) }
            else { #expect(original.pixelWidth == 32) }
            #expect(media.peekCachedImage(for: developed)?.image === paired.image)
            #expect(media.peekCachedImage(for: primary)?.image === original.image)
            let bounded = try await media.image(for: detail, priority: .preview)
            #expect(bounded.image === original.image && !bounded.isNativeResolution)
            #expect(await session.downloads.isEmpty)
            #expect(await session.previews == [2048, 2048])
            let preferences = await session.preferredPrimary
            #expect(Set(preferences) == [false, true])
            #expect(workspace.leaveSlugServer())
            #expect(media.peekCachedImage(for: primary) == nil && media.peekCachedImage(for: developed) == nil)
        }
    }
}
