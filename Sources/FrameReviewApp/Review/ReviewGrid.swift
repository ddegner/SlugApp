import AppKit
import FrameReviewCore
import SwiftUI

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

func reviewSource(_ capture: PhotoCapture, pairedJPEG: Bool) -> PhotoFile {
    pairedJPEG ? capture.raster ?? capture.primary : capture.primary
}

struct IngestGridPresentation: Equatable {
    let generation: Int
    let reverse: Bool
}

extension ReviewTab {
    var ingestGridPresentation: IngestGridPresentation? {
        showsPlannedIngestSlots ? IngestGridPresentation(generation: ingestGridGeneration, reverse: reverse) : nil
    }
}

struct ReviewGrid: NSViewControllerRepresentable {
    let workspace: Workspace
    let tab: ReviewTab
    let lease: FolderLease
    let surfaceMode: ReviewMode
    // Value inputs keep SwiftUI updates tied to changes in the model AppKit reads.
    let layout: Int
    let selected: Set<String>
    let focus: String?
    let revealRequest: ContactSheetRevealRequest?
    let marks: ReviewMarksStore.TileRevision
    let rename: RenamePresentation?
    let thumbnailSize: Double
    let preferPairedJPEG: Bool
    var ingestPresentation: IngestGridPresentation? = nil
    @Environment(\.reviewSplitIsResizing) private var isSplitResizing
    @Environment(\.reviewWindowContrast) private var windowContrast

    func makeNSViewController(context: Context) -> GridController {
        #if FRAME_REVIEW_PROFILE_PREVIEW
        let started = DispatchTime.now().uptimeNanoseconds
        defer {
            ReviewLatencyProfile.record(
                "grid_created", index: tab.focus.flatMap { tab.position[$0] } ?? -1,
                duration: DispatchTime.now().uptimeNanoseconds - started, count: tab.visible.count
            )
        }
        #endif
        return GridController(workspace: workspace, tab: tab, surfaceMode: surfaceMode)
    }

    func updateNSViewController(_ controller: GridController, context: Context) {
        controller.windowContrast = windowContrast
        controller.surfaceMode = surfaceMode
        controller.lease = lease
        controller.setNativeSplitResizing(isSplitResizing)
        controller.update(generation: layout, revealRequest: revealRequest,
                          ingestPresentation: ingestPresentation)
    }

    static func dismantleNSViewController(_ controller: GridController, coordinator: ()) {
        controller.removePhotoNavigationFocus()
        controller.stopThumbnailZoom()
        controller.cancelPrefetch()
    }
}

struct ArrangementDropTarget: Equatable {
    let boundary: Int
    let indicator: CGRect

    init?(point: CGPoint, tiles: [(index: Int, frame: CGRect)], horizontalGap: CGFloat) {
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
        let halfGap = horizontalGap / 2
        let center = before ? tile.frame.minX - halfGap : tile.frame.maxX + halfGap
        indicator = CGRect(x: center - 1.5, y: tile.frame.minY + 4, width: 3, height: max(1, tile.frame.height - 8))
    }

    private static func distance(_ value: CGFloat, minimum: CGFloat, maximum: CGFloat) -> CGFloat {
        max(0, minimum - value, value - maximum)
    }
}

@MainActor
final class GridController: NSViewController, NSCollectionViewDelegate, NSCollectionViewPrefetching {
    private struct ThumbnailRendition: Equatable {
        let pixels: Int
        let pairedJPEG: Bool
        let lease: ObjectIdentifier
    }

    private struct ThumbnailResizeAnchor {
        let id: String
        let fractionY: CGFloat
        var viewportY: CGFloat

        init(id: String, frame: CGRect, pointY: CGFloat, viewport: CGRect) {
            let y = min(frame.maxY, max(frame.minY, pointY))
            self.id = id
            fractionY = (y - frame.minY) / frame.height
            viewportY = y - viewport.minY
        }
    }

    private struct ThumbnailPinch {
        let startingSide: CGFloat
        let sizing: ContactSheetZoomSizing
        let cursorOffsetY: CGFloat
        var anchor: ThumbnailResizeAnchor?
        var requestedSide: CGFloat
    }

    private struct ThumbnailZoomPreview {
        let anchor: ThumbnailResizeAnchor?
        let pixels: Int
        var thumbnail: (request: ReviewImageRequest, image: CGImage)?
    }

    let workspace: Workspace
    let tab: ReviewTab
    var surfaceMode: ReviewMode
    var lease: FolderLease

    private let sheet = GridSurface()
    private let mounts = ContactSheetMounts()
    private var gridIDs: [String] = []
    private var mirroredSelection: Set<String>?
    private var applyingSelection = false
    private weak var trackedMenu: NSMenu?
    private weak var contextTile: NSView?
    private let photoFocusOwner = UUID()
    private let scroll = GridScrollView()
    private let layout: OriginalAspectLayout
    private var data: NSCollectionViewDiffableDataSource<Int, String>!
    private var prefetch: [String: Task<Void, Never>] = [:]
    private var prefetchRendition: ThumbnailRendition?
    private var viewportPrefetch: Task<Void, Never>?
    private var lastPrefetchViewport: CGRect?
    private var lastScrollSample: (y: CGFloat, time: TimeInterval)?
    private var lastSweepTime: TimeInterval?
    private var visibleThumbnailRendition: ThumbnailRendition?
    private var visibleMarks: ReviewMarksStore.TileRevision?
    private var visibleRename: ObjectIdentifier?
    private var visibleCaptureGeneration: Int?
    private var viewportRatingBatch: Task<Void, Never>?
    private var layoutGeneration = -1
    private var ingestPresentation: IngestGridPresentation?
    private var ingestSlotsByID: [String: IngestGridSlot] = [:]
    private var pendingLayoutSnapshot: UUID?
    private var previousFocus: String?
    private var previousRevealRequest: UUID?
    private var pendingFocusReveal: String?
    private var scheduledFocusReveal = false
    private var initialContactSheetViewportY: CGFloat?
    private var contactSheetViewportIsReady = false
    private var lastContactSheetViewport: CGRect?
    private var viewportResizeContext: (anchor: ThumbnailResizeAnchor, focus: String?, time: TimeInterval)?
    private var pendingSelectionZoom: (size: Double, anchor: ThumbnailResizeAnchor)?
    private var thumbnailPinch: ThumbnailPinch?
    private var thumbnailZoomPreview: ThumbnailZoomPreview?
    private var thumbnailZoomDisplayLink: CADisplayLink?
    private let thumbnailZoomOverlay = ContactSheetZoomOverlay(frame: .zero)
    private var keyboardZoomSettlement: Task<Void, Never>?
    private var firstDisplay = true
    private var displayedThumbnail = false
    private var contactSheetSplitIsResizing = false
    private var contactSheetSplitPixels: Int?
    private var contactSheetSplitSettlement: Task<Void, Never>?
    private weak var observedContactSheetWindow: NSWindow?
    private var contactSheetAllowsThumbnailWork = false
    private let itemName = NSUserInterfaceItemIdentifier("FrameReviewPhotoTile")

    // A key-window change needs no new thumbnails, selection paths or layout.
    var windowContrast = ReviewWindowContrast(active: true, increased: false) {
        didSet {
            guard windowContrast != oldValue else { return }
            mounts.alphaValue = windowContrast.indicators
            thumbnailZoomOverlay.applyWindowContrast(windowContrast)
            for case let tile as PhotoTile in sheet.visibleItems() {
                tile.applyWindowContrast(windowContrast)
            }
        }
    }

