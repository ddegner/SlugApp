import AppKit
import Testing
@testable import FrameReviewApp

@MainActor
struct NativePreviewTests {
    @Test func clipBoundsPanLinksWithoutEchoingAClampedAxis() throws {
        let candidate = makePreview()
        let reference = makePreview()
        let link = PreviewPanLink()
        defer { withExtendedLifetime(link) {} }
        link.attach(candidate, isReference: false)
        link.attach(reference, isReference: true)
        let candidateImage = try makeImage(width: 1200, height: 800)
        let referenceImage = try makeImage(width: 200, height: 800)
        candidate.display(candidateImage, magnification: .pixels)
        reference.display(referenceImage, magnification: .pixels)

        // Writing directly to the clip view exercises pan observation outside hand drags.
        let moved = CGPoint(x: 600, y: 300)
        candidate.contentView.scroll(to: moved)

        let viewport = candidate.contentView.bounds.size
        let center = CGPoint(x: (moved.x + viewport.width / 2) / 1200, y: (moved.y + viewport.height / 2) / 800)
        #expect(candidate.anchor.image == center)
        #expect(candidate.anchor.viewport == PreviewAnchor.midpoint)
        #expect(reference.anchor == candidate.anchor)
        #expect(reference.contentView.bounds.origin == centeredOrigin(of: reference, image: referenceImage, point: center))
        #expect(reference.contentView.bounds.minX == 0)
        #expect(candidate.contentView.bounds.origin == moved)

        link.setLinked(false)
        reference.contentView.scroll(to: CGPoint(x: 0, y: 100))
        #expect(reference.anchor.image.y != candidate.anchor.image.y)
        #expect(candidate.contentView.bounds.origin == moved)
    }

    @Test func clearingImageResetsDocumentAndRestoresAnchorOnTheNextImage() throws {
        let preview = makePreview()
        let image = try makeImage(width: 1200, height: 900)
        preview.display(image, magnification: .pixels)
        let anchor = PreviewAnchor(image: CGPoint(x: 0.625, y: 0.375), viewport: PreviewAnchor.midpoint)
        preview.place(anchor)
        let previousOrigin = preview.contentView.bounds.origin
        #expect(previousOrigin.x > 0)
        #expect(previousOrigin.y > 0)

        preview.display(nil, magnification: .pixels)

        let document = try #require(preview.documentView)
        let photo = try #require(document.subviews.first)
        #expect(document.frame.size == preview.contentView.bounds.size)
        #expect(photo.frame.isEmpty)
        #expect(photo.layer?.contents == nil)
        #expect(preview.contentView.bounds.origin == .zero)
        #expect(preview.anchor == anchor)

        preview.display(image, magnification: .pixels)
        #expect(preview.contentView.bounds.origin == previousOrigin)
        #expect(preview.anchor == anchor)
    }

    @Test func fitCentersOnlyTheCandidateWhenCompareZoomIsUnlinked() throws {
        let candidate = makePreview()
        let reference = makePreview()
        let link = PreviewPanLink()
        link.attach(candidate, isReference: false)
        link.attach(reference, isReference: true)
        let image = try makeImage(width: 1200, height: 900)
        candidate.display(image, magnification: .pixels)
        reference.display(image, magnification: .pixels)
        link.setLinked(false)
        candidate.contentView.scroll(to: CGPoint(x: 600, y: 350))
        reference.contentView.scroll(to: CGPoint(x: 200, y: 100))
        let referenceAnchor = reference.anchor
        let referenceOrigin = reference.contentView.bounds.origin
        #expect(candidate.anchor != .center)
        #expect(referenceAnchor != .center)

        link.centerForFit()
        candidate.display(image, magnification: .fit)

        #expect(candidate.anchor == .center)
        #expect(candidate.contentView.bounds.origin == .zero)
        #expect(reference.anchor == referenceAnchor)
        #expect(reference.contentView.bounds.origin == referenceOrigin)
    }

    @Test(arguments: [true, false])
    func focusingAnEyeWhileAlreadyAtActualPixelsHonorsCompareLink(linked: Bool) throws {
        let candidate = makePreview()
        let reference = makePreview()
        let link = PreviewPanLink()
        link.attach(candidate, isReference: false)
        link.attach(reference, isReference: true)
        let candidateImage = try makeImage(width: 1200, height: 900)
        let referenceImage = try makeImage(width: 900, height: 1200)
        candidate.display(candidateImage, magnification: .pixels)
        reference.display(referenceImage, magnification: .pixels)
        link.setLinked(linked)
        let referenceAnchor = reference.anchor
        let referenceOrigin = reference.contentView.bounds.origin
        let candidateOrigin = candidate.contentView.bounds.origin
        let eye = CGPoint(x: 0.68, y: 0.27)
        let eyeAnchor = PreviewAnchor(image: eye, viewport: PreviewAnchor.midpoint)

        link.focusCandidate(at: eye)

        #expect(candidate.anchor == eyeAnchor)
        #expect(candidate.contentView.bounds.origin == centeredOrigin(of: candidate, image: candidateImage, point: eye))
        #expect(candidate.contentView.bounds.origin != candidateOrigin)
        #expect(reference.anchor == (linked ? eyeAnchor : referenceAnchor))
        let expectedReferenceOrigin = linked ? centeredOrigin(of: reference, image: referenceImage, point: eye) : referenceOrigin
        #expect(reference.contentView.bounds.origin == expectedReferenceOrigin)
    }

