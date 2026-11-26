import AppKit
import FrameReviewCore
import SwiftUI

@MainActor
func reviewRequest(
    _ capture: PhotoCapture,
    representation: ReviewImageRepresentation,
    pixels: Int,
    pairedJPEG: Bool
) -> ReviewImageRequest {
    let file = reviewSource(capture, pairedJPEG: pairedJPEG && representation != .detail)
    return ReviewImageRequest(
        url: file.url, revision: file.revision, isRAW: file.kind == .raw,
        representation: representation, maximumPixelSize: pixels
    )
}

private func reviewSource(_ capture: PhotoCapture, pairedJPEG: Bool) -> PhotoFile {
    pairedJPEG ? capture.raster ?? capture.primary : capture.primary
}

struct ReviewGrid: NSViewControllerRepresentable {
    let workspace: Workspace
    let tab: ReviewTab
    let lease: FolderLease
    let filmstrip: Bool
    let surfaceMode: ReviewMode
    // Value inputs keep SwiftUI updates tied to changes in the model AppKit reads.
    let layout: Int
    let selected: Set<String>
    let focus: String?
    let marks: [String: LocalMark]
    let ratings: [String: Int]
    let labels: [String: String]
    let thumbnailSize: Double
    let preferPairedJPEG: Bool

    func makeNSViewController(context: Context) -> GridController {
        GridController(workspace: workspace, tab: tab, filmstrip: filmstrip, surfaceMode: surfaceMode)
    }

    func updateNSViewController(_ controller: GridController, context: Context) {
        controller.surfaceMode = surfaceMode
        controller.lease = lease
        controller.update(generation: layout, size: thumbnailSize)
    }

    static func dismantleNSViewController(_ controller: GridController, coordinator: ()) {
        controller.cancelPrefetch()
    }
}

struct ContactSheetThumbnailPinch {
    private var width: Double

    init(width: Double) {
        self.width = width
    }

    mutating func resize(by magnification: Double, displayedWidth: Double) -> Double? {
        guard magnification.isFinite, magnification != 0 else { return nil }
        let range = ReviewPreferences.thumbnailSizeRange
        let step = ReviewPreferences.thumbnailSizeStep
        // Retain fractional changes between the slider's size detents.
        width = min(max(width * (1 + magnification), range.lowerBound), range.upperBound)
        if width == range.lowerBound || width == range.upperBound {
            return width == displayedWidth ? nil : width
        }
        guard abs(width - displayedWidth) >= step / 2 else { return nil }
        let steps = ((width - range.lowerBound) / step).rounded()
        let snapped = min(range.upperBound, range.lowerBound + steps * step)
        return snapped == displayedWidth ? nil : snapped
    }
}

struct ArrangementDropTarget: Equatable {
    let boundary: Int
    let indicator: CGRect

    init?(point: CGPoint, tiles: [(index: Int, frame: CGRect)]) {
        let tile = tiles.min { lhs, rhs in
            let leftY = Self.distance(point.y, minimum: lhs.frame.minY, maximum: lhs.frame.maxY)
            let rightY = Self.distance(point.y, minimum: rhs.frame.minY, maximum: rhs.frame.maxY)
            if leftY != rightY { return leftY < rightY }
            let leftX = Self.distance(point.x, minimum: lhs.frame.minX, maximum: lhs.frame.maxX)
            let rightX = Self.distance(point.x, minimum: rhs.frame.minX, maximum: rhs.frame.maxX)
            return leftX == rightX ? lhs.index < rhs.index : leftX < rightX
        }
        guard let tile, !tile.frame.isEmpty else { return nil }
        let before = point.x < tile.frame.midX
        boundary = tile.index + (before ? 0 : 1)
        let halfGap = OriginalAspectGeometry.spacing / 2
        let center = before ? tile.frame.minX - halfGap : tile.frame.maxX + halfGap
        indicator = CGRect(x: center - 1.5, y: tile.frame.minY + 4, width: 3, height: max(1, tile.frame.height - 8))
    }

    private static func distance(_ value: CGFloat, minimum: CGFloat, maximum: CGFloat) -> CGFloat {
        max(0, minimum - value, value - maximum)
    }
}

@MainActor
private final class GridScrollView: NSScrollView {
    weak var owner: GridController?

    override func magnify(with event: NSEvent) {
        if owner?.handleThumbnailPinch(event) != true { super.magnify(with: event) }
    }
}

@MainActor
final class GridSurface: NSCollectionView {
    private struct ArrangementPress {
        let id: String
        let location: NSPoint
        let generation: Int
        let lease: FolderLease
        let deferredSelection: Bool
    }

