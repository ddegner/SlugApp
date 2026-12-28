import AppKit
import FrameReviewCore

@MainActor
final class GridScrollView: NSScrollView {
    weak var owner: GridController?
    private var folderPull = ContactSheetFolderPull()

    override func scrollWheel(with event: NSEvent) {
        guard let owner, owner.acceptsContactSheetScrolling else {
            super.scrollWheel(with: event)
            return
        }
        owner.finishThumbnailZoomForInteraction()
        let delta = event.scrollingDeltaY
        let vertical = abs(delta) >= abs(event.scrollingDeltaX)
        if vertical {
            let pull = event.hasPreciseScrollingDeltas ? delta : delta * 23
            if let isOpen = folderPull.scroll(delta: pull, isAtTop: documentVisibleRect.minY <= 1,
                                              isOpen: owner.folderShelfIsOpen, phase: event.phase,
                                              momentum: !event.momentumPhase.isEmpty, time: event.timestamp) {
                owner.setFolderShelfVisible(isOpen)
            }
            if !event.hasPreciseScrollingDeltas {
                owner.scrollContactSheet(by: -delta * 31)
                return
            }
        }
        super.scrollWheel(with: event)
    }

    @objc func showFolderShelfForAccessibility() -> Bool {
        guard let owner, owner.acceptsContactSheetScrolling, !owner.folderShelfIsOpen else { return false }
        owner.setFolderShelfVisible(true)
        return owner.folderShelfIsOpen
    }

    override func magnify(with event: NSEvent) {
        if owner?.handleThumbnailPinch(event) != true { super.magnify(with: event) }
    }
}

@MainActor
final class GridSurface: NSCollectionView, NSMenuItemValidation {
    private struct PhotoPress {
        let image: PhotoCapture.ImageIdentity
        let lease: FolderLease
        let point: NSPoint
        let modifiers: NSEvent.ModifierFlags

        @MainActor func currentPhoto(in owner: GridController) -> PhotoCapture? {
            let tab = owner.tab
            guard tab === owner.workspace.activeTab, tab.lease === lease, tab.canReviewPhotos,
                  !owner.workspace.reviewInteractionBlocked, tab.position[image.id] != nil,
                  let photo = tab.byID[image.id], photo.imageIdentity == image else { return nil }
            return photo
        }
    }

    private struct ArrangementPress {
        let id: String
        let location: NSPoint
        let generation: Int
        let lease: FolderLease
        var draggedIDs: Set<String>?
        var pointerLocation: NSPoint?
    }

    private var arrangementPress: ArrangementPress?
    private var arrangementPointerMonitor: Any?
    private var arrangementAutoscroll: Timer?
    private var arrangementIndicator: ArrangementInsertionIndicator?
    private let fileDrag = ReviewPhotoDrag()
    private var photoPress: PhotoPress?
    weak var owner: GridController?
    override var acceptsFirstResponder: Bool { true }

