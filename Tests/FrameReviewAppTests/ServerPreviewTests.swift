import AppKit
import Foundation
import SwiftUI
@testable import FrameReviewCore
import Testing
@testable import FrameReviewApp

@MainActor
final class FilmstripImages: FilmstripImageObserver {
    private(set) var first = [String: CGImage]()
    private(set) var current = [String: CGImage]()

    func record(_ id: String, _ image: CGImage?) {
        if first[id] == nil { first[id] = image }
        current[id] = image
    }
}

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
            await session.holdPreviews([384, 512, 1280, 2048])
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
            let images = FilmstripImages()
            let host = NSHostingView(rootView: PreviewWindowView(workspace: workspace)
                .environment(\.displayScale, 2).environment(\.filmstripImages, images))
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
            await session.holdPreviews(Set([384, 512, 1280, 2048]).subtracting([first]))
            let early = try await work.value
            try await eventually {
                host.layoutSubtreeIfNeeded()
                return viewer.image === early.image && tile.thumbnailImage != nil && images.first[photo.id] != nil
            }
            // Local reduction can finish in the same SwiftUI update as the loan.
            #expect(images.first[photo.id] === early.image || images.first[photo.id]?.height == 384)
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
                    images.current[photo.id]?.height == 384 && media.waitingDisplayCount == 0
            }
            #expect(images.current[photo.id] === media.peekCachedImage(for: strip)?.image)
            #expect(viewer.surface?.bounds.size == bounds)
            #expect(viewer.image === media.peekCachedImage(for: fit)?.image)
            #expect(tile.thumbnailImage === media.peekCachedImage(for: sheet)?.image)
            #expect(tab.focus == photo.id && tab.selection == selection)
            #expect(media.peekCachedImage(for: detail) == nil)
            #expect(await session.downloads.isEmpty)
            let expected = first == 2048 ? [2048] : [first, 1280, 2048]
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

    private struct StripHost: View {
        let workspace: Workspace
        let tab: ReviewTab
        let session: PreviewSession
        @FocusState private var focus: PreviewFocus?

        var body: some View {
            PreviewFilmstrip(workspace: workspace, tab: tab, mode: .preview, position: .bottom,
                             focus: $focus, session: session)
                .environment(\.displayScale, 1)
        }
    }

    @Test func mountedFilmstripFollowsFocusAndKeepsPixelsWhenRefinementFails() async throws {
        try await fixture(count: 2) { root, workspace, session, server in
            for i in 0...1 { try portrait(at: root.appending(path: "A\(i).jpg")) }
            server.open([])
            try await eventually { !server.loading && server.connected }
            let tab = server.tab, media = workspace.media
            let a = tab.visible[0], b = tab.visible[1]
            tab.mode = .preview
            tab.focus = a.id
            tab.selection = [a.id]
            await session.renderPreviews(using: media, withCache: true)
            await media.handleMemoryPressure(.warning)
            await session.holdPreviews([384])
            let preview = PreviewSession(), images = FilmstripImages()
            let host = NSHostingView(rootView: StripHost(workspace: workspace, tab: tab, session: preview)
                .environment(\.filmstripImages, images))
            let frame = NSRect(x: 0, y: 0, width: 900, height: 112)
            let window = PreviewReplayWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: true)
            defer { window.orderOut(nil); window.contentView = nil }
            host.frame = frame
            window.contentView = host
            try await eventually {
                host.layoutSubtreeIfNeeded()
                return media.waitingDisplayCount == 2
            }
            try await waitForPreview { await session.previews == [384] }
            tab.focus = b.id
            try await eventually {
                host.layoutSubtreeIfNeeded()
                return preview.filmstrip.origin.x > 0
            }
            // Supply both Fit replies independently of the stalled thumbnail queue.
            @MainActor func supplyFit(_ photo: PhotoCapture) async throws -> CGImage {
                let row = try #require(server.rows[photo.id])
                let result = try await session.images([row], size: 2048, preferPrimary: false)
                let fit = try #require(result[row.id])
                let request = reviewRequest(photo, representation: .fit, pixels: 2048, pairedJPEG: true)
                media.rememberServerImage(fit, for: request)
                return fit.image
            }
            let first = try await supplyFit(a)
            let second = try await supplyFit(b)
            try await eventually {
                host.layoutSubtreeIfNeeded()
                return images.current[b.id] === second
            }
            #expect(images.current[a.id] == nil && images.first[a.id] == nil)
            #expect(images.first[b.id] === second)
            tab.focus = a.id
            try await eventually {
                host.layoutSubtreeIfNeeded()
                return images.current[a.id] === first
            }
            let point = CGPoint(x: 14, y: 0)
            preview.filmstrip.userScrolled(to: point, in: tab)
            let unavailable = try #require(server.rows[a.id])
            await session.omitPreview(unavailable.id)
            await session.holdPreviews([])
            try await eventually {
                host.layoutSubtreeIfNeeded()
                return images.current[b.id]?.height == 384 && media.waitingDisplayCount == 0
            }
            #expect(images.current[a.id] === first)
            #expect(preview.filmstrip.origin == point)
            #expect(tab.previewFocus == a.id && tab.selection == [a.id])
            let groups = await session.previewGroups
            let sizes = await session.previews
            let thumbnails = zip(groups, sizes).filter { $0.1 == 384 }.flatMap { $0.0 }
            #expect(thumbnails.sorted() == server.rows.values.map(\.id).sorted())
            #expect(await session.downloads.isEmpty)
        }
    }

    @Test func tinyPairedTileIsTemporaryAndCannotSatisfyASharpRequest() async throws {
        try await fixture { root, workspace, session, server in
            let url = root.appending(path: "A0.jpg")
            let context = try #require(CGContext(data: nil, width: 1200, height: 900, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            let writer = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil))
            CGImageDestinationAddImage(writer, try #require(context.makeImage()),
                [kCGImageDestinationEmbedThumbnail: true, kCGImagePropertyOrientation: 6] as CFDictionary)
            try #require(CGImageDestinationFinalize(writer))
            try Data("unreadable".utf8).write(to: root.appending(path: "A0.ARW"))
            server.open([])
            try await eventually { !server.loading && server.connected }
            let tab = server.tab, media = workspace.media
            let pair = try #require(tab.focused)
            let sheet = reviewRequest(pair, representation: .thumbnail, pixels: 384, pairedJPEG: true)
            let raw = reviewRequest(pair, representation: .thumbnail, pixels: 384, pairedJPEG: false)
            await session.renderPreviews(using: media, withCache: true)
            await session.holdPreviews([384])
            #expect(await media.embeddedGridThumbnail(for: raw) == nil)
            let tile = PhotoTile(nibName: nil, bundle: nil)
            tile.show(capture: pair, request: sheet, selected: false, focused: true,
                      workspace: workspace, lease: tab.lease, tab: tab)
            try await waitForPreview { await session.previews == [384] }
            let tiny = try #require(tile.thumbnailImage)
            #expect(tiny.width < tiny.height && tiny.height <= 192)
            #expect(tile.imageState == .needsLoad && media.peekCachedGridThumbnail(for: sheet) == nil)
            #expect(await session.tinyGroups.count == 1)
            await session.holdPreviews([])
            try await eventually { tile.imageState == .displayed }
            #expect(tile.thumbnailImage?.height == 384 && tile.thumbnailImage?.width == 288)
            #expect(media.peekCachedGridThumbnail(for: sheet)?.image === tile.thumbnailImage)
            #expect(await session.readerAttempts == 0)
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

    @Test(arguments: [true, false])
    func pendingTileBorrowsFitOnlyAtCurrentFocus(_ initial: Bool) async throws {
        try await fixture(count: 2) { root, workspace, session, server in
            try portrait(at: root.appending(path: "A0.jpg"))
            server.open([])
            try await eventually { !server.loading && server.connected }
            let tab = server.tab, media = workspace.media
            let original = tab.visible[0], other = tab.visible[1]
            let fit = reviewRequest(original, representation: .fit, pixels: 2048, pairedJPEG: true)
            let thumb = reviewRequest(original, representation: .thumbnail, pixels: 512, pairedJPEG: true)
            await session.renderPreviews(using: media, withCache: true)
            await session.holdPreviews([2048, 512])
            let lead = Task { try await media.image(for: fit, priority: .preview) }
            defer { lead.cancel() }
            try await waitForPreview { await session.previews == [2048] }
            let tile = PhotoTile(nibName: nil, bundle: nil)
            tab.focus = initial ? original.id : other.id
            tile.show(capture: original, request: thumb, selected: false, focused: initial,
                      workspace: workspace, lease: tab.lease, tab: tab)
            try await eventually { media.waitingDisplayCount == 1 }
            try await waitForPreview { await session.cacheChecks > 0 }
            tab.focus = initial ? other.id : original.id
            tile.show(capture: original, request: thumb, selected: false, focused: !initial,
                      workspace: workspace, lease: tab.lease, tab: tab)
            // Hold the exact thumbnail long enough to inspect the borrowed pixels.
            await media.handleMemoryPressure(.warning)
            await session.holdPreviews([512])
            let borrowed = try await lead.value
            #expect((tile.thumbnailImage === borrowed.image) == !initial)
            if initial {
                #expect(tile.thumbnailImage == nil)
                tab.focus = original.id
                tile.show(capture: original, request: thumb, selected: false, focused: true,
                          workspace: workspace, lease: tab.lease, tab: tab)
                #expect(tile.thumbnailImage === borrowed.image)
            }
            try await waitForPreview { await session.previews == [2048, 512] }
            await media.handleMemoryPressure(.normal)
            await session.holdPreviews([])
            try await eventually { tile.thumbnailImage?.height == 512 }
            #expect(await session.previews == [2048, 512])
            tile.prepareForReuse()
        }
    }

    @Test func pairedFallbackTracksTheJPEGWithoutChangingSelection() async throws {
        try await fixture { root, workspace, session, server in
            let jpg = root.appending(path: "A0.jpg")
            try Data("Unsupported RAW".utf8).write(to: root.appending(path: "A0.ARW"))
            server.open([])
            try await eventually { !server.loading && server.connected }
            let tab = server.tab, media = workspace.media
            let a = try #require(tab.focused)
            try #require(a.primary.kind == .raw && a.raster != nil)
            await session.renderPreviews(using: media, withCache: true)
            let q = reviewRequest(a, representation: .fit, pixels: 2048, pairedJPEG: false)
            let shown = try await media.image(for: q, priority: .preview)
            workspace.select(a.id, surfaceMode: .preview)
            let focus = tab.focus, selection = tab.selection
            let frame = PreviewLoadedFrame(captureID: a.id, request: q, image: shown, leaseID: ObjectIdentifier(tab.lease))
            let detail = await PreviewRequestPlan.detailRequest(for: a).inspectionRequest()
            let developed = reviewRequest(a, representation: .fit, pixels: 2048, pairedJPEG: true)
            _ = try await media.image(for: developed, priority: .preview)
            try Data("<x:xmpmeta xmlns:x='adobe:ns:meta/'/>".utf8).write(to: root.appending(path: "A0.xmp"))
            await server.checkFolder()
            let marked = try #require(tab.byID[a.id])
            #expect(marked.files.count == a.files.count + 1)
            #expect(frame.belongs(to: marked))
            #expect(reviewRequest(marked, representation: .fit, pixels: 2048, pairedJPEG: false) == q)
            #expect(try await media.image(for: q, priority: .preview).image === shown.image)
            try FileManager.default.removeItem(at: jpg)
            try portrait(at: jpg)
            await server.checkFolder()
            let updated = try #require(tab.byID[a.id])
            let replacement = reviewRequest(updated, representation: .fit, pixels: 2048, pairedJPEG: false)
            #expect(a.raster?.revision != updated.raster?.revision && a.primary == updated.primary)
            #expect(!frame.belongs(to: updated))
            #expect(!PreviewRequestPlan.canReuse(q, for: replacement))
            let bounded = PreviewRequestPlan.detailRequest(for: updated, pixels: 4096)
            #expect(await bounded.inspectionRequest() == detail)
            #expect(PreviewRequestPlan.canReuse(detail, for: bounded))
            #expect(!PreviewRequestPlan.canReuse(PreviewRequestPlan.detailRequest(for: updated), for: detail))
            #expect(media.peekCachedImage(for: replacement) == nil)
            await #expect(throws: CancellationError.self) { try await media.image(for: q, priority: .preview) }
            let second = try await media.image(for: replacement, priority: .preview)
            let next = reviewRequest(updated, representation: .fit, pixels: 2048, pairedJPEG: true)
            let jpeg = try await media.image(for: next, priority: .preview)
            #expect(shown.pixelHeight == 24 && second.pixelHeight == 2048 && jpeg.pixelHeight == 2048)
            #expect(second.image !== jpeg.image && second.image !== shown.image)
            #expect(tab.focus == focus && tab.selection == selection)
            #expect(await session.preferredPrimary == [true, false, true, false])
        }
    }

    @Test func visibleFitPassesAnUnrelatedTransferUsingOnlyAnExactDiskHit() async throws {
        try await withServerFolders(count: 3) { root, state in
            try portrait(at: root.appending(path: "A0.jpg"))
            let session = try InProcessServer(root: root, state: state)
            _ = try await session.connect()
            let rows = try await session.list([]).photos
            let cache = root.deletingLastPathComponent().appending(path: "Cache")
            let warm = MediaPipeline(cacheDirectory: cache)
            await session.renderPreviews(using: warm, withCache: true)
            let queue = ServerPreviewQueue(client: session)
            defer { queue.reset() }
            #expect(try await queue.image(rows[0], size: 2048, priority: .preview)?.pixelHeight == 2048)
            try await waitForPreview { warm.pendingServerWrites == 0 }
            let cold = MediaPipeline(cacheDirectory: cache)
            await session.renderPreviews(using: cold, withCache: true)
            await session.holdPreviews([1280])
            let busy = Task { try await queue.image(rows[1], size: 1280, priority: .previewFitLookahead) }
            try await waitForPreview { await session.previews == [2048, 1280] }
            let different = Task { try await queue.image(rows[0], size: 1280, priority: .preview) }
            let hit = Task { try await queue.image(rows[0], size: 2048, priority: .preview) }
            try await waitForPreview { await session.cacheChecks == 2 }
            #expect(try await hit.value?.pixelHeight == 2048)
            #expect(await session.previews == [2048, 1280])
            await session.holdPreviews([])
            _ = try await busy.value
            #expect(try await different.value?.pixelHeight == 1280)
            #expect(await session.previews == [2048, 1280, 1280])
        }
    }

    @Test func remoteFitWaitsForVisiblePixelsAndOnlyUpgradesTheCurrentPhoto() async throws {
        try await fixture(count: 2) { _, workspace, session, server in
            let tab = server.tab, media = workspace.media
            let first = tab.visible[0], last = tab.visible[1]
            let loader = PreviewLoader()
            defer { loader.suspend() }
            tab.mode = .preview
            let demand = PreviewRenditionDemand(fitMode: .progressive)
            @MainActor func show(_ photo: PhotoCapture) {
                tab.inspect(photo.id, in: .preview)
                let plan = PreviewRequestPlan(capture: photo, demand: demand)
                loader.configure(capture: photo, in: tab, demand: demand, request: plan.primary, quick: nil,
                                 using: media, priority: .preview, isReference: false)
            }
            await session.renderPreviews(using: media, withCache: true)
            await session.holdPreviews([1280])
            show(first)
            try await waitForPreview { await session.previews == [1280] }
            // Even a reply slower than the whole pause must get a chance to display.
            try await Task.sleep(for: PreviewRequestPlan.remoteFitDelay + .milliseconds(20))
            await session.holdPreviews([])
            try await eventually { loader.rendered?.request.representation == .browsingFit }
            try await Task.sleep(for: .milliseconds(220))
            #expect(await session.previews == [1280])
            show(last)
            try await eventually { loader.rendered?.belongs(to: last) == true }
            #expect(loader.rendered?.request.representation == .browsingFit)
            try await eventually { loader.rendered?.request.representation == .fit }
            #expect(loader.rendered?.belongs(to: last) == true)
            #expect(await session.previews == [1280, 1280, 2048])
            let lastID = try #require(server.rows[last.id]?.id)
            #expect(await session.previewGroups.last == [lastID])

            // A reverse step reuses either size synchronously at keyboard commit.
            tab.inspect(first.id, in: .preview)
            loader.accept(first, in: tab, using: media, fitMode: .progressive)
            #expect(loader.rendered?.request.representation == .browsingFit)
            tab.inspect(last.id, in: .preview)
            loader.accept(last, in: tab, using: media, fitMode: .progressive)
            #expect(loader.rendered?.request.representation == .fit)
            #expect(await session.previews == [1280, 1280, 2048])
        }
    }

    @Test func remoteFitReusesFullDiskImageWithoutRequestingSmallerPixels() async throws {
        try await fixture { _, workspace, session, server in
            let media = workspace.media
            let photo = try #require(server.tab.focused)
            await session.renderPreviews(using: media, withCache: true)
            let fit = PreviewRequestPlan(capture: photo, demand: .init()).fit
            _ = try await media.image(for: fit, priority: .preview)
            try await waitForPreview { media.pendingServerWrites == 0 }
            await media.discardDecodedImages()
            #expect(media.peekCachedImage(for: fit) == nil)
            let small = PreviewRequestPlan.browsingFit(for: fit)
            let image = try await media.image(for: small, priority: .preview)
            #expect(await session.previews == [2048])
            #expect(media.peekCachedImage(for: fit)?.image === image.image)
            #expect(media.peekCachedImage(for: small) == nil)
        }
    }

    @Test func directFitDoesNotWaitForPendingRemoteRefinement() async throws {
        try await fixture { _, workspace, session, server in
            let tab = server.tab, media = workspace.media
            let photo = try #require(tab.focused)
            tab.mode = .preview
            await session.renderPreviews(using: media, withCache: true)
            let loader = PreviewLoader()
            defer { loader.suspend() }
            let fit = PreviewRequestPlan(capture: photo, demand: .init()).fit
            @MainActor func show(_ mode: PreviewFitMode) {
                loader.configure(capture: photo, in: tab, demand: .init(fitMode: mode), request: fit,
                                 quick: nil, using: media, priority: .preview, isReference: false)
            }
            show(.progressive)
            try await eventually { loader.rendered?.request.representation == .browsingFit }
            let start = ContinuousClock.now
            show(.full)
            try await eventually { loader.rendered?.request == fit }
            #expect(start.duration(to: .now) < PreviewRequestPlan.remoteFitDelay)
            #expect(await session.previews == [1280, 2048])
        }
    }

    @Test func remoteFitPreparesOnlyTheNearestPhotos() {
        let remote = PreviewLookahead.fitWindow(remote: true)
        #expect(remote.ahead == 3 && remote.behind == 1)
        let local = PreviewLookahead.fitWindow(remote: false)
        #expect(local.ahead == 36 && local.behind == 5)
    }

    @Test func visibleMissPassesBothNearbyThumbnailsAndPredictedFit() async throws {
        try await fixture(count: 5) { _, workspace, session, server in
            let rows = try server.tab.visible.map { photo in try #require(server.rows[photo.id]) }
            let queue = ServerPreviewQueue(client: session)
            defer { queue.reset() }
            await session.renderPreviews(using: workspace.media, withCache: true)
            await session.holdPreviews([2048])
            let busy = Task { try await queue.image(rows[0], size: 2048, priority: .preview) }
            try await waitForPreview { await session.previews == [2048] }
            let far = Task { try await queue.image(rows[1], size: 1280, priority: .previewFitLookahead) }
            let tile = Task { try await queue.image(rows[2], size: 512, priority: .visible) }
            let near = Task { try await queue.image(rows[3], size: 384, priority: .previewLookahead) }
            let focus = Task { try await queue.image(rows[4], size: 2048, priority: .preview) }
            try await waitForPreview { await session.cacheChecks == 2 }
            await session.holdPreviews([])
            for task in [busy, far, tile, near, focus] { #expect(try await task.value != nil) }
            #expect(await session.previews == [2048, 2048, 512, 384, 1280])
        }
    }

    @Test func focusedTileDoesNotJoinAnotherBatchWhileItsFirstLookupWaits() async throws {
        try await fixture(count: 4) { _, workspace, session, server in
            let rows = try server.tab.visible.map { photo in try #require(server.rows[photo.id]) }
            let queue = ServerPreviewQueue(client: session)
            defer { queue.reset() }
            await session.renderPreviews(using: workspace.media, withCache: true)
            await session.holdPreviews([2048])
            let busy = Task { try await queue.image(rows[0], size: 2048, priority: .preview) }
            try await waitForPreview { await session.previews == [2048] }
            await session.holdCache(true)
            let other = Task { try await queue.image(rows[1], size: 384, priority: .previewLookahead) }
            let focus = Task { try await queue.image(rows[2], size: 384, priority: .visible, focused: true) }
            try await waitForPreview { await session.cachePaused }
            let later = Task { try await queue.image(rows[3], size: 1280, priority: .previewFitLookahead) }
            await session.holdPreviews([])
            for task in [busy, focus, other, later] { #expect(try await task.value != nil) }
            await session.holdCache(false)
            let groups = await session.previewGroups
            #expect(groups == [[rows[0].id], [rows[2].id], [rows[1].id], [rows[3].id]])
        }
    }

    @Test(arguments: [true, false])
    func focusedThumbnailFollowsTheActiveReviewWindow(lightTable: Bool) async throws {
        try await fixture(count: 4) { _, workspace, session, server in
            let tab = server.tab
            await workspace.registerReviewMark(.tag(true), for: tab.captures, in: tab, mode: .grid)?.value
            try await eventually { server.fields.count == 4 }
            tab.mode = .survey
            workspace.refreshSurvey(in: tab)
            let ids = tab.survey.frames.map(\.id)
            try #require(ids.count == 4)
            tab.focus = ids[0]
            tab.survey.focus = ids[3]
            tab.selection = [ids[2]]
            workspace.surveyHasFocus = lightTable
            let target = try #require(server.rows[lightTable ? ids[3] : ids[0]])
            await session.renderPreviews(using: workspace.media, withCache: true)
            await session.holdPreviews([2048])
            let busy = Task { await server.image(ids[1], size: 2048, priority: .preview) }
            try await waitForPreview { await session.previews == [2048] }
            let tiles = ids.map { id in Task { await server.image(id, size: 384, priority: .visible) } }
            try await waitForPreview { await session.cacheChecks >= 4 }
            await session.holdPreviews([])
            _ = await busy.value
            for tile in tiles { #expect(await tile.value != nil) }
            let groups = await session.previewGroups
            try #require(groups.count > 1)
            #expect(groups[1] == [target.id])
            #expect(tab.focus == ids[0] && tab.survey.focus == ids[3] && tab.selection == [ids[2]])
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
            // For Fit, let the larger reply arrive during the suspended miss.
            if first == 2048 { await session.holdCache(true) }
            let tile = Task { try await media.image(for: target, priority: .visible) }
            let duplicate = Task { try await media.image(for: target, priority: .visible) }
            try await waitForPreview { await session.cacheChecks > 0 }
            #expect(media.peekCachedImage(for: target) == nil)
            await session.holdPreviews([1280])
            let source = try await download.value
            try await waitForPreview { await session.previews == [first, 1280] }
            if first == 2048 { await session.holdCache(false) }
            try await eventually { media.peekCachedImage(for: target) != nil }
            let exact = try await tile.value
            #expect(exact.pixelHeight == target.serverPreviewSize && exact.pixelHeight < source.pixelHeight)
            #expect(!exact.isNativeResolution)
            #expect(try await duplicate.value.image === exact.image)
            #expect(await session.cacheChecks == 2)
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

    @Test func identicalQueuedThumbnailsShareAMissAndKeepSeparateCancellations() async throws {
        try await fixture(count: 3) { _, workspace, session, server in
            let tab = server.tab
            let row = try #require(server.rows[tab.visible[0].id])
            let neighbor = try #require(server.rows[tab.visible[1].id])
            let last = try #require(server.rows[tab.visible[2].id])
            let queue = ServerPreviewQueue(client: session)
            defer { queue.reset() }
            await session.renderPreviews(using: workspace.media, withCache: true)
            await session.holdPreviews([1280])
            let busy = Task { try await queue.image(neighbor, size: 1280, priority: .previewFitLookahead) }
            try await waitForPreview { await session.previews == [1280] }
            await session.holdCache(true)
            let first = Task { try await queue.image(row, size: 384, priority: .visible) }
            try await waitForPreview { await session.cachePaused }
            let second = Task { try await queue.image(row, size: 384, priority: .visible, focused: true) }
            let third = Task { try await queue.image(row, size: 384, priority: .visible) }
            // This distinct lookup is a barrier after the three viewers.
            let tail = Task { try await queue.image(last, size: 512, priority: .visible) }
            await Task.yield()
            await session.holdCache(false)
            try await waitForPreview { await session.cacheChecks >= 2 }
            first.cancel()
            await #expect(throws: CancellationError.self) { try await first.value }
            await session.holdPreviews([])
            _ = try await busy.value
            let shared = try #require(try await second.value)
            #expect(try await third.value?.image === shared.image)
            _ = try await tail.value
            #expect(await session.cacheChecks == 2)
            #expect(await session.previews == [1280, 384, 512])
        }
    }

    enum CacheRace: CaseIterable { case cancel, reset, downloadSlotOpens }

    @Test(arguments: CacheRace.allCases, [512, 2048])
    func visiblePreviewCompletesOnceDuringCacheLookup(_ race: CacheRace, size: Int) async throws {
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
            let pending = Task { try await queue.image(row, size: size, priority: size == 512 ? .visible : .preview) }
            try await waitForPreview { await session.cachePaused }
            if race == .downloadSlotOpens {
                // The normal batch can consume the cached pixels before the local reply returns.
                await session.holdPreviews([])
                _ = try await busy.value
                #expect(try await pending.value?.pixelHeight == size)
            } else {
                if race == .reset { queue.reset() } else { pending.cancel() }
                do { _ = try await pending.value; Issue.record("A cancelled viewer received a local preview") }
                catch is CancellationError {}
                await session.holdPreviews([])
                _ = try? await busy.value
            }
            await session.holdCache(false)
            let retry = try await queue.image(row, size: size, priority: size == 512 ? .visible : .preview)
            #expect(retry?.pixelHeight == size)
            #expect(await session.previews == [2048, 1280])
        }
    }

    private func waitForPreview(_ ready: @MainActor () async -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(3)
        while !(await ready()), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(2)) }
        try #require(await ready())
    }

    private func withPreviewReader(
        _ test: (ServerPreviewQueue, InProcessServer, InProcessServer, [RemotePhoto]) async throws -> Void
    ) async throws {
        try await withServerFolders(count: 6) { root, state in
            try portrait(at: root.appending(path: "A0.jpg"))
            let media = testWorkspace().media
            let main = try InProcessServer(root: root, state: state)
            let reader = try InProcessServer(root: root, state: state)
            let hello = try await main.connect()
            let folder = try await main.list([])
            _ = try await reader.connect()
            guard case .unchanged = try await reader.command(.list(path: [], known: folder.revision)) else {
                Issue.record("The two workers did not agree on the folder.")
                return
            }
            await main.renderPreviews(using: media, withCache: true)
            await reader.renderPreviews(using: media, withCache: true)
            await main.usePreviewReader(reader)
            let queue = ServerPreviewQueue(client: main)
            defer { queue.reset() }
            queue.offerReader(for: folder, primaryWritable: hello.writable)
            queue.startReader()
            try await waitForPreview {
                if await reader.pings > 0 { return true }
                queue.keepReaderAlive()
                return false
            }
            try await test(queue, main, reader, folder.photos)
        }
    }

    @Test func contactSheetAndPredictionsShareOneConnectionUntilVisibleFit() async throws {
        try await fixture(count: 4) { _, workspace, session, server in
            let rows = try server.tab.visible.map { photo in try #require(server.rows[photo.id]) }
            await session.renderPreviews(using: workspace.media, withCache: true)
            _ = await server.image(server.tab.visible[0].id, size: 512, priority: .visible)
            _ = await server.image(server.tab.visible[1].id, size: 1280, priority: .previewFitLookahead)
            #expect(await session.readerAttempts == 0)
            _ = await server.image(server.tab.visible[2].id, size: 2048, priority: .preview)
            try await waitForPreview { await session.readerAttempts == 1 }
            _ = await server.image(server.tab.visible[3].id, size: 2048, priority: .preview)
            #expect(await session.readerAttempts == 1)
            #expect(await session.previewGroups.flatMap { $0 } == rows.map(\.id))
        }
    }

    @Test func parallelPreviewsShareFitWhileTheThumbnailConnectionIsBusy() async throws {
        try await withPreviewReader { queue, main, reader, rows in
            await reader.holdPreviews([384])
            await main.holdPreviews([2048])
            let neighbor = Task { try await queue.image(rows[1], size: 384, priority: .visible) }
            try await waitForPreview { await reader.previews == [384] }
            let fit = Task { try await queue.image(rows[0], size: 2048, priority: .preview) }
            try await waitForPreview { await main.previews == [2048] }
            let tile = Task { try await queue.image(rows[0], size: 512, priority: .visible, focused: true) }
            try await waitForPreview { await main.cacheChecks > 0 }
            await main.holdPreviews([])
            #expect(try await fit.value?.pixelHeight == 2048)
            #expect(try await tile.value?.pixelHeight == 512)
            #expect(await main.previews == [2048])
            #expect(await reader.previews == [384])
            await reader.holdPreviews([])
            #expect(try await neighbor.value != nil)
        }
    }

    @Test func parallelPreviewsKeepFocusFirstAndRetryOnlyMissingRows() async throws {
        try await withPreviewReader { queue, main, reader, rows in
            await reader.holdPreviews([512])
            let lead = Task { try await queue.image(rows[0], size: 512, priority: .visible) }
            try await waitForPreview { await reader.previews == [512] }
            await reader.omitPreview(rows[2].id)
            let waiting = rows.dropFirst().map { row in
                Task { try await queue.image(row, size: 384, priority: .visible, focused: row.id == rows[5].id) }
            }
            try await waitForPreview { await main.cacheChecks >= 5 }
            await reader.holdPreviews([])
            #expect(try await lead.value != nil)
            for work in waiting { #expect(try await work.value != nil) }
            let groups = await reader.previewGroups
            try #require(groups.count == 3)
            #expect(groups[1] == [rows[5].id])
            #expect(Set(groups[2]) == Set(rows[1...4].map(\.id)))
            #expect(await main.previewGroups == [[rows[2].id]])
            try await waitForPreview { await reader.disconnects == 1 }
            #expect(await main.disconnects == 0)
        }
    }

    @Test func parallelPreviewsSurviveAReaderErrorWithoutRepeatingTheFit() async throws {
        try await withPreviewReader { queue, main, reader, rows in
            await main.holdPreviews([1280])
            let fit = Task { try await queue.image(rows[0], size: 1280, priority: .preview) }
            try await waitForPreview { await main.previews == [1280] }
            await reader.failNextPreview()
            let tile = Task { try await queue.image(rows[1], size: 384, priority: .visible) }
            try await waitForPreview { await reader.disconnects == 1 }
            await main.holdPreviews([])
            #expect(try await fit.value != nil)
            #expect(try await tile.value != nil)
            #expect(await main.previews == [1280, 384])
            #expect(await reader.previews == [384])
            #expect(await main.disconnects == 0)
        }
    }

    @Test func parallelPreviewsCancelIndependentlyAndResetBothConnections() async throws {
        try await withPreviewReader { queue, main, reader, rows in
            await main.holdPreviews([2048])
            await reader.holdPreviews([384])
            let fit = Task { try await queue.image(rows[0], size: 2048, priority: .preview) }
            let tile = Task { try await queue.image(rows[1], size: 384, priority: .visible) }
            try await waitForPreview { await main.previews == [2048] }
            try await waitForPreview { await reader.previews == [384] }
            tile.cancel()
            await #expect(throws: CancellationError.self) { try await tile.value }
            let next = Task { try await queue.image(rows[2], size: 384, priority: .visible) }
            try await waitForPreview { await reader.previews == [384, 384] }
            #expect(await main.previews == [2048])
            queue.reset()
            await #expect(throws: CancellationError.self) { try await next.value }
            await #expect(throws: CancellationError.self) { try await fit.value }
            try await waitForPreview { await reader.disconnects == 1 }
            #expect(try await queue.image(rows[3], size: 512, priority: .visible) != nil)
            #expect(await main.previews == [2048, 512])
            #expect(await main.disconnects == 0)
        }
    }

    @Test func remoteLookaheadBatchesNeighborsAndYieldsToNewFocus() async throws {
        try await fixture(count: 7) { _, workspace, session, server in
            let tab = server.tab, media = workspace.media
            let photos = tab.visible
            let requests = photos.map { PreviewRequestPlan.quickRequest(for: $0, pairedJPEG: true) }
            let ids = try photos.map { photo in try #require(server.rows[photo.id]?.id) }
            tab.focus = photos[3].id
            tab.selection = [photos[0].id]
            await session.renderPreviews(using: media)
            await session.holdPreviews([1280, 384])
            let first = Task { await server.image(photos[3].id, size: 1280, priority: .preview) }
            try await waitForPreview { await session.previews == [1280] }

            // All six neighbors are cold. Let Preview queue work behind the current Fit.
            let lookahead = PreviewLookahead(.thumbnail)
            defer { lookahead.cancel() }
            let work = PreviewLookaheadWork(
                scope: .init(tabID: tab.id, leaseID: ObjectIdentifier(tab.lease), layout: tab.layoutGeneration,
                             mode: .preview, prefersPairedJPEG: true, pixels: PreviewRequestPlan.quickPixels),
                position: 3, current: requests[3], forward: Array(requests[4...]), backward: Array(requests[..<3].reversed()))
            lookahead.update(work, using: media, lease: tab.lease)
            await session.holdPreviews([384])
            #expect(await first.value != nil)
            try await waitForPreview { await session.previews == [1280, 384] }
            let batch = await session.previewGroups[1]
            #expect(batch.count == 4 && batch.contains(ids[2]) && batch.contains(ids[4]))

            tab.focus = photos[4].id
            let next = Task { await server.image(photos[4].id, size: 2048, priority: .preview) }
            await session.holdPreviews([])
            #expect(await next.value != nil)
            let neighbors = requests.filter { $0 != work.current }
            try await eventually { neighbors.allSatisfy { media.peekCachedImage(for: $0) != nil } }
            let groups = await session.previewGroups
            #expect(await session.previews.prefix(3) == [1280, 384, 2048])
            #expect(groups[2] == [ids[4]])
            #expect((batch + groups.dropFirst(3).flatMap { $0 }).sorted() == ids.filter { $0 != ids[3] }.sorted())
            #expect(tab.focus == photos[4].id && tab.selection == [photos[0].id])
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
