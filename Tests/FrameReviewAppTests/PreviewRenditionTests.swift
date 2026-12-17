import CoreGraphics
import Darwin
import Foundation
@testable import FrameReviewCore
import Testing
@testable import FrameReviewApp

struct PreviewRenditionTests {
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
