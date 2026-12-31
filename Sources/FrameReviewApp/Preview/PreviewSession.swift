import CoreGraphics
import FrameReviewCore
import Observation
import SwiftUI

struct PreviewAnchor: Equatable {
    let image: CGPoint
    let viewport: CGPoint
    static let midpoint = CGPoint(x: 0.5, y: 0.5)
    static let center = Self(image: midpoint, viewport: midpoint)
}

/// Continuous transforms are observed by the two viewports, independently of the toolbar and loader.
@MainActor @Observable
final class PreviewTransform {
    var anchor = PreviewAnchor.center
    private(set) var gestureZoom: PreviewMagnification?
    private(set) var interaction = UUID()
    @ObservationIgnored private var pinchStart: (zoom: PreviewMagnification, longSide: CGFloat)?
    @ObservationIgnored private var dragOrigin: CGPoint?
    @ObservationIgnored private var pinchScale: CGFloat = 1
    var isInteracting: Bool { gestureZoom != nil || pinchStart != nil || dragOrigin != nil }

    func cancel() {
        guard gestureZoom != nil || pinchStart != nil || dragOrigin != nil else { return }
        interaction = UUID()
        gestureZoom = nil
        pinchStart = nil
        dragOrigin = nil
        pinchScale = 1
    }

    func place(_ anchor: PreviewAnchor) { self.anchor = anchor }

    func beginPinch(zoom: PreviewMagnification, geometry: PreviewGeometry, location: CGPoint) {
        pinchStart = (zoom, max(geometry.imageRect.width, geometry.imageRect.height))
        let origin = origin(in: geometry)
        anchor = PreviewAnchor(
            image: geometry.imagePoint(at: CGPoint(x: origin.x + location.x, y: origin.y + location.y)),
            viewport: CGPoint(
                x: location.x / max(1, geometry.viewport.width),
                y: location.y / max(1, geometry.viewport.height)))
    }

    func pinch(scale: CGFloat, fitLongSide: CGFloat, actualLongSide: CGFloat) {
        guard let start = pinchStart, scale.isFinite, scale > 0 else { return }
        pinchScale = scale
        // Start at the image already on screen, including when its original dimensions are unknown.
        gestureZoom = PreviewMagnification.fit.pinched(
            by: start.longSide * scale / max(0.000_001, fitLongSide) - 1,
            fitLongSide: fitLongSide, actualLongSide: actualLongSide)
    }

    func rebasePinch(fitLongSide: CGFloat, actualLongSide: CGFloat) {
        pinch(scale: pinchScale, fitLongSide: fitLongSide, actualLongSide: actualLongSide)
    }

    func endPinch() -> PreviewMagnification? {
        let zoom = gestureZoom
        gestureZoom = nil
        pinchStart = nil
        return zoom
    }

    func beginDrag(in geometry: PreviewGeometry) { dragOrigin = origin(in: geometry) }

    func drag(translation: CGSize, in geometry: PreviewGeometry) {
        guard let start = dragOrigin else { return }
        scrolled(
            to: geometry.constrainedOrigin(
                CGPoint(x: start.x - translation.width, y: start.y - translation.height)),
            in: geometry)
    }

    func endDrag() { dragOrigin = nil }

    func origin(in geometry: PreviewGeometry) -> CGPoint {
        geometry.scrollOrigin(
            for: anchor.image,
            at: CGPoint(
                x: anchor.viewport.x * geometry.viewport.width,
                y: anchor.viewport.y * geometry.viewport.height))
    }

    func scrolled(to origin: CGPoint, in geometry: PreviewGeometry) {
        let origin = geometry.constrainedOrigin(origin)
        anchor = PreviewAnchor(
            image: geometry.imagePoint(
                at: CGPoint(
                    x: origin.x + geometry.viewport.width / 2,
                    y: origin.y + geometry.viewport.height / 2)),
            viewport: PreviewAnchor.midpoint)
    }
}

enum PreviewFocus: Hashable { case canvas, filmstrip }

@MainActor @Observable
final class PreviewSession {
    var linked = true
    var magnification: PreviewMagnification = .fit
    var referenceMagnification: PreviewMagnification = .fit
    let candidate = PreviewTransform()
    let reference = PreviewTransform()
    let panes: ReviewSplitPresentation
    let filmstrip = FilmstripViewport()
    let candidateLoader = PreviewLoader()
    let referenceLoader = PreviewLoader()
    @ObservationIgnored let thumbnailLookahead = PreviewLookahead(.thumbnail)
    @ObservationIgnored let fitLookahead = PreviewLookahead(.fit)
    @ObservationIgnored var navigationKeys = PreviewNavigationKeys()
    private enum FitNavigation { case idle, single, repeating }
    private var fitNavigation = FitNavigation.idle
    var isSteppingFit: Bool { fitNavigation != .idle }
    var isRepeatingFit: Bool { fitNavigation == .repeating }
    @ObservationIgnored private var fitNavigationTarget: PreviewMarkTarget?
    @ObservationIgnored private var fitSettleTask: Task<Void, Never>?