    var liveZoomSize: Double? {
        keyboardZoomSettlement != nil || thumbnailPinch != nil ? layout.preferredWidth : nil
    }

    private var allowsThumbnailWork: Bool {
        return contactSheetAllowsThumbnailWork &&
            observedContactSheetWindow?.isVisible == true &&
            observedContactSheetWindow?.isMiniaturized == false
    }

    init(workspace: Workspace, tab: ReviewTab, surfaceMode: ReviewMode = .grid) {
        self.workspace = workspace
        self.tab = tab
        self.surfaceMode = surfaceMode
        layout = OriginalAspectLayout()
        initialContactSheetViewportY = tab.contactSheetViewportY
        lease = tab.lease
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        scroll.owner = self
        scroll.documentView = sheet
        scroll.addSubview(thumbnailZoomOverlay, positioned: .above, relativeTo: scroll.contentView)
        scroll.setAccessibilityIdentifier("contact-sheet-scroll")
        scroll.drawsBackground = false
        updateScrollAxes()
        scroll.autohidesScrollers = true
        scroll.verticalScrollElasticity = .allowed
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
        sheet.allowsEmptySelection = true
        sheet.backgroundColors = [.clear]
        sheet.backgroundViewScrollsWithContent = true
        sheet.backgroundView = mounts
        sheet.delegate = self

        sheet.collectionViewLayout = layout
        sheet.register(PhotoTile.self, forItemWithIdentifier: itemName)
        sheet.setAccessibilityLabel("Photo review grid")

        sheet.setAccessibilityCustomActions([
            NSAccessibilityCustomAction(name: "Show Folder Shelf", target: scroll,
                                        selector: #selector(GridScrollView.showFolderShelfForAccessibility))
        ])

        data = NSCollectionViewDiffableDataSource<Int, String>(collectionView: sheet) { [weak self] view, index, id in
            guard let self, tab.byID[id] != nil || ingestSlotsByID[id] != nil,
                  let item = view.makeItem(withIdentifier: self.itemName, for: index) as? PhotoTile else { return nil }
            item.showsThumbnailPlaceholder = true
            self.configure(item, for: id)
            return item
        }
        view = scroll
    }

    private func updateScrollAxes() {
        scroll.hasHorizontalScroller = false
        scroll.hasVerticalScroller = true
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        updatePhotoNavigationFocus()
        refreshContactSheetVisibility()
        if firstDisplay {
            firstDisplay = false
            if let window = view.window, !(window.firstResponder is NSTextView), !(window.firstResponder is NSControl) {
                window.makeFirstResponder(sheet)
            }
        }
        restoreContactSheetViewport()
        revealPendingFocus()
        scheduleViewportRatings()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        layout.updateViewportSize(scroll.contentView.bounds.size)

        refreshContactSheetRenditionIfNeeded()
        refreshMounts()
        revealPendingFocus()
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        removePhotoNavigationFocus()
        scroll.closeFolderShelf()
        sheet.cancelArrangementPointer()
        endMenuOutline()
        pendingSelectionZoom = nil
        stopThumbnailZoom()
        contactSheetViewportIsReady = false
        lastContactSheetViewport = nil
        viewportResizeContext = nil
        cancelViewportRatings()

    }

    func contactSheetWindowDidChange(to window: NSWindow?) {
        updatePhotoNavigationFocus()
        guard observedContactSheetWindow !== window else { return }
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
            notifications.addObserver(self, selector: #selector(contactSheetResignedKey),
                                      name: NSWindow.didResignKeyNotification, object: window)
        }
        refreshContactSheetVisibility()
    }

    private func updatePhotoNavigationFocus() {
        let coordinator = workspace.focusCoordinator(for: .contactSheet)
        guard surfaceMode == .grid, workspace.activeTab === tab, sheet.window != nil else {
            coordinator.unregisterPhotoNavigation(owner: photoFocusOwner)
            return
        }
        coordinator.registerPhotoNavigation(owner: photoFocusOwner) { [weak self] in
            guard let self, workspace.activeTab === tab else { return }
            pendingFocusReveal = tab.focus
            revealPendingFocus()
        }
        coordinator.attachPhotoNavigation(sheet, owner: photoFocusOwner)
    }

    func removePhotoNavigationFocus() {
        workspace.windowRouter.contactSheetFocus.unregisterPhotoNavigation(owner: photoFocusOwner)
    }

    @objc private func contactSheetVisibilityChanged(_ notification: Notification) {
        refreshContactSheetVisibility()
    }

    @objc private func contactSheetWillClose(_ notification: Notification) {
        setContactSheetThumbnailWorkAllowed(false)
    }

    @objc private func contactSheetResignedKey(_ notification: Notification) {
        sheet.cancelArrangementPointer()
        finishThumbnailZoomForInteraction()
    }