    private static let arrangementType = NSPasteboard.PasteboardType("com.degner.framereview.arrangement")
    private var arrangementPress: ArrangementPress?
    private var arrangementDrag: (press: ArrangementPress, ids: Set<String>)?
    private var arrangementIndicator: ArrangementInsertionIndicator?
    weak var owner: GridController?
    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            arrangementPress = nil
            showArrangementIndicator(nil)
        }
        owner?.contactSheetWindowDidChange(to: window)
    }

    func registerArrangementDrops() {
        registerForDraggedTypes([Self.arrangementType])
    }

    static func find(in view: NSView?, for tab: ReviewTab, filmstrip: Bool = false) -> GridSurface? {
        guard let view else { return nil }
        if let grid = view as? GridSurface, grid.owner?.tab === tab, grid.owner?.filmstrip == filmstrip {
            return grid
        }
        return view.subviews.lazy.compactMap { find(in: $0, for: tab, filmstrip: filmstrip) }.first
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        arrangementPress = nil
        guard let owner, !owner.workspace.hasReviewModal else { return }
        let location = convert(event.locationInWindow, from: nil)
        guard let index = indexPathForItem(at: location) else {
            owner.workspace.clearSelection(surfaceMode: owner.surfaceMode)
            return
        }
        let modifiers: NSEvent.ModifierFlags = [.command, .control, .option, .shift]
        if event.clickCount == 1, event.modifierFlags.intersection(modifiers).isEmpty,
           let id = owner.arrangementItem(at: index) {
            let selected = owner.tab.selection
            let deferSelection = selected.count > 1 && selected.contains(id)
            if !deferSelection { owner.choose(at: index, modifiers: event.modifierFlags) }
            arrangementPress = ArrangementPress(id: id, location: event.locationInWindow,
                                                generation: owner.tab.layoutGeneration, lease: owner.tab.lease,
                                                deferredSelection: deferSelection)
            return
        }
        owner.choose(at: index, modifiers: event.modifierFlags)
        if event.clickCount == 2 { owner.workspace.openPreview() }
    }

    override func mouseUp(with event: NSEvent) {
        guard let press = arrangementPress else { super.mouseUp(with: event); return }
        arrangementPress = nil
        if press.deferredSelection, let owner, arrangementIsCurrent(press, owner: owner) {
            owner.workspace.select(press.id, surfaceMode: owner.surfaceMode)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let press = arrangementPress else { super.mouseDragged(with: event); return }
        let point = event.locationInWindow
        guard hypot(point.x - press.location.x, point.y - press.location.y) >= 4 else { return }
        arrangementPress = nil
        guard let owner, arrangementIsCurrent(press, owner: owner),
              let index = owner.tab.position[press.id] else { return }
        let selected = owner.tab.selection
        let moved: Set<String> = selected.contains(press.id)
            ? selected.filter { owner.tab.position[$0] != nil } : [press.id]
        let destination = NSPasteboardItem()
        destination.setString("Move", forType: Self.arrangementType)
        let item = NSDraggingItem(pasteboardWriter: destination)
        let cursor = convert(point, from: nil)
        let image = (self.item(at: IndexPath(item: index, section: 0)) as? PhotoTile)?.arrangementDragImage()
            ?? NSImage(systemSymbolName: "photo.on.rectangle", accessibilityDescription: nil)
        let naturalSize = image?.size ?? CGSize(width: 46, height: 34)
        let scale = min(1, 110 / max(1, naturalSize.width, naturalSize.height))
        let size = CGSize(width: naturalSize.width * scale, height: naturalSize.height * scale)
        let frame = CGRect(x: cursor.x - size.width / 2, y: cursor.y - size.height / 2,
                           width: size.width, height: size.height)
        item.setDraggingFrame(frame, contents: image)
        arrangementDrag = (press, moved)
        _ = beginDraggingSession(with: [item], event: event, source: self)
    }

    override func draggingSession(_ session: NSDraggingSession,
                                  sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        guard arrangementDrag != nil else { return super.draggingSession(session, sourceOperationMaskFor: context) }
        return context == .withinApplication ? .move : []
    }

    override func ignoreModifierKeys(for session: NSDraggingSession) -> Bool {
        arrangementDrag != nil || super.ignoreModifierKeys(for: session)
    }

    override func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        guard arrangementDrag != nil else { super.draggingSession(session, endedAt: screenPoint, operation: operation); return }
        arrangementDrag = nil
        showArrangementIndicator(nil)
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard Self.isArrangementDrag(sender) else { return super.draggingEntered(sender) }
        return updateArrangementDrop(sender, scroll: false)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard Self.isArrangementDrag(sender) else { return super.draggingUpdated(sender) }
        return updateArrangementDrop(sender, scroll: true)
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        if arrangementDrag != nil || sender.map(Self.isArrangementDrag) == true {
            showArrangementIndicator(nil)
        } else {
            super.draggingExited(sender)
        }
    }

    override func wantsPeriodicDraggingUpdates() -> Bool {
        arrangementDrag != nil || super.wantsPeriodicDraggingUpdates()
    }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard Self.isArrangementDrag(sender) else { return super.prepareForDragOperation(sender) }
        return arrangementDrop(sender, scroll: false) != nil
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard Self.isArrangementDrag(sender) else { return super.performDragOperation(sender) }
        defer { showArrangementIndicator(nil) }
        guard let owner, let drag = arrangementDrag, let target = arrangementDrop(sender, scroll: false) else { return false }
        return owner.workspace.moveArrangement(drag.ids, to: target.boundary, in: owner.tab)
    }

    fileprivate func showArrangementIndicator(_ frame: CGRect?) {
        guard let frame else {
            arrangementIndicator?.isHidden = true
            return
        }
        let indicator = arrangementIndicator ?? ArrangementInsertionIndicator()
        if arrangementIndicator == nil {
            arrangementIndicator = indicator
            addSubview(indicator, positioned: .above, relativeTo: nil)
        }
        indicator.frame = frame
        indicator.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        indicator.isHidden = false
    }

    private static func isArrangementDrag(_ sender: any NSDraggingInfo) -> Bool {
        sender.draggingPasteboard.availableType(from: [arrangementType]) != nil
    }

    private func arrangementIsCurrent(_ press: ArrangementPress, owner: GridController) -> Bool {
        owner.canReorderArrangement && owner.tab.lease === press.lease &&
            owner.tab.layoutGeneration == press.generation
    }

    private func arrangementDrop(_ sender: any NSDraggingInfo, scroll: Bool) -> ArrangementDropTarget? {
        guard sender.draggingSource as? GridSurface === self, let owner, let drag = arrangementDrag,
              arrangementIsCurrent(drag.press, owner: owner) else { return nil }
        if scroll { owner.scrollArrangement(toward: convert(sender.draggingLocation, from: nil)) }
        return owner.arrangementTarget(at: convert(sender.draggingLocation, from: nil))
    }

    private func updateArrangementDrop(_ sender: any NSDraggingInfo, scroll: Bool) -> NSDragOperation {
        let target = arrangementDrop(sender, scroll: scroll)
        showArrangementIndicator(target?.indicator)
        return target == nil ? [] : .move
    }

    override func keyDown(with event: NSEvent) {
        if let owner, !owner.filmstrip,
           owner.workspace.activeID == owner.tab.id,
           owner.workspace.handleKey(event, verticalGridStep: owner.verticalStep(for: event), surfaceMode: owner.surfaceMode) {
            return
        }
        super.keyDown(with: event)
    }

    override func selectAll(_ sender: Any?) {
        guard let owner, !owner.filmstrip,
              owner.workspace.activeID == owner.tab.id else {
            super.selectAll(sender)
            return
        }
        guard !owner.workspace.hasReviewModal else { return }
        owner.workspace.selectAll()
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        guard let index = indexPathForItem(at: point) else { return nil }
        return owner?.contextMenu(at: index)
    }
}

@MainActor
private final class ArrangementInsertionIndicator: NSView {
    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 1.5
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

@MainActor
final class GridController: NSViewController, NSCollectionViewDelegate, NSCollectionViewPrefetching {
    private struct ThumbnailRendition: Equatable {
        let pixels: Int
        let pairedJPEG: Bool
        let lease: ObjectIdentifier
    }

    private struct ThumbnailAspect {
        let file: PhotoFile
        let ratio: CGFloat
    }

    private struct ThumbnailResizeAnchor {
        let id: String
        let verticalFraction: CGFloat
        let viewportOffset: CGFloat
    }

    let workspace: Workspace
    let tab: ReviewTab
    let filmstrip: Bool
    var surfaceMode: ReviewMode
    var lease: FolderLease

