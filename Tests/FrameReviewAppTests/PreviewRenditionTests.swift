import CoreGraphics
import Darwin
import Foundation
@testable import FrameReviewCore
import Testing
@testable import FrameReviewApp

struct PreviewRenditionTests {
    @MainActor @Test(arguments: ["JPG", "HIF"])
    func previewUsesTheCameraRenderingWhenAvailableAndRespectsTheRAWPreference(_ suffix: String) {
        let folder = URL(filePath: "/tmp", directoryHint: .isDirectory)
        let raw = PhotoFile(url: folder.appending(path: "Frame.NEF"), kind: .raw, fileState: stat())
        let paired = PhotoFile(url: folder.appending(path: "Frame.\(suffix)"), kind: .raster, fileState: stat())
        for (files, preferPaired, source) in [([raw, paired], true, paired), ([raw], true, raw), ([raw, paired], false, raw)] {
            let capture = PhotoCapture(id: "Frame", files: files, directory: folder, storageStem: "Frame",
                                       hasAmbiguousCompanions: false)
            let plan = PreviewRequestPlan(capture: capture, demand: .init(prefersPairedJPEG: preferPaired))
            for request in [plan.quick, PreviewRequestPlan.browsingFit(for: plan.fit), plan.fit] {
                #expect(request.url == source.url)
                #expect(request.revision == source.revision)
                #expect(request.isRAW == (source.kind == .raw))
            }
            #expect(reviewRequest(capture, representation: .detail, pixels: 8192, pairedJPEG: preferPaired).url == raw.url)
        }
    }

