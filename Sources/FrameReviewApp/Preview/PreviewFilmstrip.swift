import FrameReviewCore
import SwiftUI

#if SWIFT_PACKAGE
/// The test host observes the image handed to SwiftUI, independently of the cache.
@MainActor protocol FilmstripImageObserver: AnyObject {
    func record(_ id: String, _ image: CGImage?)
}

extension EnvironmentValues {
    @Entry var filmstripImages: (any FilmstripImageObserver)?
}
#endif

struct PreviewFilmstrip: View {
    let workspace: Workspace
    let tab: ReviewTab
    let mode: ReviewMode
    let position: FilmstripPosition
    let focus: FocusState<PreviewFocus?>.Binding
    @Environment(\.reviewPaneIsVisible) private var isVisible
    @Environment(\.reviewSplitIsResizing) private var isResizing
    @Environment(\.displayScale) private var displayScale
    let session: PreviewSession
    @State private var renditionPixels: Int?
    @State private var geometryCache = FilmstripGeometryCache()
    @State private var measuredRevision = 0

    var body: some View {
        @Bindable var viewport = session.filmstrip
        GeometryReader { proxy in
            let captures = tab.previewFrames
            let positions = tab.previewPosition
            let currentID = tab.previewFocus
            let lease = tab.lease
            let cross = position.crossAxisExtent(of: proxy.size)
            let frames = FilmstripFrames(tab)
            let geometry = geometryCache.geometry(
                frames: frames, cross: cross, position: position, revision: measuredRevision
            ) { index in
                geometryCache.aspect(for: source(captures[index]))
            }
            let padding = Self.endPadding(
                geometry: geometry, count: captures.count, viewport: proxy.size, position: position)
            let layout = FilmstripViewport.Layout(
                frames: frames, size: proxy.size, position: position, revision: measuredRevision,
                leading: padding.leading, geometry: geometry)
            let window = FilmstripWindow(geometry: geometry, viewport: layout.contentRect(at: viewport.origin),
                                         count: captures.count)
            let active = isVisible && !isResizing && workspace.previewPresentation.isActive
            let repeating = session.isRepeatingFit
            let visibleCaptures = window.visible.map { captures[$0] }
            let bucket = min(
                MediaPipeline.maximumGridThumbnailPixelSize,
                max(128, Int(ceil(max(1, cross - 2 * OriginalAspectGeometry.inset) * displayScale / 64)) * 64))
            ScrollView(position.scrollsHorizontally ? .horizontal : .vertical) {
                ZStack(alignment: .topLeading) {
                    ForEach(captures[window.mounted]) { capture in
                        if let index = positions[capture.id], let rect = geometry.frame(at: index) {
                            PreviewFilmstripTile(
                                workspace: workspace, tab: tab, capture: capture, lease: lease, mode: mode,
                                pixels: renditionPixels ?? bucket,
                                priority: active ? window.priority(at: index, repeating: repeating) : nil,
                                repeating: repeating,
                                current: currentID == capture.id, width: rect.width,
                                choose: { opensReference, modifiers in
                                    // Inspect immediately, but keep the off-center tile under
                                    // the pointer so a second click hits the same filename.
                                    if tab.previewFocus != capture.id { viewport.clickedID = capture.id }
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
                    // Draw once above the thumbnails, independently of image loading and tile reuse.
                    if let currentID, let index = positions[currentID], window.mounted.contains(index),
                       let rect = geometry.frame(at: index) {
                        FilmstripFocusIndicator()
                            .frame(width: rect.width, height: max(0, rect.height - OriginalAspectGeometry.filmstripNameHeight))
                            .offset(x: rect.minX, y: rect.minY)
                    }
                }
                .frame(
                    width: geometry.contentSize.width, height: geometry.contentSize.height,
                    alignment: .topLeading
                )
                .padding(position.scrollsHorizontally ? .leading : .top, padding.leading)
                .padding(position.scrollsHorizontally ? .trailing : .bottom, padding.trailing)
            }
            .scrollPosition($viewport.scroll)
            .onScrollGeometryChange(for: CGRect.self) {
                $0.visibleRect
            } action: { _, rect in
                if viewport.scroll.isPositionedByUser {
                    viewport.userScrolled(to: rect.origin, in: tab)
                }
            }
            .focusable()
            .focused(focus, equals: .filmstrip)
            .modifier(PreviewFilmstripFocus { focus.wrappedValue = .filmstrip })
            .focusEffectDisabled()
            .overlay {
                if focus.wrappedValue == .filmstrip {
                    Rectangle().strokeBorder(.primary.opacity(0.48), lineWidth: 1)
                        .reviewWindowControl().allowsHitTesting(false)
                }
            }
            .accessibilityLabel("Preview filmstrip")
            .onChange(of: isVisible && !isResizing ? layout : nil, initial: true) { _, current in
                viewport.update(current, in: tab)
            }
            .onChange(of: focus.wrappedValue) { _, focused in
                if focused == .filmstrip { viewport.follow(tab, force: true) }
            }
            .onChange(of: currentID) { _, _ in viewport.follow(tab) }
            .task(id: viewport.clickedID) {
                guard let id = viewport.clickedID else { return }
                do { try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval)) }
                catch { return }
                viewport.finishClick(id, in: tab)
            }
            .task(id: ThumbnailExtent(pixels: bucket, resizing: isResizing, visible: isVisible)) {
                guard isVisible, !isResizing else { return }
                if renditionPixels != nil {
                    do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                }
                renditionPixels = bucket
            }
            .onChange(of: isVisible ? visibleCaptures.map(\.id) : [], initial: true) { _, ids in
                guard workspace.activeTab === tab else { return }
                session.filmstripVisibleIDs = ids
            }
            .task(id: VisibleMarks(captures: visibleCaptures, lease: ObjectIdentifier(lease), active: active)) {
                guard active else { return }
                do { try await Task.sleep(for: .milliseconds(160)) } catch { return }
                guard workspace.activeTab === tab, tab.lease === lease else { return }
                await workspace.loadViewportReviewMarks(visibleCaptures, in: tab)
            }
        }
        .background { ReviewSheetBackground(preview: true) }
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
        reviewSource(capture, pairedJPEG: workspace.preferences.preferPairedJPEG)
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

/// The folder and Survey can have the same count and generation in different orders.
/// Use the same identity for cached geometry, scrolling and keyboard navigation.
struct FilmstripFrames: Equatable {
    let tabID: UUID
    let leaseID: ObjectIdentifier
    let survey: Bool
    let generation: Int
    let count: Int

    @MainActor init(_ tab: ReviewTab) {
        tabID = tab.id
        leaseID = ObjectIdentifier(tab.lease)
        survey = tab.mode == .survey
        generation = survey ? tab.survey.layoutGeneration : tab.layoutGeneration
        count = tab.previewFrames.count
    }
}

/// The window's scroll position advances in the same transaction as the photo.
/// Pointer scrolling owns the leading edge until the next navigation.
@MainActor @Observable
final class FilmstripViewport {
    struct Layout: Equatable {
        let frames: FilmstripFrames
        let size: CGSize
        let position: FilmstripPosition
        let revision: Int
        let leading: CGFloat
        let geometry: OriginalAspectGeometry

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.frames == rhs.frames && lhs.position == rhs.position && lhs.size == rhs.size
                && lhs.revision == rhs.revision && lhs.leading == rhs.leading
        }

        func contentRect(at origin: CGPoint) -> CGRect {
            CGRect(origin: origin, size: size).offsetBy(
                dx: position.scrollsHorizontally ? -leading : 0,
                dy: position.scrollsHorizontally ? 0 : -leading)
        }
    }

    var scroll = ScrollPosition(point: .zero)
    private(set) var origin = CGPoint.zero
    var clickedID: String?
    @ObservationIgnored private var layout: Layout?
    @ObservationIgnored private var focusedID: String?
    @ObservationIgnored private var anchor: (id: String, offset: CGFloat)?

    func update(_ next: Layout?, in tab: ReviewTab) {
        if let layout, let next, layout.position != next.position || layout.frames.survey != next.frames.survey
            || layout.frames.tabID != next.frames.tabID || layout.frames.leaseID != next.frames.leaseID {
            anchor = nil
            clickedID = nil
        }
        layout = next
        guard let next else {
            clickedID = nil
            return
        }
        if let anchor, focusedID == tab.previewFocus, let index = tab.previewPosition[anchor.id],
           let frame = next.geometry.frame(at: index) {
            move(to: next.position.scrollsHorizontally
                ? CGPoint(x: frame.minX + next.leading - anchor.offset, y: 0)
                : CGPoint(x: 0, y: frame.minY + next.leading - anchor.offset))
        } else {
            follow(tab, force: true)
        }
    }

    func follow(_ tab: ReviewTab, force: Bool = false) {
        guard let layout, layout.frames == FilmstripFrames(tab),
              let id = tab.previewFocus, force || id != focusedID,
              let index = tab.previewPosition[id], let rect = layout.geometry.frame(at: index) else { return }
        focusedID = id
        anchor = nil
        guard id != clickedID else { return }
        clickedID = nil
        move(to: PreviewFilmstrip.centeredPoint(for: rect, viewport: layout.size, position: layout.position,
                                               leadingPadding: layout.leading))
    }

    func finishClick(_ id: String, in tab: ReviewTab) {
        guard clickedID == id else { return }
        clickedID = nil
        if anchor == nil && tab.previewFocus == id { follow(tab, force: true) }
    }

    func userScrolled(to point: CGPoint, in tab: ReviewTab) {
        guard let layout, layout.frames == FilmstripFrames(tab) else { return }
        origin = point
        let rect = layout.contentRect(at: point)
        guard let index = layout.geometry.items(in: rect).first, tab.previewFrames.indices.contains(index),
              let frame = layout.geometry.frame(at: index) else { return }
        anchor = (tab.previewFrames[index].id, layout.position.scrollsHorizontally
            ? frame.minX - rect.minX : frame.minY - rect.minY)
    }

    private func move(to point: CGPoint) {
        guard origin != point else { return }
        origin = point
        scroll.scrollTo(point: point)
    }
}

/// Only the two immediate neighbors need a head start as the strip moves.
struct FilmstripWindow {
    let visible: [Int]
    let mounted: Range<Int>

    init(geometry: OriginalAspectGeometry, viewport: CGRect, count: Int) {
        visible = geometry.items(in: viewport)
        if let first = visible.first, let last = visible.last {
            mounted = max(0, first - 1)..<min(count, last + 2)
        } else {
            mounted = 0..<0
        }
    }

    func priority(at index: Int, repeating: Bool = false) -> ReviewImagePriority? {
        guard mounted.contains(index) else { return nil }
        if visible.contains(index) { return .visible }
        return repeating ? nil : .prefetch
    }
}

@MainActor
final class FilmstripGeometryCache {
    private struct Key: Equatable {
        let frames: FilmstripFrames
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
        frames: FilmstripFrames, cross: CGFloat, position: FilmstripPosition, revision: Int,
        aspect: (Int) -> CGFloat?
    ) -> OriginalAspectGeometry {
        let next = Key(frames: frames, cross: cross, position: position, revision: revision)
        if key != next {
            value = OriginalAspectGeometry(
                itemCount: frames.count, viewportExtent: cross, preferredWidth: 106,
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
    let priority: ReviewImagePriority?
    let repeating: Bool
    let current: Bool
    let width: CGFloat
    @Environment(\.reviewWindowContrast) private var windowContrast
    let choose: (Bool, NSEvent.ModifierFlags) -> Void
    let aspect: (CGFloat) -> Void
    #if SWIFT_PACKAGE
    @Environment(\.filmstripImages) private var filmstripImages
    #endif
    @State private var rendition: (request: ReviewImageRequest, image: ReviewImage)?
    @State private var interim: (request: ReviewImageRequest, lease: ObjectIdentifier, pixels: CGImage)?
    @State private var failedRequest: ReviewImageRequest?
    @State private var renameSession: RenameSession?
    @State private var pointer: FilmstripPointerSelection?

    private struct RenameSession {
        let originalFilename: String
        let capture: PhotoCapture
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.workspace === rhs.workspace && lhs.tab === rhs.tab && lhs.capture == rhs.capture && lhs.lease === rhs.lease
            && lhs.pixels == rhs.pixels && lhs.priority == rhs.priority && lhs.current == rhs.current
            && lhs.mode == rhs.mode && lhs.repeating == rhs.repeating && lhs.width == rhs.width
    }

    var body: some View {
        let request = reviewRequest(
            capture, representation: .thumbnail, pixels: pixels,
            pairedJPEG: workspace.preferences.preferPairedJPEG)
        let cached = workspace.media.peekCachedGridThumbnail(for: request)
        let retained = rendition.flatMap {
            $0.request.hasSameSource(as: request) ? $0.image : nil
        }
        let image = cached ?? retained ?? workspace.media.peekCachedThumbnail(for: request)
        // A cached thumbnail from this revision is sufficient until the arrow is released.
        let loadPriority = repeating && image != nil ? nil : priority
        let entry = workspace.marksStore.entry(for: capture.id)
        VStack(spacing: 0) {
            // Temporary pixels change neither the strip geometry nor the drag image.
            let borrowed = interim?.request == request && interim?.lease == ObjectIdentifier(lease) ? interim?.pixels : nil
            let photo = ReviewFittedPhoto(image: image?.image ?? borrowed, filmstrip: true)
            photo
                .overlay(alignment: .topTrailing) { FilmstripMarks(entry: entry, width: width).padding(6) }
                #if SWIFT_PACKAGE
                .onChange(of: photo.image.map(ObjectIdentifier.init), initial: true) { _, _ in
                    filmstripImages?.record(capture.id, photo.image)
                }
                #endif
            filename.frame(height: OriginalAspectGeometry.filmstripNameHeight)
        }
        .contentShape(Rectangle())
        .background {
            if renameSession == nil {
                FilmstripPhotoHover {
                    workspace.photoToolTip(for: capture, in: tab, thumbnailUnavailable: image == nil && failedRequest == request)
                }
                .accessibilityHidden(true)
            }
        }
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
        .onDisappear { pointer?.cancel(); pointer = nil; interim = nil }
        .modifier(PreviewOutgoingDrag(workspace: workspace, capture: capture, enabled: renameSession == nil, image: image?.image))
        .contextMenu {
            if workspace.activeTab === tab, !workspace.hasReviewModal {
                PhotoContextMenu(actions: PhotoContextActions(workspace: workspace, tab: tab, capture: capture, filmstrip: true))
            }
        }
        // Keep a single photo button until the inline editor needs its own focus.
        .accessibilityElement(children: renameSession == nil ? .ignore : .contain)
        .accessibilityLabel(workspace.displayFilename(for: capture))
        .accessibilityValue(entry.accessibilityValue(selected: nil))
        .accessibilityHint(current ? "Current photo" : "")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { choose(false, []) }
        .onChange(of: image.map { CGSize(width: $0.pixelWidth, height: $0.pixelHeight) }, initial: true) { _, size in
            if let size { aspect(size.width / max(1, size.height)) }
        }
        .onChange(of: current) { _, focused in
            guard focused, image == nil, interim == nil, loadPriority == .visible || loadPriority == .preview,
                  let borrowed = workspace.media.peekFocusedThumbnail(for: request) else { return }
            interim = (request, ObjectIdentifier(lease), borrowed.image)
        }
        .task(id: ThumbnailWork(request: request, lease: ObjectIdentifier(lease), priority: loadPriority)) {
            interim = nil
            guard let priority = loadPriority else { return }
            defer { withExtendedLifetime(lease) {} }
            let value =
                if let cached { cached } else {
                    try? await workspace.media.displayImage(
                        for: request, priority: priority, canBorrowFit: { tab.previewFocus == capture.id }
                    ) { early in
                        guard image == nil, interim == nil, tab.lease === lease, tab.byID[capture.id]?.imageIdentity == capture.imageIdentity
                        else { return }
                        interim = (request, ObjectIdentifier(lease), early.image)
                    }
                }
            guard !Task.isCancelled, tab.lease === lease, tab.byID[capture.id]?.imageIdentity == capture.imageIdentity else { return }
            guard let value else { failedRequest = request; return }
            failedRequest = nil
            rendition = (request, value)
            interim = nil
        }
    }

    private struct ThumbnailWork: Equatable {
        let request: ReviewImageRequest
        let lease: ObjectIdentifier
        let priority: ReviewImagePriority?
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
            .background { ReviewBarBackground() }
        } else {
            let name = workspace.displayFilename(for: capture)
            let font = NSFont.systemFont(ofSize: 11, weight: current ? .semibold : .regular)
            let label = PhotoTileFilename.label(name, keepExtension: tab.keepsExtensionInTileLabel(for: name)) {
                ($0 as NSString).size(withAttributes: [.font: font]).width <= width - 4
            }
            Text(verbatim: label.text)
                .font(Font(font)).lineLimit(1)
                .truncationMode(label.lineBreakMode == .byTruncatingHead ? .head :
                                label.lineBreakMode == .byTruncatingTail ? .tail : .middle)
                .foregroundStyle(.primary)
                .opacity(windowContrast.controls * (current ? 1 : 0.78))
                .padding(.horizontal, 2)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    guard workspace.canRenamePreviewPhoto(capture, in: tab) else { return }
                    choose(false, [])
                    renameSession = RenameSession(originalFilename: workspace.displayFilename(for: capture), capture: capture)
                }
        }
    }
}

struct FilmstripMarks: View {
    let entry: ReviewMarksEntry
    let width: CGFloat
    @Environment(\.reviewWindowContrast) private var windowContrast

    var body: some View {
        let rating = entry.displayedRating ?? 0
        let color = LocalLabel.swatchColor(for: entry.displayedLabel)
        if entry.displayedTag || color != nil || rating != 0 {
            // A narrow portrait can have only 32 points between the corners.
            let compact = width < 68
            let tagSize: CGFloat = compact ? 8 : 11
            let swatchSize: CGFloat = compact ? 6 : 8
            HStack(spacing: compact ? 1 : 3) {
                if entry.displayedTag {
                    Image(systemName: "tag.fill").resizable().scaledToFit().frame(width: tagSize, height: tagSize)
                }
                if let color {
                    Circle().fill(Color(nsColor: color))
                        .overlay { Circle().strokeBorder(.white.opacity(0.72), lineWidth: 0.75) }
                        .frame(width: swatchSize, height: swatchSize)
                }
                if rating < 0 { Text("×") }
                if rating > 0 {
                    ViewThatFits(in: .horizontal) {
                        Text(String(repeating: "★", count: min(5, rating))).fixedSize()
                        Text("\(rating)★").lineLimit(1).minimumScaleFactor(0.75)
                    }
                }
            }
            .font(.system(size: compact ? 9 : 10, weight: .semibold))
            .foregroundStyle(.white)
            .opacity(windowContrast.controls)
            .padding(.horizontal, compact ? 1 : 4).padding(.vertical, 2)
            .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 3))
        }
    }
}

struct FilmstripFocusIndicator: View {
    @Environment(\.reviewWindowContrast) private var windowContrast
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let width: CGFloat = contrast == .increased ? 4 : 3
        ZStack {
            FilmstripCorners().stroke(.black.opacity(0.85), style: StrokeStyle(lineWidth: width + 2, lineCap: .round))
            FilmstripCorners().stroke(.white, style: StrokeStyle(lineWidth: width, lineCap: .round))
        }
        .opacity(windowContrast.indicators)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct FilmstripCorners: Shape {
    func path(in rect: CGRect) -> Path {
        let bounds = rect.insetBy(dx: 3, dy: 3)
        guard !bounds.isEmpty else { return Path() }
        let shortSide = min(bounds.width, bounds.height)
        let arm = min(shortSide / 4, max(15, shortSide * 0.18), 22)
        return Path(ContactSheetMounts.cornerPath(in: bounds, arm: arm))
    }
}