    isolated deinit { cancelArrangementPointer() }

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        enclosingScrollView?.wantsLayer = true
        enclosingScrollView?.layer?.borderColor = NSColor.secondaryLabelColor.cgColor
        enclosingScrollView?.layer?.borderWidth = 1
        return true
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        enclosingScrollView?.layer?.borderWidth = 0
        return true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { cancelPointer() }
        owner?.contactSheetWindowDidChange(to: window)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        owner?.refreshContactSheetRenditionIfNeeded()
    }

    static func find(in view: NSView?, for tab: ReviewTab) -> GridSurface? {
        guard let view else { return nil }
        if let grid = view as? GridSurface, grid.owner?.tab === tab {
            return grid
        }
        return view.subviews.lazy.compactMap { find(in: $0, for: tab) }.first
    }

    override func mouseDown(with event: NSEvent) {
        cancelPointer()
        owner?.workspace.windowRouter.thumbnailClick.finish(before: event)
        guard let owner, !owner.workspace.reviewInteractionBlocked else { return }
        if event.modifierFlags.contains(.control) {
            if let menu = menu(for: event) { NSMenu.popUpContextMenu(menu, with: event, for: self) }
            return
        }
        window?.makeFirstResponder(self)
        owner.finishThumbnailZoomForInteraction()
        let location = convert(event.locationInWindow, from: nil)
        guard let index = indexPathForItem(at: location) else {
            owner.workspace.clearSelection(surfaceMode: .grid, keepingFocus: true)
            return
        }
        guard let capture = owner.capture(at: index) else { return }
        let modifiers: NSEvent.ModifierFlags = [.command, .option, .shift]
        let flags = event.modifierFlags.intersection(modifiers)
        let doubleClick = event.clickCount == 2 && flags.isEmpty
        if doubleClick, owner.beginFilenameEditing(at: index, event: event) { return }
        if event.clickCount < 2, flags.isEmpty,
           window != nil, let id = owner.arrangementItem(at: index) {
            arrangementPress = ArrangementPress(id: id, location: event.locationInWindow,
                                                generation: owner.tab.layoutGeneration, lease: owner.tab.lease)
            monitorArrangementPointer()
            return
        }
        if event.clickCount == 1, !event.modifierFlags.contains(.shift) {
            photoPress = PhotoPress(image: capture.imageIdentity, lease: owner.tab.lease,
                                    point: event.locationInWindow, modifiers: flags)
            return
        }
        owner.choose(at: index, modifiers: event.modifierFlags, opensPreview: doubleClick)
    }

    override func mouseUp(with event: NSEvent) {
        if let photoPress {
            self.photoPress = nil
            guard let owner, let capture = photoPress.currentPhoto(in: owner) else { return }
            if photoPress.modifiers.isEmpty, let window {
                owner.workspace.windowRouter.thumbnailClick.begin(capture, in: owner.tab,
                    mode: .grid, workspace: owner.workspace, window: window)
            } else {
                owner.selectFrame(capture.id, modifiers: photoPress.modifiers)
            }
            return
        }
        if !routeArrangementPointer(event) { super.mouseUp(with: event) }
    }

    override func mouseDragged(with event: NSEvent) {
        if let press = photoPress, let owner {
            guard hypot(event.locationInWindow.x - press.point.x, event.locationInWindow.y - press.point.y) >= 5 else { return }
            photoPress = nil
            guard let capture = press.currentPhoto(in: owner) else { return }
            beginPhotoDrag(capture, event: event, owner: owner)
            return
        }
        if !routeArrangementPointer(event) { super.mouseDragged(with: event) }
    }

    private func beginPhotoDrag(_ capture: PhotoCapture, event: NSEvent, owner: GridController) {
        guard owner.workspace.activeTab === owner.tab, !owner.workspace.hasReviewModal else { return }
        if !event.modifierFlags.contains(.command), !owner.tab.selection.contains(capture.id) {
            owner.selectFrame(capture.id)
            guard owner.tab.selection.contains(capture.id) else { return }
        }
        fileDrag.begin(from: self, event: event, grabbed: capture, captures: owner.workspace.capturesForDragging(capture, in: .grid),
                       lease: owner.tab.lease, workspace: owner.workspace, image: owner.dragImage(for: capture))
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
            if let owner, let clip = enclosingScrollView?.contentView,
               !clip.bounds.insetBy(dx: -10, dy: -10).contains(clip.convert(event.locationInWindow, from: nil)),
               let capture = owner.tab.byID[press.id] {
                cancelArrangementPointer()
                beginPhotoDrag(capture, event: event, owner: owner)
            } else {
                updateArrangementPointer(at: event.locationInWindow)
            }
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
        } else if let capture = owner.tab.byID[press.id], let window {
            owner.workspace.windowRouter.thumbnailClick.begin(capture, in: owner.tab, mode: .grid,
                                                              workspace: owner.workspace, window: window)
        }
    }

    private func arrangementIDs(for press: ArrangementPress, at location: NSPoint, owner: GridController) -> Set<String>? {
        if let draggedIDs = press.draggedIDs { return draggedIDs }
        guard hypot(location.x - press.location.x, location.y - press.location.y) >= 4,
              owner.tab.position[press.id] != nil else { return nil }
        if !owner.tab.selection.contains(press.id) { owner.selectFrame(press.id) }
        guard owner.tab.selection.contains(press.id) else { return nil }
        return owner.tab.visibleSelectionIDs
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

    func cancelPointer() {
        photoPress = nil
        cancelArrangementPointer()
    }

    // Layout changes invalidate drop positions. An ordinary press follows its original photo.
    func cancelArrangementPointer() {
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
        if owner?.handleGridKey(event) == true { return }
        super.keyDown(with: event)
    }

    private var photoCopy: ReviewCommandAction? {
        guard let owner, owner.workspace.activeTab === owner.tab else { return nil }
        return owner.workspace.reviewCommandAction(.copyToClipboard, surfaceMode: .grid)
    }

    @objc func copy(_ sender: Any?) {
        guard let action = photoCopy, action.isEnabled else { return }
        action.perform()
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(selectAll(_:)), let owner {
            return owner.workspace.reviewCommandAction(.selectAllPhotos, surfaceMode: .grid).isEnabled
        }
        return menuItem.action != #selector(copy(_:)) || photoCopy?.isEnabled == true
    }

    override func selectAll(_ sender: Any?) {
        guard let owner, owner.workspace.activeID == owner.tab.id else {
            super.selectAll(sender)
            return
        }
        owner.workspace.reviewCommandAction(.selectAllPhotos, surfaceMode: .grid).perform()
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        owner?.finishThumbnailZoomForInteraction()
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