    private let sheet = GridSurface()
    private let scroll = GridScrollView()
    private let layout: OriginalAspectLayout
    private var data: NSCollectionViewDiffableDataSource<Int, String>!
    private var layoutOrder: [String] = []
    private var aspects: [String: ThumbnailAspect] = [:]
    private var aspectUpdate: Task<Void, Never>?
    private var prefetch: [String: Task<Void, Never>] = [:]
    private var prefetchRendition: ThumbnailRendition?
    private var viewportRatingBatch: Task<Void, Never>?
    private var layoutGeneration = -1
    private var pendingLayoutSnapshot: Int?
    private var previousFocus: String?
    private var pendingFocusReveal: String?
    private var scheduledFocusReveal = false
    private var currentSize: Double = 174
    private var thumbnailPinch: (scale: ContactSheetThumbnailPinch, anchor: ThumbnailResizeAnchor?)?
    private var pendingPinchResize: (width: Double, anchor: ThumbnailResizeAnchor)?
    private var firstDisplay = true
    private var displayedThumbnail = false
    private weak var observedContactSheetWindow: NSWindow?
    private var contactSheetAllowsThumbnailWork = false
    private let itemName = NSUserInterfaceItemIdentifier("FrameReviewPhotoTile")

    private var allowsThumbnailWork: Bool {
        filmstrip || (contactSheetAllowsThumbnailWork &&
            observedContactSheetWindow?.isVisible == true &&
            observedContactSheetWindow?.isMiniaturized == false)
    }

    init(workspace: Workspace, tab: ReviewTab, filmstrip: Bool, surfaceMode: ReviewMode = .grid) {
        self.workspace = workspace
        self.tab = tab
        self.filmstrip = filmstrip
        self.surfaceMode = surfaceMode
        layout = OriginalAspectLayout(filmstrip: filmstrip)
        lease = tab.lease
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        scroll.owner = self
        scroll.documentView = sheet
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = !filmstrip
        scroll.hasHorizontalScroller = filmstrip
        scroll.autohidesScrollers = true
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentView.postsBoundsChangedNotifications = true
        scroll.contentView.postsFrameChangedNotifications = true
        let notifications = NotificationCenter.default
        notifications.addObserver(
            self, selector: #selector(viewportDidChange), name: NSView.boundsDidChangeNotification,
            object: scroll.contentView
        )
        notifications.addObserver(
            self, selector: #selector(viewportDidChange), name: NSView.frameDidChangeNotification,
            object: scroll.contentView
        )
        sheet.owner = self
        sheet.isSelectable = true
        sheet.allowsMultipleSelection = true
        sheet.backgroundColors = [.clear]
        sheet.delegate = self
        sheet.prefetchDataSource = self
        sheet.collectionViewLayout = layout
        sheet.register(PhotoTile.self, forItemWithIdentifier: itemName)
        if !filmstrip { sheet.registerArrangementDrops() }
        sheet.setAccessibilityLabel(filmstrip ? "Preview filmstrip" : "Photo review grid")
        layout.aspectRatioAtIndex = { [weak self] index in
            guard let self, !aspects.isEmpty, layoutOrder.indices.contains(index) else { return nil }
            return aspects[layoutOrder[index]]?.ratio
        }
        data = NSCollectionViewDiffableDataSource<Int, String>(collectionView: sheet) { [weak self] view, index, id in
            guard let self, let capture = tab.byID[id],
                  let item = view.makeItem(withIdentifier: self.itemName, for: index) as? PhotoTile else { return nil }
            self.configure(item, with: capture)
            return item
        }
        view = scroll
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        refreshContactSheetVisibility()
        if !filmstrip && firstDisplay {
            firstDisplay = false
            if let window = view.window, !(window.firstResponder is NSTextView), !(window.firstResponder is NSControl) {
                window.makeFirstResponder(sheet)
            }
        }
        revealPendingFocus()
        scheduleViewportRatings()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        layout.updateViewportSize(scroll.contentSize)
        revealPendingFocus()
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        sheet.showArrangementIndicator(nil)
        resetThumbnailPinch()
        cancelViewportRatings()
    }

    func contactSheetWindowDidChange(to window: NSWindow?) {
        guard !filmstrip, observedContactSheetWindow !== window else { return }
        let notifications = NotificationCenter.default
        if let previousWindow = observedContactSheetWindow {
            notifications.removeObserver(self, name: nil, object: previousWindow)
        }
        observedContactSheetWindow = window
        if let window {
            for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didBecomeKeyNotification,
                         NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification] {
                notifications.addObserver(self, selector: #selector(contactSheetVisibilityChanged),
                                          name: name, object: window)
            }
            notifications.addObserver(self, selector: #selector(contactSheetWillClose),
                                      name: NSWindow.willCloseNotification, object: window)
        }
        refreshContactSheetVisibility()
    }

    @objc private func contactSheetVisibilityChanged(_ notification: Notification) {
        refreshContactSheetVisibility()
    }

    @objc private func contactSheetWillClose(_ notification: Notification) {
        setContactSheetThumbnailWorkAllowed(false)
    }

    private func refreshContactSheetVisibility() {
        guard !filmstrip else { return }
        // Occlusion changes also signal ordering changes. An open covered window still needs its grid.
        let visible = observedContactSheetWindow?.isVisible == true &&
            observedContactSheetWindow?.isMiniaturized == false
        setContactSheetThumbnailWorkAllowed(visible)
    }

    private func setContactSheetThumbnailWorkAllowed(_ allowed: Bool) {
        guard contactSheetAllowsThumbnailWork != allowed else { return }
        contactSheetAllowsThumbnailWork = allowed
        if allowed {
            scheduledFocusReveal = false
            lease = tab.lease
            layout.invalidateGeometry()
            update(generation: tab.layoutGeneration, size: workspace.preferences.thumbnailSize)
            scheduleViewportRatings()
        } else {
            resetThumbnailPinch()
            cancelPrefetch()
            for case let tile as PhotoTile in sheet.visibleItems() { tile.cancelVisible() }
        }
    }

