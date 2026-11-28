import AppKit
import Observation
import SwiftUI

struct PaneReordering<Item: Hashable>: ViewModifier {
    let item: Item
    let drag: PaneDragController<Item>
    var isEnabled = true
    var spansListSection = false
    var moveUp: (() -> Void)?
    var moveDown: (() -> Void)?
    let move: (Item, VerticalEdge) -> Void

    @ViewBuilder var moveActions: some View {
        if let moveUp { Button("Move Up", systemImage: "chevron.up", action: moveUp) }
        if let moveDown { Button("Move Down", systemImage: "chevron.down", action: moveDown) }
    }

    func surface(help: String, onClick: @escaping () -> Void) -> some View {
        PaneDragSurface(item: item, drag: drag, help: help, onClick: onClick)
            .id(item)
            .disabled(!isEnabled)
            .accessibilityHidden(true)
    }

    func body(content: Content) -> some View {
        let edge = drag.target?.item == item ? drag.target?.edge : nil
        content
            .background {
                PaneDropRegion(item: item, drag: drag, spansListSection: spansListSection, move: move)
                    .id(item)
                    .disabled(!isEnabled)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .overlay(alignment: edge == .top ? .top : .bottom) {
                if edge != nil, !spansListSection {
                    Capsule()
                        .fill(.secondary)
                        .frame(height: 2)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }
}

@MainActor @Observable final class PaneDragController<Item: Hashable> {
    struct Target {
        let item: Item
        let edge: VerticalEdge
    }

    private struct Region {
        weak var view: PaneDropRegion<Item>.RegionView?
    }

    private(set) var target: Target?
    private(set) var isDragging = false
    private let canMove: (Item, Item) -> Bool
    @ObservationIgnored private var regions: [Item: Region] = [:]
    @ObservationIgnored private weak var source: PaneDragSurface<Item>.TrackingView?
    @ObservationIgnored private var keyMonitor: Any?
    @ObservationIgnored private var resignObserver: NSObjectProtocol?
    @ObservationIgnored private var scrollTask: Task<Void, Never>?
    @ObservationIgnored private var pointer: CGPoint?
    @ObservationIgnored private var sectionIndicator: PaneSectionDropIndicator?

    init(canMove: @escaping (Item, Item) -> Bool = { _, _ in true }) {
        self.canMove = canMove
    }

    fileprivate func register(_ view: PaneDropRegion<Item>.RegionView) {
        regions[view.item] = Region(view: view)
    }

    fileprivate func unregister(_ view: PaneDropRegion<Item>.RegionView) {
        if regions[view.item]?.view === view { regions.removeValue(forKey: view.item) }
    }

    fileprivate func begin(_ view: PaneDragSurface<Item>.TrackingView) {
        guard let window = view.window else { return }
        cancel()
        source = view
        isDragging = true
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak window] event in
            guard let self, let window, event.window === window, event.keyCode == 53 else { return event }
            cancel()
            return nil
        }
        resignObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification,
                                                                  object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.cancel() }
        }
    }

    fileprivate func track(_ view: PaneDragSurface<Item>.TrackingView, at point: CGPoint) {
        guard source === view, let scroll = view.enclosingScrollView else { return }
        pointer = point
        updateTarget(at: point, using: scroll, from: view)
        if scrollDelta(at: point, in: scroll) == 0 {
            scrollTask?.cancel()
            scrollTask = nil
        } else if scrollTask == nil {
            scrollTask = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(30)) } catch { return }
                    guard self?.autoscroll() == true else { return }
                }
            }
        }
    }

    private func autoscroll() -> Bool {
        guard let point = pointer, let source, let scroll = source.enclosingScrollView else {
            scrollTask = nil
            return false
        }
        let delta = scrollDelta(at: point, in: scroll)
        let clip = scroll.contentView
        let bounds = clip.bounds.offsetBy(dx: 0, dy: delta)
        let origin = clip.constrainBoundsRect(bounds).origin
        guard delta != 0, origin != clip.bounds.origin else {
            scrollTask = nil
            return false
        }
        clip.scroll(to: origin)
        scroll.reflectScrolledClipView(clip)
        updateTarget(at: point, using: scroll, from: source)
        return true
    }

    private func scrollDelta(at point: CGPoint, in scroll: NSScrollView) -> CGFloat {
        let clip = scroll.contentView
        let viewport = clip.convert(clip.visibleRect, to: nil)
        let margin = min(24, viewport.height / 4)
        guard viewport.insetBy(dx: 0, dy: -margin).contains(point) else { return 0 }
        let top = max(0, point.y - viewport.maxY + margin)
        let bottom = max(0, viewport.minY + margin - point.y)
        return (clip.isFlipped ? -1 : 1) * (top - bottom) * 0.75
    }

    private func updateTarget(at point: CGPoint, using scroll: NSScrollView,
                              from source: PaneDragSurface<Item>.TrackingView) {
        let clip = scroll.contentView
        guard clip.convert(clip.visibleRect, to: nil).contains(point), let window = source.window else {
            target = nil
            sectionIndicator?.removeFromSuperview()
            return
        }
        let sectionDrag = regions[source.item]?.view?.spansListSection == true
        let rows = regions.compactMap { item, region -> (Item, CGRect)? in
            guard canMove(source.item, item), let view = region.view, view.window === window, view.isEnabled,
                  let frame = view.dropFrame() else { return nil }
            return (item, frame)
        }
        target = Self.dropTarget(for: source.item, at: point.y, in: rows, snapToSectionEdges: sectionDrag, canMove: canMove)
        if sectionDrag, let target, let frame = rows.first(where: { $0.0 == target.item })?.1 {
            let indicator = sectionIndicator ?? PaneSectionDropIndicator()
            sectionIndicator = indicator
            if indicator.superview !== clip {
                clip.addSubview(indicator, positioned: .above, relativeTo: nil)
            }
            let edgeY = target.edge == .top ? frame.maxY - 2 : frame.minY
            indicator.frame = clip.convert(CGRect(x: frame.minX, y: edgeY, width: frame.width, height: 2), from: nil)
        } else {
            sectionIndicator?.removeFromSuperview()
        }
    }

    static func dropTarget(for source: Item, at y: CGFloat, in rows: [(Item, CGRect)],
                           snapToSectionEdges: Bool = false,
                           canMove: (Item, Item) -> Bool = { _, _ in true }) -> Target? {
        let hovered = rows.first { item, rect in y >= rect.minY && y < rect.maxY && canMove(source, item) }
        let match = hovered ?? (snapToSectionEdges ? nearestSection() : nil)
        guard let (item, rect) = match, item != source else { return nil }
        return Target(item: item, edge: y >= rect.midY ? .top : .bottom)

        func nearestSection() -> (Item, CGRect)? {
            rows.filter { canMove(source, $0.0) }.min { first, second in
                let firstDistance = distance(to: first.1)
                let secondDistance = distance(to: second.1)
                return firstDistance == secondDistance ? first.1.maxY > second.1.maxY : firstDistance < secondDistance
            }
        }
        func distance(to rect: CGRect) -> CGFloat { max(rect.minY - y, y - rect.maxY, 0) }
    }

    fileprivate func finish(_ view: PaneDragSurface<Item>.TrackingView, at point: CGPoint) {
        guard source === view, let scroll = view.enclosingScrollView else {
            cancel(ifSource: view)
            return
        }
        updateTarget(at: point, using: scroll, from: view)
        let completed = target
        cancel()
        if let completed, let destination = regions[completed.item]?.view, destination.window === view.window {
            destination.move?(view.item, completed.edge)
        }
    }

    fileprivate func cancel(ifSource view: PaneDragSurface<Item>.TrackingView) {
        if source === view { cancel() }
    }

    func cancel() {
        source = nil
        target = nil
        sectionIndicator?.removeFromSuperview()
        pointer = nil
        isDragging = false
        scrollTask?.cancel()
        scrollTask = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        keyMonitor = nil
        resignObserver = nil
    }
}

