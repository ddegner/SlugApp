import AppKit
import SwiftUI

enum ReviewResizablePane: String, Hashable {
    case folders, details, filmstripBottom, filmstripLeft

    var limits: ClosedRange<CGFloat> {
        switch self {
        case .folders: 160...400
        case .details: 220...520
        case .filmstripBottom: 72...260
        case .filmstripLeft: 88...300
        }
    }

    var defaultSize: CGFloat {
        switch self {
        case .folders: 220
        case .details: 240
        case .filmstripBottom: 112
        case .filmstripLeft: 144
        }
    }

    func clamped(_ size: CGFloat) -> CGFloat {
        guard size.isFinite else { return defaultSize }
        return min(limits.upperBound, max(limits.lowerBound, size))
    }
}

struct ReviewPaneSizes: DynamicProperty {
    @AppStorage private var folders: Double
    @AppStorage private var details: Double
    @AppStorage("reviewLayout.preview.filmstripBottom") private var filmstripBottom = 112.0
    @AppStorage("reviewLayout.preview.filmstripLeft") private var filmstripLeft = 144.0

    init(window: ReviewWindow) {
        _folders = AppStorage(wrappedValue: 220, "reviewLayout.\(window.rawValue).folders")
        _details = AppStorage(wrappedValue: Double(ReviewResizablePane.details.defaultSize),
                              "reviewLayout.\(window.rawValue).details")
    }

    subscript(pane: ReviewResizablePane) -> CGFloat {
        get {
            let size = switch pane {
            case .folders: folders
            case .details: details
            case .filmstripBottom: filmstripBottom
            case .filmstripLeft: filmstripLeft
            }
            return pane.clamped(size)
        }
        nonmutating set {
            let size = pane.clamped(newValue)
            switch pane {
            case .folders: folders = size
            case .details: details = size
            case .filmstripBottom: filmstripBottom = size
            case .filmstripLeft: filmstripLeft = size
            }
        }
    }
}

struct ReviewSplitConfiguration: Equatable {
    var folders: CGFloat?
    var details: CGFloat?
    var filmstrip: CGFloat? = nil
    var position: FilmstripPosition = .bottom
    var isPreview = false

    var canvasMinimumWidth: CGFloat { isPreview ? 380 : 440 }
    var canvasMinimumHeight: CGFloat { 320 }
    var filmstripPane: ReviewResizablePane { position == .bottom ? .filmstripBottom : .filmstripLeft }

    func resolve(in size: CGSize, divider: CGFloat) -> [ReviewResizablePane: CGFloat] {
        let horizontal: [ReviewResizablePane] = [.folders, .filmstripLeft, .details]
        var shown: [ReviewResizablePane: CGFloat] = [:]
        shown[.folders] = folders.map(ReviewResizablePane.folders.clamped)
        shown[.details] = details.map(ReviewResizablePane.details.clamped)
        if position == .left { shown[.filmstripLeft] = filmstrip.map(ReviewResizablePane.filmstripLeft.clamped) }

        var available = max(0, size.width - canvasMinimumWidth)
        for pane in horizontal where shown[pane] != nil {
            let required = shown.keys.reduce(CGFloat(0)) { $0 + $1.limits.lowerBound + divider }
            if required <= available { break }
            shown[pane] = nil
        }
        available -= CGFloat(shown.count) * divider
        var excess = shown.values.reduce(0, +) - available
        for pane in horizontal {
            guard excess > 0, let width = shown[pane] else { continue }
            let reduction = min(excess, width - pane.limits.lowerBound)
            shown[pane] = width - reduction
            excess -= reduction
        }

        let stripHeight = size.height - canvasMinimumHeight - divider
        if position == .bottom, let filmstrip, stripHeight >= ReviewResizablePane.filmstripBottom.limits.lowerBound {
            shown[.filmstripBottom] = min(stripHeight, ReviewResizablePane.filmstripBottom.clamped(filmstrip))
        }
        return shown
    }
}

@MainActor @Observable
final class ReviewSplitPresentation {
    fileprivate(set) var visible: Set<ReviewResizablePane> = []
    fileprivate(set) var isResizing = false
}