    private func refreshContactSheetVisibility() {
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
            update(generation: tab.layoutGeneration,
                   revealRequest: tab.contactSheetReveal, ingestPresentation: tab.ingestGridPresentation)
            scheduleViewportRatings()
        } else {
            visibleThumbnailRendition = nil
            scroll.closeFolderShelf()
            sheet.cancelArrangementPointer()
            pendingSelectionZoom = nil
            lastContactSheetViewport = nil
            viewportResizeContext = nil
            stopThumbnailZoom()
            cancelPrefetch()
            for case let tile as PhotoTile in sheet.visibleItems() { tile.cancelVisible() }
        }
    }

    func setNativeSplitResizing(_ isResizing: Bool) {
        guard contactSheetSplitIsResizing != isResizing else { return }
        contactSheetSplitIsResizing = isResizing
        if isResizing {
            contactSheetSplitSettlement?.cancel()
            contactSheetSplitSettlement = nil
            if contactSheetSplitPixels == nil {
                contactSheetSplitPixels = visibleThumbnailRendition?.pixels ?? thumbnailRendition().pixels
            }
            return
        }
        guard contactSheetSplitPixels != nil, contactSheetSplitSettlement == nil else { return }
        // Let AppKit finish laying out the panes before issuing requests at the new grid density.
        contactSheetSplitSettlement = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(65)) }
            catch { return }
            guard let self else { return }
            contactSheetSplitSettlement = nil
            contactSheetSplitPixels = nil
            refreshContactSheetRenditionIfNeeded()
        }
    }

    private func clearContactSheetSplitRendition() {
        contactSheetSplitSettlement?.cancel()
        contactSheetSplitSettlement = nil
        contactSheetSplitPixels = nil
    }

    private func refreshContactSheetRenditionIfNeeded() {
        if allowsThumbnailWork, visibleThumbnailRendition != thumbnailRendition() { configureVisibleTiles() }
    }

    func update(
        generation: Int, revealRequest: ContactSheetRevealRequest? = nil,
        ingestPresentation: IngestGridPresentation? = nil
    ) {
        loadViewIfNeeded()
        updatePhotoNavigationFocus()
        // Hidden surfaces resume from the current tab without applying intermediate snapshots.
        guard allowsThumbnailWork else {
                return
        }
        #if FRAME_REVIEW_PROFILE_PREVIEW
        let updateStarted = DispatchTime.now().uptimeNanoseconds
        let profileSurface = "grid"
        let profileIndex = tab.focus.flatMap { tab.position[$0] } ?? -1
        defer {
            ReviewLatencyProfile.record(
                "\(profileSurface)_update", index: profileIndex,
                duration: DispatchTime.now().uptimeNanoseconds - updateStarted, count: tab.visible.count
            )
        }
        #endif
        let focus = tab.focus
        var shouldReveal = false
        if let revealRequest, revealRequest.token != previousRevealRequest {
            previousRevealRequest = revealRequest.token
            shouldReveal = revealRequest.captureID == focus
        }
        if focus != previousFocus || shouldReveal {
            previousFocus = focus
            // A first verified capture can gain focus while the user is scrolling the planned grid.
            let displaysPlannedIngest = ingestPresentation != nil || self.ingestPresentation != nil
            if shouldReveal || (!displaysPlannedIngest && initialContactSheetViewportY == nil) {
                pendingFocusReveal = focus
            } else if displaysPlannedIngest {
                pendingFocusReveal = nil
            }
            scheduledFocusReveal = false
        }
        let changedIngestPresentation = ingestPresentation != self.ingestPresentation
        let changedItems = generation != layoutGeneration || changedIngestPresentation
        if changedItems, liveZoomSize != nil { stopThumbnailZoom() }
        let size = workspace.preferences.thumbnailSize
        let changedSize = liveZoomSize == nil && layout.preferredWidth != size
        if changedSize {
            if !contactSheetSplitIsResizing { clearContactSheetSplitRendition() }
            if let pendingSelectionZoom, pendingSelectionZoom.size != size { self.pendingSelectionZoom = nil }
            layout.setPreferredWidth(size)
        }
        if changedItems {
            viewportResizeContext = nil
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
            sheet.cancelArrangementPointer()
            layoutGeneration = generation
            if changedIngestPresentation {
                self.ingestPresentation = ingestPresentation
                ingestSlotsByID = ingestPresentation == nil ? [:] :
                    Dictionary(uniqueKeysWithValues: tab.plannedIngestSlots.map { ($0.id, $0) })
            }
            let ids = gridItemIDs()
            if gridIDs != ids {
                let previous = gridIDs
                gridIDs = ids
                let snapshotID = UUID()
                pendingLayoutSnapshot = snapshotID
                var snapshot: NSDiffableDataSourceSnapshot<Int, String>
                if let removed = Self.singleDeletion(from: previous, to: ids) {
                    snapshot = data.snapshot()
                    snapshot.deleteItems([removed])
                } else {
                    snapshot = NSDiffableDataSourceSnapshot<Int, String>()
                    snapshot.appendSections([0])
                    snapshot.appendItems(ids)
                }
                data.apply(snapshot, animatingDifferences: false) { [weak self] in
                    guard let self, pendingLayoutSnapshot == snapshotID else { return }
                    pendingLayoutSnapshot = nil
                    mirroredSelection = nil
                    synchronizeNativeSelection()
                    layout.invalidateGeometry()
                    restoreContactSheetViewport()
                    restoreSelectionAfterZoom()
                    revealPendingFocus()
                    refreshMounts(force: true)
                    scheduleViewportPrefetch()
                }
                #if FRAME_REVIEW_PROFILE_PREVIEW
                appliedSnapshot = true
                #endif
            }
        }
        restoreSelectionAfterZoom()
        synchronizeNativeSelection()
        // Rescans can change revisions while leaving the diffable IDs unchanged.
        #if FRAME_REVIEW_PROFILE_PREVIEW
        let visibleStarted = DispatchTime.now().uptimeNanoseconds
        #endif
        let visibleCount = configureVisibleTiles(itemsChanged: changedItems)
        #if FRAME_REVIEW_PROFILE_PREVIEW
        ReviewLatencyProfile.record(
            "\(profileSurface)_visible", index: profileIndex,
            duration: DispatchTime.now().uptimeNanoseconds - visibleStarted, count: visibleCount
        )
        #endif
        revealPendingFocus()
        if changedItems || changedSize {
            scheduleViewportRatings()
            scheduleViewportPrefetch()
        }
    }

    private func gridItemIDs() -> [String] {
        guard let ingestPresentation, !ingestSlotsByID.isEmpty else { return tab.visible.map(\.id) }
        var waiting = tab.plannedIngestSlots
        if ingestPresentation.reverse { waiting.reverse() }
        var nextSlot = waiting.startIndex
        var ids: [String] = []
        var caseSensitiveNames: Bool?
        ids.reserveCapacity(waiting.count + tab.visible.count)
        for capture in tab.visible {
            let stem: String
            if capture.usesFilenameID {
                // Split captures use a full filename as their identity, while the scanner orders them by stem.
                let sensitivity = caseSensitiveNames ?? PhotoLibrary.caseSensitiveNames(at: tab.lease.url)
                caseSensitiveNames = sensitivity
                let stemID = PhotoLibrary.captureID(for: capture.primary.url, caseSensitive: sensitivity)
                stem = IngestGridSlot.sortStem(forCaptureID: stemID)
            } else {
                stem = IngestGridSlot.sortStem(forCaptureID: capture.id)
            }
            while nextSlot < waiting.endIndex {
                let planned = waiting[nextSlot]
                let precedes = ingestPresentation.reverse
                    ? PhotoLibrary.filenameStemPrecedes(stem, planned.sortStem)
                    : PhotoLibrary.filenameStemPrecedes(planned.sortStem, stem)
                guard precedes else { break }
                ids.append(planned.id)
                nextSlot += 1
            }
            ids.append(capture.id)
        }
        ids.append(contentsOf: waiting[nextSlot...].map(\.id))
        return ids
    }

    private static func singleDeletion(from previous: [String], to next: [String]) -> String? {
        guard previous.count == next.count + 1 else { return nil }
        let index = next.indices.first { previous[$0] != next[$0] } ?? next.endIndex
        guard (index..<next.endIndex).allSatisfy({ previous[$0 + 1] == next[$0] }) else { return nil }
        return previous[index]
    }

    private func revealPendingFocus() {
        guard allowsThumbnailWork, pendingLayoutSnapshot == nil,
              let id = pendingFocusReveal, tab.focus == id, view.window != nil,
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

            revealContactSheetFrame(frame, in: viewport)
    }

    func handleGridKey(_ event: NSEvent) -> Bool {
        guard workspace.activeID == tab.id else { return false }
        if event.keyCode == 53, event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
           let window = view.window, workspace.permitsReviewShortcuts(in: window, surfaceMode: surfaceMode),
           scroll.closeFolderShelf() {
            return true
        }
        let previous = tab.focus
        let previousSelection = tab.selection
        guard workspace.handleKey(event, verticalGridStep: verticalStep(for: event), surfaceMode: surfaceMode) else {
            return false
        }
        if tab.focus != previous || tab.selection != previousSelection {
            finishThumbnailZoomForInteraction()
            synchronizeNativeSelection()
            refreshMounts(force: true)
        }
        if let focus = tab.focus, focus != previous, pendingLayoutSnapshot == nil,
           let index = data.indexPath(for: focus), let frame = layout.frame(at: index) {
            scroll.closeFolderShelf()
            previousFocus = focus
            pendingFocusReveal = nil
            // Update the selection and clip origin in the same AppKit event.
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                context.allowsImplicitAnimation = false
                revealContactSheetFrame(frame, in: scroll.documentVisibleRect)
                for case let item as PhotoTile in sheet.visibleItems() {
                    guard let id = item.captureID, let capture = tab.byID[id],
                          id == previous || id == focus || previousSelection.contains(id) != tab.selection.contains(id)
                    else { continue }
                    configure(item, with: capture)
                }
            }
        }
        return true
    }

    private func revealContactSheetFrame(_ frame: CGRect, in viewport: CGRect) {
        guard !viewport.isEmpty, !viewport.contains(frame) else { return }
        let gutter = OriginalAspectGeometry.inset
        let top = frame.minY - gutter
        let bottom = frame.maxY + gutter - viewport.height
        let y = top < bottom || frame.minY < viewport.minY ? top : bottom
        moveViewport(to: CGPoint(x: viewport.minX, y: y))
    }

    private func restoreContactSheetViewport() {
        guard allowsThumbnailWork, pendingLayoutSnapshot == nil, !contactSheetViewportIsReady,
              data.snapshot().numberOfItems > 0 else { return }
        scroll.layoutSubtreeIfNeeded()
        if let y = initialContactSheetViewportY {
            initialContactSheetViewportY = nil
            moveViewport(to: CGPoint(x: scroll.documentVisibleRect.minX, y: y))
        }
        contactSheetViewportIsReady = true
        lastContactSheetViewport = scroll.documentVisibleRect
    }

    func prepareSelectionForZoom(to size: Double) {
        finishThumbnailZoomForInteraction()
        guard workspace.preferences.thumbnailSize != size else { return }
        let previous = pendingSelectionZoom
        pendingSelectionZoom = nil
        guard allowsThumbnailWork, contactSheetViewportIsReady,
              let grid = layout.thumbnailGrid, ContactSheetZoomSizing(width: grid.viewportWidth).side(forPreference: size) != grid.side,
              let id = tab.focus, tab.selection.contains(id) else { return }
        if pendingLayoutSnapshot == nil {
            guard let anchor = selectionZoomAnchor(in: scroll.documentVisibleRect, frameAt: layout.frame(at:)) else { return }
            pendingSelectionZoom = (size, anchor)
        } else if let previous, previous.anchor.id == id {
            pendingSelectionZoom = (size, previous.anchor)
        }
    }

    private func restoreSelectionAfterZoom() {
        guard pendingLayoutSnapshot == nil, let zoom = pendingSelectionZoom, zoom.size == layout.preferredWidth else { return }
        pendingSelectionZoom = nil
        guard allowsThumbnailWork, workspace.activeTab === tab,
              tab.focus == zoom.anchor.id, tab.selection.contains(zoom.anchor.id),
              let index = data.indexPath(for: zoom.anchor.id) else { return }
        scroll.layoutSubtreeIfNeeded()
        scrollToZoomAnchor(zoom.anchor, at: index)
    }

    func zoomThumbnailsFromKeyboard(by steps: Int) -> Bool {
        guard allowsThumbnailWork, contactSheetViewportIsReady else { return false }
        if thumbnailPinch != nil { finishThumbnailPinch() }
        if keyboardZoomSettlement == nil, layout.setPreferredWidth(workspace.preferences.thumbnailSize) {
            scroll.layoutSubtreeIfNeeded()
            restoreSelectionAfterZoom()
        }
        guard let current = layout.thumbnailGrid else { return false }
        let sizing = ContactSheetZoomSizing(width: current.viewportWidth)
        let size = ContactSheetZoomSizing.keyboardSize(from: current.side, by: steps)
        guard sizing.side(forPreference: size) != current.side else { return true }

        pendingSelectionZoom = nil
        if thumbnailZoomPreview == nil {
            viewportResizeContext = nil
            let viewport = scroll.documentVisibleRect
            let center = CGPoint(x: viewport.midX, y: viewport.midY)
            beginThumbnailZoom(around: selectionZoomAnchor(in: viewport, frameAt: layout.frame(at:)) ?? thumbnailAnchor(at: center))
        }
        keyboardZoomSettlement?.cancel()
        keyboardZoomSettlement = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(90)) }
            catch { return }
            self?.settleThumbnailZoom()
        }
        renderThumbnailZoom(to: size, anchor: thumbnailZoomPreview?.anchor)
        return true
    }

    private func selectionZoomAnchor(
        in viewport: CGRect, frameAt: (IndexPath) -> CGRect?
    ) -> ThumbnailResizeAnchor? {
        guard let id = tab.focus, tab.selection.contains(id),
              let index = data.indexPath(for: id), let frame = frameAt(index) else { return nil }
        let visible = frame.intersection(viewport)
        guard !visible.isEmpty else { return nil }
        return ThumbnailResizeAnchor(id: id, frame: frame, pointY: visible.midY, viewport: viewport)
    }

    func handleThumbnailPinch(_ event: NSEvent) -> Bool {
        guard allowsThumbnailWork, workspace.activeID == tab.id, !workspace.isQuitting,
              let window = view.window, workspace.permitsReviewInteraction(in: window) else {
            if thumbnailPinch != nil { finishThumbnailPinch() }
            return false
        }
        let phase = event.phase
        if phase.contains(.cancelled) {
            finishThumbnailPinch()
            return true
        }

        // Remaining events from an interrupted gesture cannot start a new resize.
        if phase.contains(.began) {
            finishThumbnailZoomForInteraction()
            guard let grid = layout.thumbnailGrid else { return true }
            let point = sheet.convert(event.locationInWindow, from: nil)
            let viewport = scroll.documentVisibleRect
            let sizing = ContactSheetZoomSizing(width: grid.viewportWidth)
            pendingSelectionZoom = nil
            let anchor = thumbnailAnchor(at: point)
            let cursorOffsetY = anchor.map { $0.viewportY - (point.y - viewport.minY) } ?? 0
            thumbnailPinch = ThumbnailPinch(startingSide: grid.side, sizing: sizing, cursorOffsetY: cursorOffsetY,
                                            anchor: anchor, requestedSide: grid.side)
        }

        guard var pinch = thumbnailPinch else { return true }
        let previousSide = pinch.requestedSide
        let magnification = event.magnification
        if magnification.isFinite, magnification != 0 {
            pinch.requestedSide = pinch.sizing.side(forPreference: pinch.requestedSide * (1 + 1.3 * magnification))
        }
        let previousY = pinch.anchor?.viewportY
        let point = sheet.convert(event.locationInWindow, from: nil)
        let viewport = scroll.documentVisibleRect
        if viewport.contains(point) {
            pinch.anchor?.viewportY = point.y - viewport.minY + pinch.cursorOffsetY
        }
        thumbnailPinch = pinch
        if phase.contains(.ended) {
            finishThumbnailPinch()
        } else if pinch.requestedSide != previousSide || (thumbnailZoomPreview != nil && pinch.anchor?.viewportY != previousY) {
            requestPinchFrame(pinch)
        }
        return true
    }

    private func thumbnailAnchor(at point: CGPoint) -> ThumbnailResizeAnchor? {
        let viewport = scroll.documentVisibleRect
        let columnCenter = layout.thumbnailGrid.map { grid in
            grid.x(of: grid.column(nearestTo: point.x)) + grid.side / 2
        } ?? point.x
        let tile = sheet.indexPathForItem(at: point).flatMap { indexPath in
            layout.frame(at: indexPath).map { (indexPath: indexPath, frame: $0) }
        } ?? layout.itemFrames(in: viewport).min {
            (abs($0.frame.midY - point.y), abs($0.frame.midX - columnCenter))
                < (abs($1.frame.midY - point.y), abs($1.frame.midX - columnCenter))
        }
        guard let tile, !tile.frame.isEmpty, let id = data.itemIdentifier(for: tile.indexPath) else { return nil }
        return ThumbnailResizeAnchor(id: id, frame: tile.frame, pointY: point.y, viewport: viewport)
    }

    private func thumbnailTile(for id: String) -> PhotoTile? {
        guard let index = data.indexPath(for: id), let item = sheet.item(at: index) as? PhotoTile,
              item.captureID == id else { return nil }
        return item
    }

    private func beginThumbnailZoom(around anchor: ThumbnailResizeAnchor?) {
        guard thumbnailZoomPreview == nil else { return }
        let item = anchor.flatMap { thumbnailTile(for: $0.id) }
        thumbnailZoomOverlay.begin(with: item?.thumbnailMetadata)
        let pixels = (visibleThumbnailRendition ?? thumbnailRendition()).pixels
        let thumbnail = item?.request.flatMap { request in
            item?.thumbnailImage.map { image in (request, image) }
        }
        thumbnailZoomPreview = ThumbnailZoomPreview(anchor: anchor, pixels: pixels, thumbnail: thumbnail)
        cancelViewportRatings()
        viewportPrefetch?.cancel()
        viewportPrefetch = nil
        cancelImagePrefetch()
    }

    private func requestPinchFrame(_ pinch: ThumbnailPinch) {
        if let link = thumbnailZoomDisplayLink {
            link.isPaused = false
            return
        }
        // Present the first change immediately, then coalesce input at the display cadence.
        renderPinch(pinch)
        guard thumbnailPinch != nil, view.window?.occlusionState.contains(.visible) == true else { return }
        let link = sheet.displayLink(target: self, selector: #selector(displayThumbnailPinch(_:)))
        link.isPaused = true
        link.add(to: .main, forMode: .common)
        thumbnailZoomDisplayLink = link
    }

    @objc private func displayThumbnailPinch(_ link: CADisplayLink) {
        link.isPaused = true
        if let pinch = thumbnailPinch { renderPinch(pinch) }
    }

    private func renderPinch(_ pinch: ThumbnailPinch) {
        guard let current = layout.thumbnailGrid, current.viewportWidth == pinch.sizing.width else { return }
        let changesSize = pinch.requestedSide != current.side
        guard changesSize || thumbnailZoomPreview != nil else { return }
        beginThumbnailZoom(around: pinch.anchor)
        let size = changesSize ? pinch.requestedSide : layout.preferredWidth
        renderThumbnailZoom(to: size, anchor: pinch.anchor)
    }

    private func renderThumbnailZoom(to size: Double, anchor: ThumbnailResizeAnchor?) {
        guard allowsThumbnailWork, !scroll.contentView.bounds.isEmpty else { return }
        let index = anchor.flatMap { data.indexPath(for: $0.id) }
        NSAnimationContext.runAnimationGroup { context in
            context.allowsImplicitAnimation = false
            layout.zoomPreviewAnchor = index
            if layout.setPreferredWidth(size) {
                // Update the clip's scroll limits now and let AppKit lay out tile views for display.
                let documentSize = layout.collectionViewContentSize
                if sheet.frame.size != documentSize { sheet.setFrameSize(documentSize) }
            }
            if let anchor, let index, thumbnailZoomPreview != nil { scrollToZoomAnchor(anchor, at: index) }
            guard let preview = thumbnailZoomPreview, let grid = layout.thumbnailGrid else { return }
            let viewport = scroll.documentVisibleRect
            thumbnailZoomOverlay.present(in: scroll.contentView.frame, viewport: viewport, grid: grid,
                                         items: layout.itemFrames(in: viewport), anchor: index, image: preview.thumbnail?.image)
        }
    }

    private func scrollToZoomAnchor(_ anchor: ThumbnailResizeAnchor, at index: IndexPath) {
        guard let frame = layout.frame(at: index) else { return }
        if pendingFocusReveal == anchor.id { pendingFocusReveal = nil }
        let y = frame.minY + anchor.fractionY * frame.height - anchor.viewportY
        moveViewport(to: CGPoint(x: 0, y: y))
    }

    private func finishThumbnailPinch() {
        guard let pinch = thumbnailPinch else { return }
        renderPinch(pinch)
        if let grid = layout.thumbnailGrid, grid.viewportWidth == pinch.sizing.width, grid.side != pinch.startingSide {
            workspace.commitContactSheetThumbnailSize(layout.preferredWidth)
        }
        settleThumbnailZoom()
    }

    func finishThumbnailZoomForInteraction() {
        viewportResizeContext = nil
        guard liveZoomSize != nil else { return }
        if thumbnailPinch != nil { finishThumbnailPinch() }
        else { settleThumbnailZoom() }
    }

    private func settleThumbnailZoom() {
        let restoresTileViews = !thumbnailZoomOverlay.isHidden
        stopThumbnailZoom()
        if restoresTileViews { scroll.layoutSubtreeIfNeeded() }
        refreshContactSheetRenditionIfNeeded()
        scheduleViewportRatings()
        scheduleViewportPrefetch()
    }

    fileprivate func stopThumbnailZoom() {
        let keyboardSize = keyboardZoomSettlement == nil ? nil : layout.preferredWidth
        keyboardZoomSettlement?.cancel()
        keyboardZoomSettlement = nil
        let wasPinching = thumbnailPinch != nil
        thumbnailPinch = nil
        thumbnailZoomDisplayLink?.invalidate()
        thumbnailZoomDisplayLink = nil
        if thumbnailZoomPreview != nil {
            thumbnailZoomPreview = nil
            thumbnailZoomOverlay.dismiss()
            layout.zoomPreviewAnchor = nil
            visibleThumbnailRendition = nil
            if contactSheetViewportIsReady { tab.contactSheetViewportY = max(0, scroll.documentVisibleRect.minY) }
            if !contactSheetSplitIsResizing { clearContactSheetSplitRendition() }
        }
        if let keyboardSize { workspace.commitContactSheetThumbnailSize(keyboardSize) }
        else if wasPinching { layout.setPreferredWidth(workspace.preferences.thumbnailSize) }
    }

    private static func thumbnailPixelBucket(for extent: CGFloat, scale: CGFloat) -> Int {
        let size = Int(min(CGFloat(MediaPipeline.maximumGridThumbnailPixelSize), (extent * scale).rounded(.up)))
        return max(128, ((size + 63) / 64) * 64)
    }

    private func thumbnailRendition() -> ThumbnailRendition {
        let scale = view.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let pixels: Int
        if let thumbnailZoomPreview {
            pixels = thumbnailZoomPreview.pixels
        } else if let contactSheetSplitPixels {
            pixels = contactSheetSplitPixels
        } else {
            let side = layout.thumbnailSide ?? layout.preferredWidth
            pixels = Self.thumbnailPixelBucket(for: side, scale: scale)
        }
        return ThumbnailRendition(
            pixels: pixels,
            pairedJPEG: workspace.preferences.preferPairedJPEG,
            lease: ObjectIdentifier(lease)
        )
    }

    func verticalStep(for event: NSEvent) -> Int? {
        guard event.keyCode == 125 || event.keyCode == 126,
              let focus = tab.focus, let index = data.indexPath(for: focus)?.item else { return nil }
        let direction = event.keyCode == 125 ? 1 : -1
        guard !ingestSlotsByID.isEmpty, let position = tab.position[focus] else {
            return layout.verticalDestination(from: index, step: direction).map { $0 - index } ?? 0
        }
        var current = index
        while let next = layout.verticalDestination(from: current, step: direction) {
            if let id = data.itemIdentifier(for: IndexPath(item: next, section: 0)), let nextPosition = tab.position[id] {
                return nextPosition - position
            }
            current = next
        }
        return 0
    }

    private func moveViewport(to origin: CGPoint) {
        let clip = scroll.contentView
        let proposed = CGRect(origin: origin, size: clip.bounds.size)
        let adjusted = clip.constrainBoundsRect(proposed).origin
        guard adjusted != clip.bounds.origin else { return }
        clip.scroll(to: adjusted)
        scroll.reflectScrolledClipView(clip)
    }

    var acceptsContactSheetScrolling: Bool {
        allowsThumbnailWork && workspace.activeTab === tab && !workspace.hasReviewModal
    }

    func scrollContactSheet(by distance: CGFloat) {
        let origin = scroll.documentVisibleRect.origin
        moveViewport(to: CGPoint(x: origin.x, y: origin.y + distance))
    }

    var folderShelfIsOpen: Bool { tab.folderDrawer.isOpen }

    func setFolderShelfVisible(_ visible: Bool) {
        if visible { tab.folderDrawer.show(in: tab, workspace: workspace) }
        else { tab.folderDrawer.hide() }
    }

    private func configure(_ item: PhotoTile, for id: String) {
        if let capture = tab.byID[id], tab.position[id] != nil {
            configure(item, with: capture)
        } else if let slot = ingestSlotsByID[id] {
            item.showPendingIngest(filename: slot.filename)
        }
    }

    private func configureAccessibilitySelection(_ item: PhotoTile, id: String) {
        item.accessibilitySelect = { [weak self] in
            guard let self, workspace.activeTab === tab, !workspace.hasReviewModal else { return }
            // An accessibility press should move the keyboard into photos just like a click.
            sheet.window?.makeFirstResponder(sheet)
            finishThumbnailZoomForInteraction()
            selectFrame(id)
        }
    }

    private func configure(_ item: PhotoTile, with capture: PhotoCapture, rendition: ThumbnailRendition? = nil) {
        let id = capture.id
        #if FRAME_REVIEW_PROFILE_PREVIEW
        let loads = item.profileLoads
        #endif
        let request: ReviewImageRequest?
        if allowsThumbnailWork {
            let rendition = rendition ?? thumbnailRendition()
            request = reviewRequest(
                capture, representation: .thumbnail, pixels: rendition.pixels, pairedJPEG: rendition.pairedJPEG
            )
        } else {
            request = nil
        }

        item.imageReady = { [weak self, weak item] in
            guard let self else { return }
            if thumbnailZoomPreview?.anchor?.id == id, let item, item.captureID == id,
               let request = item.request, let image = item.thumbnailImage {
                thumbnailZoomPreview?.thumbnail = (request, image)
                thumbnailZoomOverlay.setPhoto(image)
            }
            if !displayedThumbnail {
                displayedThumbnail = true
                workspace.signposter.emitEvent("FirstThumbnailLayerAssignment")
            }
            if let profile = tab.folderOpenProfile, let index = tab.position[id] {
                profile.recordThumbnail(at: index)
            }
        }
        configureAccessibilitySelection(item, id: id)
        let previewImage = thumbnailZoomPreview?.anchor?.id == id ? thumbnailZoomPreview?.thumbnail : nil
        let entry = workspace.marksStore.entry(for: id)
        let selected = tab.selection.contains(id)
        let focused = tab.focus == id
        item.show(
            capture: capture, request: request, mark: entry.displayMark ?? LocalMark(),
            rating: entry.displayedRating, selected: selected, focused: focused, workspace: workspace, lease: lease, tab: tab,
            retainedThumbnail: previewImage?.request == request ? previewImage?.image : nil,
            deferThumbnailUpgrade: { [weak self] in
                guard let time = self?.lastSweepTime else { return false }
                return ProcessInfo.processInfo.systemUptime - time < 0.12
            }
        )
        #if FRAME_REVIEW_PROFILE_PREVIEW
        if item.profileLoads != loads { profileThumbnail("load", capture) }
        #endif
    }

    private func synchronizeNativeSelection() {
        guard pendingLayoutSnapshot == nil, !applyingSelection, mirroredSelection != tab.selection else { return }
        applyingSelection = true
        defer { applyingSelection = false }
        // The diffable source includes planned ingest slots, so sheet indexes can differ from tab.position.
        let paths = Set(tab.selection.compactMap { id -> IndexPath? in
            guard tab.position[id] != nil else { return nil }
            return data.indexPath(for: id)
        })
        mirroredSelection = tab.selection
        if sheet.selectionIndexPaths != paths { sheet.selectionIndexPaths = paths }
    }

    func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
        acceptNativeSelection()
    }

    func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) {
        acceptNativeSelection()
    }

    private func acceptNativeSelection() {
        guard !applyingSelection, pendingLayoutSnapshot == nil, workspace.activeTab === tab else { return }
        mirroredSelection = nil
        guard !workspace.hasReviewModal, tab.canReviewPhotos else { synchronizeNativeSelection(); return }
        let ids = Set(sheet.selectionIndexPaths.compactMap { capture(at: $0)?.id })
        if ids != tab.visibleSelectionIDs {
            workspace.applySheetSelection(ids, in: tab)
        }
        synchronizeNativeSelection()
    }

    private func refreshMounts(force: Bool = false) {
        guard allowsThumbnailWork, thumbnailZoomPreview == nil else { return }
        mounts.update(grid: layout.thumbnailGrid, viewport: scroll.documentVisibleRect, ids: gridIDs,
                      selection: tab.selection, focus: tab.focus, force: force)
    }

    @discardableResult
    private func configureVisibleTiles(itemsChanged: Bool = false) -> Int {
        guard allowsThumbnailWork, thumbnailZoomPreview == nil else { return 0 }
        let rendition = thumbnailRendition()
        let marks = workspace.marksStore.tileRevision
        let rename = workspace.transferWorkflow.presentedRename.map(ObjectIdentifier.init)
        let selectionOnly = !itemsChanged && visibleThumbnailRendition == rendition &&
            visibleMarks == marks && visibleRename == rename && visibleCaptureGeneration == tab.captureGeneration
        visibleMarks = marks
        visibleRename = rename
        visibleCaptureGeneration = tab.captureGeneration
        visibleThumbnailRendition = rendition
        reconcileImagePrefetch(for: rendition)
        refreshMounts(force: true)
        let selected = tab.selection
        let focus = tab.focus
        let visibleItems = sheet.visibleItems()
        for case let item as PhotoTile in visibleItems {
            if selectionOnly, let id = item.captureID,
               item.matchesSelection(selected: selected.contains(id), focused: focus == id) {
                continue
            }
            if let id = item.captureID, tab.position[id] != nil, let capture = tab.byID[id] {
                configure(item, with: capture, rendition: rendition)
            } else if let index = sheet.indexPath(for: item), let id = data.itemIdentifier(for: index) {
                configure(item, for: id)
            }
        }
        return visibleItems.count
    }

    #if FRAME_REVIEW_PROFILE_PREVIEW
    private func profileThumbnail(_ event: String, _ capture: PhotoCapture) {
        let window = view.window
        let state = window?.isMiniaturized == true ? 2 : (window?.isVisible == true ? 1 : 0)
        let surface = "grid"
        ReviewLatencyProfile.record("\(surface)_thumbnail_\(event)", index: tab.position[capture.id] ?? -1, count: state)
    }
    #endif

    func beginFilenameEditing(at index: IndexPath, event: NSEvent) -> Bool {
        guard let capture = capture(at: index), workspace.renameProblem(for: [capture], in: tab) == nil,
              let item = sheet.item(at: index) as? PhotoTile else { return false }
        return item.beginFilenameEditing(with: event, filename: workspace.displayFilename(for: capture)) { [weak self] name in
            guard let self else { return }
            workspace.renamePhotoInline(capture, name: name, in: tab)
        }
    }

    func capture(at index: IndexPath) -> PhotoCapture? {
        data.itemIdentifier(for: index).flatMap { tab.byID[$0] }
    }

    func dragImage(for capture: PhotoCapture) -> NSImage? {
        guard let index = data.indexPath(for: capture.id), let item = sheet.item(at: index) as? PhotoTile
        else { return nil }
        return item.dragImage
    }

    func choose(at index: IndexPath, modifiers: NSEvent.ModifierFlags, opensPreview: Bool = false) {
        guard let capture = capture(at: index), tab.position[capture.id] != nil else { return }
        if opensPreview {
            selectFrame(capture.id, modifiers: modifiers) { [weak self] in self?.workspace.openPreview() }
        } else {
            selectFrame(capture.id, modifiers: modifiers)
        }
    }

    func selectFrame(
        _ id: PhotoCapture.ID, modifiers: NSEvent.ModifierFlags = [],
        afterSelection: (@MainActor () -> Void)? = nil
    ) {
        workspace.select(id, modifiers: modifiers, surfaceMode: surfaceMode, afterSelection: afterSelection)
        synchronizeNativeSelection()
    }

    var canReorderArrangement: Bool {
        surfaceMode == .grid && pendingLayoutSnapshot == nil && layoutGeneration == tab.layoutGeneration &&
            workspace.canReorderArrangement(in: tab)
    }

    func arrangementItem(at index: IndexPath) -> String? {
        guard canReorderArrangement, let id = data.itemIdentifier(for: index), tab.position[id] == index.item else { return nil }
        return id
    }

    func arrangementTarget(at point: NSPoint) -> ArrangementDropTarget? {
        let viewport = scroll.documentVisibleRect
        guard viewport.contains(point) else { return nil }
        let nearbyTiles = layout.itemFrames(in: viewport.insetBy(dx: 0, dy: -OriginalAspectGeometry.spacing))
            .map { ($0.indexPath.item, $0.frame) }
        guard let gap = layout.thumbnailGrid?.horizontalGap else { return nil }
        return ArrangementDropTarget(point: point, tiles: nearbyTiles, horizontalGap: gap)
    }

    func scrollArrangement(toward point: NSPoint) -> Bool {
        let viewport = scroll.documentVisibleRect
        guard viewport.contains(point) else { return false }
        let edge = min(32, viewport.height / 4)
        let top = point.y - viewport.minY
        let bottom = viewport.maxY - point.y
        let offset = top < edge ? top - edge : bottom < edge ? edge - bottom : 0
        guard offset != 0 else { return false }
        moveViewport(to: CGPoint(x: viewport.minX, y: viewport.minY + offset))
        return scroll.documentVisibleRect.origin != viewport.origin
    }

    func collectionView(_ collectionView: NSCollectionView, willDisplay item: NSCollectionViewItem, forRepresentedObjectAt indexPath: IndexPath) {
        if let item = item as? PhotoTile, let id = data.itemIdentifier(for: indexPath) {
            item.applyWindowContrast(windowContrast)
            configure(item, for: id)
        }
    }

    func collectionView(_ collectionView: NSCollectionView, shouldSelectItemsAt indexPaths: Set<IndexPath>) -> Set<IndexPath> {
        guard !ingestSlotsByID.isEmpty else { return indexPaths }
        return indexPaths.filter { capture(at: $0) != nil }
    }

    func collectionView(_ collectionView: NSCollectionView, didEndDisplaying item: NSCollectionViewItem, forRepresentedObjectAt indexPath: IndexPath) {
        if item.view === contextTile { endMenuOutline() }
        (item as? PhotoTile)?.cancelVisible()
    }

    func collectionView(_ collectionView: NSCollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
        prefetchThumbnails(at: indexPaths, limit: 20)
    }

    private func prefetchThumbnails(at indexPaths: [IndexPath], limit: Int) {
        guard allowsThumbnailWork, thumbnailZoomPreview == nil else { return }
        let rendition = thumbnailRendition()
        reconcileImagePrefetch(for: rendition)
        let pipeline = workspace.media
        let lease = self.lease
        var remaining = limit - prefetch.count
        for index in indexPaths {
            guard remaining > 0 else { break }
            guard let id = data.itemIdentifier(for: index), prefetch[id] == nil,
                  let capture = tab.byID[id] else { continue }
            let request = reviewRequest(
                capture, representation: .thumbnail, pixels: rendition.pixels, pairedJPEG: rendition.pairedJPEG
            )
            if pipeline.peekCachedGridThumbnail(for: request) != nil {
                continue
            }
            remaining -= 1
            #if FRAME_REVIEW_PROFILE_PREVIEW
            profileThumbnail("prefetch", capture)
            #endif
            prefetch[id] = Task(priority: .utility) { [weak self] in
                _ = try? await pipeline.image(for: request, priority: .prefetch)
                withExtendedLifetime(lease) {}
                guard !Task.isCancelled, let self else { return }
                prefetch.removeValue(forKey: id)

            }
        }
    }

    func collectionView(_ collectionView: NSCollectionView, cancelPrefetchingForItemsAt indexPaths: [IndexPath]) {
        for index in indexPaths {
            if let id = data.itemIdentifier(for: index) { prefetch.removeValue(forKey: id)?.cancel() }
        }
    }

    func cancelPrefetch() {
        viewportPrefetch?.cancel()
        viewportPrefetch = nil
        lastPrefetchViewport = nil
        lastScrollSample = nil
        lastSweepTime = nil
        cancelImagePrefetch()
        cancelViewportRatings()
        if !contactSheetSplitIsResizing { clearContactSheetSplitRendition() }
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

    private func scheduleViewportPrefetch() {
        guard allowsThumbnailWork, thumbnailZoomPreview == nil,
              pendingLayoutSnapshot == nil, viewportPrefetch == nil else { return }
        viewportPrefetch = Task(priority: .utility) { [weak self] in
            do { try await Task.sleep(for: .milliseconds(24)) }
            catch { return }
            guard let self, !Task.isCancelled else { return }
            viewportPrefetch = nil
            prefetchViewportNeighbors()
        }
    }

    private func prefetchViewportNeighbors() {
        guard allowsThumbnailWork, pendingLayoutSnapshot == nil else { return }
        let viewport = scroll.documentVisibleRect
        guard !viewport.isEmpty, tab.visible.count > 1 else { return }
        let movingUp = lastPrefetchViewport.map { viewport.minY < $0.minY - 1 } == true
        lastPrefetchViewport = viewport
        let above = viewport.height * (movingUp ? 1.7 : 0.6)
        let below = viewport.height * (movingUp ? 0.6 : 1.7)
        let nearby = CGRect(x: viewport.minX, y: viewport.minY - above, width: viewport.width,
                            height: viewport.height + above + below)
        let candidates = layout.itemFrames(in: nearby)
        let retained = Set(candidates.compactMap { data.itemIdentifier(for: $0.indexPath) })
        for id in prefetch.keys.filter({ !retained.contains($0) }) {
            prefetch.removeValue(forKey: id)?.cancel()
        }
        let queued = candidates.compactMap { candidate -> (indexPath: IndexPath, distance: CGFloat, x: CGFloat)? in
            let frame = candidate.frame
            guard !frame.intersects(viewport) else { return nil }
            let distance = frame.maxY <= viewport.minY ? (viewport.minY - frame.maxY) * (movingUp ? 1 : 2)
                : (frame.minY - viewport.maxY) * (movingUp ? 2 : 1)
            return (candidate.indexPath, distance, frame.minX)
        }.sorted { ($0.distance, $0.x) < ($1.distance, $1.x) }
        let pixels = thumbnailRendition().pixels
        let limit = min(120, max(24, 6_000_000 / (pixels * pixels)))
        prefetchThumbnails(at: queued.map(\.indexPath), limit: limit)
    }

    @objc private func viewportDidChange(_ notification: Notification) {
        let viewport = scroll.documentVisibleRect
        let previous = lastContactSheetViewport
        lastContactSheetViewport = viewport
        let previousThumbnailSize = layout.preferredWidth
        layout.updateViewportSize(scroll.contentView.bounds.size)
        if notification.name == NSView.frameDidChangeNotification,
           !thumbnailZoomOverlay.isHidden, thumbnailZoomOverlay.frame != scroll.contentView.frame {
            stopThumbnailZoom()
        }
        if let previous, previous.width != viewport.width {
            restoreViewportAfterReflow(from: previous, to: viewport, previousThumbnailSize: previousThumbnailSize)
        }
        guard thumbnailZoomPreview == nil else { return }
        refreshMounts()
        if contactSheetViewportIsReady, pendingLayoutSnapshot == nil {
            let viewport = scroll.documentVisibleRect
            let y = max(0, viewport.minY)
            tab.contactSheetViewportY = y
            if notification.name == NSView.boundsDidChangeNotification, viewport.height > 0 {
                noteVerticalScroll(to: y, viewportHeight: viewport.height)
            }
        }
        scheduleViewportRatings()
        scheduleViewportPrefetch()
    }

    private func restoreViewportAfterReflow(from previous: CGRect, to viewport: CGRect, previousThumbnailSize: CGFloat) {
        guard allowsThumbnailWork, contactSheetViewportIsReady, pendingLayoutSnapshot == nil,
              workspace.activeTab === tab, !previous.isEmpty, !viewport.isEmpty else { return }
        let previousGrid = ContactSheetZoomSizing(width: previous.width).grid(forPreference: previousThumbnailSize)
        let currentGrid = ContactSheetZoomSizing(width: viewport.width).grid(forPreference: layout.preferredWidth)
        guard previousGrid.columns != currentGrid.columns || previousGrid.side != currentGrid.side else { return }

        let now = ProcessInfo.processInfo.systemUptime
        let anchor = if let context = viewportResizeContext, context.focus == tab.focus,
                        scroll.inLiveResize || contactSheetSplitIsResizing || now - context.time < 0.25 {
            Optional(context.anchor)
        } else {
            captureViewportResizeAnchor(in: previous, thumbnailSize: previousThumbnailSize)
        }
        guard var anchor, let index = data.indexPath(for: anchor.id) else { return }
        viewportResizeContext = (anchor, tab.focus, now)

        // The old document can have very different scroll limits after the rows wrap.
        lastScrollSample = nil
        let documentSize = layout.collectionViewContentSize
        if sheet.frame.size != documentSize { sheet.setFrameSize(documentSize) }
        anchor.viewportY = min(anchor.viewportY, max(0, scroll.documentVisibleRect.height - 1))
        scrollToZoomAnchor(anchor, at: index)
    }

    private func captureViewportResizeAnchor(in viewport: CGRect, thumbnailSize: CGFloat) -> ThumbnailResizeAnchor? {
        guard sheet.numberOfSections > 0 else { return nil }
        // AppKit may already have prepared the new layout by the time the clip view posts its resize.
        let geometry = OriginalAspectGeometry(itemCount: sheet.numberOfItems(inSection: 0), viewportExtent: viewport.width,
                                              preferredWidth: thumbnailSize, aspectRatioAtIndex: { _ in nil })
        if let selection = selectionZoomAnchor(in: viewport, frameAt: { geometry.frame(at: $0.item) }) {
            return selection
        }
        guard let grid = geometry.contactSheet else { return nil }
        func distanceToCenter(_ item: Int) -> CGFloat {
            let frame = grid.frame(at: item)
            return hypot(frame.midX - viewport.midX, frame.midY - viewport.midY)
        }
        guard let item = geometry.items(in: viewport).min(by: { distanceToCenter($0) < distanceToCenter($1) }),
              let id = data.itemIdentifier(for: IndexPath(item: item, section: 0)) else { return nil }
        let frame = grid.frame(at: item)
        return ThumbnailResizeAnchor(id: id, frame: frame, pointY: frame.intersection(viewport).midY, viewport: viewport)
    }

    private func noteVerticalScroll(to y: CGFloat, viewportHeight: CGFloat) {
        guard lastScrollSample?.y != y else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if let previous = lastScrollSample {
            let distance = abs(y - previous.y)
            let elapsed = now - previous.time
            if distance >= viewportHeight / 2 ||
                (elapsed < 0.15 && distance > max(24, viewportHeight * 4 * elapsed)) {
                lastSweepTime = now
            }
        }
        lastScrollSample = (y, now)
    }

    private func cancelViewportRatings() {
        viewportRatingBatch?.cancel()
        viewportRatingBatch = nil
    }

    func capturesInViewport() -> [PhotoCapture] {
        guard allowsThumbnailWork, isViewLoaded, view.window != nil else { return [] }
        let viewport = sheet.visibleRect
        return sheet.indexPathsForVisibleItems().sorted { $0.item < $1.item }.compactMap { index in
            guard let frame = layout.frame(at: index), frame.intersects(viewport),
                  let id = data.itemIdentifier(for: index) else { return nil }
            return tab.byID[id]
        }
    }

    private func scheduleViewportRatings() {
        cancelViewportRatings()
        guard allowsThumbnailWork, thumbnailZoomPreview == nil, !tab.visible.isEmpty,
              isViewLoaded, view.window != nil else { return }
        viewportRatingBatch = Task(priority: .utility) { [weak self] in
            do { try await Task.sleep(for: .milliseconds(160)) }
            catch { return }
            guard let self, !Task.isCancelled else { return }
            await workspace.loadViewportReviewMarks(capturesInViewport(), in: tab)
        }
    }

    func contextMenu(at index: IndexPath) -> NSHostingMenu<PhotoContextMenu>? {
        guard !workspace.hasReviewModal, workspace.activeID == tab.id,
              let id = data.itemIdentifier(for: index), let position = tab.position[id] else {
            return nil
        }
        let capture = tab.visible[position]
        let actions = PhotoContextActions(workspace: workspace, tab: tab, capture: capture, window: .contactSheet)
        let menu = NSHostingMenu(rootView: PhotoContextMenu(actions: actions))
        endMenuOutline()
        if !tab.selection.contains(id), let tile = sheet.item(at: index)?.view {
            trackedMenu = menu
            contextTile = tile
            let notifications = NotificationCenter.default
            notifications.addObserver(self, selector: #selector(beginMenuOutline), name: NSMenu.didBeginTrackingNotification, object: menu)
            notifications.addObserver(self, selector: #selector(endMenuOutline), name: NSMenu.didEndTrackingNotification, object: menu)
        }
        return menu
    }

    @objc private func beginMenuOutline() {
        guard let tile = contextTile else { return }
        tile.effectiveAppearance.performAsCurrentDrawingAppearance {
            tile.layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.75).cgColor
        }
        tile.layer?.borderWidth = 1.5
    }

    @objc private func endMenuOutline() {
        contextTile?.layer?.borderWidth = 0
        if let menu = trackedMenu { NotificationCenter.default.removeObserver(self, name: nil, object: menu) }
        trackedMenu = nil
        contextTile = nil
    }
}
