import AppKit
import CoreGraphics
import Testing
@testable import FrameReviewApp

@MainActor
struct PreviewSessionTests {
    private let viewport = CGSize(width: 400, height: 300)

    private func geometry(_ zoom: PreviewMagnification = .pixels, width: CGFloat = 1200, height: CGFloat = 900) -> PreviewGeometry {
        PreviewGeometry(viewport: viewport, pixels: CGSize(width: width, height: height), backingScale: 1, magnification: zoom)
    }

    @Test func panLinksWithoutEchoingAClampedAxis() {
        let session = PreviewSession()
        let candidate = geometry(height: 800)
        let reference = geometry(width: 200, height: 800)
        let moved = CGPoint(x: 600, y: 300)
        session.candidate.scrolled(to: moved, in: candidate)
        session.moved(isReference: false)
        let center = CGPoint(x: 800.0 / 1200, y: 450.0 / 800)
        #expect(session.candidate.anchor.image == center)
        #expect(session.reference.anchor == session.candidate.anchor)
        #expect(session.reference.origin(in: reference).x == 0)
        #expect(session.candidate.origin(in: candidate) == moved)
        session.setLinked(false)
        session.reference.scrolled(to: CGPoint(x: 0, y: 100), in: reference)
        session.moved(isReference: true)
        #expect(session.reference.anchor.image.y != session.candidate.anchor.image.y)
        #expect(session.candidate.origin(in: candidate) == moved)
    }

    @Test func clearingImageRetainsTheAnchorForTheNextRendition() {
        let transform = PreviewTransform()
        let anchor = PreviewAnchor(image: CGPoint(x: 0.625, y: 0.375), viewport: PreviewAnchor.midpoint)
        transform.place(anchor)
        let previousOrigin = transform.origin(in: geometry())
        let empty = PreviewGeometry(viewport: viewport, pixels: .zero, backingScale: 1, magnification: .pixels)
        #expect(empty.documentSize == viewport)
        #expect(empty.imageRect.isEmpty)
        #expect(transform.origin(in: empty) == .zero)
        #expect(transform.anchor == anchor)
        #expect(transform.origin(in: geometry()) == previousOrigin)
    }

    @Test func fitCentersOnlyCandidateWhenCompareIsIndependent() {
        let session = PreviewSession()
        session.commit(.pixels)
        session.setLinked(false)
        session.candidate.scrolled(to: CGPoint(x: 600, y: 350), in: geometry())
        session.reference.scrolled(to: CGPoint(x: 200, y: 100), in: geometry())
        let anchor = session.reference.anchor
        let origin = session.reference.origin(in: geometry())
        session.fit()
        #expect(session.candidate.anchor == .center)
        #expect(session.candidate.origin(in: geometry(.fit)) == .zero)
        #expect(session.reference.anchor == anchor)
        #expect(session.referenceMagnification == .pixels)
        #expect(session.reference.origin(in: geometry()) == origin)
    }

    @Test(arguments: [true, false])
    func zoomToEyeHonorsCompareLink(linked: Bool) {
        let session = PreviewSession()
        session.commit(.pixels)
        session.setLinked(linked)
        let originalReference = session.reference.anchor
        let eye = CGPoint(x: 0.68, y: 0.27)
        session.focusEye(at: eye)
        let anchor = PreviewAnchor(image: eye, viewport: PreviewAnchor.midpoint)
        #expect(session.magnification == .pixels)
        #expect(session.candidate.anchor == anchor)
        #expect(session.candidate.origin(in: geometry()) == geometry().scrollOrigin(for: eye, at: CGPoint(x: 200, y: 150)))
        #expect(session.reference.anchor == (linked ? anchor : originalReference))
        // A fitted draft cannot pan, but must retain the inspected point for original pixels.
        #expect(session.candidate.origin(in: geometry(.fit, width: 80, height: 60)) == .zero)
        #expect(session.candidate.anchor == anchor)
    }