private final class PaneSectionDropIndicator: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.secondaryLabelColor.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 1, yRadius: 1).fill()
    }
}

private struct PaneDropRegion<Item: Hashable>: NSViewRepresentable {
    @Environment(\.isEnabled) private var isEnabled
    let item: Item
    let drag: PaneDragController<Item>
    let spansListSection: Bool
    let move: (Item, VerticalEdge) -> Void

    func makeNSView(context: Context) -> RegionView { RegionView(item: item, drag: drag) }

    func updateNSView(_ view: RegionView, context: Context) {
        view.isEnabled = isEnabled
        view.spansListSection = spansListSection
        view.move = move
    }

    static func dismantleNSView(_ view: RegionView, coordinator: ()) { view.drag?.unregister(view) }

    final class RegionView: NSView {
        let item: Item
        weak var drag: PaneDragController<Item>?
        var isEnabled = true
        var spansListSection = false
        var move: ((Item, VerticalEdge) -> Void)?

        init(item: Item, drag: PaneDragController<Item>) {
            self.item = item
            self.drag = drag
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        func dropFrame() -> CGRect? {
            let frame = convert(bounds, to: nil)
            guard spansListSection else { return frame }
            guard let outline = enclosingScrollView?.documentView as? NSOutlineView else { return nil }
            let headerRow = outline.row(for: self)
            guard headerRow >= 0, let header = outline.item(atRow: headerRow),
                  let section = outline.parent(forItem: header) else { return nil }
            // The native Section owns the heading and all of its visible content rows.
            let lastChildIndex = outline.numberOfChildren(ofItem: section) - 1
            guard lastChildIndex >= 0 else { return nil }
            let lastRow = outline.row(forItem: outline.child(lastChildIndex, ofItem: section))
            guard lastRow >= headerRow else { return nil }
            let extent = outline.rect(ofRow: headerRow).union(outline.rect(ofRow: lastRow))
            let windowExtent = outline.convert(extent, to: nil)
            return CGRect(x: frame.minX, y: windowExtent.minY, width: frame.width, height: windowExtent.height)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { drag?.unregister(self) }
            else { drag?.register(self) }
        }
    }
}

private struct PaneDragSurface<Item: Hashable>: NSViewRepresentable {
    @Environment(\.isEnabled) private var isEnabled
    let item: Item
    let drag: PaneDragController<Item>
    let help: String
    let onClick: () -> Void

