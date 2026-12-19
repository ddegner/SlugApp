import CoreGraphics
import Testing
@testable import FrameReviewApp

struct PreviewGeometryTests {
    @Test func sliderProgressUsesTheSameModesAsTheFitAnd100PercentButtons() {
        let fit = PreviewMagnification(progress: 0)
        let midpoint = PreviewMagnification(progress: 0.5)
        let fullSize = PreviewMagnification(progress: 1)

        #expect(fit == .fit)
        #expect(fit.progress == 0)
        #expect(!fit.inspectsPixels)
        #expect(PreviewMagnification(progress: -0.01) == .fit)
        #expect(midpoint == .towardPixels(0.5))
        #expect(midpoint.progress == 0.5)
        #expect(midpoint.inspectsPixels)
        #expect(fullSize == .pixels)
        #expect(fullSize.progress == 1)
        #expect(fullSize.inspectsPixels)
        #expect(PreviewMagnification(progress: 1.01) == .pixels)
    }

    @Test func keyboardStepsCanZoomBeyondBothSliderEndpoints() {
        let viewport = CGSize(width: 800, height: 600)
        let pixels = CGSize(width: 3200, height: 2400)
        let small = PreviewMagnification.fit.stepped(by: -1)
        let large = PreviewMagnification.pixels.stepped(by: 1).stepped(by: 1)
        #expect(small.progress == 0)
        #expect(small.stepped(by: 1) == .fit)
        #expect(large.progress == 1)
        #expect(large == .beyondPixels(4))
        #expect(large.stepped(by: -1).stepped(by: -1) == .pixels)
        let reduced = PreviewGeometry(viewport: viewport, pixels: pixels, backingScale: 2, magnification: small)
        let enlarged = PreviewGeometry(viewport: viewport, pixels: pixels, backingScale: 2, magnification: large)
        #expect(reduced.imageRect.size == CGSize(width: 400, height: 300))
        #expect(enlarged.imageRect.size == CGSize(width: 6400, height: 4800))
    }

    @Test func pinchUsesIncrementalScaleBeyondBothSliderEndpoints() {
        let preview = PreviewMagnification.fit.pinched(by: 0.25, fitLongSide: 400, actualLongSide: 800)
        let enlarged = preview.pinched(by: 0.2, fitLongSide: 400, actualLongSide: 800)

        #expect(preview == .towardPixels(0.25))
        #expect(enlarged == .towardPixels(0.5))
        #expect(enlarged.pinched(by: 1, fitLongSide: 400, actualLongSide: 800) == .beyondPixels(1.5))
        #expect(enlarged.pinched(by: -0.75, fitLongSide: 400, actualLongSide: 800) == .belowFit(0.375))
        #expect(enlarged.pinched(by: .nan, fitLongSide: 400, actualLongSide: 800) == enlarged)
    }

    @Test func repeatedPinchesContinueFromTheScaleOutsideTheSlider() {
        let enlarged = PreviewMagnification.pixels.pinched(by: 1, fitLongSide: 400, actualLongSide: 800)
        #expect(enlarged == .beyondPixels(2))
        #expect(enlarged.pinched(by: 0.5, fitLongSide: 400, actualLongSide: 800) == .beyondPixels(3))
        #expect(enlarged.pinched(by: -0.5, fitLongSide: 400, actualLongSide: 800) == .pixels)

        let reduced = PreviewMagnification.fit.pinched(by: -0.5, fitLongSide: 400, actualLongSide: 800)
        #expect(reduced == .belowFit(0.5))
        #expect(reduced.pinched(by: -0.5, fitLongSide: 400, actualLongSide: 800) == .belowFit(0.25))
        #expect(reduced.pinched(by: 1, fitLongSide: 400, actualLongSide: 800) == .fit)
        #expect(reduced.pinched(by: 2, fitLongSide: 400, actualLongSide: 800) == .towardPixels(0.5))
    }

    @Test func pinchCanZoomWhenFitIsAlready100Percent() {
        #expect(PreviewMagnification.fit.pinched(by: 0.25, fitLongSide: 400, actualLongSide: 400) == .beyondPixels(1.25))
        #expect(PreviewMagnification.fit.pinched(by: -0.5, fitLongSide: 400, actualLongSide: 400) == .belowFit(0.5))
    }