    @Test(arguments: [PreviewMagnification.towardPixels(0.5), .pixels])
    func provisionalRenditionDoesNotMoveTheReference(zoom: PreviewMagnification) {
        let session = PreviewSession()
        session.commit(zoom)
        session.candidate.scrolled(to: CGPoint(x: 300, y: 220), in: geometry(zoom))
        session.moved(isReference: false)
        let anchor = session.candidate.anchor
        let referenceOrigin = session.reference.origin(in: geometry(zoom))
        #expect(session.candidate.origin(in: geometry(.fit, width: 80, height: 60)) == .zero)
        #expect(session.candidate.anchor == anchor)
        #expect(session.reference.origin(in: geometry(zoom)) == referenceOrigin)
        session.reference.scrolled(to: CGPoint(x: 200, y: 150), in: geometry(zoom))
        session.moved(isReference: true)
        #expect(session.candidate.anchor == session.reference.anchor)
        #expect(session.candidate.origin(in: geometry(zoom, width: 1600, height: 1200)) ==
            geometry(zoom, width: 1600, height: 1200).scrollOrigin(for: session.reference.anchor.image, at: CGPoint(x: 200, y: 150)))
    }

    @Test(arguments: [true, false])
    func pinchKeepsPointerThroughRenditionChanges(linked: Bool) throws {
        let session = PreviewSession()
        session.setLinked(linked)
        let pointer = CGPoint(x: 260, y: 104)
        session.candidate.beginPinch(zoom: .fit, geometry: geometry(.fit), location: pointer)
        session.candidate.pinch(scale: 1.5, fitLongSide: 400, actualLongSide: 1200)
        session.moved(isReference: false, zoom: session.candidate.gestureZoom)
        let zoom = try #require(session.candidate.gestureZoom)
        #expect(zoom == .towardPixels(0.25))
        let enlarged = geometry(zoom)
        #expect(enlarged.imageRect.width == 600)
        #expect(session.candidate.origin(in: enlarged) == CGPoint(x: 130, y: 52))
        #expect(session.reference.anchor == (linked ? session.candidate.anchor : .center))
        #expect(session.reference.gestureZoom == (linked ? zoom : nil))
        let anchor = session.candidate.anchor
        session.commit(try #require(session.candidate.endPinch()))
        #expect(session.candidate.anchor == anchor)
        #expect(session.magnification == zoom)
        #expect(session.candidate.origin(in: geometry(zoom)) == CGPoint(x: 130, y: 52))
    }

    @Test(arguments: [true, false])
    func repeatedPinchesRetainExtendedBoundsAndAnchor(linked: Bool) throws {
        let session = PreviewSession()
        session.setLinked(linked)
        session.commit(.pixels)
        for (scale, expected, width) in [(1.5, PreviewMagnification.beyondPixels(1.5), 1800.0),
                                         (2, .beyondPixels(3), 3600), (0.25, .towardPixels(0.625), 900),
                                         (0.25, .belowFit(0.5625), 225)] {
            let current = geometry(session.magnification)
            session.candidate.beginPinch(zoom: session.magnification, geometry: current, location: CGPoint(x: 260, y: 104))
            session.candidate.pinch(scale: scale, fitLongSide: 400, actualLongSide: 1200)
            let zoom = try #require(session.candidate.endPinch())
            session.moved(isReference: false)
            session.commit(zoom)
            #expect(zoom == expected)
            #expect(abs(geometry(zoom).imageRect.width - width) < 0.0001)
            #expect(session.reference.anchor == (linked ? session.candidate.anchor : .center))
        }
    }

    @Test(arguments: [6000.0, 200.0])
    func gestureRespondsBeforeHeaderReadAndRebasesWithoutMovingThePoint(sourceWidth: CGFloat) throws {
        let transform = PreviewTransform()
        transform.beginPinch(zoom: .fit, geometry: geometry(.fit), location: CGPoint(x: 260, y: 104))
        transform.pinch(scale: 1.25, fitLongSide: 400, actualLongSide: 1200)
        let first = try #require(transform.gestureZoom)
        #expect(abs(geometry(first).imageRect.width - 500) < 0.0001) // No header or asynchronous work has run.
        let anchor = transform.anchor
        transform.rebasePinch(fitLongSide: 400, actualLongSide: sourceWidth)
        let rebased = try #require(transform.gestureZoom)
        #expect(abs(geometry(rebased, width: sourceWidth, height: sourceWidth * 0.75).imageRect.width - 500) < 0.0001)
        #expect(transform.anchor == anchor)
        transform.pinch(scale: 1.5, fitLongSide: 400, actualLongSide: sourceWidth)
        #expect(abs(geometry(try #require(transform.gestureZoom), width: sourceWidth, height: sourceWidth * 0.75).imageRect.width - 600) < 0.0001)
    }

    @Test func explicitCommandsAndPhotoLeaseOrModalChangesInvalidateInteractions() {
        let session = PreviewSession()
        session.candidate.beginPinch(zoom: .fit, geometry: geometry(.fit), location: CGPoint(x: 200, y: 150))
        session.candidate.pinch(scale: 1.25, fitLongSide: 400, actualLongSide: 1200)
        let previous = session.candidate.interaction
        session.commit(.pixels)
        #expect(session.candidate.interaction != previous)
        #expect(session.candidate.gestureZoom == nil)
        session.candidate.pinch(scale: 2, fitLongSide: 400, actualLongSide: 1200)
        #expect(session.candidate.endPinch() == nil)
        #expect(session.magnification == .pixels)
        session.cancelInteractions()
        #expect(session.reference.gestureZoom == nil)
    }

    @Test func aNewLinkedPinchCancelsTheOtherPanesOldGesture() {
        let session = PreviewSession()
        session.reference.beginPinch(zoom: .fit, geometry: geometry(.fit), location: CGPoint(x: 100, y: 75))
        session.reference.pinch(scale: 1.25, fitLongSide: 400, actualLongSide: 6000)
        session.cancelInteractions()
        session.candidate.beginPinch(zoom: .fit, geometry: geometry(.fit), location: CGPoint(x: 260, y: 185))
        session.candidate.pinch(scale: 1.5, fitLongSide: 400, actualLongSide: 1200)
        session.moved(isReference: false, zoom: session.candidate.gestureZoom)
        #expect(session.candidate.gestureZoom == .towardPixels(0.25))
        #expect(session.reference.anchor == session.candidate.anchor)
        #expect(session.reference.endPinch() == .towardPixels(0.25))
    }

    @Test func sameSizeReferenceCanZoomBothPhotosBeyond100Percent() throws {
        let session = PreviewSession()
        session.reference.beginPinch(zoom: .fit, geometry: geometry(.fit, width: 400, height: 300), location: CGPoint(x: 200, y: 150))
        session.reference.pinch(scale: 1.25, fitLongSide: 400, actualLongSide: 400)
        session.moved(isReference: true, zoom: session.reference.gestureZoom)
        let zoom = try #require(session.reference.endPinch())
        session.commit(zoom, isReference: true)
        #expect(zoom == .beyondPixels(1.25))
        #expect(geometry(zoom, width: 400, height: 300).imageRect.width == 500)
        #expect(geometry(session.magnification, width: 1600, height: 1200).imageRect.width == 2000)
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
