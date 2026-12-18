import FrameReviewCore
import SwiftUI

struct PreviewFilmstrip: View {
    let workspace: Workspace
    let tab: ReviewTab
    let mode: ReviewMode
    let position: FilmstripPosition
    let focus: FocusState<PreviewFocus?>.Binding
    @Environment(\.reviewPaneIsVisible) private var isVisible
    @Environment(\.reviewSplitIsResizing) private var isResizing
    @Environment(\.displayScale) private var displayScale
    @State private var scroll = ScrollPosition(point: .zero)
    @State private var visible = CGRect.zero
    @State private var renditionPixels: Int?
    @State private var geometryCache = FilmstripGeometryCache()
    @State private var measuredRevision = 0
    @State private var centersFocus = true
    @State private var clickedID: PhotoCapture.ID?
    @State private var leadingAnchor: (id: String, offset: CGFloat)?

    var body: some View {
        GeometryReader { proxy in
            let captures = tab.previewFrames
            let positions = tab.previewPosition
            let lease = tab.lease
            let cross = position.crossAxisExtent(of: proxy.size)
            let geometry = geometryCache.geometry(
                layout: mode == .survey ? tab.survey.layoutGeneration : tab.layoutGeneration, count: captures.count,
                cross: cross, position: position, revision: measuredRevision
            ) { index in
                geometryCache.aspect(for: source(captures[index]))
            }
            let padding = Self.endPadding(
                geometry: geometry, count: captures.count, viewport: proxy.size, position: position)
            let rawViewport = visible.isEmpty ? CGRect(origin: .zero, size: proxy.size) : visible
            let viewport = rawViewport.offsetBy(
                dx: position.scrollsHorizontally ? -padding.leading : 0,
                dy: position.scrollsHorizontally ? 0 : -padding.leading)
            let overscan = viewport.insetBy(
                dx: position.scrollsHorizontally ? -proxy.size.width : 0,
                dy: position.scrollsHorizontally ? 0 : -proxy.size.height)
            let indices = geometry.items(in: overscan)
            let bucket = min(
                MediaPipeline.maximumGridThumbnailPixelSize,
                max(128, Int(ceil(max(1, cross - 2 * OriginalAspectGeometry.inset) * displayScale / 64)) * 64))
            ScrollView(position.scrollsHorizontally ? .horizontal : .vertical) {
                ZStack(alignment: .topLeading) {
                    ForEach(indices.map { captures[$0] }) { capture in
                        if let index = positions[capture.id], let rect = geometry.frame(at: index) {
                            PreviewFilmstripTile(
                                workspace: workspace, tab: tab, capture: capture, lease: lease, mode: mode,
                                pixels: renditionPixels ?? bucket,
                                loads: isVisible && !isResizing && workspace.previewPresentation.isActive,
                                selected: tab.selection.contains(capture.id),
                                choose: { opensReference, modifiers in
                                    // Select immediately, but keep the off-center tile under
                                    // the pointer so a second click hits the same filename.
                                    if tab.previewFocus != capture.id { clickedID = capture.id }
                                    focus.wrappedValue = .filmstrip
                                    FrozenMenuTarget(workspace: workspace, tab: tab, capture: capture)
                                        .choosePreviewFrame(opensReference: opensReference, modifiers: modifiers)
                                },
                                aspect: { ratio in
                                    geometryCache.recordAspect(ratio, for: source(capture)) {
                                        measuredRevision += 1
                                    }
                                }
                            )
                            .equatable()
                            .frame(width: rect.width, height: rect.height)
                            .offset(x: rect.minX, y: rect.minY)
                        }
                    }
                }
                .frame(
                    width: geometry.contentSize.width, height: geometry.contentSize.height,
                    alignment: .topLeading
                )
                .padding(position.scrollsHorizontally ? .leading : .top, padding.leading)
                .padding(position.scrollsHorizontally ? .trailing : .bottom, padding.trailing)
            }
            .scrollPosition($scroll)
            .onScrollGeometryChange(for: CGRect.self) {
                $0.visibleRect
            } action: { _, rect in
                visible = rect
                let geometryRect = rect.offsetBy(
                    dx: position.scrollsHorizontally ? -padding.leading : 0,
                    dy: position.scrollsHorizontally ? 0 : -padding.leading)
                if scroll.isPositionedByUser {
                    centersFocus = false
                    if let index = geometry.items(in: geometryRect).first, let frame = geometry.frame(at: index) {
                        leadingAnchor = (
                            captures[index].id,
                            position.scrollsHorizontally
                                ? frame.minX - geometryRect.minX : frame.minY - geometryRect.minY
                        )
                    }
                }
                guard workspace.activeTab === tab else { return }
                workspace.previewSession?.filmstripVisibleIDs = geometry.items(in: geometryRect).map {
                    captures[$0].id
                }
            }
            .focusable()
            .focused(focus, equals: .filmstrip)
            .modifier(PreviewFilmstripFocus { focus.wrappedValue = .filmstrip })
            .focusEffectDisabled()
            .accessibilityLabel("Preview filmstrip")
            .onChange(of: focus.wrappedValue) { _, focused in
                if focused == .filmstrip {
                    centersFocus = true
                    center(geometry, viewport: proxy.size)
                }
            }
            .onChange(of: tab.previewFocus, initial: true) { _, current in
                if clickedID != current { clickedID = nil }
                centersFocus = true
                center(geometry, viewport: proxy.size)
            }
            .task(id: clickedID) {
                guard let clickedID else { return }
                do { try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval)) }
                catch { return }
                guard self.clickedID == clickedID else { return }
                self.clickedID = nil
                if centersFocus, tab.previewFocus == clickedID { center(geometry, viewport: proxy.size) }
            }
            .onChange(of: position) { _, _ in
                centersFocus = true
                center(geometry, viewport: proxy.size)
            }
            .onChange(of: proxy.size) { _, size in
                guard isVisible, !isResizing else { return }
                if centersFocus { center(geometry, viewport: size) }
                else if let anchor = leadingAnchor, let index = tab.previewPosition[anchor.id], let frame = geometry.frame(at: index) {
                    let point = position.scrollsHorizontally
                        ? CGPoint(x: frame.minX + padding.leading - anchor.offset, y: 0)
                        : CGPoint(x: 0, y: frame.minY + padding.leading - anchor.offset)
                    visible = CGRect(origin: point, size: size)
                    scroll.scrollTo(point: point)
                }
            }
            .onChange(of: isVisible) { _, shown in
                if shown {
                    centersFocus = true
                    center(geometry, viewport: proxy.size)
                }
            }
            .onChange(of: geometry.contentSize) { _, _ in
                guard !isResizing else { return }
                if centersFocus {
                    center(geometry, viewport: proxy.size)
                } else if let anchor = leadingAnchor, let index = tab.previewPosition[anchor.id],
                    let frame = geometry.frame(at: index)
                {
                    let point =
                        position.scrollsHorizontally
                        ? CGPoint(x: frame.minX + padding.leading - anchor.offset, y: 0)
                        : CGPoint(x: 0, y: frame.minY + padding.leading - anchor.offset)
                    scroll.scrollTo(point: point)
                }
            }
            .onChange(of: isResizing) { _, resizing in
                if !resizing && centersFocus { center(geometry, viewport: proxy.size) }
            }
            .task(id: ThumbnailExtent(pixels: bucket, resizing: isResizing, visible: isVisible)) {
                guard isVisible, !isResizing else { return }
                if renditionPixels != nil {
                    do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                }
                renditionPixels = bucket
            }
            .task(
                id: VisibleMarks(
                    captures: geometry.items(in: viewport).map { captures[$0] },
                    lease: ObjectIdentifier(tab.lease),
                    active: isVisible && !isResizing && workspace.previewPresentation.isActive)
            ) {
                guard isVisible, !isResizing, workspace.previewPresentation.isActive else { return }
                do { try await Task.sleep(for: .milliseconds(160)) } catch { return }
                guard workspace.activeTab === tab, tab.lease === lease else { return }
                await workspace.loadViewportReviewMarks(geometry.items(in: viewport).map { captures[$0] }, in: tab)
            }
        }
        .background(.black.opacity(0.15))
        .reviewPhotoDrop(workspace: workspace, into: tab.lease.url)
        .onDisappear { geometryCache.cancelPending() }
    }

    private struct VisibleMarks: Equatable {
        let captures: [PhotoCapture]
        let lease: ObjectIdentifier
        let active: Bool
    }

    private struct ThumbnailExtent: Equatable {
        let pixels: Int
        let resizing: Bool
        let visible: Bool
    }

    private func source(_ capture: PhotoCapture) -> PhotoFile {
        workspace.preferences.preferPairedJPEG ? capture.raster ?? capture.primary : capture.primary
    }

    private func center(_ geometry: OriginalAspectGeometry, viewport: CGSize) {
        guard isVisible, !isResizing, let id = tab.previewFocus, id != clickedID, let index = tab.previewPosition[id],
            let rect = geometry.frame(at: index)
        else { return }
        let padding = Self.endPadding(
            geometry: geometry, count: tab.previewFrames.count, viewport: viewport, position: position)
        let point = Self.centeredPoint(
            for: rect, viewport: viewport, position: position, leadingPadding: padding.leading)
        guard visible != CGRect(origin: point, size: viewport) else { return }
        visible = CGRect(origin: point, size: viewport)
        scroll.scrollTo(point: point)
    }
    nonisolated static func centeredPoint(
        for rect: CGRect, viewport: CGSize, position: FilmstripPosition,
        leadingPadding: CGFloat = 0
    ) -> CGPoint {
        CGPoint(
            x: position.scrollsHorizontally ? rect.midX + leadingPadding - viewport.width / 2 : 0,
            y: position.scrollsHorizontally ? 0 : rect.midY + leadingPadding - viewport.height / 2)
    }

    nonisolated static func endPadding(
        geometry: OriginalAspectGeometry, count: Int, viewport: CGSize,
        position: FilmstripPosition
    ) -> (leading: CGFloat, trailing: CGFloat) {
        guard let first = geometry.frame(at: 0), let last = geometry.frame(at: count - 1) else { return (0, 0) }
        let horizontal = position.scrollsHorizontally
        let half = (horizontal ? viewport.width : viewport.height) / 2
        return (
            max(0, half - (horizontal ? first.midX : first.midY)),
            max(
                0,
                half - (horizontal ? geometry.contentSize.width - last.midX : geometry.contentSize.height - last.midY))
        )
    }

}

