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

private func reviewSource(_ capture: PhotoCapture, pairedJPEG: Bool) -> PhotoFile {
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
    let marks: [String: LocalMark]
    let ratings: [String: Int]
    let labels: [String: String]
    let thumbnailSize: Double
    let preferPairedJPEG: Bool
    var ingestPresentation: IngestGridPresentation? = nil
    @Environment(\.reviewSplitIsResizing) private var isSplitResizing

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
        controller.surfaceMode = surfaceMode
        controller.lease = lease
        controller.setNativeSplitResizing(isSplitResizing)
        controller.update(generation: layout, size: thumbnailSize, revealRequest: revealRequest,
                          ingestPresentation: ingestPresentation)
    }

    static func dismantleNSViewController(_ controller: GridController, coordinator: ()) {
        controller.removePhotoNavigationFocus()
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
final class GridController: NSViewController, NSCollectionViewDelegate, NSCollectionViewPrefetching {
    private struct ThumbnailRendition: Equatable {
        let pixels: Int
        let pairedJPEG: Bool
        let lease: ObjectIdentifier
    }

    private struct ThumbnailResizeAnchor {
        let id: String
        let verticalFraction: CGFloat
        let viewportOffset: CGFloat
    }

    let workspace: Workspace
    let tab: ReviewTab
    var surfaceMode: ReviewMode
    var lease: FolderLease

    private let sheet = GridSurface()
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
    private var currentSize: Double = 174
    private var thumbnailPinch: (scale: ContactSheetThumbnailPinch, anchor: ThumbnailResizeAnchor?)?
    private var pendingPinchResize: (width: Double, anchor: ThumbnailResizeAnchor)?
    private var firstDisplay = true
    private var displayedThumbnail = false
    private var contactSheetSplitIsResizing = false
    private var contactSheetSplitPixels: Int?
    private var contactSheetSplitSettlement: Task<Void, Never>?
    private weak var observedContactSheetWindow: NSWindow?
    private var contactSheetAllowsThumbnailWork = false
    private let itemName = NSUserInterfaceItemIdentifier("FrameReviewPhotoTile")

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
        sheet.backgroundColors = [.clear]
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
        layout.updateViewportSize(scroll.contentSize)

            refreshContactSheetRenditionIfNeeded()
        revealPendingFocus()
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        removePhotoNavigationFocus()
        contactSheetViewportIsReady = false
        scroll.closeFolderShelf()
        sheet.cancelArrangementPointer()
        resetThumbnailPinch()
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
            update(generation: tab.layoutGeneration, size: workspace.preferences.thumbnailSize,
                   revealRequest: tab.contactSheetReveal, ingestPresentation: tab.ingestGridPresentation)
            scheduleViewportRatings()
        } else {
            scroll.closeFolderShelf()
            sheet.cancelArrangementPointer()
            resetThumbnailPinch()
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
        generation: Int, size: Double, revealRequest: ContactSheetRevealRequest? = nil,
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
        let changedSize = currentSize != size
        let changedIngestPresentation = ingestPresentation != self.ingestPresentation
        let changedItems = generation != layoutGeneration || changedIngestPresentation
        if changedSize, !contactSheetSplitIsResizing { clearContactSheetSplitRendition() }
        currentSize = size

        let resizeAnchor = pendingPinchResize?.width == size ? pendingPinchResize?.anchor : nil
        if pendingPinchResize != nil, size == workspace.preferences.thumbnailSize { pendingPinchResize = nil }
        if changedSize {
            layout.preferredWidth = size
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
            sheet.cancelArrangementPointer()
            layoutGeneration = generation
            if changedIngestPresentation {
                self.ingestPresentation = ingestPresentation
                ingestSlotsByID = ingestPresentation == nil ? [:] :
                    Dictionary(uniqueKeysWithValues: tab.plannedIngestSlots.map { ($0.id, $0) })
            }
            let ids = gridItemIDs()
            var snapshot = data.snapshot()
            let previous = snapshot.itemIdentifiers
            if previous != ids {
                let snapshotID = UUID()
                pendingLayoutSnapshot = snapshotID
                if let removed = Self.singleDeletion(from: previous, to: ids) {
                    snapshot.deleteItems([removed])
                } else {
                    snapshot = NSDiffableDataSourceSnapshot<Int, String>()
                    snapshot.appendSections([0])
                    snapshot.appendItems(ids)
                }
                data.apply(snapshot, animatingDifferences: false) { [weak self] in
                    guard let self, pendingLayoutSnapshot == snapshotID else { return }
                    pendingLayoutSnapshot = nil
                    layout.invalidateGeometry()
                    restoreContactSheetViewport()
                    if let resizeAnchor, currentSize == size, pendingFocusReveal == nil {
                        restoreThumbnailAnchor(resizeAnchor)
                    }
                    revealPendingFocus()
                    scheduleViewportPrefetch()
                }
                #if FRAME_REVIEW_PROFILE_PREVIEW
                appliedSnapshot = true
                #endif
            }
        }
        if changedSize, let resizeAnchor, pendingLayoutSnapshot == nil, pendingFocusReveal == nil {
            restoreThumbnailAnchor(resizeAnchor)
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
        if changedItems || changedSize {
            scheduleViewportRatings()
            scheduleViewportPrefetch()
        }
    }

    private func gridItemIDs() -> [String] {
        guard let ingestPresentation, !ingestSlotsByID.isEmpty else { return tab.visible.map(\.id) }
        var waiting = tab.plannedIngestSlots.filter { tab.byID[$0.id] == nil }
        if ingestPresentation.reverse { waiting.reverse() }
        var nextSlot = waiting.startIndex
        var ids: [String] = []
        var caseSensitiveNames: Bool?
        ids.reserveCapacity(waiting.count + tab.visible.count)
        for capture in tab.visible {
            let stem: String
            if capture.hasAmbiguousCompanions {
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
    }

    private func resetThumbnailPinch() {
        thumbnailPinch = nil
        pendingPinchResize = nil
    }

    func handleThumbnailPinch(_ event: NSEvent) -> Bool {
        guard allowsThumbnailWork, workspace.activeID == tab.id, !workspace.isQuitting,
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
        let tile = sheet.indexPathForItem(at: point).flatMap { indexPath in
            layout.frame(at: indexPath).map { (indexPath: indexPath, frame: $0) }
        } ?? layout.itemFrames(in: viewport).min {
            (abs($0.frame.midY - point.y), abs($0.frame.midX - point.x))
                < (abs($1.frame.midY - point.y), abs($1.frame.midX - point.x))
        }
        guard let tile, tile.frame.height > 0, let id = data.itemIdentifier(for: tile.indexPath) else { return nil }
        let frame = tile.frame
        let y = min(max(point.y, frame.minY), frame.maxY)
        return ThumbnailResizeAnchor(id: id, verticalFraction: (y - frame.minY) / frame.height,
                                     viewportOffset: y - viewport.minY)
    }

    private func restoreThumbnailAnchor(_ anchor: ThumbnailResizeAnchor) {
        scroll.layoutSubtreeIfNeeded()
        guard let index = data.indexPath(for: anchor.id),
              let frame = layout.frame(at: index) else { return }
        let y = frame.minY + anchor.verticalFraction * frame.height - anchor.viewportOffset
        moveViewport(to: CGPoint(x: scroll.contentView.bounds.minX, y: y))
    }

    private static func thumbnailPixelBucket(for extent: CGFloat, scale: CGFloat) -> Int {
        let size = Int(min(CGFloat(MediaPipeline.maximumGridThumbnailPixelSize), (extent * scale).rounded(.up)))
        return max(128, ((size + 63) / 64) * 64)
    }

    private func thumbnailRendition() -> ThumbnailRendition {
        let scale = view.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let viewportWidth = scroll.contentView.bounds.width
        let pixels: Int
        if let contactSheetSplitPixels {
            pixels = contactSheetSplitPixels
        } else {
            let side = if viewportWidth > 0 {
                OriginalAspectGeometry.contactSheetColumns(width: viewportWidth, preferredWidth: currentSize).side
            } else { CGFloat(currentSize) }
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

    private func configure(_ item: PhotoTile, with capture: PhotoCapture) {
        let id = capture.id
        #if FRAME_REVIEW_PROFILE_PREVIEW
        let loads = item.profileLoads
        #endif
        let request: ReviewImageRequest?
        if allowsThumbnailWork {
            let rendition = thumbnailRendition()
            request = reviewRequest(
                capture, representation: .thumbnail, pixels: rendition.pixels, pairedJPEG: rendition.pairedJPEG
            )
        } else {
            request = nil
        }

        item.imageReady = { [weak self] in
            guard let self else { return }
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
            selectFrame(id)
        }
        item.show(
            capture: capture, request: request, mark: workspace.marksStore.entry(for: id).localMark ?? LocalMark(),
            rating: workspace.marksStore.entry(for: id).rating, selected: tab.selection.contains(id),
            focused: tab.focus == id, workspace: workspace, lease: lease,
            deferThumbnailUpgrade: { [weak self] in
                guard let time = self?.lastSweepTime else { return false }
                return ProcessInfo.processInfo.systemUptime - time < 0.12
            }
        )
        #if FRAME_REVIEW_PROFILE_PREVIEW
        if item.profileLoads != loads { profileThumbnail("load", capture) }
        #endif
    }

    @discardableResult
    private func configureVisibleTiles() -> Int {
        guard allowsThumbnailWork else { return 0 }
        let rendition = thumbnailRendition()
        visibleThumbnailRendition = rendition
        reconcileImagePrefetch(for: rendition)
        let visibleItems = sheet.visibleItems()
        for case let item as PhotoTile in visibleItems {
            if let id = item.captureID, tab.position[id] != nil, let capture = tab.byID[id] {
                configure(item, with: capture)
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
        guard tab.canWrite, workspace.activeTab === tab, let capture = capture(at: index),
              let item = sheet.item(at: index) as? PhotoTile else { return false }
        return item.beginFilenameEditing(with: event, filename: capture.filename) { [weak self] name in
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
        return ArrangementDropTarget(point: point, tiles: nearbyTiles)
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
            configure(item, for: id)
        }
    }

    func collectionView(_ collectionView: NSCollectionView, shouldSelectItemsAt indexPaths: Set<IndexPath>) -> Set<IndexPath> {
        guard !ingestSlotsByID.isEmpty else { return indexPaths }
        return indexPaths.filter { capture(at: $0) != nil }
    }

    func collectionView(_ collectionView: NSCollectionView, didEndDisplaying item: NSCollectionViewItem, forRepresentedObjectAt indexPath: IndexPath) {
        (item as? PhotoTile)?.cancelVisible()
    }

    func collectionView(_ collectionView: NSCollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
        prefetchThumbnails(at: indexPaths, limit: 20)
    }

    private func prefetchThumbnails(at indexPaths: [IndexPath], limit: Int) {
        guard allowsThumbnailWork else { return }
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
        guard allowsThumbnailWork, pendingLayoutSnapshot == nil, viewportPrefetch == nil else { return }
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
        layout.updateViewportSize(scroll.contentSize)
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
        guard allowsThumbnailWork, !tab.visible.isEmpty, isViewLoaded, view.window != nil else { return }
        viewportRatingBatch = Task(priority: .utility) { [weak self] in
            do { try await Task.sleep(for: .milliseconds(160)) }
            catch { return }
            guard let self, !Task.isCancelled else { return }
            await workspace.loadViewportReviewMarks(capturesInViewport(), in: tab)
        }
    }

    func contextMenu(at index: IndexPath) -> NSMenu? {
        guard !workspace.hasReviewModal, workspace.activeID == tab.id,
              let id = data.itemIdentifier(for: index), let position = tab.position[id] else {
            return nil
        }
        let clickedFrame = PreviewMarkTarget(tab: tab, capture: tab.visible[position])
        let isReference = tab.mode == .compare && tab.reference == id
        let selectsOnAction = workspace.hasUncommittedSelectionMetadata(in: tab.id)
        if isReference && !selectsOnAction {
            if !tab.selection.contains(id) {
                // Menu eligibility follows the clicked photo. Keep the candidate on screen during tracking.
                tab.choose(id, extending: false, toggling: false, focusTarget: false)
            }
        } else if !selectsOnAction {
            focusMenuFrame(id)
        }
        let menu = NSMenu()
        func menuItem(_ name: String, _ action: Selector, targetsClickedFrame: Bool = false) -> NSMenuItem {
            let requiresTarget = selectsOnAction || isReference || targetsClickedFrame
            let item = NSMenuItem(title: name, action: requiresTarget ? #selector(performMenuFrameAction(_:)) : action,
                                  keyEquivalent: "")
            if requiresTarget { item.representedObject = (clickedFrame, action) }
            item.target = self
            return item
        }
        func add(_ name: String, _ action: Selector) { menu.addItem(menuItem(name, action)) }
        add("Open in Frame Review Preview", #selector(preview))
        add("Open in Preview", #selector(openInSystemPreview))
        add("Share…", #selector(sharePhotos(_:)))
        if tab.canWrite && !workspace.currentSelection.isEmpty {
            add("Duplicate Photos", #selector(duplicatePhotos))
        }
        if workspace.canOpenInEditor {
            add("Open in Editor", #selector(openInEditor))
        }
        if workspace.canPinComparisonReference {
            add("Compare From Here", #selector(compare))
        }
        menu.addItem(menuItem(workspace.marksStore.entry(for: id).localMark?.picked == true ? "Untag Frame" : "Tag Frame",
                              #selector(pick), targetsClickedFrame: true))
        let ratingMenu = NSMenu()
        for rating in 0...5 {
            let item = menuItem(rating == 0 ? "Unrated" : "\(rating) Star\(rating == 1 ? "" : "s")",
                                #selector(rate(_:)), targetsClickedFrame: true)
            item.tag = rating
            ratingMenu.addItem(item)
        }
        let ratingItem = NSMenuItem(title: "Rate Frame", action: nil, keyEquivalent: "")
        ratingItem.submenu = ratingMenu
        menu.addItem(ratingItem)
        menu.addItem(.separator())

            if workspace.canEmbedMetadata(in: .jpeg) { add(MetadataEmbeddingFormat.jpeg.commandTitle, #selector(embedJPEG)) }
            if workspace.canEmbedMetadata(in: .dng) { add(MetadataEmbeddingFormat.dng.commandTitle, #selector(embedDNG)) }
            if workspace.canEmbedMetadata(in: .arw) { add(MetadataEmbeddingFormat.arw.commandTitle, #selector(embedARW)) }
            if workspace.canEmbedMetadata(in: .nef) { add(MetadataEmbeddingFormat.nef.commandTitle, #selector(embedNEF)) }
            if workspace.canBeginCopyPhotos { add("Copy Photos…", #selector(copyPhotos)) }
            if workspace.canBeginExport { add("Export Photos…", #selector(exportPhotos)) }
        if workspace.canRename {
            add("Rename Selection…", #selector(rename))
        }
        add("Reveal in Finder", #selector(reveal))
        return menu
    }

    @objc private func performMenuFrameAction(_ sender: NSMenuItem) {
        guard let (target, action) = sender.representedObject as? (PreviewMarkTarget, Selector) else { return }
        let frozen = FrozenMenuTarget(workspace: workspace, tab: tab, target: target, lease: tab.lease)
        guard let capture = frozen.resolveVisible(
            noticeOnMissing: "The selected photo changed. Open its menu and try again."
        ) else { return }
        let perform: @MainActor () -> Void = { [weak self] in
            // Saving the intervening draft may legitimately revise the selected file's metadata.
            guard let self, frozen.isStillFocused(capture) else { return }
            NSApp.sendAction(action, to: self, from: sender)
        }

            focusMenuFrame(capture.id, afterSelection: perform)
    }

    private func focusMenuFrame(_ id: String, afterSelection: (@MainActor () -> Void)? = nil) {
        if !tab.selection.contains(id) { selectFrame(id, afterSelection: afterSelection) }
        else {
            tab.cancelPendingReviewPosition()
            tab.focus = id
            workspace.loadFocusedMetadata()
            afterSelection?()
        }
    }

    @objc private func preview() { workspace.openPreview() }
    @objc private func openInSystemPreview() {
        workspace.openPhotosInPreview(workspace.currentSelection, lease: tab.lease)
    }
    @objc private func sharePhotos(_ sender: NSMenuItem) {
        workspace.sharePhotos(workspace.currentSelection, from: sheet)
    }
    @objc private func duplicatePhotos() { workspace.duplicateSelectedPhotos() }
    @objc private func compare() { workspace.compareFromCurrentFrame() }
    @objc private func pick() { workspace.togglePick(surfaceMode: surfaceMode) }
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
        if let capture = workspace.focusedCapture { workspace.revealPhotos([capture]) }
    }
}