    func makeNSView(context: Context) -> TrackingView { TrackingView(item: item, drag: drag) }

    func updateNSView(_ view: TrackingView, context: Context) {
        if view.isEnabled != isEnabled {
            view.isEnabled = isEnabled
            view.window?.invalidateCursorRects(for: view)
            if !isEnabled { view.cancelPress() }
        }
        view.onClick = onClick
        view.toolTip = isEnabled ? help : nil
    }

    static func dismantleNSView(_ view: TrackingView, coordinator: ()) { view.cancelPress() }

    final class TrackingView: NSView {
        let item: Item
        weak var drag: PaneDragController<Item>?
        var isEnabled = true
        var onClick: (() -> Void)?
        private var pressLocation: CGPoint?
        private var didDrag = false

        init(item: Item, drag: PaneDragController<Item>) {
            self.item = item
            self.drag = drag
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { cancelPress() }
        }

        func cancelPress() {
            pressLocation = nil
            drag?.cancel(ifSource: self)
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard isEnabled else { return nil }
            if let event = NSApp.currentEvent,
               event.type == .rightMouseDown || (event.type == .leftMouseDown && event.modifierFlags.contains(.control)) {
                return nil
            }
            return super.hitTest(point)
        }

        override func resetCursorRects() {
            if isEnabled { addCursorRect(bounds, cursor: .openHand) }
        }

        override func mouseDown(with event: NSEvent) {
            pressLocation = event.locationInWindow
            didDrag = false
        }

        override func mouseDragged(with event: NSEvent) {
            guard let pressLocation, isEnabled else { return }
            let point = event.locationInWindow
            if !didDrag {
                guard hypot(point.x - pressLocation.x, point.y - pressLocation.y) >= 5 else { return }
                didDrag = true
                drag?.begin(self)
            }
            drag?.track(self, at: point)
        }

        override func mouseUp(with event: NSEvent) {
            guard pressLocation != nil else { return }
            pressLocation = nil
            guard isEnabled else { return }
            if didDrag {
                drag?.finish(self, at: event.locationInWindow)
            } else if bounds.contains(convert(event.locationInWindow, from: nil)) {
                onClick?()
            }
        }
    }
}