    func update(generation: Int, size: Double) {
        loadViewIfNeeded()
        // A hidden Contact Sheet can resume from the current tab without applying intermediate snapshots.
        guard allowsThumbnailWork else { return }
        #if FRAME_REVIEW_PROFILE_PREVIEW
        let updateStarted = DispatchTime.now().uptimeNanoseconds
        let profileSurface = filmstrip ? "filmstrip" : "grid"
        let profileIndex = tab.focus.flatMap { tab.position[$0] } ?? -1
        defer {
            ReviewLatencyProfile.record(
                "\(profileSurface)_update", index: profileIndex,
                duration: DispatchTime.now().uptimeNanoseconds - updateStarted, count: tab.visible.count
            )
        }
        #endif
        let focus = tab.focus
        if focus != previousFocus {
            previousFocus = focus
            pendingFocusReveal = focus
            scheduledFocusReveal = false
        }
        let changedSize = currentSize != size
        let changedItems = generation != layoutGeneration
        currentSize = size
        let rendition = thumbnailRendition()
        if !aspects.isEmpty, changedItems || prefetchRendition?.pairedJPEG != rendition.pairedJPEG {
            let previousCount = aspects.count
            aspects = aspects.filter { id, aspect in
                guard let capture = tab.byID[id] else { return false }
                return aspect.file == reviewSource(capture, pairedJPEG: rendition.pairedJPEG)
            }
            if aspects.count != previousCount { layout.invalidateGeometry() }
        }
        reconcileImagePrefetch(for: rendition)
        let resizeAnchor = pendingPinchResize?.width == size ? pendingPinchResize?.anchor : nil
        if pendingPinchResize != nil, size == workspace.preferences.thumbnailSize { pendingPinchResize = nil }
        if changedSize {
            layout.preferredWidth = size
            if let resizeAnchor, !changedItems, pendingFocusReveal == nil { restoreThumbnailAnchor(resizeAnchor) }
        }
        if changedItems {
            #if FRAME_REVIEW_PROFILE_PREVIEW
            let snapshotStarted = DispatchTime.now().uptimeNanoseconds
            var appliedSnapshot = false
            defer {
                ReviewLatencyProfile.record(
                    "\(profileSurface)_snapshot", index: profileIndex, key: appliedSnapshot ? 1 : 0,
                    duration: DispatchTime.now().uptimeNanoseconds - snapshotStarted, count: tab.visible.count
                )
            }
            #endif
            cancelImagePrefetch()
            sheet.showArrangementIndicator(nil)
            layoutGeneration = generation
            let ids = tab.visible.map(\.id)
            var snapshot = data.snapshot()
            let previous = snapshot.itemIdentifiers
            if previous != ids {
                layoutOrder = ids
                if !filmstrip { pendingLayoutSnapshot = generation }
                if let removed = Self.singleDeletion(from: previous, to: ids) {
                    snapshot.deleteItems([removed])
                } else {
                    snapshot = NSDiffableDataSourceSnapshot<Int, String>()
                    snapshot.appendSections([0])
                    snapshot.appendItems(ids)
                }
                data.apply(snapshot, animatingDifferences: false) { [weak self] in
                    guard let self else { return }
                    if pendingLayoutSnapshot == generation { pendingLayoutSnapshot = nil }
                    layout.invalidateGeometry()
                    revealPendingFocus()
                }
                #if FRAME_REVIEW_PROFILE_PREVIEW
                appliedSnapshot = true
                #endif
            }
        }
        // Rescans can change revisions while leaving the diffable IDs unchanged.
        #if FRAME_REVIEW_PROFILE_PREVIEW
        let visibleStarted = DispatchTime.now().uptimeNanoseconds
        #endif
        let visibleCount = configureVisibleTiles()
        #if FRAME_REVIEW_PROFILE_PREVIEW
        ReviewLatencyProfile.record(
            "\(profileSurface)_visible", index: profileIndex,
            duration: DispatchTime.now().uptimeNanoseconds - visibleStarted, count: visibleCount
        )
        #endif
        revealPendingFocus()
        if changedItems || changedSize { scheduleViewportRatings() }
    }

    private static func singleDeletion(from previous: [String], to next: [String]) -> String? {
        guard previous.count == next.count + 1 else { return nil }
        let index = next.indices.first { previous[$0] != next[$0] } ?? next.endIndex
        guard (index..<next.endIndex).allSatisfy({ previous[$0 + 1] == next[$0] }) else { return nil }
        return previous[index]
    }

    private func revealPendingFocus() {
        guard allowsThumbnailWork, let id = pendingFocusReveal, tab.focus == id, view.window != nil,
              let index = data.indexPath(for: id) else { return }
        let viewport = scroll.contentView.documentVisibleRect
        guard let frame = sheet.layoutAttributesForItem(at: index)?.frame,
              !frame.isEmpty, !viewport.isEmpty, sheet.bounds.contains(frame) else {
            guard !scheduledFocusReveal else { return }
            scheduledFocusReveal = true
            // The collection can compute the item frame before the scroll document finishes sizing.
            DispatchQueue.main.async { [weak self] in
                guard let self, allowsThumbnailWork, pendingFocusReveal == id else { return }
                scroll.layoutSubtreeIfNeeded()
                revealPendingFocus()
            }
            return
        }
        pendingFocusReveal = nil
        if !viewport.contains(frame) {
            sheet.scrollToVisible(frame)
            if !scroll.contentView.documentVisibleRect.intersects(frame), tab.focus == id {
                pendingFocusReveal = id
            }
        }
    }

    private func resetThumbnailPinch() {
        thumbnailPinch = nil
        pendingPinchResize = nil
    }

    func handleThumbnailPinch(_ event: NSEvent) -> Bool {
        guard !filmstrip, allowsThumbnailWork, workspace.activeID == tab.id, !workspace.isQuitting,
              let window = view.window, workspace.permitsReviewInteraction(in: window) else {
            resetThumbnailPinch()
            return false
        }
        let phase = event.phase
        if phase.contains(.cancelled) {
            thumbnailPinch = nil
            return true
        }

        let width = workspace.preferences.thumbnailSize
        // Remaining events from an interrupted gesture cannot start a new resize.
        if phase.contains(.began) {
            let point = sheet.convert(event.locationInWindow, from: nil)
            thumbnailPinch = (ContactSheetThumbnailPinch(width: width), thumbnailAnchor(at: point))
        }

        if let resized = thumbnailPinch?.scale.resize(by: event.magnification, displayedWidth: width) {
            pendingPinchResize = thumbnailPinch?.anchor.map { (resized, $0) }
            workspace.preferences.thumbnailSize = resized
        }
        if phase.contains(.ended) { thumbnailPinch = nil }
        return true
    }

    private func thumbnailAnchor(at point: CGPoint) -> ThumbnailResizeAnchor? {
        let viewport = scroll.documentVisibleRect
        let attributes = sheet.indexPathForItem(at: point).flatMap { layout.layoutAttributesForItem(at: $0) }
            ?? layout.layoutAttributesForElements(in: viewport).min {
                (abs($0.frame.midY - point.y), abs($0.frame.midX - point.x))
                    < (abs($1.frame.midY - point.y), abs($1.frame.midX - point.x))
            }
        guard let attributes, attributes.frame.height > 0, let index = attributes.indexPath,
              let id = data.itemIdentifier(for: index) else { return nil }
        let frame = attributes.frame
        let y = min(max(point.y, frame.minY), frame.maxY)
        return ThumbnailResizeAnchor(id: id, verticalFraction: (y - frame.minY) / frame.height,
                                     viewportOffset: y - viewport.minY)
    }

