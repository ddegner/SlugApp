import AppKit
import Foundation
import SwiftUI
@testable import FrameReviewCore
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

    @Test(arguments: [384, 512, 2048], [false, true])
    func remoteViewsShareTheFirstPixelsAndFinishAtTheirOwnSizes(first: Int, paired: Bool) async throws {
        try await fixture { root, workspace, session, server in
            try portrait(at: root.appending(path: "A0.jpg"))
            if paired { try Data("Unsupported RAW".utf8).write(to: root.appending(path: "A0.ARW")) }
            server.open([])
            try await eventually { !server.loading && server.connected }
            let tab = server.tab, media = workspace.media
            let photo = try #require(tab.focused)
            try #require((photo.primary.kind == .raw) == paired && photo.raster != nil)
            await session.renderPreviews(using: media, withCache: true)
            workspace.defaults.set(false, forKey: "reviewPreviewShowsDetails")
            tab.mode = .preview
            let sheet = reviewRequest(photo, representation: .thumbnail, pixels: 512, pairedJPEG: true)
            let strip = PreviewRequestPlan.quickRequest(for: photo, pairedJPEG: true)
            let fit = reviewRequest(photo, representation: .fit, pixels: 2048, pairedJPEG: true)
            let detail = await PreviewRequestPlan.detailRequest(for: photo).inspectionRequest()
            let lead = first == 2048 ? fit : first == 512 ? sheet : strip
            // Hold one transfer in flight before mounting the other views. Let
            // the production queue choose the next request with no reordering.
            await session.holdPreviews([384, 512, 2048])
            let work = Task { try await media.image(for: lead, priority: .visible) }
            defer { work.cancel() }
            let deadline = ContinuousClock.now + .seconds(5)
            while await session.previews.isEmpty, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(2))
            }
            try #require(await session.previews == [first])
            workspace.select(photo.id, surfaceMode: .preview)
            let selection = tab.selection
            let tile = PhotoTile(nibName: nil, bundle: nil)
            tile.show(capture: photo, request: sheet, selected: false, focused: true,
                      workspace: workspace, lease: tab.lease, tab: tab)
            let frame = NSRect(x: 0, y: 0, width: 1080, height: 760)
            let host = NSHostingView(rootView: PreviewWindowView(workspace: workspace).environment(\.displayScale, 2))
            let window = PreviewReplayWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: true)
            defer { workspace.windowRouter.register(nil, as: .preview); window.orderOut(nil); window.contentView = nil }
            host.frame = frame
            workspace.windowRouter.register(window, as: .preview)
            window.contentView = host
            let viewer = workspace.previewPresentation
            try await eventually {
                host.layoutSubtreeIfNeeded()
                return viewer.surface != nil && media.waitingDisplayCount >= 3
            }
            #expect(viewer.image == nil && tile.thumbnailImage == nil)
            let bounds = viewer.surface?.bounds.size
            await session.holdPreviews(Set([384, 512, 2048]).subtracting([first]))
            let early = try await work.value
            try await eventually {
                host.layoutSubtreeIfNeeded()
                return viewer.image === early.image && tile.thumbnailImage != nil
            }
            if first != 2048 {
                #expect(tile.thumbnailImage === early.image)
                #expect(media.peekCachedImage(for: fit) == nil)
            }
            if first == 384 {
                #expect(tile.imageState == .needsLoad && media.peekCachedGridThumbnail(for: sheet) == nil)
            }
            #expect(viewer.target?.captureID == photo.id)
            await session.holdPreviews([])
            try await eventually {
                host.layoutSubtreeIfNeeded()
                return viewer.image?.height == 2048 && tile.thumbnailImage?.height == 512 &&
                    media.peekCachedImage(for: strip)?.pixelHeight == 384 && media.waitingDisplayCount == 0
            }
            #expect(viewer.surface?.bounds.size == bounds)
            #expect(viewer.image === media.peekCachedImage(for: fit)?.image)
            #expect(tile.thumbnailImage === media.peekCachedImage(for: sheet)?.image)
            #expect(tab.focus == photo.id && tab.selection == selection)
            #expect(media.peekCachedImage(for: detail) == nil)
            #expect(await session.downloads.isEmpty)
            let expected = first == 2048 ? [2048] : [first, 2048]
            if paired {
                // Eye detection needs the primary crop after the developed Fit settles.
                // Wait for it so this check also catches accidental cross-source reuse.
                let primary = reviewRequest(photo, representation: .fit, pixels: 1536, pairedJPEG: false)
                try await eventually {
                    host.layoutSubtreeIfNeeded()
                    return media.peekCachedImage(for: primary) != nil
                }
                #expect(media.peekCachedImage(for: primary)?.image !== viewer.image)
            }
            let transfers = await session.previews
            let sources = await session.preferredPrimary
            #expect(transfers == expected + (paired ? [2048] : []))
            #expect(sources == Array(repeating: false, count: expected.count) + (paired ? [true] : []))
        }
    }

    @Test func borrowedThumbnailsStopAtReuseAndCannotCrossPhotoOrSource() async throws {
        try await fixture(count: 2) { root, workspace, session, server in
            try portrait(at: root.appending(path: "A0.jpg"))
            try Data("Unsupported RAW".utf8).write(to: root.appending(path: "A0.ARW"))
            server.open([])
            try await eventually { !server.loading && server.connected }
            let tab = server.tab, media = workspace.media
            let pair = try #require(tab.visible.first { $0.raster != nil && $0.primary.kind == .raw })
            let other = try #require(tab.visible.first { $0.id != pair.id })
            await session.renderPreviews(using: media, withCache: true)
            let primary = PreviewRequestPlan.quickRequest(for: pair, pairedJPEG: false)
            let sheet = reviewRequest(pair, representation: .thumbnail, pixels: 512, pairedJPEG: true)
            let quick = PreviewRequestPlan.quickRequest(for: pair, pairedJPEG: true)
            let otherQuick = PreviewRequestPlan.quickRequest(for: other, pairedJPEG: true)
            _ = try await media.image(for: primary, priority: .preview)
            await session.holdPreviews([384, 512])
            let tile = PhotoTile(nibName: nil, bundle: nil)
            tile.show(capture: pair, request: sheet, selected: false, focused: true,
                      workspace: workspace, lease: tab.lease, tab: tab)
            try await eventually { media.waitingDisplayCount == 1 }
            #expect(tile.thumbnailImage == nil)
            tile.prepareForReuse()
            let request = Task { try await media.image(for: sheet, priority: .preview) }
            defer { request.cancel() }
            let end = ContinuousClock.now + .seconds(5)
            while await session.previews.last != 512, ContinuousClock.now < end {
                try await Task.sleep(for: .milliseconds(2))
            }
            try #require(await session.previews.last == 512)
            tile.show(capture: other, request: otherQuick, selected: false, focused: false,
                      workspace: workspace, lease: tab.lease, tab: tab)
            await session.holdPreviews([384])
            let larger = try await request.value
            #expect(tile.thumbnailImage == nil)
            let late = PhotoTile(nibName: nil, bundle: nil)
            late.show(capture: pair, request: quick, selected: false, focused: false,
                      workspace: workspace, lease: tab.lease, tab: tab)
            #expect(late.thumbnailImage === larger.image && late.imageState == .needsLoad)
            #expect(media.peekCachedImage(for: quick) == nil)
            server.open([])
            await session.holdPreviews([])
            try await eventually { !server.loading && server.connected && media.waitingDisplayCount == 0 }
            #expect(tile.thumbnailImage == nil && media.peekCachedImage(for: quick) == nil)
        }
    }

    /// Wait on a real, lower-priority thumbnail while an unrelated download is blocked.
    /// A faster network or a cache hit at the front of the download queue cannot pass this check.
    @Test(arguments: [512, 2048])
    func largerReplyFinishesWaitingThumbnailsDuringLookahead(first: Int) async throws {
        try await fixture(count: 3) { root, workspace, session, server in
            try portrait(at: root.appending(path: "A0.jpg"))
            server.open([])
            try await eventually { !server.loading && server.connected }
            let tab = server.tab, media = workspace.media
            let photo = try #require(tab.focused)
            let neighbor = tab.visible[1]
            let lead = reviewRequest(photo, representation: first == 512 ? .thumbnail : .fit, pixels: first, pairedJPEG: true)
            let target = reviewRequest(photo, representation: .thumbnail, pixels: first == 512 ? 384 : 512, pairedJPEG: true)
            await session.renderPreviews(using: media, withCache: true)
            await session.holdPreviews([first, 1280])
            let download = Task { try await media.image(for: lead, priority: .preview) }
            try await waitForPreview { await session.previews == [first] }
            let next = Task { await server.image(neighbor.id, size: 1280, priority: .previewFitLookahead) }
            let tile = Task { try await media.image(for: target, priority: .visible) }
            let duplicate = Task { try await media.image(for: target, priority: .visible) }
            try await waitForPreview { await session.cacheChecks > 0 }
            #expect(media.peekCachedImage(for: target) == nil)
            await session.holdPreviews([1280])
            let source = try await download.value
            try await waitForPreview { await session.previews == [first, 1280] }
            try await eventually { media.peekCachedImage(for: target) != nil }
            let exact = try await tile.value
            #expect(exact.pixelHeight == target.serverPreviewSize && exact.pixelHeight < source.pixelHeight)
            #expect(!exact.isNativeResolution)
            #expect(try await duplicate.value.image === exact.image)
            #expect(await session.previews == [first, 1280])
            await session.holdPreviews([])
            #expect(await next.value != nil)
            #expect(await session.previews == [first, 1280])
        }
    }

    @Test func lateThumbnailCanFinishLocallyWhileOtherSourcesAndMissesWait() async throws {
        try await fixture(count: 3) { root, workspace, session, server in
            try portrait(at: root.appending(path: "A0.jpg"))
            server.open([])
            try await eventually { !server.loading && server.connected }
            let tab = server.tab, media = workspace.media
            let row = try #require(server.rows[tab.visible[0].id])
            let neighbor = try #require(server.rows[tab.visible[1].id])
            let queue = ServerPreviewQueue(client: session)
            defer { queue.reset() }
            await session.renderPreviews(using: media, withCache: true)
            _ = try await queue.image(row, size: 2048, priority: .preview)
            await session.holdPreviews([1280])
            let busy = Task { try await queue.image(neighbor, size: 1280, priority: .previewFitLookahead) }
            try await waitForPreview { await session.previews == [2048, 1280] }
            let other = Task { try await queue.image(row, size: 384, priority: .visible, preferPrimary: true) }
            let tiny = Task { try await queue.image(neighbor, size: 512, priority: .visible, focused: true) }
            let local = try await queue.image(row, size: 384, priority: .visible)
            #expect(local?.pixelHeight == 384)
            try await waitForPreview { await session.cacheChecks >= 3 }
            #expect(await session.previews == [2048, 1280])
            await session.holdPreviews([])
            _ = try await busy.value
            let small = try await tiny.value
            #expect(small?.pixelWidth == 32)
            let primary = try #require(try await other.value)
            #expect(primary.pixelHeight == 384 && primary.image !== local?.image)
            #expect(await session.previews == [2048, 1280, 512, 384])
            #expect(await session.preferredPrimary == [false, false, false, true])
        }
    }

    enum CacheRace: CaseIterable { case cancel, reset, downloadSlotOpens }

    @Test(arguments: CacheRace.allCases)
    func waitingThumbnailCompletesOnceDuringCacheLookup(_ race: CacheRace) async throws {
        try await fixture(count: 2) { root, workspace, session, server in
            try portrait(at: root.appending(path: "A0.jpg"))
            server.open([])
            try await eventually { !server.loading && server.connected }
            let row = try #require(server.rows[server.tab.visible[0].id])
            let neighbor = try #require(server.rows[server.tab.visible[1].id])
            let queue = ServerPreviewQueue(client: session)
            defer { queue.reset() }
            await session.renderPreviews(using: workspace.media, withCache: true)
            _ = try await queue.image(row, size: 2048, priority: .preview)
            await session.holdPreviews([1280])
            let busy = Task { try await queue.image(neighbor, size: 1280, priority: .previewFitLookahead) }
            try await waitForPreview { await session.previews == [2048, 1280] }
            await session.holdCache(true)
            let pending = Task { try await queue.image(row, size: 512, priority: .visible) }
            try await waitForPreview { await session.cachePaused }
            if race == .downloadSlotOpens {
                // The normal batch can consume the cached pixels before the local reply returns.
                await session.holdPreviews([])
                _ = try await busy.value
                #expect(try await pending.value?.pixelHeight == 512)
            } else {
                if race == .reset { queue.reset() } else { pending.cancel() }
                do { _ = try await pending.value; Issue.record("A cancelled viewer received a local thumbnail") }
                catch is CancellationError {}
                await session.holdPreviews([])
                _ = try? await busy.value
            }
            await session.holdCache(false)
            let retry = try await queue.image(row, size: 512, priority: .visible)
            #expect(retry?.pixelHeight == 512)
            #expect(await session.previews == [2048, 1280])
        }
    }

    private func waitForPreview(_ ready: @MainActor () async -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(3)
        while !(await ready()), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(2)) }
        try #require(await ready())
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