    @Test func eyeAnchorSurvivesFittingTheProvisionalPreview() throws {
        let candidate = makePreview()
        let link = PreviewPanLink()
        link.attach(candidate, isReference: false)
        let thumbnail = try makeImage(width: 80, height: 60)
        let actualImage = try makeImage(width: 1200, height: 900)
        let eye = CGPoint(x: 0.68, y: 0.27)
        let eyeAnchor = PreviewAnchor(image: eye, viewport: PreviewAnchor.midpoint)
        candidate.display(thumbnail, magnification: .fit)

        link.focusCandidate(at: eye)
        candidate.display(thumbnail, magnification: .pixels, isProvisional: true)

        #expect(candidate.anchor == eyeAnchor)
        #expect(candidate.contentView.bounds.origin == .zero)

        candidate.display(actualImage, magnification: .pixels)

        #expect(candidate.anchor == eyeAnchor)
        #expect(candidate.contentView.bounds.origin == centeredOrigin(of: candidate, image: actualImage, point: eye))
    }

    @Test(arguments: [PreviewMagnification.towardPixels(0.5), .pixels])
    func provisionalPreviewFitsWhileLinkedReferenceKeepsItsPan(magnification: PreviewMagnification) throws {
        let candidate = makePreview()
        let reference = makePreview()
        let link = PreviewPanLink()
        defer { withExtendedLifetime(link) {} }
        link.attach(candidate, isReference: false)
        link.attach(reference, isReference: true)
        let firstImage = try makeImage(width: 1200, height: 900)
        let nextImage = try makeImage(width: 1600, height: 1200)
        let thumbnail = try makeImage(width: 80, height: 60)
        candidate.display(firstImage, magnification: magnification)
        reference.display(firstImage, magnification: magnification)
        candidate.contentView.scroll(to: CGPoint(x: 300, y: 220))
        let originalAnchor = candidate.anchor
        let originalReferenceOrigin = reference.contentView.bounds.origin

        candidate.display(nil, magnification: magnification)
        candidate.display(thumbnail, magnification: magnification, isProvisional: true)

        let document = try #require(candidate.documentView)
        let photo = try #require(document.subviews.first)
        let viewport = candidate.contentView.bounds.size
        let fitWidth = min(viewport.width, viewport.height * 4 / 3)
        #expect(document.frame.size == viewport)
        #expect(abs(photo.frame.width - fitWidth) < 0.001)
        #expect(photo.frame.width > CGFloat(thumbnail.width))
        #expect(candidate.contentView.bounds.origin == .zero)
        #expect(candidate.anchor == originalAnchor)
        #expect(reference.anchor == originalAnchor)
        #expect(reference.contentView.bounds.origin == originalReferenceOrigin)

        let updatedReferenceOrigin = CGPoint(x: 200, y: 150)
        reference.contentView.scroll(to: updatedReferenceOrigin)
        let updatedAnchor = reference.anchor
        #expect(updatedAnchor != originalAnchor)
        #expect(candidate.anchor == updatedAnchor)
        #expect(candidate.contentView.bounds.origin == .zero)

        candidate.display(nextImage, magnification: magnification)
        #expect(candidate.contentView.bounds.origin == centeredOrigin(
            of: candidate, image: nextImage, point: updatedAnchor.image, magnification: magnification
        ))
        #expect(candidate.anchor == updatedAnchor)
        #expect(reference.contentView.bounds.origin == updatedReferenceOrigin)
    }

    @Test(arguments: [true, false])
    func pinchKeepsThePointInPlaceThroughProvisionalAndOriginalPixels(linked: Bool) throws {
        let candidate = makePreview()
        let reference = makePreview()
        let link = PreviewPanLink()
        link.attach(candidate, isReference: false)
        link.attach(reference, isReference: true)
        link.setLinked(linked)
        let draft = try makeImage(width: 200, height: 150)
        let original = try makeImage(width: 1200, height: 900)
        candidate.display(draft, magnification: .fit, captureID: "candidate", estimatedLongSide: original.width)
        reference.display(draft, magnification: .fit, captureID: "reference", estimatedLongSide: original.width)
        let candidatePhoto = try #require(candidate.documentView?.subviews.first)
        let referencePhoto = try #require(reference.documentView?.subviews.first)
        var zoom = PreviewMagnification.fit
        candidate.onZoom = { mode in
            zoom = mode
            candidate.display(draft, magnification: mode, isProvisional: true,
                              captureID: "candidate", estimatedLongSide: original.width)
            if linked {
                reference.display(draft, magnification: mode, isProvisional: true,
                                  captureID: "reference", estimatedLongSide: original.width)
            }
        }
        defer {
            candidate.onZoom = nil
            withExtendedLifetime(link) {}
        }

        let pointer = CGPoint(x: 260, y: 104)
        candidate.pinch(by: 0.5, at: pointer)

        #expect(zoom == .towardPixels(0.25))
        #expect(candidatePhoto.frame.width == 600)
        #expect(candidate.contentView.bounds.origin == CGPoint(x: 130, y: 52))
        #expect(referencePhoto.frame.width == (linked ? 600 : 400))
        #expect(reference.anchor == (linked ? candidate.anchor : .center))
        let origin = candidate.contentView.bounds.origin
        let anchor = candidate.anchor

        candidate.display(original, magnification: zoom, captureID: "candidate", estimatedLongSide: original.width)

        #expect(candidatePhoto.frame.width == 600)
        #expect(candidate.contentView.bounds.origin == origin)
        #expect(candidate.anchor == anchor)

        candidate.display(draft, magnification: zoom, isProvisional: true,
                          captureID: "next candidate", estimatedLongSide: original.width)

        #expect(candidatePhoto.frame.width == 400)
        #expect(candidate.contentView.bounds.origin == .zero)
        #expect(candidate.anchor == anchor)
    }

    @Test func pinchAccumulatesBeforeDisplayUpdatesAndKeepsTheDraftVisibleWhileReadingTheHeader() throws {
        let preview = makePreview()
        let draft = try makeImage(width: 200, height: 150)
        preview.display(draft, magnification: .fit)
        let photo = try #require(preview.documentView?.subviews.first)
        var reported: [PreviewMagnification] = []
        preview.onZoom = { reported.append($0) }

        let center = CGPoint(x: 200, y: 150)
        preview.pinch(by: 0.25, at: center)
        preview.pinch(by: 0.2, at: center)

        #expect(reported == [.towardPixels(0.125), .towardPixels(0.25)])
        let zoom = try #require(reported.last)
        preview.display(draft, magnification: zoom, isProvisional: true)
        #expect(photo.frame.width == 400)
        #expect(photo.layer?.contents != nil)

        preview.display(draft, magnification: zoom, isProvisional: true, estimatedLongSide: 1200)
        #expect(photo.frame.width == 600)
        #expect(preview.contentView.bounds.origin == CGPoint(x: 100, y: 75))
        #expect(photo.layer?.contents != nil)
    }

    @Test func canvasRoutesNativeMagnificationPhasesToItsViewer() throws {
        let preview = makePreview()
        let image = try makeImage(width: 1200, height: 900)
        preview.display(image, magnification: .fit, estimatedLongSide: image.width)
        let canvas = try #require(preview.documentView)
        let location = canvas.convert(CGPoint(x: 200, y: 150), to: nil)
        var changes: [PreviewMagnification] = []
        preview.onZoom = { changes.append($0) }

        canvas.magnify(with: TestPinchEvent(phase: .began, amount: 0, location: location))
        canvas.magnify(with: TestPinchEvent(phase: .changed, amount: 0.25, location: location))
        canvas.magnify(with: TestPinchEvent(phase: .ended, amount: 0.2, location: location))
        canvas.magnify(with: TestPinchEvent(phase: .cancelled, amount: 1, location: location))

        #expect(changes == [.towardPixels(0.125), .towardPixels(0.25)])
    }

    private func makePreview() -> PreviewScroll {
        let preview = PreviewScroll(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        preview.scrollerStyle = .overlay
        preview.layoutSubtreeIfNeeded()
        return preview
    }

    private func makeImage(width: Int, height: Int) throws -> CGImage {
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        return try #require(context.makeImage())
    }

    private func centeredOrigin(
        of preview: PreviewScroll, image: CGImage, point: CGPoint, magnification: PreviewMagnification = .pixels
    ) -> CGPoint {
        let viewport = preview.contentView.bounds.size
        let geometry = PreviewGeometry(
            viewport: viewport, pixels: CGSize(width: image.width, height: image.height),
            backingScale: 1, magnification: magnification
        )
        return geometry.scrollOrigin(for: point, at: CGPoint(x: viewport.width / 2, y: viewport.height / 2))
    }
}

final class TestPinchEvent: NSEvent {
    override var phase: NSEvent.Phase { eventPhase }
    override var magnification: CGFloat { amount }
    override var locationInWindow: NSPoint { location }

    private let eventPhase: NSEvent.Phase
    private let amount: CGFloat
    private let location: CGPoint

    init(phase: NSEvent.Phase, amount: CGFloat, location: CGPoint) {
        eventPhase = phase
        self.amount = amount
        self.location = location
        super.init()
    }

    required init?(coder: NSCoder) { nil }
}