@MainActor
final class FilmstripGeometryCache {
    private struct Key: Equatable {
        let layout: Int
        let count: Int
        let cross: CGFloat
        let position: FilmstripPosition
        let revision: Int
    }
    private var key: Key?
    private var value = OriginalAspectGeometry(
        itemCount: 0, viewportExtent: 0, preferredWidth: 106,
        filmstrip: true, aspectRatioAtIndex: { _ in nil })
    private var aspects: [PhotoFile: CGFloat] = [:]
    private var pending: [PhotoFile: CGFloat] = [:]
    private var flushTask: Task<Void, Never>?

    var hasPendingAspects: Bool { !pending.isEmpty }
    func aspect(for file: PhotoFile) -> CGFloat? { aspects[file] }

    func recordAspect(_ ratio: CGFloat, for file: PhotoFile, onFlush: @escaping @MainActor () -> Void) {
        guard ratio.isFinite, ratio > 0 else { return }
        let clamped = min(3, max(0.5, ratio))
        let current = pending[file] ?? aspects[file] ?? OriginalAspectGeometry.fallbackRatio
        guard abs(current - clamped) > 0.015 else { return }
        pending[file] = clamped
        flushTask?.cancel()
        flushTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(65)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.aspects.merge(self.pending) { _, new in new }
            self.pending.removeAll()
            self.flushTask = nil
            onFlush()
        }
    }

    func cancelPending() {
        flushTask?.cancel()
        flushTask = nil
        pending.removeAll()
    }

    isolated deinit { cancelPending() }

    func geometry(
        layout: Int, count: Int, cross: CGFloat, position: FilmstripPosition, revision: Int,
        aspect: (Int) -> CGFloat?
    ) -> OriginalAspectGeometry {
        let next = Key(
            layout: layout, count: count, cross: cross, position: position, revision: revision)
        if key != next {
            value = OriginalAspectGeometry(
                itemCount: count, viewportExtent: cross, preferredWidth: 106,
                filmstrip: true, filmstripPosition: position, aspectRatioAtIndex: aspect)
            key = next
        }
        return value
    }
}

