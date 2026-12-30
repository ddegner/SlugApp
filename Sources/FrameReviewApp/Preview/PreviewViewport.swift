import FrameReviewCore
import SwiftUI

/// A fixed matte keeps the background from showing through translucent pixels.
struct ReviewFittedPhoto: View {
    let image: CGImage?
    var filmstrip = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let gray = filmstrip ? (scheme == .dark ? 0.055 : 0.75) : 0.12
        Color(white: gray).overlay {
            if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFit()
            }
        }
    }
}

struct PreviewViewport: View {
    let workspace: Workspace
    let capture: PhotoCapture?
    let rendition: ReviewImage?
    private var image: CGImage? { rendition?.image }
    let originalLongSide: Int?
    let provisionalLongSide: Int?
    let magnification: PreviewMagnification
    let session: PreviewSession
    let isReference: Bool
    let title: String?
    let viewerValue: String?
    let viewerHelp: String?
    let markTarget: PreviewMarkTarget?
    let focus: FocusState<PreviewFocus?>.Binding
    let demandChanged: (Int, Bool) -> Void
    @Environment(\.displayScale) private var displayScale
    @State private var position = ScrollPosition(point: .zero)
    @State private var pinching = false
    @State private var dragging = false
    @State private var offset = CGPoint.zero
    @State private var measuredLongSide: Int?
    @State private var interactionToken: UUID?

    private var transform: PreviewTransform { session.transform(isReference: isReference) }