    private func restoreThumbnailAnchor(_ anchor: ThumbnailResizeAnchor) {
        scroll.layoutSubtreeIfNeeded()
        guard let index = data.indexPath(for: anchor.id),
              let frame = layout.layoutAttributesForItem(at: index)?.frame else { return }
        let y = frame.minY + anchor.verticalFraction * frame.height - anchor.viewportOffset
        moveViewport(to: CGPoint(x: scroll.contentView.bounds.minX, y: y))
    }

    private func thumbnailRendition() -> ThumbnailRendition {
        let scale = view.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let size = min(MediaPipeline.maximumGridThumbnailPixelSize, Int((filmstrip ? 106 : currentSize) * scale))
        return ThumbnailRendition(
            pixels: max(128, ((size + 63) / 64) * 64),
            pairedJPEG: workspace.preferences.preferPairedJPEG,
            lease: ObjectIdentifier(lease)
        )
    }

    func verticalStep(for event: NSEvent) -> Int? {
        guard event.keyCode == 125 || event.keyCode == 126,
              let focus = tab.focus, let index = data.indexPath(for: focus)?.item else { return nil }
        let direction = event.keyCode == 125 ? 1 : -1
        return layout.verticalDestination(from: index, step: direction).map { $0 - index } ?? 0
    }