extension EnvironmentValues {
    @Entry var reviewPaneIsVisible = true
    @Entry var reviewSplitIsResizing = false
}

struct ReviewSplitHost: NSViewControllerRepresentable {
    let configuration: ReviewSplitConfiguration
    let presentation: ReviewSplitPresentation
    let folders: AnyView
    let canvas: AnyView
    let details: AnyView
    var filmstrip: AnyView? = nil
    let sizeChanged: (ReviewResizablePane, CGFloat) -> Void

    func makeNSViewController(context: Context) -> ReviewPaneController {
        ReviewPaneController(presentation: presentation, hasFilmstrip: configuration.isPreview)
    }

    func updateNSViewController(_ controller: ReviewPaneController, context: Context) {
        controller.update(self, isEnabled: context.environment.isEnabled)
    }
}

@MainActor
final class ReviewPaneController: NSViewController {
    private let presentation: ReviewSplitPresentation
    private let outer: ReviewDividerController
    private let inner: ReviewDividerController?
    private let folders = NSHostingController(rootView: AnyView(EmptyView()))
    private let canvas = NSHostingController(rootView: AnyView(EmptyView()))
    private let details = NSHostingController(rootView: AnyView(EmptyView()))
    private let filmstrip = NSHostingController(rootView: AnyView(EmptyView()))
    private lazy var foldersItem = paneItem(folders)
    private lazy var detailsItem = paneItem(details)
    private lazy var filmstripItem = paneItem(filmstrip)
    private var configuration = ReviewSplitConfiguration()
    private var appliedConfiguration: ReviewSplitConfiguration?
    private var appliedSize: CGSize?
    private var currentPosition = FilmstripPosition.bottom
    private var applying = false
    private var dragging = false
    private var pendingVisibility: Set<ReviewResizablePane> = []
    private var sizeChanged: ((ReviewResizablePane, CGFloat) -> Void)?