    var body: some View {
        GeometryReader { proxy in
            let pixels = pixelsForGeometry
            let zoom = transform.gestureZoom ?? magnification
            let geometry = PreviewGeometry(
                viewport: proxy.size, pixels: pixels, backingScale: displayScale, magnification: zoom,
                cameraFrame: rendition?.cameraFrame)
            let fit = PreviewGeometry(
                viewport: proxy.size, pixels: pixels, backingScale: displayScale, magnification: .fit)
            let fitLong = max(fit.imageRect.width, fit.imageRect.height)
            let actualLong = max(pixels.width, pixels.height) / max(1, displayScale)
            let canPan = geometry.documentSize.width > geometry.viewport.width + 0.5
                || geometry.documentSize.height > geometry.viewport.height + 0.5
            ScrollView([.horizontal, .vertical]) {
                ZStack(alignment: .topLeading) {
                    if let image, isReference || zoom != .fit {
                        let nativePixels = zoom == .pixels && originalLongSide == max(image.width, image.height)
                        Image(decorative: image, scale: 1)
                            .resizable()
                            .interpolation(nativePixels ? .none : .high)
                            .frame(width: geometry.imageRect.width, height: geometry.imageRect.height)
                            .offset(x: geometry.imageRect.minX, y: geometry.imageRect.minY)
                    }
                }
                .frame(width: geometry.documentSize.width, height: geometry.documentSize.height, alignment: .topLeading)
            }
            .scrollIndicators(.hidden)
            .scrollPosition($position)
            .scrollDisabled(pinching || dragging)
            .onScrollGeometryChange(for: CGPoint.self) {
                $0.contentOffset
            } action: { _, point in
                offset = point
                // Programmatic anchor placement must not echo a clamped axis back to its peer.
                guard position.isPositionedByUser, !pinching, !dragging else { return }
                session.cancelEyeZoom()
                transform.scrolled(to: point, in: geometry)
                session.moved(isReference: isReference)
            }
            .contentShape(Rectangle())
            .pointerStyle(!canPan ? .default : dragging ? .grabActive : .grabIdle)
            .simultaneousGesture(magnify(geometry: geometry, fitLong: fitLong, actualLong: actualLong))
            .simultaneousGesture(pan(geometry: geometry, canPan: canPan))
            .simultaneousGesture(
                SpatialTapGesture(count: 2).onEnded { event in
                    guard permitsInteraction else { return }
                    focus.wrappedValue = .canvas
                    if zoom == .fit {
                        let origin = transform.origin(in: geometry)
                        let point = geometry.imagePoint(
                            at: CGPoint(x: origin.x + event.location.x, y: origin.y + event.location.y))
                        transform.place(
                            PreviewAnchor(
                                image: point,
                                viewport: CGPoint(
                                    x: event.location.x / max(1, proxy.size.width),
                                    y: event.location.y / max(1, proxy.size.height))))
                        session.moved(isReference: isReference)
                        session.commit(.pixels, isReference: isReference)
                    } else {
                        transform.place(.center)
                        session.moved(isReference: isReference)
                        session.commit(.fit, isReference: isReference)
                    }
                }
            )
            .onTapGesture { focus.wrappedValue = .canvas }
            .modifier(
                PreviewOutgoingDrag(
                    workspace: workspace, capture: capture, enabled: zoom == .fit && image != nil, image: image)
            )
            .focusable(!isReference)
            .focused(focus, equals: .canvas)
            .focusEffectDisabled()
            .accessibilityLabel(title.map { "\($0) photo viewer" } ?? "Photo viewer")
            .accessibilityValue(viewerValue ?? "")
            .accessibilityHint(viewerHelp ?? "")
            .overlay {
                if !isReference {
                    PreviewDisplayObserver(workspace: workspace, target: markTarget, image: image, fits: zoom == .fit)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .onChange(of: geometry, initial: true) { _, _ in place(in: geometry) }
            .onChange(of: transform.anchor) { _, _ in place(in: geometry) }
            .onChange(of: transform.interaction) { _, token in
                if interactionToken != token {
                    pinching = false
                    dragging = false
                }
            }
            .onChange(of: originalLongSide) { _, longSide in
                // Rebase a provisional transform without moving the inspected point or jumping in size.
                guard let longSide, measuredLongSide != longSide else { return }
                let oldLong = max(geometry.imageRect.width, geometry.imageRect.height)
                measuredLongSide = longSide
                if pinching {
                    transform.rebasePinch(
                        fitLongSide: fitLong, actualLongSide: CGFloat(longSide) / max(1, displayScale))
                    session.moved(isReference: isReference, zoom: transform.gestureZoom)
                } else if magnification != .fit && magnification != .pixels {
                    let rebased = PreviewMagnification.fit.pinched(
                        by: oldLong / max(0.000_001, fitLong) - 1,
                        fitLongSide: fitLong, actualLongSide: CGFloat(longSide) / max(1, displayScale))
                    session.commit(rebased, isReference: isReference, explicit: false)
                }
            }
            .onChange(of: provisionalLongSide, initial: true) { _, size in
                if measuredLongSide == nil { measuredLongSide = originalLongSide ?? size }
            }
            .onChange(
                of: DetailDemand(
                    pixels: PreviewRendition.detailPixels(
                        for: geometry.imageRect.size, displayScale: displayScale),
                    immediate: !pinching && !dragging), initial: true
            ) { _, demand in
                demandChanged(demand.pixels, demand.immediate)
            }
        }
        .onChange(of: capture?.imageIdentity) { _, _ in
            cancel()
            measuredLongSide = originalLongSide ?? provisionalLongSide
        }
        .onChange(of: workspace.hasReviewModal) { _, blocked in if blocked { cancel() } }
        .onDisappear { cancel() }
        .contextMenu {
            if let capture, let tab = workspace.activeTab, !workspace.hasReviewModal {
                PhotoContextMenu(actions: PhotoContextActions(workspace: workspace, tab: tab, capture: capture))
            }
        }
    }

    private struct DetailDemand: Equatable {
        let pixels: Int
        let immediate: Bool
    }

    private var pixelsForGeometry: CGSize {
        guard let image else { return .zero }
        let longSide = CGFloat(
            measuredLongSide ?? provisionalLongSide ?? max(image.width, image.height))
        let ratio = longSide / CGFloat(max(1, image.width, image.height))
        return CGSize(width: CGFloat(image.width) * ratio, height: CGFloat(image.height) * ratio)
    }

    private var permitsInteraction: Bool {
        guard !workspace.hasReviewModal, !workspace.isQuitting, let tab = workspace.activeTab,
            let capture, (isReference ? tab.pinned : tab.previewFocused)?.imageIdentity == capture.imageIdentity
        else { return false }
        return true
    }

    private func magnify(geometry: PreviewGeometry, fitLong: CGFloat, actualLong: CGFloat)
        -> some Gesture
    {
        MagnifyGesture(minimumScaleDelta: 0).onChanged { value in
            guard permitsInteraction else {
                cancel()
                return
            }
            if !pinching {
                session.cancelInteractions()
                interactionToken = transform.interaction
                pinching = true
                focus.wrappedValue = .canvas
                transform.beginPinch(zoom: magnification, geometry: geometry, location: value.startLocation)
            }
            transform.pinch(scale: value.magnification, fitLongSide: fitLong, actualLongSide: actualLong)
            session.moved(isReference: isReference, zoom: transform.gestureZoom)
        }.onEnded { value in
            transform.pinch(scale: value.magnification, fitLongSide: fitLong, actualLongSide: actualLong)
            guard pinching, permitsInteraction, let zoom = transform.endPinch() else {
                cancel()
                return
            }
            pinching = false
            session.commit(zoom, isReference: isReference, explicit: false)
        }
    }

    private func pan(geometry: PreviewGeometry, canPan: Bool) -> some Gesture {
        DragGesture(minimumDistance: 3).onChanged { value in
            guard permitsInteraction, canPan, !pinching else { return }
            if !dragging {
                session.cancelEyeZoom()
                transform.beginDrag(in: geometry)
                dragging = true
                focus.wrappedValue = .canvas
            }
            transform.drag(translation: value.translation, in: geometry)
            session.moved(isReference: isReference)
        }.onEnded { _ in
            dragging = false
            transform.endDrag()
        }
    }

    private func place(in geometry: PreviewGeometry) {
        let point = transform.origin(in: geometry)
        guard abs(offset.x - point.x) > 0.1 || abs(offset.y - point.y) > 0.1 else { return }
        position.scrollTo(point: point)
    }

    private func cancel() {
        pinching = false
        dragging = false
        interactionToken = nil
        session.cancelInteractions()
    }
}
