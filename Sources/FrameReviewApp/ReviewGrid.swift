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
    let revealRequest: ContactSheetRevealRequest?
    let marks: [String: LocalMark]
    let ratings: [String: Int]
    let labels: [String: String]
    let thumbnailSize: Double
    let preferPairedJPEG: Bool
    var filmstripPosition: FilmstripPosition = .bottom
    var filmstripIsVisible = true
    var filmstripIsResizing = false

    func makeNSViewController(context: Context) -> GridController {
        GridController(workspace: workspace, tab: tab, filmstrip: filmstrip, surfaceMode: surfaceMode,
                       filmstripPosition: filmstripPosition, filmstripIsVisible: filmstripIsVisible,
                       filmstripIsResizing: filmstripIsResizing)
    }

    func updateNSViewController(_ controller: GridController, context: Context) {
        controller.surfaceMode = surfaceMode
        controller.lease = lease
        controller.setFilmstrip(position: filmstripPosition, isVisible: filmstripIsVisible, isResizing: filmstripIsResizing)
        controller.update(generation: layout, size: thumbnailSize, revealRequest: revealRequest)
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
        var draggedIDs: Set<String>?
        var pointerLocation: NSPoint?
    }

    private var arrangementPress: ArrangementPress?
    private var arrangementPointerMonitor: Any?
    private var arrangementAutoscroll: Timer?
    private var arrangementIndicator: ArrangementInsertionIndicator?
    weak var owner: GridController?
    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { cancelArrangementPointer() }
        owner?.contactSheetWindowDidChange(to: window)
        owner?.filmstripWindowDidChange(to: window)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        owner?.queueFilmstripRenditionUpdate()
    }

    static func find(in view: NSView?, for tab: ReviewTab, filmstrip: Bool = false) -> GridSurface? {
        guard let view else { return nil }
        if let grid = view as? GridSurface, grid.owner?.tab === tab, grid.owner?.filmstrip == filmstrip {
            return grid
        }
        return view.subviews.lazy.compactMap { find(in: $0, for: tab, filmstrip: filmstrip) }.first
    }

    static func setSplitResizing(_ isResizing: Bool, in view: NSView) {
        if let grid = view as? GridSurface {
            grid.owner?.setNativeSplitResizing(isResizing)
        } else {
            for subview in view.subviews { setSplitResizing(isResizing, in: subview) }
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        cancelArrangementPointer()
        guard let owner, !owner.workspace.hasReviewModal else { return }
        let location = convert(event.locationInWindow, from: nil)
        guard let index = indexPathForItem(at: location) else {
            owner.workspace.clearSelection(surfaceMode: owner.surfaceMode)
            return
        }
        let modifiers: NSEvent.ModifierFlags = [.command, .control, .option, .shift]
        if event.clickCount < 2, event.modifierFlags.intersection(modifiers).isEmpty,
           window != nil, let id = owner.arrangementItem(at: index) {
            let selected = owner.tab.selection
            let deferSelection = selected.count > 1 && selected.contains(id)
            if !deferSelection { owner.choose(at: index, modifiers: event.modifierFlags) }
            arrangementPress = ArrangementPress(id: id, location: event.locationInWindow,
                                                generation: owner.tab.layoutGeneration, lease: owner.tab.lease,
                                                deferredSelection: deferSelection)
            monitorArrangementPointer()
            return
        }
        owner.choose(at: index, modifiers: event.modifierFlags, opensPreview: event.clickCount == 2)
    }

    override func mouseUp(with event: NSEvent) {
        if !routeArrangementPointer(event) { super.mouseUp(with: event) }
    }

    override func mouseDragged(with event: NSEvent) {
        if !routeArrangementPointer(event) { super.mouseDragged(with: event) }
    }

    private func monitorArrangementPointer() {
        // The press can start in a thumbnail subview. Track its drag and release
        // before the collection or scroll view interprets the same mouse sequence.
        arrangementPointerMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDragged, .leftMouseUp, .keyDown]
        ) { [weak self] event in
            self?.routeArrangementPointer(event) == true ? nil : event
        }
    }

    private func routeArrangementPointer(_ event: NSEvent) -> Bool {
        guard let press = arrangementPress else { return false }
        guard let window, event.window === window || event.windowNumber == window.windowNumber else {
            if event.type == .leftMouseUp { cancelArrangementPointer() }
            return false
        }
        switch event.type {
        case .leftMouseDragged:
            updateArrangementPointer(at: event.locationInWindow)
        case .leftMouseUp:
            finishArrangementPointer(press, at: event.locationInWindow)
        case .keyDown where event.keyCode == 53 && press.draggedIDs != nil:
            cancelArrangementPointer()
        default:
            return false
        }
        return true
    }

    private func updateArrangementPointer(at location: NSPoint) {
        guard let owner, var press = arrangementPress, arrangementIsCurrent(press, owner: owner) else {
            cancelArrangementPointer()
            return
        }
        guard let ids = arrangementIDs(for: press, at: location, owner: owner) else { return }
        press.draggedIDs = ids
        press.pointerLocation = location
        arrangementPress = press
        updateArrangementFeedback()
    }

    private func finishArrangementPointer(_ press: ArrangementPress, at location: NSPoint) {
        cancelArrangementPointer()
        guard let owner, arrangementIsCurrent(press, owner: owner) else { return }
        if let ids = arrangementIDs(for: press, at: location, owner: owner) {
            let point = convert(location, from: nil)
            if let target = owner.arrangementTarget(at: point) {
                owner.workspace.moveArrangement(ids, to: target.boundary, in: owner.tab)
            }
        } else if press.deferredSelection {
            owner.workspace.select(press.id, surfaceMode: owner.surfaceMode)
        }
    }

    private func arrangementIDs(for press: ArrangementPress, at location: NSPoint, owner: GridController) -> Set<String>? {
        if let draggedIDs = press.draggedIDs { return draggedIDs }
        guard hypot(location.x - press.location.x, location.y - press.location.y) >= 4,
              owner.tab.position[press.id] != nil else { return nil }
        let selected = owner.tab.selection
        return selected.contains(press.id) ? selected.filter { owner.tab.position[$0] != nil } : [press.id]
    }

    private func updateArrangementFeedback() {
        guard let owner, let press = arrangementPress, let location = press.pointerLocation,
              arrangementIsCurrent(press, owner: owner) else {
            cancelArrangementPointer()
            return
        }
        let scrolling = owner.scrollArrangement(toward: convert(location, from: nil))
        showArrangementIndicator(owner.arrangementTarget(at: convert(location, from: nil))?.indicator)
        if scrolling {
            guard arrangementAutoscroll == nil else { return }
            let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] timer in
                guard let self else { timer.invalidate(); return }
                MainActor.assumeIsolated { self.updateArrangementFeedback() }
            }
            arrangementAutoscroll = timer
            RunLoop.main.add(timer, forMode: .common)
        } else {
            stopArrangementAutoscroll()
        }
    }

    fileprivate func cancelArrangementPointer() {
        arrangementPress = nil
        if let monitor = arrangementPointerMonitor { NSEvent.removeMonitor(monitor) }
        arrangementPointerMonitor = nil
        stopArrangementAutoscroll()
        showArrangementIndicator(nil)
    }

    private func stopArrangementAutoscroll() {
        arrangementAutoscroll?.invalidate()
        arrangementAutoscroll = nil
    }

    private func showArrangementIndicator(_ frame: CGRect?) {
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
        indicator.needsDisplay = true
        indicator.isHidden = false
    }

    private func arrangementIsCurrent(_ press: ArrangementPress, owner: GridController) -> Bool {
        owner.canReorderArrangement && owner.tab.lease === press.lease &&
            owner.tab.layoutGeneration == press.generation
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
    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = NSColor.controlAccentColor.cgColor
    }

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
    private var visibleThumbnailRendition: ThumbnailRendition?
    private var viewportRatingBatch: Task<Void, Never>?
    private var layoutGeneration = -1
    private var pendingLayoutSnapshot: Int?
    private var previousFocus: String?
    private var previousRevealRequest: UUID?
    private var pendingFocusReveal: String?
    private var scheduledFocusReveal = false
    private var currentSize: Double = 174
    private var thumbnailPinch: (scale: ContactSheetThumbnailPinch, anchor: ThumbnailResizeAnchor?)?
    private var pendingPinchResize: (width: Double, anchor: ThumbnailResizeAnchor)?
    private var firstDisplay = true
    private var displayedThumbnail = false
    private var filmstripIsVisible: Bool
    private var filmstripIsResizing: Bool
    private var filmstripResizeFocus: String?
    private var filmstripRenditionPixels: Int?
    private var filmstripRenditionTarget: Int?
    private var filmstripRenditionUpdate: Task<Void, Never>?
    private var contactSheetSplitIsResizing = false
    private var contactSheetSplitPixels: Int?
    private var contactSheetSplitSettlement: Task<Void, Never>?
    private weak var observedContactSheetWindow: NSWindow?
    private var contactSheetAllowsThumbnailWork = false
    private let itemName = NSUserInterfaceItemIdentifier("FrameReviewPhotoTile")

    private var allowsThumbnailWork: Bool {
        if filmstrip { return filmstripIsVisible && tab.canReviewPhotos }
        return contactSheetAllowsThumbnailWork &&
            observedContactSheetWindow?.isVisible == true &&
            observedContactSheetWindow?.isMiniaturized == false
    }

    init(workspace: Workspace, tab: ReviewTab, filmstrip: Bool, surfaceMode: ReviewMode = .grid,
         filmstripPosition: FilmstripPosition = .bottom, filmstripIsVisible: Bool = true,
         filmstripIsResizing: Bool = false) {
        self.workspace = workspace
        self.tab = tab
        self.filmstrip = filmstrip
        self.surfaceMode = surfaceMode
        self.filmstripIsVisible = filmstripIsVisible
        self.filmstripIsResizing = filmstripIsResizing
        layout = OriginalAspectLayout(filmstrip: filmstrip, filmstripPosition: filmstripPosition)
        lease = tab.lease
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        scroll.owner = self
        scroll.documentView = sheet
        scroll.drawsBackground = false
        updateScrollAxes()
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
        sheet.setAccessibilityLabel(filmstrip ? "Preview filmstrip" : "Photo review grid")
        if filmstrip {
            layout.aspectRatioAtIndex = { [weak self] index in
                guard let self, !aspects.isEmpty, layoutOrder.indices.contains(index) else { return nil }
                return aspects[layoutOrder[index]]?.ratio
            }
        }
        data = NSCollectionViewDiffableDataSource<Int, String>(collectionView: sheet) { [weak self] view, index, id in
            guard let self, let capture = tab.byID[id],
                  let item = view.makeItem(withIdentifier: self.itemName, for: index) as? PhotoTile else { return nil }
            item.showsThumbnailPlaceholder = !filmstrip
            self.configure(item, with: capture)
            return item
        }
        view = scroll
    }

    private func updateScrollAxes() {
        let horizontal = filmstrip && layout.filmstripPosition.scrollsHorizontally
        scroll.hasHorizontalScroller = horizontal
        scroll.hasVerticalScroller = !horizontal
    }

    func setFilmstrip(position: FilmstripPosition, isVisible: Bool, isResizing: Bool) {
        guard filmstrip else { return }
        let positionChanged = layout.filmstripPosition != position
        let visibilityChanged = filmstripIsVisible != isVisible
        let resizingChanged = filmstripIsResizing != isResizing
        guard positionChanged || visibilityChanged || resizingChanged else { return }

        if resizingChanged, isResizing {
            filmstripResizeFocus = isFocusedFilmstripTileVisible ? tab.focus : nil
            cancelFilmstripRenditionUpdate()
        }
        filmstripIsResizing = isResizing
        filmstripIsVisible = isVisible
        if positionChanged {
            layout.filmstripPosition = position
            if isViewLoaded { updateScrollAxes() }
        } else if visibilityChanged, isVisible {
            layout.invalidateGeometry()
        }
        let keepFocusAtEnd = resizingChanged && !isResizing && filmstripResizeFocus != nil && filmstripResizeFocus == tab.focus
        if positionChanged || (visibilityChanged && isVisible) || keepFocusAtEnd {
            requestFilmstripFocusReveal()
        }
        if !isResizing || !isVisible { filmstripResizeFocus = nil }
        if !isVisible { suspendFilmstripWork() }
        else { queueFilmstripRenditionUpdate() }
    }

    private var isFocusedFilmstripTileVisible: Bool {
        guard isViewLoaded, let id = tab.focus, let index = data.indexPath(for: id),
              let frame = layout.layoutAttributesForItem(at: index)?.frame else { return false }
        return scroll.documentVisibleRect.intersects(frame)
    }

    private func requestFilmstripFocusReveal() {
        pendingFocusReveal = tab.focus
        scheduledFocusReveal = false
    }

    fileprivate func filmstripWindowDidChange(to window: NSWindow?) {
        guard filmstrip else { return }
        if window == nil {
            suspendFilmstripWork()
        } else {
            requestFilmstripFocusReveal()
            queueFilmstripRenditionUpdate()
        }
    }

    private func suspendFilmstripWork() {
        cancelPrefetch()
        guard isViewLoaded else { return }
        for case let tile as PhotoTile in sheet.visibleItems() { tile.cancelVisible() }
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
        if filmstrip, allowsThumbnailWork { configureVisibleTiles() }
        revealPendingFocus()
        scheduleViewportRatings()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        layout.updateViewportSize(scroll.contentSize)
        if filmstrip {
            queueFilmstripRenditionUpdate()
            if let filmstripResizeFocus, filmstripResizeFocus == tab.focus, !isFocusedFilmstripTileVisible {
                pendingFocusReveal = filmstripResizeFocus
            }
        } else {
            refreshContactSheetRenditionIfNeeded()
        }
        revealPendingFocus()
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        sheet.cancelArrangementPointer()
        resetThumbnailPinch()
        cancelViewportRatings()
        if filmstrip { suspendFilmstripWork() }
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
            notifications.addObserver(self, selector: #selector(contactSheetResignedKey),
                                      name: NSWindow.didResignKeyNotification, object: window)
        }
        refreshContactSheetVisibility()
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
            update(generation: tab.layoutGeneration, size: workspace.preferences.thumbnailSize,
                   revealRequest: tab.contactSheetReveal)
            scheduleViewportRatings()
        } else {
            sheet.cancelArrangementPointer()
            resetThumbnailPinch()
            cancelPrefetch()
            for case let tile as PhotoTile in sheet.visibleItems() { tile.cancelVisible() }
        }
    }

    fileprivate func setNativeSplitResizing(_ isResizing: Bool) {
        guard !filmstrip, contactSheetSplitIsResizing != isResizing else { return }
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

    func update(generation: Int, size: Double, revealRequest: ContactSheetRevealRequest? = nil) {
        loadViewIfNeeded()
        // Hidden surfaces resume from the current tab without applying intermediate snapshots.
        guard allowsThumbnailWork else {
            if filmstrip { suspendFilmstripWork() }
            return
        }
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
        var shouldReveal = false
        if !filmstrip, let revealRequest, revealRequest.token != previousRevealRequest {
            previousRevealRequest = revealRequest.token
            shouldReveal = revealRequest.captureID == focus
        }
        if focus != previousFocus || shouldReveal {
            previousFocus = focus
            pendingFocusReveal = focus
            scheduledFocusReveal = false
        }
        let changedSize = currentSize != size
        let changedItems = generation != layoutGeneration
        if changedSize, !filmstrip, !contactSheetSplitIsResizing { clearContactSheetSplitRendition() }
        currentSize = size
        let rendition = thumbnailRendition()
        if filmstrip, !aspects.isEmpty, changedItems || prefetchRendition?.pairedJPEG != rendition.pairedJPEG {
            let previousCount = aspects.count
            aspects = aspects.filter { id, aspect in
                guard let capture = tab.byID[id] else { return false }
                return aspect.file == reviewSource(capture, pairedJPEG: rendition.pairedJPEG)
            }
            if aspects.count != previousCount { layout.invalidateGeometry() }
        }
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
            sheet.cancelArrangementPointer()
            layoutGeneration = generation
            let ids = tab.visible.map(\.id)
            var snapshot = data.snapshot()
            let previous = snapshot.itemIdentifiers
            if previous != ids {
                if filmstrip { layoutOrder = ids }
                else { pendingLayoutSnapshot = generation }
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

    fileprivate func queueFilmstripRenditionUpdate() {
        guard filmstrip, isViewLoaded, allowsThumbnailWork, !filmstripIsResizing,
              let scale = view.window?.backingScaleFactor else { return }
        let extent = layout.filmstripPosition.crossAxisExtent(of: scroll.contentView.bounds.size)
        guard extent > 2 * OriginalAspectGeometry.inset else { return }
        let pixels = Self.thumbnailPixelBucket(for: extent - 2 * OriginalAspectGeometry.inset, scale: scale)
        if filmstripRenditionPixels == nil {
            filmstripRenditionPixels = pixels
            if visibleThumbnailRendition != thumbnailRendition() { configureVisibleTiles() }
            return
        }
        if filmstripRenditionPixels == pixels {
            cancelFilmstripRenditionUpdate()
            return
        }
        guard filmstripRenditionTarget != pixels else { return }
        cancelFilmstripRenditionUpdate()
        filmstripRenditionTarget = pixels
        // Geometry follows the divider immediately. Keep existing pixels until the viewport settles.
        filmstripRenditionUpdate = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(100)) }
            catch { return }
            guard let self else { return }
            filmstripRenditionUpdate = nil
            filmstripRenditionTarget = nil
            guard allowsThumbnailWork, !filmstripIsResizing, view.window != nil else { return }
            filmstripRenditionPixels = pixels
            configureVisibleTiles()
        }
    }

    private func cancelFilmstripRenditionUpdate() {
        filmstripRenditionUpdate?.cancel()
        filmstripRenditionUpdate = nil
        filmstripRenditionTarget = nil
    }

    private static func thumbnailPixelBucket(for extent: CGFloat, scale: CGFloat) -> Int {
        let size = Int(min(CGFloat(MediaPipeline.maximumGridThumbnailPixelSize), (extent * scale).rounded(.up)))
        return max(128, ((size + 63) / 64) * 64)
    }

    private func thumbnailRendition() -> ThumbnailRendition {
        let scale = view.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let viewportWidth = scroll.contentView.bounds.width
        let pixels: Int
        if filmstrip {
            pixels = filmstripRenditionPixels ?? Self.thumbnailPixelBucket(for: 106, scale: scale)
        } else if let contactSheetSplitPixels {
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
        return layout.verticalDestination(from: index, step: direction).map { $0 - index } ?? 0
    }

    private func recordAspect(_ ratio: CGFloat, for request: ReviewImageRequest, id: String) {
        guard filmstrip, allowsThumbnailWork, ratio.isFinite, ratio > 0, let capture = tab.byID[id] else { return }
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
        if filmstrip {
            item.imageAspectReady = { [weak self] request, ratio in
                self?.recordAspect(ratio, for: request, id: id)
            }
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
        let rendition = thumbnailRendition()
        visibleThumbnailRendition = rendition
        reconcileImagePrefetch(for: rendition)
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

    func choose(at index: IndexPath, modifiers: NSEvent.ModifierFlags, opensPreview: Bool = false) {
        guard let id = data.itemIdentifier(for: index) else { return }
        if opensPreview { showReferenceAloneIfNeeded(id) }
        workspace.select(id, modifiers: modifiers, surfaceMode: surfaceMode)
        if opensPreview { workspace.openPreview() }
    }

    private func showReferenceAloneIfNeeded(_ id: String) {
        guard filmstrip, surfaceMode == .compare, tab.reference == id else { return }
        // Opening the reference or invoking its file actions makes it the current photo.
        workspace.setPreviewLayout(.single)
        surfaceMode = .preview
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

    fileprivate func scrollArrangement(toward point: NSPoint) -> Bool {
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
                if filmstrip { recordAspect(CGFloat(image.pixelWidth) / CGFloat(image.pixelHeight), for: request, id: id) }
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
                if filmstrip, let image {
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
        cancelFilmstripRenditionUpdate()
        if !contactSheetSplitIsResizing { clearContactSheetSplitRendition() }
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
        if notification.name == NSView.frameDidChangeNotification { queueFilmstripRenditionUpdate() }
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
        if isReference {
            if !tab.selection.contains(id) {
                // Menu eligibility follows the clicked photo. Keep the candidate on screen during tracking.
                tab.choose(id, extending: false, toggling: false, focusTarget: false)
            }
        } else {
            focusMenuFrame(id)
        }
        let menu = NSMenu()
        func menuItem(_ name: String, _ action: Selector, targetsClickedFrame: Bool = false) -> NSMenuItem {
            let requiresTarget = isReference || targetsClickedFrame
            let item = NSMenuItem(title: name, action: requiresTarget ? #selector(performMenuFrameAction(_:)) : action,
                                  keyEquivalent: "")
            if requiresTarget { item.representedObject = (clickedFrame, action) }
            item.target = self
            return item
        }
        func add(_ name: String, _ action: Selector) { menu.addItem(menuItem(name, action)) }
        add("Preview Frame", #selector(preview))
        if workspace.canOpenInEditor { add("Open in Editor", #selector(openInEditor)) }
        if workspace.canPinComparisonReference { add("Compare From Here", #selector(compare)) }
        menu.addItem(menuItem(workspace.saved.marks[id]?.picked == true ? "Untag Frame" : "Tag Frame",
                              #selector(pick), targetsClickedFrame: true))
        if !filmstrip {
            if workspace.canSetPickedForSelection(true) { add("Tag Selected in View", #selector(pickSelected)) }
            if workspace.canSetPickedForSelection(false) { add("Untag Selected in View", #selector(unpickSelected)) }
        }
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
        if !filmstrip {
            if workspace.canEmbedMetadata(in: .jpeg) { add(MetadataEmbeddingFormat.jpeg.commandTitle, #selector(embedJPEG)) }
            if workspace.canEmbedMetadata(in: .dng) { add(MetadataEmbeddingFormat.dng.commandTitle, #selector(embedDNG)) }
            if workspace.canEmbedMetadata(in: .arw) { add(MetadataEmbeddingFormat.arw.commandTitle, #selector(embedARW)) }
            if workspace.canEmbedMetadata(in: .nef) { add(MetadataEmbeddingFormat.nef.commandTitle, #selector(embedNEF)) }
            if workspace.canRename { add("Rename Selection…", #selector(rename)) }
            if workspace.canBeginCopyPhotos { add("Copy Photos…", #selector(copyPhotos)) }
            if workspace.canBeginExport { add("Export Photos…", #selector(exportPhotos)) }
        }
        add("Reveal Frame in Finder", #selector(reveal))
        return menu
    }

    @objc private func performMenuFrameAction(_ sender: NSMenuItem) {
        guard let (target, action) = sender.representedObject as? (PreviewMarkTarget, Selector),
              !workspace.hasReviewModal, workspace.activeTab === tab else { return }
        guard let capture = target.captureIfVisible(in: tab) else {
            workspace.notice = "The selected photo changed. Open its menu and try again."
            return
        }
        showReferenceAloneIfNeeded(capture.id)
        focusMenuFrame(capture.id)
        NSApp.sendAction(action, to: self, from: sender)
    }

    private func focusMenuFrame(_ id: String) {
        if !tab.selection.contains(id) { workspace.select(id, surfaceMode: surfaceMode) }
        else {
            tab.cancelPendingReviewPosition()
            tab.focus = id
            workspace.loadFocusedMetadata()
        }
    }

    @objc private func preview() { workspace.openPreview() }
    @objc private func compare() { workspace.compareFromCurrentFrame() }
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
    var onAppearanceChange: (() -> Void)?

    func setSelectionShadowVisible(_ visible: Bool) {
        guard let layer, (layer.shadowOpacity > 0) != visible else { return }
        // The image layer keeps its corner clip while this layer casts into the gutter.
        layer.masksToBounds = !visible
        if visible {
            layer.shadowColor = NSColor.black.cgColor
            layer.shadowOpacity = 0.76
            layer.shadowOffset = CGSize(width: 0, height: -4)
            layer.shadowRadius = 4.5
            updateSelectionShadowPath()
        } else {
            layer.shadowOpacity = 0
            layer.shadowPath = nil
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = frame.size != newSize
        super.setFrameSize(newSize)
        if changed { updateSelectionShadowPath() }
    }

    private func updateSelectionShadowPath() {
        guard let layer, layer.shadowOpacity > 0 else { return }
        layer.shadowPath = CGPath(roundedRect: bounds, cornerWidth: layer.cornerRadius,
                                  cornerHeight: layer.cornerRadius, transform: nil)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChange?()
    }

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
    private static let imageBackground = NSColor.black.withAlphaComponent(0.22).cgColor
    private var lastPresentation: Presentation?
    private var request: ReviewImageRequest?
    private var load: Task<Void, Never>?
    private weak var imageLease: FolderLease?
    private(set) var imageState: ImageState = .needsLoad
    #if FRAME_REVIEW_PROFILE_PREVIEW
    private(set) var profileLoads = 0
    #endif
    fileprivate(set) var captureID: String?
    var showsThumbnailPlaceholder = false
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
        pixelsView.layer?.cornerRadius = 4
        pixelsView.layer?.contentsGravity = .resizeAspect
        pixelsView.layer?.backgroundColor = Self.imageBackground
        surface.setAccessibilityElement(true)
        surface.setAccessibilityRole(.button)
        for element in [pixelsView, overlay] {
            element.frame = surface.bounds
            element.autoresizingMask = [.width, .height]
            element.setAccessibilityElement(false)
            surface.addSubview(element)
        }
        overlay.layerContentsRedrawPolicy = .duringViewResize
        surface.onAppearanceChange = { [weak self] in
            self?.updateTileAppearance()
            self?.overlay.needsDisplay = true
        }
        view = surface
    }

    func show(
        capture: PhotoCapture, request: ReviewImageRequest?, mark: LocalMark, rating: Int?, selected: Bool, focused: Bool,
        workspace: Workspace, lease: FolderLease
    ) {
        _ = view
        captureID = capture.id
        let label = workspace.portableLabels[capture.id] ?? (mark.label == .none ? "" : mark.label.title)
        updatePresentation(for: capture, mark: mark, label: label, rating: rating, selected: selected, focused: focused)
        guard let request else { return }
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
        updateThumbnailPresentation()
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
                updateThumbnailPresentation()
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
        updateTileAppearance()
    }

    private func updateTileAppearance() {
        let selected = lastPresentation?.selected == true
        let focused = lastPresentation?.focused == true
        let usesDarkTheme = ReviewTheme.isDark(surface.effectiveAppearance)
        overlay.usesDarkTheme = usesDarkTheme
        surface.effectiveAppearance.performAsCurrentDrawingAppearance {
            if usesDarkTheme {
                surface.layer?.backgroundColor = selected ? ReviewTheme.selectedTile.cgColor : nil
                surface.layer?.borderColor = nil
                surface.layer?.borderWidth = 0
            } else {
                surface.layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
                surface.layer?.borderColor = selected ? NSColor.controlAccentColor.cgColor : nil
                surface.layer?.borderWidth = selected ? (focused ? 2 : 1.5) : 0
            }
        }
        let showsShadow = usesDarkTheme && selected
        pixelsView.layer?.masksToBounds = showsShadow
        surface.setSelectionShadowVisible(showsShadow)
        updateThumbnailPresentation()
    }

    private func updateThumbnailPresentation() {
        guard let layer = pixelsView.layer else { return }
        let placeholder = showsThumbnailPlaceholder && lastPresentation != nil && layer.contents == nil
        let unavailable = placeholder && imageState == .failed
        overlay.thumbnailUnavailable = unavailable
        var background = overlay.usesDarkTheme ? nil : Self.imageBackground
        if placeholder {
            surface.effectiveAppearance.performAsCurrentDrawingAppearance {
                background = NSColor.labelColor.withAlphaComponent(0.075).cgColor
            }
        }
        if layer.backgroundColor != background { layer.backgroundColor = background }

        let status = placeholder ? (unavailable ? "Thumbnail unavailable" : "Thumbnail loading") : nil
        if lastPresentation?.focused == true {
            surface.setAccessibilityHelp(status.map { "Current frame, \($0)" } ?? "Current frame")
        } else {
            surface.setAccessibilityHelp(status)
        }
    }

    @discardableResult
    private func display(_ image: ReviewImage) -> Bool {
        guard let layer = pixelsView.layer, let request else { return false }
        layer.contents = image.image
        imageState = .displayed
        updateThumbnailPresentation()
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
        updateTileAppearance()
        surface.toolTip = nil
        accessibilitySelect = nil
        imageReady = nil
        imageAspectReady = nil
    }
}

enum PhotoTileFilename {
    static func label(_ filename: String, fits: (String) -> Bool) -> (text: String, lineBreakMode: NSLineBreakMode) {
        if fits(filename) { return (filename, .byTruncatingMiddle) }

        let stem = (filename as NSString).deletingPathExtension
        if fits(stem) { return (stem, .byTruncatingMiddle) }

        let numbers = stem.matches(of: /\d+/)
        // Prefer a frame-sized number over a short edit or copy suffix.
        guard let number = numbers.last(where: { $0.output.count >= 3 }) ?? numbers.last else {
            return (stem, .byTruncatingMiddle)
        }

        if fits(stem[..<number.range.upperBound] + "…") {
            return (stem, .byTruncatingTail)
        }
        let numberAndSuffix = stem[number.range.lowerBound...]
        let digits = String(number.output)
        for abbreviation in ["…" + numberAndSuffix, String(numberAndSuffix), "…" + digits + "…", digits] {
            if fits(abbreviation) { return (abbreviation, .byTruncatingMiddle) }
        }
        return (digits, .byTruncatingHead)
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

    private struct BadgeStyle {
        let filename: [NSAttributedString.Key: Any]
        let rating: [NSAttributedString.Key: Any]
        let background: NSColor

        init(text: NSColor, opacity: CGFloat = 0.58) {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingMiddle
            filename = [.font: NSFont.systemFont(ofSize: 10), .foregroundColor: text, .paragraphStyle: paragraph]
            rating = [.font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular), .foregroundColor: text]
            background = NSColor.black.withAlphaComponent(opacity)
        }
    }

    private static let lightBadge = BadgeStyle(text: .white)
    private static let activeBadge = BadgeStyle(text: ReviewTheme.activeText)
    // Keep subdued labels legible over bright photo pixels.
    private static let inactiveBadge = BadgeStyle(text: ReviewTheme.inactiveText, opacity: 0.68)
    private static let badgeHeight: CGFloat = 15
    private static let tagImage = NSImage(systemSymbolName: "tag", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 10, weight: .regular, scale: .small))?
        .withSymbolConfiguration(.init(paletteColors: [.white]))
    private static let unavailableImage = NSImage(systemSymbolName: "exclamationmark.circle", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 18, weight: .regular))?
        .withSymbolConfiguration(.init(hierarchicalColor: .secondaryLabelColor))

    var metadata: Metadata? { didSet { needsDisplay = true } }
    var usesDarkTheme = false {
        didSet { if oldValue != usesDarkTheme { needsDisplay = true } }
    }
    var thumbnailUnavailable = false {
        didSet { if oldValue != thumbnailUnavailable { needsDisplay = true } }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let metadata, bounds.width > 12, bounds.height > 19 else { return }
        if usesDarkTheme && metadata.selected {
            drawSelectionBrackets(focused: metadata.focused)
        }
        if thumbnailUnavailable, let image = Self.unavailableImage {
            let frame = NSRect(x: bounds.midX - image.size.width / 2, y: bounds.midY - image.size.height / 2,
                               width: image.size.width, height: image.size.height)
            image.draw(in: frame)
        }
        let narrow = bounds.width < 72
        let inset: CGFloat
        if usesDarkTheme {
            inset = bounds.width < 82 ? 5 : (bounds.width < 148 ? 6 : 8)
        } else {
            inset = narrow ? 3 : 5
        }
        let available = bounds.width - 2 * inset
        guard available > 0 else { return }
        let right = bounds.maxX - inset
        let bottom = bounds.minY + inset
        let style: BadgeStyle = switch (usesDarkTheme, metadata.selected || metadata.focused) {
        case (false, _): Self.lightBadge
        case (true, true): Self.activeBadge
        case (true, false): Self.inactiveBadge
        }
        let showCurrent = metadata.focused && !metadata.selected
        let nameInsets: CGFloat = showCurrent ? 14 : 8
        let titleWidth = ceil((metadata.filename as NSString).size(withAttributes: style.filename).width)
        let marksWidth = drawMarks(metadata, right: right, bottom: bottom, available: available,
                                   filenameWidth: titleWidth + nameInsets, narrow: narrow, style: style)
        let nameWidth = available - (marksWidth > 0 ? marksWidth + 4 : 0)

        if nameWidth >= (showCurrent ? 40 : 35) {
            drawFilename(metadata.filename, at: CGPoint(x: bounds.minX + inset, y: bottom),
                         width: nameWidth, showCurrent: showCurrent, style: style)
        } else if available >= 29, bounds.height >= 39 {
            let top = bounds.maxY - inset - Self.badgeHeight
            drawFilename(metadata.filename, at: CGPoint(x: bounds.minX + inset, y: top),
                         width: available, showCurrent: showCurrent, style: style)
        }
    }

    private func drawSelectionBrackets(focused: Bool) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let width: CGFloat = focused ? 2 : 1.5
        let inset = 1 + width / 2
        let rectangle = bounds.insetBy(dx: inset, dy: inset)
        let arm = min(bounds.width < 148 ? 10 : 12, min(rectangle.width, rectangle.height) / 3)
        let radius = min(4, arm / 2)
        let path = CGMutablePath()
        let sides: [(CGFloat, CGFloat)] = [(rectangle.minX, 1), (rectangle.maxX, -1)]
        let ends: [(CGFloat, CGFloat)] = [(rectangle.minY, 1), (rectangle.maxY, -1)]
        for (x, dx) in sides {
            for (y, dy) in ends {
                let end = CGPoint(x: x + dx * arm, y: y)
                path.move(to: CGPoint(x: x, y: y + dy * arm))
                path.addArc(tangent1End: CGPoint(x: x, y: y), tangent2End: end, radius: radius)
                path.addLine(to: end)
            }
        }
        context.saveGState()
        // Filmstrip photos can fill the tile up to the corners.
        context.setLineWidth(width + 1.5)
        context.setStrokeColor(NSColor.black.withAlphaComponent(0.72).cgColor)
        context.addPath(path)
        context.strokePath()
        context.setLineWidth(width)
        context.setStrokeColor(ReviewTheme.brackets.withAlphaComponent(focused ? 1 : 0.82).cgColor)
        context.addPath(path)
        context.strokePath()
        context.restoreGState()
    }

    private func drawFilename(_ filename: String, at origin: CGPoint, width: CGFloat, showCurrent: Bool, style: BadgeStyle) {
        let leading: CGFloat = showCurrent ? 10 : 4
        let contentWidth = width - leading - 4
        let label = PhotoTileFilename.label(filename) {
            ceil(($0 as NSString).size(withAttributes: style.filename).width) <= contentWidth
        }
        let title = label.text as NSString
        let textWidth = ceil(title.size(withAttributes: style.filename).width)
        let rect = NSRect(origin: origin,
                          size: CGSize(width: min(textWidth + leading + 4, width), height: Self.badgeHeight))
        drawBackground(rect, color: style.background)
        if showCurrent {
            let marker = NSRect(x: rect.minX + 4, y: rect.midY - 3.5, width: 2, height: 7)
            NSColor.controlAccentColor.setFill()
            NSBezierPath(roundedRect: marker, xRadius: 1, yRadius: 1).fill()
        }
        let textRect = NSRect(x: rect.minX + leading, y: rect.minY + 1,
                              width: rect.width - leading - 4, height: rect.height - 2)
        var attributes = style.filename
        if label.lineBreakMode != .byTruncatingMiddle {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = label.lineBreakMode
            attributes[.paragraphStyle] = paragraph
        }
        title.draw(in: textRect, withAttributes: attributes)
    }

    private func drawMarks(_ metadata: Metadata, right: CGFloat, bottom: CGFloat, available: CGFloat,
                           filenameWidth: CGFloat, narrow: Bool, style: BadgeStyle) -> CGFloat {
        let (standardRating, compactRating): (String, String) = switch metadata.rating {
        case ..<0: ("Rejected", "×")
        case 0: ("", "")
        case let number: (String(repeating: "★", count: min(5, number)), "\(number)★")
        }
        let tagSide: CGFloat = narrow ? 8 : 10
        let swatchSide: CGFloat = narrow ? 7 : 8
        let tight = usesDarkTheme && available < 38
        let padding: CGFloat = tight ? 1 : (narrow ? 2 : 4)
        let spacing: CGFloat = tight ? 0 : (narrow ? 1 : 4)
        let symbolWidths = [metadata.tagged ? tagSide : 0, metadata.label == nil ? 0 : swatchSide].filter { $0 > 0 }
        func badgeWidth(_ rating: String) -> CGFloat {
            let ratingWidth = ceil((rating as NSString).size(withAttributes: style.rating).width)
            let widths = rating.isEmpty ? symbolWidths : symbolWidths + [ratingWidth]
            guard !widths.isEmpty else { return 0 }
            return 2 * padding + widths.reduce(0, +) + CGFloat(widths.count - 1) * spacing
        }

        let standardWidth = badgeWidth(standardRating)
        let needsCompact = bounds.width < 148 || standardWidth + 4 + filenameWidth > available
        let compactWidth = needsCompact ? badgeWidth(compactRating) : standardWidth
        let compact = bounds.width < 148 || compactWidth < standardWidth
        let naturalWidth = compact ? compactWidth : standardWidth
        guard naturalWidth > 0 else { return 0 }
        let rating = compact ? compactRating : standardRating
        let ratingAttributes = (compact ? metadata.rating > 0 : metadata.rating < 0) ? style.rating : Self.lightBadge.rating
        let rect = NSRect(x: right - min(available, naturalWidth), y: bottom,
                          width: min(available, naturalWidth), height: Self.badgeHeight)
        drawBackground(rect, color: style.background)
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
            (rating as NSString).draw(at: CGPoint(x: x, y: rect.minY + 1), withAttributes: ratingAttributes)
        }
        return rect.width
    }

    private func drawBackground(_ rect: NSRect, color: NSColor) {
        color.setFill()
        NSBezierPath(roundedRect: rect, xRadius: 3, yRadius: 3).fill()
    }
}