    init(panes: ReviewSplitPresentation = ReviewSplitPresentation()) {
        self.panes = panes
    }

    isolated deinit {
        fitSettleTask?.cancel()
        thumbnailLookahead.cancel()
        fitLookahead.cancel()
    }

    func loader(isReference: Bool) -> PreviewLoader { isReference ? referenceLoader : candidateLoader }
    var focus: PreviewFocus = .canvas
    var focusRequest = UUID()
    let eyeFocus = EyeFocusPreparation()
    var eyeZoomRequest: EyeZoomRequest?
    var eyeZoomStatus: String?
    var fitPercentage: CGFloat?
    var commandGeneration = 0
    @ObservationIgnored var filmstripVisibleIDs: [String] = []

    static let fitSettleDelay = Duration.milliseconds(180)

    // Keep keyboard repeat, filmstrip and metadata timing independent of a server decode.
    func fitMode(for lease: FolderLease, allowsBrowsing: Bool) -> PreviewFitMode {
        guard allowsBrowsing else { return .full }
        if lease.url.scheme == "slug" { return .progressive }
        return isSteppingFit ? .browsing : .full
    }

    func updateFitNavigation(_ target: PreviewMarkTarget?) {
        if target == nil { navigationKeys.end() }
        guard fitNavigationTarget != target else { return }
        let previous = fitNavigationTarget
        fitNavigationTarget = target
        fitSettleTask?.cancel()
        guard let previous, let target, previous.tabID == target.tabID, previous.leaseID == target.leaseID,
              previous.captureID != target.captureID else {
            fitNavigation = .idle
            fitSettleTask = nil
            return
        }
        fitNavigation = isSteppingFit ? .repeating : .single
        fitSettleTask = Task { [weak self] in
            do { try await Task.sleep(for: Self.fitSettleDelay) } catch { return }
            guard let self, !Task.isCancelled, self.fitNavigationTarget == target else { return }
            self.fitNavigation = .idle
            self.fitSettleTask = nil
        }
    }

    func cancelEyeZoom(clearingStatus: Bool = true) {
        eyeZoomRequest = nil
        if clearingStatus { eyeZoomStatus = nil }
    }

    func cancelInteractions() {
        candidate.cancel()
        reference.cancel()
        cancelEyeZoom()
    }

    func transform(isReference: Bool) -> PreviewTransform { isReference ? reference : candidate }

    func moved(isReference: Bool, zoom: PreviewMagnification? = nil) {
        guard linked else { return }
        let source = transform(isReference: isReference)
        let peer = transform(isReference: !isReference)
        peer.place(source.anchor)
        if let zoom { peer.follow(zoom: zoom) }
    }

    func commit(_ zoom: PreviewMagnification, isReference: Bool = false, explicit: Bool = true) {
        cancelInteractions()
        if isReference && !linked { referenceMagnification = zoom } else { magnification = zoom }
        if explicit { commandGeneration += 1 }
    }

    func fit() {
        cancelInteractions()
        candidate.place(.center)
        if linked { reference.place(.center) }
        magnification = .fit
        commandGeneration += 1
    }

    func setLinked(_ value: Bool) {
        cancelInteractions()
        if !value { referenceMagnification = magnification }
        linked = value
        if value { reference.place(candidate.anchor) }
    }

    func focusEye(at point: CGPoint) {
        cancelInteractions()
        candidate.place(.init(image: point, viewport: PreviewAnchor.midpoint))
        moved(isReference: false)
        commit(.pixels)
    }

    func restoreFocus() { focusRequest = UUID() }
}

extension PreviewTransform {
    fileprivate func follow(zoom: PreviewMagnification) { gestureZoom = zoom }
}

enum PixelInspectionStatus: Equatable { case ready, loading, previewOnly }

struct EyeZoomRequest: Equatable {
    let token = UUID()
    let capture: PhotoCapture
    let leaseID: ObjectIdentifier
    let navigation: UInt64
    let magnification: PreviewMagnification
    let anchor: PreviewAnchor?
}

enum EyeZoomResult {
    case eye(CGPoint)
    case noEye, unavailable
}