    init(presentation: ReviewSplitPresentation, hasFilmstrip: Bool) {
        self.presentation = presentation
        self.outer = ReviewDividerController(vertical: true)
        self.inner = hasFilmstrip ? ReviewDividerController(vertical: false) : nil
        super.init(nibName: nil, bundle: nil)
        for host in [folders, canvas, details, filmstrip] {
            host.sizingOptions = []
        }
        foldersItem.isCollapsed = true
        detailsItem.isCollapsed = true
        filmstripItem.isCollapsed = true
        if let inner {
            inner.addSplitViewItem(NSSplitViewItem(viewController: canvas))
            inner.addSplitViewItem(filmstripItem)
        }
        outer.addSplitViewItem(foldersItem)
        outer.addSplitViewItem(NSSplitViewItem(viewController: (inner as NSViewController?) ?? canvas))
        outer.addSplitViewItem(detailsItem)
        outer.didLayout = { [weak self] in self?.applyLayout() }
        configureDrag(outer)
        if let inner { configureDrag(inner) }
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let container = ReviewPhotoDropContainer()
        addChild(outer)
        let split = outer.view
        split.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(split)
        NSLayoutConstraint.activate([
            split.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            split.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            split.topAnchor.constraint(equalTo: container.topAnchor),
            split.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
        view = container
    }

    func update(_ input: ReviewSplitHost, isEnabled: Bool) {
        #if FRAME_REVIEW_PROFILE_PREVIEW
        let started = DispatchTime.now().uptimeNanoseconds
        defer {
            ReviewLatencyProfile.record("split_host_updated", duration: DispatchTime.now().uptimeNanoseconds - started)
        }
        #endif
        let changed = configuration != input.configuration
        configuration = input.configuration
        sizeChanged = input.sizeChanged
        folders.rootView = hosted(input.folders, visible: presentation.visible.contains(.folders), enabled: isEnabled)
        canvas.rootView = hosted(input.canvas, visible: true, enabled: isEnabled)
        details.rootView = hosted(input.details, visible: presentation.visible.contains(.details), enabled: isEnabled)
        if let strip = input.filmstrip {
            filmstrip.rootView = hosted(strip, visible: presentation.visible.contains(configuration.filmstripPane), enabled: isEnabled)
        }
        if changed && isViewLoaded {
            Task { @MainActor [weak self] in self?.applyLayout() }
        }
    }

    private func hosted(_ content: AnyView, visible: Bool, enabled: Bool) -> AnyView {
        AnyView(content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .environment(\.reviewPaneIsVisible, visible)
            .environment(\.reviewSplitIsResizing, presentation.isResizing)
            .disabled(!enabled))
    }

    private func paneItem(_ host: NSViewController) -> NSSplitViewItem {
        let item = NSSplitViewItem(viewController: host)
        item.canCollapse = false
        item.collapseBehavior = .preferResizingSiblingsWithFixedSplitView
        item.holdingPriority = NSLayoutConstraint.Priority(350)
        return item
    }

    private func applyLayout() {
        let split = outer.splitView
        let size = split.bounds.size
        guard !applying, !dragging, size.width > 0, size.height > 0,
              appliedSize != size || appliedConfiguration != configuration else { return }
        applying = true
        defer { applying = false }
        appliedSize = size
        appliedConfiguration = configuration

        let extents = configuration.resolve(in: size, divider: split.dividerThickness)
        let visible = Set(extents.keys)
        let leavingFocus = relinquishFocus(whenHiding: [
            (foldersItem, !visible.contains(.folders)),
            (detailsItem, !visible.contains(.details)),
            (filmstripItem, !visible.contains(configuration.filmstripPane) || currentPosition != configuration.position)
        ])
        foldersItem.isCollapsed = !visible.contains(.folders)
        detailsItem.isCollapsed = !visible.contains(.details)
        if let inner, currentPosition != configuration.position {
            inner.removeSplitViewItem(filmstripItem)
            inner.splitView.isVertical = configuration.position == .left
            inner.insertSplitViewItem(filmstripItem, at: configuration.position == .left ? 0 : 1)
            currentPosition = configuration.position
        }
        if inner != nil { filmstripItem.isCollapsed = !visible.contains(configuration.filmstripPane) }
        split.layoutSubtreeIfNeeded()

        let sides: [(ReviewResizablePane, NSSplitViewItem, Int, Bool)] = [
            (.folders, foldersItem, 0, true), (.details, detailsItem, 1, false)
        ]
        // Free space before expanding a neighbor so the native divider limits agree.
        for shrink in [true, false] {
            for (pane, item, index, leading) in sides {
                guard let extent = extents[pane], (item.viewController.view.frame.width > extent) == shrink else { continue }
                setExtent(extent, dividerAt: index, leading: leading, in: split)
            }
        }
        if let inner, let extent = extents[configuration.filmstripPane] {
            inner.splitView.layoutSubtreeIfNeeded()
            setExtent(extent, dividerAt: 0, leading: configuration.position == .left, in: inner.splitView)
        }
        outer.rememberGeometry()
        inner?.rememberGeometry()
        if leavingFocus { focusCanvas() }
        if pendingVisibility != visible {
            pendingVisibility = visible
            Task { @MainActor [weak self] in
                guard let self, pendingVisibility == visible else { return }
                presentation.visible = visible
            }
        }
    }

    private func setExtent(_ extent: CGFloat, dividerAt index: Int, leading: Bool, in split: NSSplitView) {
        let total = split.isVertical ? split.bounds.width : split.bounds.height
        guard total > 0 else { return }
        let target = leading ? extent : total - split.dividerThickness - extent
        let minimum = split.minPossiblePositionOfDivider(at: index)
        let maximum = split.maxPossiblePositionOfDivider(at: index)
        guard minimum <= maximum else { return }
        split.setPosition(min(maximum, max(minimum, target)), ofDividerAt: index)
    }

    private func configureDrag(_ controller: ReviewDividerController) {
        NotificationCenter.default.addObserver(self, selector: #selector(dividersDidResize(_:)),
                                               name: NSSplitView.didResizeSubviewsNotification,
                                               object: controller.splitView)
        controller.trackingView.dragStarted = { [weak self, weak controller] in
            guard let self, let controller else { return }
            dragging = true
            presentation.isResizing = true
            if !configuration.isPreview { GridSurface.setSplitResizing(true, in: canvas.view) }
            constrainDrag(in: controller)
        }
        controller.trackingView.dragEnded = { [weak self, weak controller] before in
            guard let self, let controller else { return }
            saveWidths(after: before, in: controller)
            for item in controller.splitViewItems {
                item.minimumThickness = NSSplitViewItem.unspecifiedDimension
                item.maximumThickness = NSSplitViewItem.unspecifiedDimension
            }
            dragging = false
            presentation.isResizing = false
            if !configuration.isPreview { GridSurface.setSplitResizing(false, in: canvas.view) }
            controller.rememberGeometry()
        }
    }

    @objc private func dividersDidResize(_ notification: Notification) {
        guard !applying, !dragging, let split = notification.object as? NSSplitView else { return }
        let controller = split === outer.splitView ? outer : inner
        // Accessibility adjustments move a divider without entering mouse tracking.
        Task { @MainActor [weak self, weak controller] in
            guard let self, let controller, !applying, !dragging,
                  appliedConfiguration == configuration, appliedSize == outer.splitView.bounds.size,
                  controller.measuredSize == controller.splitView.bounds.size else { return }
            saveWidths(after: controller.measuredPanes, in: controller)
            controller.rememberGeometry()
        }
    }

    private func constrainDrag(in controller: ReviewDividerController) {
        let center: NSSplitViewItem
        let reserve: CGFloat
        let panes: [(NSSplitViewItem, ReviewResizablePane)]
        if controller === outer {
            center = controller.splitViewItems[1]
            reserve = configuration.canvasMinimumWidth + (filmstripItem.isCollapsed || configuration.position != .left
                ? 0 : filmstrip.view.frame.width + (inner?.splitView.dividerThickness ?? 0))
            panes = [(foldersItem, .folders), (detailsItem, .details)]
        } else {
            center = controller.splitViewItems[configuration.position == .left ? 1 : 0]
            reserve = configuration.position == .left ? configuration.canvasMinimumWidth : configuration.canvasMinimumHeight
            panes = [(filmstripItem, configuration.filmstripPane)]
        }
        let vertical = controller.splitView.isVertical
        let frame = center.viewController.view.frame
        center.minimumThickness = min(reserve, vertical ? frame.width : frame.height)
        for (item, pane) in panes where !item.isCollapsed {
            let frame = item.viewController.view.frame
            item.minimumThickness = min(pane.limits.lowerBound, vertical ? frame.width : frame.height)
            item.maximumThickness = pane.limits.upperBound
        }
    }

    private func saveWidths(after before: [CGSize], in controller: ReviewDividerController) {
        let sizes = controller.trackingView.paneSizes
        guard sizes.count == before.count else { return }
        let panes: [(ReviewResizablePane, NSSplitViewItem, Bool)] = controller === outer
            ? [(.folders, foldersItem, true), (.details, detailsItem, true)]
            : [(configuration.filmstripPane, filmstripItem, configuration.position == .left)]
        for (pane, item, isWidth) in panes {
            guard !item.isCollapsed, let index = controller.splitViewItems.firstIndex(of: item) else { continue }
            let previous = isWidth ? before[index].width : before[index].height
            let current = isWidth ? sizes[index].width : sizes[index].height
            if abs(current - previous) >= 0.5 { sizeChanged?(pane, current) }
        }
    }

    private func relinquishFocus(whenHiding panes: [(NSSplitViewItem, Bool)]) -> Bool {
        guard let window = outer.view.window, let responder = window.firstResponder as? NSView else { return false }
        let field = (responder as? NSTextView).flatMap { $0.isFieldEditor ? $0.delegate as? NSView : nil }
        guard panes.contains(where: { item, hiding in
            guard hiding, !item.isCollapsed else { return false }
            let pane = item.viewController.view
            return responder.isDescendant(of: pane) || field?.isDescendant(of: pane) == true
        }) else { return false }
        window.makeFirstResponder(nil)
        return true
    }

    private func focusCanvas() {
        func responder(in view: NSView) -> NSView? {
            if view is GridSurface || (view as? PreviewScroll)?.prefersInitialFocus == true { return view }
            return view.subviews.lazy.compactMap { responder(in: $0) }.first
        }
        guard let window = canvas.view.window else { return }
        window.makeFirstResponder(responder(in: canvas.view))
    }
}

@MainActor
private final class ReviewDividerController: NSSplitViewController {
    let trackingView = ReviewDividerView()
    var didLayout: (() -> Void)?
    private(set) var measuredSize = CGSize.zero
    private(set) var measuredPanes: [CGSize] = []

    init(vertical: Bool) {
        super.init(nibName: nil, bundle: nil)
        trackingView.isVertical = vertical
        trackingView.dividerStyle = .thin
        splitView = trackingView
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidLayout() {
        super.viewDidLayout()
        didLayout?()
    }

    override func splitView(
        _ splitView: NSSplitView, effectiveRect proposedEffectiveRect: NSRect,
        forDrawnRect drawnRect: NSRect, ofDividerAt dividerIndex: Int
    ) -> NSRect {
        let native = super.splitView(splitView, effectiveRect: proposedEffectiveRect,
                                     forDrawnRect: drawnRect, ofDividerAt: dividerIndex)
        guard !native.isEmpty, dividerIndex >= 0, dividerIndex + 1 < splitViewItems.count,
              !splitViewItems[dividerIndex].isCollapsed, !splitViewItems[dividerIndex + 1].isCollapsed else {
            return native
        }
        return trackingView.expandedDividerRect(native)
    }

    func rememberGeometry() {
        measuredSize = splitView.bounds.size
        measuredPanes = trackingView.paneSizes
    }
}

@MainActor
private final class ReviewDividerView: NSSplitView {
    private struct Drag {
        let divider: Int
        let start: CGFloat
        let position: CGFloat
        let paneSizes: [CGSize]
    }

    var dragStarted: (() -> Void)?
    var dragEnded: (([CGSize]) -> Void)?
    private var drag: Drag?
    private var mouseMonitor: Any?

    var paneSizes: [CGSize] { arrangedSubviews.map(\.frame.size) }

    override var dividerColor: NSColor {
        ReviewTheme.isDark(effectiveAppearance) ? ReviewTheme.divider : super.dividerColor
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        mouseMonitor = nil
        if let drag {
            self.drag = nil
            dragEnded?(drag.paneSizes)
        }
        guard window != nil else { return }
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) {
            [weak self] event in
            self?.trackDivider(event) == true ? nil : event
        }
    }

    private func trackDivider(_ event: NSEvent) -> Bool {
        guard let window, event.window === window, !isHiddenOrHasHiddenAncestor else { return false }
        let point = convert(event.locationInWindow, from: nil)
        if event.type == .leftMouseDown {
            guard let divider = divider(at: point) else { return false }
            drag = Drag(divider: divider, start: coordinate(at: point),
                        position: coordinate(at: dividerFrame(divider).origin), paneSizes: paneSizes)
            dragStarted?()
            return true
        }
        guard let drag else { return false }
        let position = drag.position + coordinate(at: point) - drag.start
        let minimum = minPossiblePositionOfDivider(at: drag.divider)
        let maximum = maxPossiblePositionOfDivider(at: drag.divider)
        if minimum <= maximum {
            setPosition(min(maximum, max(minimum, position)), ofDividerAt: drag.divider)
        }
        if event.type == .leftMouseUp {
            self.drag = nil
            dragEnded?(drag.paneSizes)
        }
        return true
    }

    private func divider(at point: CGPoint) -> Int? {
        guard bounds.contains(point) else { return nil }
        return arrangedSubviews.indices.dropLast().first { index in
            guard !arrangedSubviews[index].frame.isEmpty,
                  !arrangedSubviews[index + 1].frame.isEmpty else { return false }
            return expandedDividerRect(dividerFrame(index)).contains(point)
        }
    }

    func expandedDividerRect(_ rect: CGRect) -> CGRect {
        isVertical ? rect.insetBy(dx: -5, dy: 0) : rect.insetBy(dx: 0, dy: -5)
    }

    private func dividerFrame(_ index: Int) -> CGRect {
        let view = arrangedSubviews[index].frame
        return isVertical
            ? CGRect(x: view.maxX, y: bounds.minY, width: dividerThickness, height: bounds.height)
            : CGRect(x: bounds.minX, y: view.maxY, width: bounds.width, height: dividerThickness)
    }

    private func coordinate(at point: CGPoint) -> CGFloat { isVertical ? point.x : point.y }
}