    @Test func pinchRetainsFiniteGeometryBounds() {
        #expect(PreviewMagnification.pixels.pinched(by: .greatestFiniteMagnitude, fitLongSide: 400, actualLongSide: 800)
            == .beyondPixels(16_384))
        #expect(PreviewMagnification.fit.pinched(by: -1, fitLongSide: 400, actualLongSide: 800)
            == .belowFit(0.000_001))
        #expect(PreviewMagnification.fit.pinched(by: .infinity, fitLongSide: 400, actualLongSide: 800) == .fit)
        #expect(PreviewMagnification.pixels.pinched(by: 1, fitLongSide: 400, actualLongSide: 0) == .pixels)
    }

    @Test func pinchingInCanReachActualPixelsOfATinyPhoto() {
        let zoom = PreviewMagnification.fit.pinched(by: -0.25, fitLongSide: 400, actualLongSide: 200)
        #expect(zoom == .towardPixels(0.5))
        #expect(zoom.pinched(by: -0.5, fitLongSide: 400, actualLongSide: 200) == .belowFit(0.375))
        #expect(zoom.pinched(by: 0.5, fitLongSide: 400, actualLongSide: 200) == .beyondPixels(2.25))
    }

    @Test func zoomKeepsThePointUnderTheCursorWhenRAWRevealsPixelsOutsideTheCameraFrame() {
        let viewport = CGSize(width: 800, height: 450)
        let cursor = CGPoint(x: 200, y: 100)
        let fit = PreviewGeometry(viewport: viewport, pixels: CGSize(width: 1600, height: 900),
                                  backingScale: 1, magnification: .fit)
        let raw = PreviewGeometry(viewport: viewport, pixels: CGSize(width: 4000, height: 3000),
                                  backingScale: 1, magnification: .pixels,
                                  cameraFrame: CGRect(x: 0, y: 0.125, width: 1, height: 0.75))
        let anchor = fit.imagePoint(at: cursor)
        let origin = raw.scrollOrigin(for: anchor, at: cursor)
        #expect(origin == CGPoint(x: 800, y: 775))
        #expect(raw.imagePoint(at: CGPoint(x: origin.x + cursor.x, y: origin.y + cursor.y)) == anchor)
        // The revealed margins remain reachable and round-trip during a pan.
        let top = raw.imagePoint(at: CGPoint(x: 1000, y: 100))
        #expect(raw.scrollOrigin(for: top, at: cursor) == CGPoint(x: 800, y: 0))
    }

    @Test func fittingAndZoomingPreservePortraitProportions() {
        let viewport = CGSize(width: 800, height: 512)
        let pixels = CGSize(width: 1024, height: 2048)
        let fit = PreviewGeometry(viewport: viewport, pixels: pixels, backingScale: 2, magnification: .fit)
        let zoom = PreviewGeometry(viewport: viewport, pixels: pixels, backingScale: 2, magnification: .towardPixels(0.5))

        #expect(fit.documentSize == viewport)
        #expect(fit.imageRect == CGRect(x: 272, y: 0, width: 256, height: 512))
        #expect(zoom.documentSize == CGSize(width: 800, height: 768))
        #expect(zoom.imageRect == CGRect(x: 208, y: 0, width: 384, height: 768))
        #expect(zoom.imagePoint(at: CGPoint(x: 304, y: 192)) == CGPoint(x: 0.25, y: 0.25))
        #expect(zoom.imagePoint(at: CGPoint(x: 80, y: 800)) == CGPoint(x: 0, y: 1))
    }

    @Test(arguments: [256.0, 1024.0, 2048.0])
    func zoomStaysBetweenFitAnd100PercentForSmallAndLargeImages(width: CGFloat) {
        let viewport = CGSize(width: 512, height: 256)
        let pixels = CGSize(width: width, height: width / 2)
        let widths = [0.0, 0.25, 0.5, 0.75, 1.0].map { progress in
            PreviewGeometry(
                viewport: viewport, pixels: pixels, backingScale: 2,
                magnification: PreviewMagnification(progress: progress)
            ).imageRect.width
        }
        let nativeWidth = pixels.width / 2

        #expect(widths == [viewport.width, (3 * viewport.width + nativeWidth) / 4,
                           (viewport.width + nativeWidth) / 2, (viewport.width + 3 * nativeWidth) / 4, nativeWidth])
    }

    @Test(arguments: [1.0, 2.0])
    func actualPixelsUseTheDisplaysBackingScale(backing: CGFloat) {
        let pixels = CGSize(width: 1800, height: 1200)
        let geometry = PreviewGeometry(
            viewport: CGSize(width: 750, height: 500),
            pixels: pixels,
            backingScale: backing,
            magnification: .pixels
        )

        #expect(geometry.imageRect.width * backing == pixels.width)
        #expect(geometry.imageRect.height * backing == pixels.height)
        #expect(geometry.documentSize == geometry.imageRect.size)
    }

    @Test func actualPixelsCenterASmallImageWithoutUpscalingIt() {
        let viewport = CGSize(width: 1000, height: 600)
        let geometry = PreviewGeometry(
            viewport: viewport,
            pixels: CGSize(width: 251, height: 201),
            backingScale: 2,
            magnification: .pixels
        )

        #expect(geometry.documentSize == viewport)
        #expect(geometry.imageRect == CGRect(x: 437, y: 249.5, width: 125.5, height: 100.5))
        #expect(geometry.constrainedOrigin(CGPoint(x: 6, y: 10)) == .zero)
        #expect(
            geometry.imagePoint(at: CGPoint(x: geometry.imageRect.midX, y: geometry.imageRect.midY))
                == CGPoint(x: 0.5, y: 0.5)
        )
    }

    @Test func zoomKeepsAnOffCenterPhotoPointUnderThePointer() {
        let viewport = CGSize(width: 800, height: 600)
        let pixels = CGSize(width: 3200, height: 2400)
        let fit = PreviewGeometry(viewport: viewport, pixels: pixels, backingScale: 2, magnification: .fit)
        let zoom = PreviewGeometry(viewport: viewport, pixels: pixels, backingScale: 2, magnification: .pixels)
        let pointer = CGPoint(x: 520, y: 180)
        let photoPoint = fit.imagePoint(at: pointer)
        let origin = zoom.scrollOrigin(for: photoPoint, at: pointer)

        #expect(origin == CGPoint(x: 520, y: 180))
        #expect(zoom.imagePoint(at: CGPoint(x: origin.x + pointer.x, y: origin.y + pointer.y)) == photoPoint)
    }

    @Test func panClampsEachAxisAndAlignsRetinaScrollOffsets() {
        let geometry = PreviewGeometry(
            viewport: CGSize(width: 799.75, height: 600),
            pixels: CGSize(width: 3200, height: 2400),
            backingScale: 2,
            magnification: .pixels
        )

        #expect(geometry.constrainedOrigin(CGPoint(x: 999, y: -10)) == CGPoint(x: 800, y: 0))
        #expect(geometry.constrainedOrigin(CGPoint(x: 40.24, y: 20.27)) == CGPoint(x: 40, y: 20.5))
        #expect(geometry.scrollOrigin(for: .zero, at: CGPoint(x: 400, y: 300)) == .zero)
    }

    @Test func matchingNormalizedCentersWorkAcrossDifferentImageShapes() {
        let viewport = CGSize(width: 800, height: 600)
        let reference = PreviewGeometry(
            viewport: viewport,
            pixels: CGSize(width: 2400, height: 4000),
            backingScale: 2,
            magnification: .pixels
        )
        let candidate = PreviewGeometry(
            viewport: viewport,
            pixels: CGSize(width: 3200, height: 2400),
            backingScale: 2,
            magnification: .pixels
        )
        let center = CGPoint(x: 400, y: 300)
        let photoPoint = CGPoint(x: 0.625, y: 0.375)
        let referenceOrigin = reference.scrollOrigin(for: photoPoint, at: center)
        let candidateOrigin = candidate.scrollOrigin(for: photoPoint, at: center)

        #expect(referenceOrigin == CGPoint(x: 350, y: 450))
        #expect(candidateOrigin == CGPoint(x: 600, y: 150))
        #expect(reference.imagePoint(at: CGPoint(x: 750, y: 750)) == photoPoint)
        #expect(candidate.imagePoint(at: CGPoint(x: 1000, y: 450)) == photoPoint)
    }
}
