import FrameReviewCore
import SwiftUI

struct PreviewViewport: View {
    let workspace: Workspace
    let capture: PhotoCapture?
    let image: CGImage?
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
                viewport: proxy.size, pixels: pixels, backingScale: displayScale, magnification: zoom)
            let fit = PreviewGeometry(
                viewport: proxy.size, pixels: pixels, backingScale: displayScale, magnification: .fit)
            let fitLong = max(fit.imageRect.width, fit.imageRect.height)
            let actualLong = max(pixels.width, pixels.height) / max(1, displayScale)
            ScrollView([.horizontal, .vertical]) {
                ZStack(alignment: .topLeading) {
                    if let image {
                        Image(decorative: image, scale: 1)
                            .resizable()
                            .interpolation(zoom == .pixels ? .none : .high)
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
                transform.scrolled(to: point, in: geometry)
                session.moved(isReference: isReference)
            }
            .contentShape(Rectangle())
            .pointerStyle(zoom == .fit ? .default : dragging ? .grabActive : .grabIdle)
            .simultaneousGesture(magnify(geometry: geometry, fitLong: fitLong, actualLong: actualLong))
            .simultaneousGesture(pan(geometry: geometry, zoom: zoom))
            .simultaneousGesture(
                SpatialTapGesture(count: 2).onEnded { event in
                    guard permitsInteraction else { return }
                    focus.wrappedValue = .canvas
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
                    session.commit(zoom == .fit ? .pixels : .fit, isReference: isReference)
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
            .background {
                if !isReference {
                    PreviewDisplayObserver(workspace: workspace, target: markTarget, image: image)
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
        .onChange(of: capture) { _, _ in
            cancel()
            measuredLongSide = originalLongSide ?? provisionalLongSide
        }
        .onChange(of: workspace.hasReviewModal) { _, blocked in if blocked { cancel() } }
        .onDisappear { cancel() }
        .contextMenu { if !isReference { PreviewPhotoMenu(workspace: workspace, capture: capture) } }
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
            let capture, (isReference ? tab.pinned : tab.focused) == capture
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

    private func pan(geometry: PreviewGeometry, zoom: PreviewMagnification) -> some Gesture {
        DragGesture(minimumDistance: 3).onChanged { value in
            guard permitsInteraction, zoom != .fit, !pinching else { return }
            if !dragging {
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

struct PreviewPhotoMenu: View {
    let workspace: Workspace
    let capture: PhotoCapture?
    var body: some View {
        if let capture, let tab = workspace.activeTab {
            let target = PreviewMarkTarget(tab: tab, capture: capture)
            let captures = workspace.capturesForDragging(capture)
            Button("Open in Preview") {
                guard valid(target, captures: captures) else { return }
                workspace.openPhotosInPreview(captures, lease: tab.lease)
            }
            ShareLink(items: captures.map { $0.raster?.url ?? $0.primary.url }) { Text("Share…") }
            if tab.canWrite {
                Button("Duplicate Photos") {
                    guard valid(target, captures: captures) else { return }
                    workspace.duplicateSelectedPhotos(captures)
                }
                Button("Rename Photo…") {
                    guard valid(target, captures: captures) else { return }
                    workspace.select(capture.id, surfaceMode: .grid) { workspace.beginRename() }
                }
            }
            Divider()
            Button("Reveal in Finder") {
                guard valid(target, captures: captures) else { return }
                workspace.revealPhotos(captures)
            }
        }
    }

    private func valid(_ target: PreviewMarkTarget, captures: [PhotoCapture]) -> Bool {
        guard !workspace.hasReviewModal, let tab = workspace.activeTab,
            target.captureIfVisible(in: tab) != nil
        else { return false }
        return captures.allSatisfy { tab.byID[$0.id] == $0 && tab.position[$0.id] != nil }
    }
}