    @MainActor @Test func onlyLargeRemoteSinglePhotoFitNeedsAnIntermediateRequest() throws {
        let session = PreviewSession()
        let local = FolderLease(URL(filePath: "/tmp", directoryHint: .isDirectory))
        let remote = FolderLease(try #require(URL(string: "slug://test/photos")))
        #expect(session.fitMode(for: local, allowsBrowsing: true) == .full)
        #expect(session.fitMode(for: remote, allowsBrowsing: false) == .full)
        let mode = session.fitMode(for: remote, allowsBrowsing: true)
        #expect(mode == .progressive)
        func request(_ kind: ReviewImageRepresentation, _ pixels: Int) -> ReviewImageRequest {
            ReviewImageRequest(url: remote.url.appending(path: "Frame.HIF"), revision: "1", isRAW: false,
                               representation: kind, maximumPixelSize: pixels)
        }
        #expect(mode.interimFit(for: request(.fit, 2048))?.serverPreviewSize == 1280)
        #expect(mode.interimFit(for: request(.fit, 1280)) == nil)
        #expect(mode.interimFit(for: request(.detail, 8192)) == nil)
        #expect(PreviewFitMode.full.interimFit(for: request(.fit, 2048)) == nil)
    }

    @Test func returningToFitRestoresTheCameraRenderingEvenForASingleRAW() {
        func request(_ kind: ReviewImageRepresentation, _ pixels: Int) -> ReviewImageRequest {
            ReviewImageRequest(url: URL(filePath: "/tmp/frame.NEF"), revision: "1", isRAW: true,
                               representation: kind, maximumPixelSize: pixels)
        }
        let fit = request(.fit, 2048)
        let browsing = PreviewRequestPlan.browsingFit(for: fit)
        let detail = request(.detail, 8192)
        #expect(browsing.representation == .browsingFit)
        #expect(browsing.maximumPixelSize == 2048)
        #expect(PreviewRequestPlan.canReuse(fit, for: browsing))
        #expect(PreviewRequestPlan.canReuse(request(.fit, 1600), for: browsing, fitPixels: 1600))
        #expect(PreviewRequestPlan.canReuse(fit, for: request(.fit, 1400)))
        #expect(!PreviewRequestPlan.canReuse(request(.fit, 1400), for: fit))
        #expect(PreviewRequestPlan.canReuse(request(.detail, 3072), for: request(.detail, 2048)))
        #expect(!PreviewRequestPlan.canReuse(request(.detail, 2048), for: request(.detail, 4096)))
        #expect(!PreviewRequestPlan.canReuse(browsing, for: fit))
        #expect(!PreviewRequestPlan.canReuse(detail, for: fit))
        #expect(!PreviewRequestPlan.canReuse(detail, for: browsing))
        #expect(!PreviewRequestPlan.canReuse(fit, for: detail))
        let small = request(.fit, 1024)
        #expect(PreviewRequestPlan.browsingFit(for: small) == small)
    }

    @Test func filmstripCentersTheCurrentPhotoIncludingBothEnds() {
        let viewport = CGSize(width: 900, height: 112)
        let geometry = OriginalAspectGeometry(itemCount: 2000, viewportExtent: 112, preferredWidth: 106,
                                              filmstrip: true) { _ in 1.5 }
        let padding = PreviewFilmstrip.endPadding(geometry: geometry, count: 2000, viewport: viewport, position: .bottom)
        for index in [0, 1, 1000, 1999] {
            let rect = geometry.frame(at: index)!
            let origin = PreviewFilmstrip.centeredPoint(for: rect, viewport: viewport, position: .bottom, leadingPadding: padding.leading)
            #expect(rect.midX + padding.leading - origin.x == viewport.width / 2)
            #expect(origin.x >= 0)
            #expect(origin.x <= geometry.contentSize.width + padding.leading + padding.trailing - viewport.width)
            #expect(origin.y == 0)
        }
        let portrait = CGRect(x: 6, y: 6, width: 132, height: 198)
        let origin = PreviewFilmstrip.centeredPoint(for: portrait, viewport: CGSize(width: 144, height: 700), position: .left)
        #expect(portrait.midY - origin.y == 350)
        #expect(origin.x == 0)
    }

    @Test(arguments: FilmstripPosition.allCases)
    func filmstripOnlyPromotesVisibleTilesAndWarmsOneNeighborPerEdge(_ position: FilmstripPosition) throws {
        let count = 2_000
        let size = position == .bottom ? CGSize(width: 919, height: 112) : CGSize(width: 112, height: 612)
        let geometry = OriginalAspectGeometry(itemCount: count, viewportExtent: position.crossAxisExtent(of: size),
                                              preferredWidth: 106, filmstrip: true, filmstripPosition: position) {
            [0.5, 1.5, 3.0][$0 % 3]
        }

        for index in [0, 1, 987, 988, 987, count - 1] {
            let frame = try #require(geometry.frame(at: index))
            let origin = PreviewFilmstrip.centeredPoint(for: frame, viewport: size, position: position)
            let viewport = CGRect(origin: origin, size: size)
            let window = FilmstripWindow(geometry: geometry, viewport: viewport, count: count)
            let visible = geometry.frames.indices.filter { geometry.frame(at: $0)?.intersects(viewport) == true }
            #expect(window.visible == visible)
            #expect(window.priority(at: index) == .visible)
            #expect(visible.allSatisfy { window.priority(at: $0) == .visible })
            let first = try #require(visible.first)
            let last = try #require(visible.last)
            let neighbors = [first - 1, last + 1].filter { (0..<count).contains($0) }
            #expect(window.mounted.filter { !visible.contains($0) } == neighbors)
            #expect(neighbors.allSatisfy { window.priority(at: $0) == .prefetch })
            #expect(neighbors.allSatisfy { window.priority(at: $0, repeating: true) == nil })
            #expect(visible.allSatisfy { window.priority(at: $0, repeating: true) == .visible })
            #expect(window.priority(at: first - 2) == nil)
            #expect(window.priority(at: last + 2) == nil)
        }
        let empty = FilmstripWindow(geometry: geometry, viewport: .zero, count: count)
        #expect(empty.mounted.isEmpty)
        #expect(empty.priority(at: 0) == nil)
    }

    @Test func detailTracksDisplayedPhysicalSizeIn256PixelBuckets() {
        #expect(PreviewRendition.detailPixels(for: CGSize(width: 600, height: 400), displayScale: 2) == 1280)
        #expect(PreviewRendition.detailPixels(for: CGSize(width: 630, height: 420), displayScale: 2) == 1280)
        #expect(PreviewRendition.detailPixels(for: CGSize(width: 641, height: 427), displayScale: 2) == 1536)
        #expect(PreviewRendition.detailPixels(for: CGSize(width: 16000, height: 12000), displayScale: 2) == 8192)
    }

    @Test func fitRetainsExistingLimitsAcrossDisplayScales() {
        #expect(PreviewRendition.fitPixels(for: CGSize(width: 320, height: 200), displayScale: 1) == 768)
        #expect(PreviewRendition.fitPixels(for: CGSize(width: 1160, height: 800), displayScale: 2) == 2560)
        #expect(PreviewRendition.fitPixels(for: CGSize(width: 4000, height: 2000), displayScale: 2) == 4800)
    }

    @Test func extremeOrInvalidGeometryCannotOverflowRequestPlanning() {
        #expect(PreviewRendition.detailPixels(for: CGSize(width: CGFloat.greatestFiniteMagnitude, height: 1), displayScale: 2) == 8192)
        #expect(PreviewRendition.detailPixels(for: CGSize(width: CGFloat.nan, height: 1), displayScale: 2) == 256)
        #expect(PreviewRendition.detailPixels(for: .zero, displayScale: 0) == 256)
    }

    @MainActor @Test func filmstripGeometryCacheIgnoresDefaultRatioAndCoalescesMeasurements() async throws {
        let cache = FilmstripGeometryCache()
        let first = PhotoFile(url: URL(filePath: "/tmp/a.jpg"), kind: .raster, fileState: stat())
        let second = PhotoFile(url: URL(filePath: "/tmp/b.jpg"), kind: .raster, fileState: stat())
        let third = PhotoFile(url: URL(filePath: "/tmp/c.jpg"), kind: .raster, fileState: stat())
        var flushes = 0

        cache.recordAspect(1.5, for: first) { flushes += 1 }
        #expect(!cache.hasPendingAspects)
        #expect(flushes == 0)
        #expect(cache.aspect(for: first) == nil)

        cache.recordAspect(0.75, for: second) { flushes += 1 }
        cache.recordAspect(2.0, for: third) { flushes += 1 }
        let deadline = ContinuousClock.now + .seconds(10)
        while flushes == 0 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(flushes == 1)
        #expect(cache.aspect(for: second) == 0.75)
        #expect(cache.aspect(for: third) == 2.0)
    }
}