private struct PreviewFilmstripTile: View, Equatable {
    let workspace: Workspace
    let tab: ReviewTab
    let capture: PhotoCapture
    let lease: FolderLease
    let mode: ReviewMode
    let pixels: Int
    let loads: Bool
    let selected: Bool
    let choose: (Bool, NSEvent.ModifierFlags) -> Void
    let aspect: (CGFloat) -> Void
    @State private var rendition: (request: ReviewImageRequest, image: ReviewImage)?
    @State private var renameSession: RenameSession?
    @State private var pointer: FilmstripPointerSelection?

    private struct RenameSession {
        let originalFilename: String
        let capture: PhotoCapture
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.workspace === rhs.workspace && lhs.tab === rhs.tab && lhs.capture == rhs.capture && lhs.lease === rhs.lease
            && lhs.pixels == rhs.pixels && lhs.loads == rhs.loads && lhs.selected == rhs.selected
            && lhs.mode == rhs.mode
    }

    var body: some View {
        let request = reviewRequest(
            capture, representation: .thumbnail, pixels: pixels,
            pairedJPEG: workspace.preferences.preferPairedJPEG)
        let cached = workspace.media.peekCachedGridThumbnail(for: request)
        let retained = rendition.flatMap {
            $0.request.url == request.url && $0.request.revision == request.revision ? $0.image : nil
        }
        let image = cached ?? retained ?? workspace.media.peekCachedThumbnail(for: request)
        let entry = workspace.marksStore.entry(for: capture.id)
        ZStack {
            Rectangle().fill(.black.opacity(0.25))
            if let image {
                Image(decorative: image.image, scale: 1).resizable().scaledToFit()
            }
        }
        .overlay(alignment: .topTrailing) { badges(for: entry).padding(6) }
        .overlay(alignment: .bottomLeading) { filename.padding(3) }
        .overlay {
            if selected {
                FilmstripSelection().stroke(.black.opacity(0.72), lineWidth: 3.5)
                FilmstripSelection().stroke(Color(nsColor: ReviewTheme.brackets), lineWidth: 2)
            }
        }
        .contentShape(Rectangle())
        .simultaneousGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    guard renameSession == nil else { return }
                    if pointer == nil {
                        pointer = FilmstripPointerSelection(workspace: workspace, tab: tab, capture: capture)
                    }
                    pointer?.update(translation: value.translation)
                }
                .onEnded { value in
                    let press = pointer
                    pointer = nil
                    press?.finish(translation: value.translation) {
                        choose(NSApp.currentEvent?.clickCount == 2, NSEvent.modifierFlags)
                    }
                })
        .onChange(of: workspace.hasReviewModal) { _, presented in if presented { pointer?.cancel() } }
        .onDisappear { pointer?.cancel(); pointer = nil }
        .modifier(PreviewOutgoingDrag(workspace: workspace, capture: capture, enabled: renameSession == nil, image: image?.image))
        .contextMenu {
            if workspace.activeTab === tab, !workspace.hasReviewModal {
                PhotoContextMenu(actions: PhotoContextActions(workspace: workspace, tab: tab, capture: capture))
            }
        }
        // Keep a single photo button until the inline editor needs its own focus.
        .accessibilityElement(children: renameSession == nil ? .ignore : .contain)
        .accessibilityLabel(capture.filename)
        .accessibilityValue(PhotoAccessibilityDescription(
            filename: capture.filename, format: capture.formatLabel, selected: selected,
            tagged: entry.displayedTag,
            rating: entry.displayedRating,
            label: entry.displayedLabel ?? entry.displayMark?.label.title ?? "").value)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { choose(false, []) }
        .onChange(of: image.map { CGSize(width: $0.pixelWidth, height: $0.pixelHeight) }, initial: true) { _, size in
            if let size { aspect(size.width / max(1, size.height)) }
        }
        .task(id: ThumbnailWork(request: loads ? request : nil, lease: ObjectIdentifier(lease))) {
            guard loads else { return }
            defer { withExtendedLifetime(lease) {} }
            let value =
                if let cached { cached } else {
                    try? await workspace.media.image(for: request, priority: .visible)
                }
            guard let value, !Task.isCancelled, tab.lease === lease, tab.byID[capture.id] == capture else { return }
            rendition = (request, value)
        }
    }

    private struct ThumbnailWork: Equatable {
        let request: ReviewImageRequest?
        let lease: ObjectIdentifier
    }

    @ViewBuilder private func badges(for entry: ReviewMarksEntry) -> some View {
        let mark = entry.displayMark ?? LocalMark()
        let rating = workspace.requestedRating(for: capture.id) ?? entry.rating ?? 0
        let color = LocalLabel.swatchColor(
            for: entry.displayedLabel ?? (mark.label == .none ? "" : mark.label.title))
        if mark.picked || color != nil || rating != 0 {
            HStack(spacing: 3) {
                if mark.picked { Image(systemName: "tag.fill") }
                if let color { Circle().fill(Color(nsColor: color)).frame(width: 8, height: 8) }
                if rating < 0 { Text("×") }
                if rating > 0 {
                    ViewThatFits(in: .horizontal) {
                        Text(String(repeating: "★", count: min(5, rating))).fixedSize()
                        Text("\(rating)★").fixedSize()
                    }
                }
            }
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 4).padding(.vertical, 2)
            .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 3))
        }
    }

    @ViewBuilder private var filename: some View {
        if let session = renameSession {
            InlineNameEditor(
                title: session.originalFilename,
                label: "Filename",
                selectionMode: .stem,
                style: .filmstrip,
                commit: { proposed in
                    renameSession = nil
                    workspace.renamePhotoInline(session.capture, name: proposed, in: tab)
                },
                cancel: { renameSession = nil }
            )
            .padding(3)
            .background(.background)
        } else {
            Text(capture.filename).font(.system(size: 11)).lineLimit(1).truncationMode(.middle)
                .foregroundStyle(.white).padding(.horizontal, 4).padding(.vertical, 2)
                .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 3))
                .onTapGesture(count: 2) {
                    guard tab.canWrite, workspace.canStartInlinePhotoRename else { return }
                    choose(false, [])
                    renameSession = RenameSession(originalFilename: capture.filename, capture: capture)
                }
        }
    }
}

private struct FilmstripSelection: Shape {
    func path(in rect: CGRect) -> Path {
        let bounds = rect.insetBy(dx: 2, dy: 2)
        let arm = min(12, min(bounds.width, bounds.height) / 3)
        var path = Path()
        for (x, dx) in [(bounds.minX, 1.0), (bounds.maxX, -1.0)] {
            for (y, dy) in [(bounds.minY, 1.0), (bounds.maxY, -1.0)] {
                path.move(to: CGPoint(x: x, y: y + dy * arm))
                path.addLine(to: CGPoint(x: x, y: y))
                path.addLine(to: CGPoint(x: x + dx * arm, y: y))
            }
        }
        return path
    }
}