    private func recordAspect(_ ratio: CGFloat, for request: ReviewImageRequest, id: String) {
        guard allowsThumbnailWork, ratio.isFinite, ratio > 0, let capture = tab.byID[id] else { return }
        let file = reviewSource(capture, pairedJPEG: workspace.preferences.preferPairedJPEG)
        guard request.url == file.url, request.revision == file.revision else { return }
        let previous = aspects[id]?.ratio ?? 1.5
        guard abs(previous - ratio) > 0.015 else { return }
        aspects[id] = ThumbnailAspect(file: file, ratio: ratio)
        guard aspectUpdate == nil else { return }
        aspectUpdate = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(65)) }
            catch { return }
            guard let self else { return }
            aspectUpdate = nil
            guard allowsThumbnailWork else { return }
            repackMeasuredAspects()
        }
    }

    private func repackMeasuredAspects() {
        let viewport = scroll.documentVisibleRect
        let anchor = sheet.indexPathsForVisibleItems().sorted { $0.item < $1.item }.lazy.compactMap { index in
            self.layout.layoutAttributesForItem(at: index).flatMap { attributes in
                attributes.frame.intersects(viewport) ? (index, attributes.frame.origin) : nil
            }
        }.first
        let shouldKeepAnchor = pendingFocusReveal == nil
        layout.invalidateGeometry()
        guard shouldKeepAnchor, let (index, oldOrigin) = anchor else { return }
        scroll.layoutSubtreeIfNeeded()
        guard let newOrigin = layout.layoutAttributesForItem(at: index)?.frame.origin else { return }
        moveViewport(to: CGPoint(x: viewport.minX + newOrigin.x - oldOrigin.x,
                                 y: viewport.minY + newOrigin.y - oldOrigin.y))
    }

    private func moveViewport(to origin: CGPoint) {
        let clip = scroll.contentView
        let proposed = CGRect(origin: origin, size: clip.bounds.size)
        let adjusted = clip.constrainBoundsRect(proposed).origin
        guard adjusted != clip.bounds.origin else { return }
        clip.scroll(to: adjusted)
        scroll.reflectScrolledClipView(clip)
    }

    private func configure(_ item: PhotoTile, with capture: PhotoCapture) {
        let id = capture.id
        guard allowsThumbnailWork else {
            item.captureID = id
            return
        }
        #if FRAME_REVIEW_PROFILE_PREVIEW
        let loads = item.profileLoads
        #endif
        let rendition = thumbnailRendition()
        let request = reviewRequest(
            capture, representation: .thumbnail, pixels: rendition.pixels, pairedJPEG: rendition.pairedJPEG
        )
        item.imageAspectReady = { [weak self] request, ratio in
            self?.recordAspect(ratio, for: request, id: id)
        }
        item.imageReady = { [weak self] in
            guard let self, !filmstrip else { return }
            if !displayedThumbnail {
                displayedThumbnail = true
                workspace.signposter.emitEvent("FirstThumbnailLayerAssignment")
            }
            if let profile = tab.folderOpenProfile, let index = tab.position[id] {
                profile.recordThumbnail(at: index)
            }
        }
        item.accessibilitySelect = { [weak self] in
            guard let self, !workspace.hasReviewModal else { return }
            workspace.select(id, surfaceMode: surfaceMode)
        }
        item.show(
            capture: capture, request: request, mark: workspace.saved.marks[id] ?? LocalMark(),
            rating: workspace.ratings[id], selected: tab.selection.contains(id),
            focused: tab.focus == id, workspace: workspace, lease: lease
        )
        #if FRAME_REVIEW_PROFILE_PREVIEW
        if item.profileLoads != loads { profileThumbnail("load", capture) }
        #endif
    }

    @discardableResult
    private func configureVisibleTiles() -> Int {
        guard allowsThumbnailWork else { return 0 }
        let visibleItems = sheet.visibleItems()
        for case let item as PhotoTile in visibleItems {
            if let id = item.captureID, tab.position[id] != nil, let capture = tab.byID[id] {
                configure(item, with: capture)
            }
        }
        return visibleItems.count
    }

    #if FRAME_REVIEW_PROFILE_PREVIEW
    private func profileThumbnail(_ event: String, _ capture: PhotoCapture) {
        let window = view.window
        let state = window?.isMiniaturized == true ? 2 : (window?.isVisible == true ? 1 : 0)
        let surface = filmstrip ? "filmstrip" : "grid"
        ReviewLatencyProfile.record("\(surface)_thumbnail_\(event)", index: tab.position[capture.id] ?? -1, count: state)
    }
    #endif

    func choose(at index: IndexPath, modifiers: NSEvent.ModifierFlags) {
        guard let id = data.itemIdentifier(for: index) else { return }
        workspace.select(id, modifiers: modifiers, surfaceMode: surfaceMode)
    }

    fileprivate var canReorderArrangement: Bool {
        !filmstrip && surfaceMode == .grid && pendingLayoutSnapshot == nil && layoutGeneration == tab.layoutGeneration &&
            workspace.canReorderArrangement(in: tab)
    }

    fileprivate func arrangementItem(at index: IndexPath) -> String? {
        guard canReorderArrangement, let id = data.itemIdentifier(for: index), tab.position[id] == index.item else { return nil }
        return id
    }

    fileprivate func arrangementTarget(at point: NSPoint) -> ArrangementDropTarget? {
        let viewport = scroll.documentVisibleRect
        guard viewport.contains(point) else { return nil }
        let nearbyTiles = layout.layoutAttributesForElements(in: viewport.insetBy(dx: 0, dy: -OriginalAspectGeometry.spacing))
            .compactMap { attributes in attributes.indexPath.map { ($0.item, attributes.frame) } }
        return ArrangementDropTarget(point: point, tiles: nearbyTiles)
    }

    fileprivate func scrollArrangement(toward point: NSPoint) {
        let viewport = scroll.documentVisibleRect
        guard viewport.contains(point) else { return }
        let edge = min(32, viewport.height / 4)
        let top = point.y - viewport.minY
        let bottom = viewport.maxY - point.y
        let offset = top < edge ? top - edge : bottom < edge ? edge - bottom : 0
        guard offset != 0 else { return }
        moveViewport(to: CGPoint(x: viewport.minX, y: viewport.minY + offset))
    }

    func collectionView(_ collectionView: NSCollectionView, willDisplay item: NSCollectionViewItem, forRepresentedObjectAt indexPath: IndexPath) {
        if let item = item as? PhotoTile, let id = data.itemIdentifier(for: indexPath), let capture = tab.byID[id] {
            configure(item, with: capture)
        }
    }

    func collectionView(_ collectionView: NSCollectionView, didEndDisplaying item: NSCollectionViewItem, forRepresentedObjectAt indexPath: IndexPath) {
        (item as? PhotoTile)?.cancelVisible()
    }

    func collectionView(_ collectionView: NSCollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
        guard allowsThumbnailWork else { return }
        let rendition = thumbnailRendition()
        reconcileImagePrefetch(for: rendition)
        let pipeline = workspace.media
        let lease = self.lease
        let pendingLimit = 20
        var remaining = min(14, pendingLimit - prefetch.count)
        for index in indexPaths.prefix(pendingLimit * 2) {
            guard remaining > 0 else { break }
            guard let id = data.itemIdentifier(for: index), prefetch[id] == nil,
                  let capture = tab.byID[id] else { continue }
            let request = reviewRequest(
                capture, representation: .thumbnail, pixels: rendition.pixels, pairedJPEG: rendition.pairedJPEG
            )
            if let image = pipeline.peekCachedGridThumbnail(for: request) {
                recordAspect(CGFloat(image.pixelWidth) / CGFloat(image.pixelHeight), for: request, id: id)
                continue
            }
            remaining -= 1
            #if FRAME_REVIEW_PROFILE_PREVIEW
            profileThumbnail("prefetch", capture)
            #endif
            prefetch[id] = Task(priority: .utility) { [weak self] in
                let image = try? await pipeline.image(for: request, priority: .prefetch)
                withExtendedLifetime(lease) {}
                guard !Task.isCancelled, let self else { return }
                prefetch.removeValue(forKey: id)
                if let image {
                    recordAspect(CGFloat(image.pixelWidth) / CGFloat(image.pixelHeight), for: request, id: id)
                }
            }
        }
    }

    func collectionView(_ collectionView: NSCollectionView, cancelPrefetchingForItemsAt indexPaths: [IndexPath]) {
        for index in indexPaths {
            if let id = data.itemIdentifier(for: index) { prefetch.removeValue(forKey: id)?.cancel() }
        }
    }

    func cancelPrefetch() {
        cancelImagePrefetch()
        cancelViewportRatings()
        aspectUpdate?.cancel()
        aspectUpdate = nil
    }

    private func reconcileImagePrefetch(for rendition: ThumbnailRendition) {
        guard prefetchRendition != rendition else { return }
        cancelImagePrefetch()
        prefetchRendition = rendition
    }

    private func cancelImagePrefetch() {
        for task in prefetch.values { task.cancel() }
        prefetch.removeAll()
    }

    @objc private func viewportDidChange(_ notification: Notification) {
        layout.updateViewportSize(scroll.contentSize)
        scheduleViewportRatings()
    }

    private func cancelViewportRatings() {
        viewportRatingBatch?.cancel()
        viewportRatingBatch = nil
    }

    func capturesInViewport() -> [PhotoCapture] {
        guard allowsThumbnailWork, isViewLoaded, view.window != nil else { return [] }
        let viewport = sheet.visibleRect
        return sheet.indexPathsForVisibleItems().sorted { $0.item < $1.item }.compactMap { index in
            guard let frame = layout.layoutAttributesForItem(at: index)?.frame, frame.intersects(viewport),
                  let id = data.itemIdentifier(for: index) else { return nil }
            return tab.byID[id]
        }
    }

    private func scheduleViewportRatings() {
        cancelViewportRatings()
        guard allowsThumbnailWork, isViewLoaded, view.window != nil else { return }
        viewportRatingBatch = Task(priority: .utility) { [weak self] in
            do { try await Task.sleep(for: .milliseconds(160)) }
            catch { return }
            guard let self, !Task.isCancelled else { return }
            await workspace.loadViewportReviewMarks(capturesInViewport(), in: tab)
        }
    }

    func contextMenu(at index: IndexPath) -> NSMenu? {
        guard !workspace.hasReviewModal, workspace.activeID == tab.id,
              let id = data.itemIdentifier(for: index), tab.position[id] != nil else {
            return nil
        }
        if !tab.selection.contains(id) { workspace.select(id, surfaceMode: surfaceMode) }
        else {
            tab.cancelPendingReviewPosition()
            tab.focus = id
            workspace.loadFocusedMetadata()
        }
        let menu = NSMenu()
        func add(_ name: String, _ action: Selector) {
            let item = NSMenuItem(title: name, action: action, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        add("Preview Frame", #selector(preview))
        if workspace.canOpenInEditor { add("Open in Editor", #selector(openInEditor)) }
        add("Compare From Here", #selector(compare))
        add(workspace.saved.marks[id]?.picked == true ? "Untag Frame" : "Tag Frame", #selector(pick))
        if !filmstrip {
            if workspace.canSetPickedForSelection(true) { add("Tag Selected in View", #selector(pickSelected)) }
            if workspace.canSetPickedForSelection(false) { add("Untag Selected in View", #selector(unpickSelected)) }
        }
        let ratingMenu = NSMenu()
        for rating in 0...5 {
            let item = NSMenuItem(
                title: rating == 0 ? "Unrated" : "\(rating) Star\(rating == 1 ? "" : "s")",
                action: #selector(rate(_:)), keyEquivalent: ""
            )
            item.tag = rating
            item.target = self
            ratingMenu.addItem(item)
        }
        let ratingItem = NSMenuItem(title: "Rate Frame", action: nil, keyEquivalent: "")
        ratingItem.submenu = ratingMenu
        menu.addItem(ratingItem)
        menu.addItem(.separator())
        if !filmstrip {
            if workspace.canEmbedMetadata(in: .jpeg) { add(MetadataEmbeddingFormat.jpeg.commandTitle, #selector(embedJPEG)) }
            if workspace.canEmbedMetadata(in: .dng) { add(MetadataEmbeddingFormat.dng.commandTitle, #selector(embedDNG)) }
            if workspace.canEmbedMetadata(in: .arw) { add(MetadataEmbeddingFormat.arw.commandTitle, #selector(embedARW)) }
            if workspace.canEmbedMetadata(in: .nef) { add(MetadataEmbeddingFormat.nef.commandTitle, #selector(embedNEF)) }
            if workspace.canRename { add("Rename Selection…", #selector(rename)) }
            if workspace.canHandoff { add("Copy Photos…", #selector(copyPhotos)) }
            if workspace.canBeginExport { add("Export Photos…", #selector(exportPhotos)) }
        }
        add("Reveal Frame in Finder", #selector(reveal))
        return menu
    }

    @objc private func preview() { workspace.openPreview() }
    @objc private func compare() { workspace.pinReference(); workspace.openComparison() }
    @objc private func pick() { workspace.togglePick(surfaceMode: surfaceMode) }
    @objc private func pickSelected() { workspace.setPickedForSelection(true, surfaceMode: surfaceMode) }
    @objc private func unpickSelected() { workspace.setPickedForSelection(false, surfaceMode: surfaceMode) }
    @objc private func rate(_ sender: NSMenuItem) { workspace.rate(sender.tag, surfaceMode: surfaceMode) }
    @objc private func embedJPEG() { workspace.requestMetadataEmbedding(in: .jpeg) }
    @objc private func embedDNG() { workspace.requestMetadataEmbedding(in: .dng) }
    @objc private func embedARW() { workspace.requestMetadataEmbedding(in: .arw) }
    @objc private func embedNEF() { workspace.requestMetadataEmbedding(in: .nef) }
    @objc private func rename() { workspace.beginRename() }
    @objc private func copyPhotos() { workspace.beginCopyPhotos() }
    @objc private func exportPhotos() { workspace.beginExport() }
    @objc private func openInEditor() { workspace.openInEditor() }
    @objc private func reveal() {
        if let url = workspace.focusedCapture?.primary.url {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }
}

final class AccessiblePhotoTile: NSView {
    var onSelect: (() -> Void)?
    override func accessibilityPerformPress() -> Bool {
        guard let onSelect else { return false }
        onSelect()
        return true
    }
}

@objc(FrameReviewPhotoTile)
final class PhotoTile: NSCollectionViewItem {
    enum ImageState {
        case needsLoad
        case displayed
        case failed
    }

    private struct Presentation: Equatable {
        let primaryURL: URL
        let pairedRasterURL: URL?
        let picked: Bool
        let label: String
        let rating: Int?
        let selected: Bool
        let focused: Bool
        let appearance: NSAppearance.Name
        let accent: CGColor?
    }

    private let surface = AccessiblePhotoTile(frame: NSRect(x: 0, y: 0, width: 174, height: 181))
    private let pixelsView = NSView()
    private let overlay = PhotoTileOverlay()
    private var lastPresentation: Presentation?
    private var request: ReviewImageRequest?
    private var load: Task<Void, Never>?
    private weak var imageLease: FolderLease?
    private(set) var imageState: ImageState = .needsLoad
    #if FRAME_REVIEW_PROFILE_PREVIEW
    private(set) var profileLoads = 0
    #endif
    fileprivate(set) var captureID: String?
    var imageReady: (() -> Void)?
    var imageAspectReady: ((ReviewImageRequest, CGFloat) -> Void)?
    var accessibilitySelect: (() -> Void)? {
        didSet { surface.onSelect = accessibilitySelect }
    }

    override init(nibName nibNameOrNil: NSNib.Name?, bundle nibBundleOrNil: Bundle?) {
        super.init(nibName: nil, bundle: nil)
        loadView()
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        surface.identifier = NSUserInterfaceItemIdentifier("FrameReviewPhotoTile")
        for element in [surface, pixelsView] { element.wantsLayer = true }
        surface.layer?.cornerRadius = 4
        surface.layer?.masksToBounds = true
        pixelsView.layer?.contentsGravity = .resizeAspect
        pixelsView.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.22).cgColor
        surface.setAccessibilityElement(true)
        surface.setAccessibilityRole(.button)
        for element in [pixelsView, overlay] {
            element.frame = surface.bounds
            element.autoresizingMask = [.width, .height]
            element.setAccessibilityElement(false)
            surface.addSubview(element)
        }
        overlay.layerContentsRedrawPolicy = .duringViewResize
        view = surface
    }

    func show(
        capture: PhotoCapture, request: ReviewImageRequest, mark: LocalMark, rating: Int?, selected: Bool, focused: Bool,
        workspace: Workspace, lease: FolderLease
    ) {
        _ = view
        captureID = capture.id
        let label = workspace.portableLabels[capture.id] ?? (mark.label == .none ? "" : mark.label.title)
        updatePresentation(for: capture, mark: mark, label: label, rating: rating, selected: selected, focused: focused)
        let renewedAccess = imageLease !== lease
        imageLease = lease
        var sourceChanged = false
        if self.request != request {
            sourceChanged = self.request?.url != request.url || self.request?.revision != request.revision ||
                self.request?.isRAW != request.isRAW
            cancelVisible()
            self.request = request
            imageState = .needsLoad
        } else if renewedAccess, imageState != .displayed {
            cancelVisible()
            imageState = .needsLoad
        }
        guard imageState == .needsLoad else { return }
        if let cached = workspace.media.peekCachedGridThumbnail(for: request), display(cached) {
            cancelVisible()
            return
        }
        if sourceChanged { pixelsView.layer?.contents = nil }
        guard load == nil else { return }
        #if FRAME_REVIEW_PROFILE_PREVIEW
        profileLoads += 1
        #endif
        load = Task { [weak self] in
            defer { withExtendedLifetime(lease) {} }
            do {
                let result = try await workspace.media.image(for: request, priority: .visible)
                guard !Task.isCancelled, let self, self.request == request else { return }
                display(result)
                load = nil
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, let self, self.request == request else { return }
                imageState = .failed
                load = nil
            }
        }
    }

    private func updatePresentation(
        for capture: PhotoCapture, mark: LocalMark, label: String, rating: Int?, selected: Bool, focused: Bool
    ) {
        let primary = capture.primary
        let accent = selected || focused ? NSColor.controlAccentColor.cgColor : nil
        let presentation = Presentation(
            primaryURL: primary.url, pairedRasterURL: primary.kind == .raw ? capture.raster?.url : nil,
            picked: mark.picked, label: label, rating: rating, selected: selected, focused: focused,
            appearance: surface.effectiveAppearance.name, accent: accent
        )
        guard presentation != lastPresentation else { return }
        lastPresentation = presentation

        overlay.metadata = PhotoTileOverlay.Metadata(
            filename: capture.filename, rating: rating ?? 0, tagged: mark.picked,
            label: LocalLabel.swatchColor(for: label), focused: focused, selected: selected
        )
        let ratingDescription = switch rating ?? 0 {
        case ..<0: "Rejected"
        case 0: ""
        case 1: "1 star"
        case let rating: "\(rating) stars"
        }
        let description = [capture.filename, capture.formatLabel, ratingDescription,
                           mark.picked ? "Tagged" : "", label.isEmpty ? "" : "\(label) label"]
            .filter { !$0.isEmpty }.joined(separator: ", ")
        surface.toolTip = description
        surface.setAccessibilityLabel(description)
        surface.setAccessibilityValue(selected ? "Selected" : "Unselected")
        surface.setAccessibilityHelp(focused ? "Current frame" : nil)
        surface.layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
        surface.layer?.borderColor = accent ?? NSColor.separatorColor.cgColor
        surface.layer?.borderWidth = focused ? 2 : selected ? 1.5 : 0.5
    }

    @discardableResult
    private func display(_ image: ReviewImage) -> Bool {
        guard let layer = pixelsView.layer, let request else { return false }
        layer.contents = image.image
        imageState = .displayed
        imageReady?()
        if image.pixelWidth > 0, image.pixelHeight > 0 {
            imageAspectReady?(request, CGFloat(image.pixelWidth) / CGFloat(image.pixelHeight))
        }
        return true
    }

    func cancelVisible() {
        load?.cancel()
        load = nil
    }

    fileprivate func arrangementDragImage() -> NSImage? {
        guard let bitmap = surface.bitmapImageRepForCachingDisplay(in: surface.bounds) else { return nil }
        surface.cacheDisplay(in: surface.bounds, to: bitmap)
        let image = NSImage(size: surface.bounds.size)
        image.addRepresentation(bitmap)
        return image
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        cancelVisible()
        captureID = nil
        lastPresentation = nil
        request = nil
        imageLease = nil
        imageState = .needsLoad
        pixelsView.layer?.contents = nil
        overlay.metadata = nil
        surface.toolTip = nil
        accessibilitySelect = nil
        imageReady = nil
        imageAspectReady = nil
    }
}

private final class PhotoTileOverlay: NSView {
    struct Metadata {
        let filename: String
        let rating: Int
        let tagged: Bool
        let label: NSColor?
        let focused: Bool
        let selected: Bool
    }

    private static let background = NSColor.black.withAlphaComponent(0.73)
    private static let filenameAttributes: [NSAttributedString.Key: Any] = {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingMiddle
        return [.font: NSFont.systemFont(ofSize: 11, weight: .medium),
                .foregroundColor: NSColor.white, .paragraphStyle: paragraph]
    }()
    private static let ratingAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .semibold), .foregroundColor: NSColor.white
    ]
    private static let tagImage = NSImage(systemSymbolName: "tag", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 10, weight: .medium, scale: .small))?
        .withSymbolConfiguration(.init(paletteColors: [.white]))

    var metadata: Metadata? { didSet { needsDisplay = true } }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let metadata, bounds.width > 12, bounds.height > 19 else { return }
        let narrow = bounds.width < 72
        let inset: CGFloat = narrow ? 3 : 5
        let available = bounds.width - 2 * inset
        let right = bounds.maxX - inset
        let bottom = bounds.minY + inset
        let marksWidth = drawMarks(metadata, right: right, bottom: bottom, available: available, narrow: narrow)
        let nameWidth = available - (marksWidth > 0 ? marksWidth + 4 : 0)

        if nameWidth >= 35 {
            drawFilename(metadata.filename, at: CGPoint(x: bounds.minX + inset, y: bottom), width: nameWidth)
        } else if (metadata.focused || metadata.selected), available >= 29, bounds.height >= 39 {
            drawFilename(metadata.filename, at: CGPoint(x: bounds.minX + inset, y: bounds.maxY - inset - 17), width: available)
        }

        if metadata.focused {
            let ring = NSBezierPath(roundedRect: bounds.insetBy(dx: 2.5, dy: 2.5), xRadius: 2, yRadius: 2)
            ring.lineWidth = 1
            NSColor.white.withAlphaComponent(0.86).setStroke()
            ring.stroke()
        }
    }

    private func drawFilename(_ filename: String, at origin: CGPoint, width: CGFloat) {
        let title = filename as NSString
        let textWidth = ceil(title.size(withAttributes: Self.filenameAttributes).width)
        let rect = NSRect(origin: origin, size: CGSize(width: min(textWidth + 8, width), height: 17))
        drawBackground(rect)
        title.draw(in: rect.insetBy(dx: 4, dy: 1), withAttributes: Self.filenameAttributes)
    }

    private func drawMarks(_ metadata: Metadata, right: CGFloat, bottom: CGFloat, available: CGFloat, narrow: Bool) -> CGFloat {
        let rating = switch metadata.rating {
        case ..<0: bounds.width < 148 ? "×" : "Rejected"
        case 0: ""
        case let number: bounds.width < 148 ? "\(number)★" : String(repeating: "★", count: min(5, number))
        }
        let text = rating as NSString
        let tagSide: CGFloat = narrow ? 8 : 10
        let swatchSide: CGFloat = narrow ? 7 : 8
        let widths: [CGFloat] = [metadata.tagged ? tagSide : 0, metadata.label == nil ? 0 : swatchSide,
                                 ceil(text.size(withAttributes: Self.ratingAttributes).width)].filter { $0 > 0 }
        guard !widths.isEmpty else { return 0 }
        let padding: CGFloat = narrow ? 2 : 4
        let spacing: CGFloat = narrow ? 1 : 4
        let naturalWidth = 2 * padding + widths.reduce(0, +) + CGFloat(widths.count - 1) * spacing
        let rect = NSRect(x: right - min(available, naturalWidth), y: bottom, width: min(available, naturalWidth), height: 17)
        drawBackground(rect)
        var x = rect.minX + padding
        if metadata.tagged {
            Self.tagImage?.draw(in: NSRect(x: x, y: rect.midY - tagSide / 2, width: tagSide, height: tagSide))
            x += tagSide + spacing
        }
        if let label = metadata.label {
            let swatch = NSBezierPath(
                roundedRect: NSRect(x: x, y: rect.midY - swatchSide / 2, width: swatchSide, height: swatchSide),
                xRadius: 1.5, yRadius: 1.5
            )
            label.setFill()
            swatch.fill()
            NSColor.white.withAlphaComponent(0.72).setStroke()
            swatch.lineWidth = 0.5
            swatch.stroke()
            x += swatchSide + spacing
        }
        if !rating.isEmpty {
            text.draw(at: CGPoint(x: x, y: rect.minY + 2), withAttributes: Self.ratingAttributes)
        }
        return rect.width
    }

    private func drawBackground(_ rect: NSRect) {
        Self.background.setFill()
        NSBezierPath(roundedRect: rect, xRadius: 3, yRadius: 3).fill()
    }
}
