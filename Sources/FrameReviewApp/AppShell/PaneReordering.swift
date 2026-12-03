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
        PaneDragSurface(item: item, drag: drag, isEnabled: isEnabled, help: help, onClick: onClick)
            .id(item)
            .accessibilityHidden(true)
    }

    func body(content: Content) -> some View {
        let _ = drag.register(item: item, isEnabled: isEnabled, spansListSection: spansListSection, move: move)
        let spaceName = drag.spaceName
        content
            .onGeometryChange(for: CGRect.self) { geometry in
                geometry.frame(in: .named(spaceName))
            } action: { rect in
                drag.updateGeometry(rect, for: item, spansListSection: spansListSection)
            }
            .onChange(of: isEnabled) { _, enabled in
                if !enabled { drag.cancel(ifSource: item) }
            }
            .onDisappear {
                drag.unregister(item)
            }
    }
}

extension View {
    func paneDropContainer<Item: Hashable>(_ drag: PaneDragController<Item>) -> some View {
        modifier(PaneDropContainerModifier(drag: drag))
    }

    func paneSectionMember<Item: Hashable, MemberID: Hashable>(
        _ item: Item, id: MemberID, drag: PaneDragController<Item>
    ) -> some View {
        let key = AnyHashable(id)
        let spaceName = drag.spaceName
        return self
            .onGeometryChange(for: CGRect.self) { geometry in
                geometry.frame(in: .named(spaceName))
            } action: { rect in
                drag.setMemberFrame(rect, for: item, member: key)
            }
            .onDisappear {
                drag.removeMemberFrame(for: item, member: key)
            }
    }
}

private struct PaneScrollMetrics: Equatable, Sendable {
    let offsetY: CGFloat
    let contentHeight: CGFloat
    let visibleHeight: CGFloat
    let topInset: CGFloat
    let bottomInset: CGFloat

    init(geometry: ScrollGeometry) {
        offsetY = geometry.contentOffset.y
        contentHeight = geometry.contentSize.height
        visibleHeight = geometry.visibleRect.height
        topInset = geometry.contentInsets.top
        bottomInset = geometry.contentInsets.bottom
    }
}

private struct PaneDropContainerModifier<Item: Hashable>: ViewModifier {
    let drag: PaneDragController<Item>
    @State private var scrollPosition = ScrollPosition(edge: .top)
    @State private var viewportHeight: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .coordinateSpace(name: drag.spaceName)
            .scrollPosition($scrollPosition)
            .onScrollGeometryChange(for: PaneScrollMetrics.self) { geometry in
                PaneScrollMetrics(geometry: geometry)
            } action: { _, metrics in
                drag.updateScrollMetrics(metrics)
            }
            .onGeometryChange(for: CGSize.self) { geometry in
                geometry.size
            } action: { size in
                viewportHeight = size.height
                drag.setViewport(CGRect(origin: .zero, size: size))
            }
            .overlay(alignment: .topLeading) {
                PaneDropIndicatorOverlay(drag: drag, viewportHeight: viewportHeight)
            }
            .clipped()
            .onAppear {
                drag.setScrollHandler { y in scrollPosition.scrollTo(y: y) }
            }
            .onDisappear {
                drag.cancel()
                drag.setScrollHandler(nil)
            }
    }
}

private struct PaneDropIndicatorOverlay<Item: Hashable>: View {
    let drag: PaneDragController<Item>
    let viewportHeight: CGFloat

    var body: some View {
        if let target = drag.target, let frame = drag.targetFrame, !frame.isEmpty {
            let y = target.edge == .top
                ? max(1, frame.minY + 1)
                : min(max(1, viewportHeight - 1), frame.maxY - 1)
            Capsule()
                .fill(.secondary)
                .frame(width: frame.width, height: 2)
                .position(x: frame.midX, y: y)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

@MainActor @Observable final class PaneDragController<Item: Hashable> {
    struct Target: Equatable {
        let item: Item
        let edge: VerticalEdge
    }

    private(set) var target: Target?
    private(set) var targetFrame: CGRect?
    private(set) var isDragging = false
    private(set) var activeSource: Item?

    @ObservationIgnored let spaceName = UUID()
    private let canMove: (Item, Item) -> Bool

    // Store geometry and routing outside Observation so scrolling/resizing never invalidates SwiftUI views.
    @ObservationIgnored private var frames: [Item: CGRect] = [:]
    @ObservationIgnored private var headerFrames: [Item: CGRect] = [:]
    @ObservationIgnored private var memberFrames: [Item: [AnyHashable: CGRect]] = [:]
    @ObservationIgnored private var enabledItems: Set<Item> = []
    @ObservationIgnored private var spanningItems: Set<Item> = []
    @ObservationIgnored private var moves: [Item: (Item, VerticalEdge) -> Void] = [:]
    @ObservationIgnored private var viewport: CGRect = .zero
    @ObservationIgnored private var scrollMetrics: PaneScrollMetrics?
    @ObservationIgnored private var scrollHandler: ((CGFloat) -> Void)?
    @ObservationIgnored private var activeSession: UUID?
    @ObservationIgnored private var pointer: CGPoint?
    @ObservationIgnored private var keyMonitor: Any?
    @ObservationIgnored private var resignObserver: NSObjectProtocol?
    @ObservationIgnored private var scrollTask: Task<Void, Never>?

    init(canMove: @escaping (Item, Item) -> Bool = { _, _ in true }) {
        self.canMove = canMove
    }

    func register(
        item: Item,
        isEnabled: Bool,
        spansListSection: Bool,
        move: @escaping (Item, VerticalEdge) -> Void
    ) {
        if isEnabled { enabledItems.insert(item) } else { enabledItems.remove(item) }
        if spansListSection { spanningItems.insert(item) } else { spanningItems.remove(item) }
        moves[item] = move
    }

    func unregister(_ item: Item) {
        enabledItems.remove(item)
        spanningItems.remove(item)
        moves.removeValue(forKey: item)
        frames.removeValue(forKey: item)
        headerFrames.removeValue(forKey: item)
        memberFrames.removeValue(forKey: item)
        cancel(ifSource: item)
    }

    func setViewport(_ rect: CGRect) {
        viewport = rect
        refreshTargetIfDragging()
    }

    fileprivate func updateScrollMetrics(_ metrics: PaneScrollMetrics) {
        scrollMetrics = metrics
        refreshTargetIfDragging()
    }

    fileprivate func setScrollHandler(_ handler: ((CGFloat) -> Void)?) {
        scrollHandler = handler
    }

    func updateGeometry(_ rect: CGRect, for item: Item, spansListSection: Bool) {
        if spansListSection {
            spanningItems.insert(item)
            if rect.isEmpty { headerFrames.removeValue(forKey: item) } else { headerFrames[item] = rect }
        } else {
            spanningItems.remove(item)
            if rect.isEmpty { frames.removeValue(forKey: item) } else { frames[item] = rect }
        }
        refreshTargetIfDragging()
    }

    func setMemberFrame(_ rect: CGRect, for item: Item, member: AnyHashable) {
        if rect.isEmpty {
            removeMemberFrame(for: item, member: member)
            return
        }
        memberFrames[item, default: [:]][member] = rect
        refreshTargetIfDragging()
    }

    func removeMemberFrame(for item: Item, member: AnyHashable) {
        memberFrames[item]?.removeValue(forKey: member)
        if memberFrames[item]?.isEmpty == true { memberFrames.removeValue(forKey: item) }
        refreshTargetIfDragging()
    }

    func resolvedFrame(for item: Item) -> CGRect? {
        if spanningItems.contains(item) {
            var rects: [CGRect] = []
            if let header = headerFrames[item], !header.isEmpty { rects.append(header) }
            if let members = memberFrames[item]?.values {
                rects.append(contentsOf: members.filter { !$0.isEmpty })
            }
            guard let first = rects.first else { return nil }
            let union = rects.dropFirst().reduce(first) { $0.union($1) }
            if let header = headerFrames[item], !header.isEmpty {
                return CGRect(x: header.minX, y: union.minY, width: header.width, height: union.height)
            }
            return union
        }
        guard let frame = frames[item], !frame.isEmpty else { return nil }
        return frame
    }

    func begin(
        _ item: Item,
        session: UUID = UUID(),
        window: NSWindow? = NSApp.currentEvent?.window ?? NSApp.keyWindow
    ) {
        cancel()
        activeSource = item
        activeSession = session
        isDragging = true
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak window] event in
            guard let self, event.keyCode == 53 else { return event }
            if let window, event.window !== window { return event }
            cancel()
            return nil
        }
        if let window {
            resignObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didResignKeyNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.cancel() }
            }
        }
    }

    func track(_ item: Item, session: UUID, at point: CGPoint) {
        guard activeSession == session, activeSource == item else { return }
        pointer = point
        updateTarget(at: point, for: item)
        if Self.scrollDelta(at: point, in: viewport) == 0 {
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
        guard let point = pointer, let activeSource, let metrics = scrollMetrics else {
            scrollTask = nil
            return false
        }
        let delta = Self.scrollDelta(at: point, in: viewport)
        let minY = -metrics.topInset
        let maxY = max(minY, metrics.contentHeight + metrics.bottomInset - metrics.visibleHeight)
        let nextY = min(maxY, max(minY, metrics.offsetY + delta))
        guard delta != 0, abs(nextY - metrics.offsetY) >= 0.5 else {
            scrollTask = nil
            return false
        }
        scrollHandler?(nextY)
        updateTarget(at: point, for: activeSource)
        return true
    }

    static func scrollDelta(at point: CGPoint, in viewport: CGRect) -> CGFloat {
        guard viewport.height > 0 else { return 0 }
        let margin = min(24, viewport.height / 4)
        guard viewport.insetBy(dx: 0, dy: -margin).contains(point) else { return 0 }
        let topPull = max(0, viewport.minY + margin - point.y)
        let bottomPull = max(0, point.y - (viewport.maxY - margin))
        return (bottomPull - topPull) * 0.75
    }

    private func refreshTargetIfDragging() {
        guard isDragging, let pointer, let activeSource else { return }
        updateTarget(at: pointer, for: activeSource)
    }

    private func updateTarget(at point: CGPoint, for source: Item) {
        guard viewport.contains(point) else {
            target = nil
            targetFrame = nil
            return
        }
        let sectionDrag = spanningItems.contains(source)
        var candidateFrames: [Item: CGRect] = [:]
        var rows: [(Item, CGRect)] = []
        for item in enabledItems where canMove(source, item) {
            if let frame = resolvedFrame(for: item) {
                candidateFrames[item] = frame
                rows.append((item, frame))
            }
        }
        let nextTarget = Self.dropTarget(
            for: source, at: point.y, in: rows, snapToSectionEdges: sectionDrag, canMove: canMove
        )
        target = nextTarget
        targetFrame = nextTarget.flatMap { candidateFrames[$0.item] }
    }

    static func dropTarget(for source: Item, at y: CGFloat, in rows: [(Item, CGRect)],
                           snapToSectionEdges: Bool = false,
                           canMove: (Item, Item) -> Bool = { _, _ in true }) -> Target? {
        let hovered = rows.first { item, rect in y >= rect.minY && y < rect.maxY && canMove(source, item) }
        let match = hovered ?? (snapToSectionEdges ? nearestSection() : nil)
        guard let (item, rect) = match, item != source else { return nil }
        return Target(item: item, edge: y <= rect.midY ? .top : .bottom)

        func nearestSection() -> (Item, CGRect)? {
            rows.filter { canMove(source, $0.0) }.min { first, second in
                let firstDistance = distance(to: first.1)
                let secondDistance = distance(to: second.1)
                return firstDistance == secondDistance ? first.1.minY < second.1.minY : firstDistance < secondDistance
            }
        }
        func distance(to rect: CGRect) -> CGFloat { max(rect.minY - y, y - rect.maxY, 0) }
    }

    func finish(_ item: Item, session: UUID, at point: CGPoint) {
        guard activeSession == session, activeSource == item else { return }
        updateTarget(at: point, for: item)
        let completed = target
        cancel()
        if let completed, enabledItems.contains(completed.item) {
            moves[completed.item]?(item, completed.edge)
        }
    }

    func cancel(ifSource item: Item) {
        if activeSource == item { cancel() }
    }

    func cancel() {
        activeSource = nil
        activeSession = nil
        target = nil
        targetFrame = nil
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

private struct PaneDragSurface<Item: Hashable>: View {
    private struct PressState {
        let session = UUID()
        var didDrag = false
    }

    let item: Item
    let drag: PaneDragController<Item>
    let isEnabled: Bool
    let help: String
    let onClick: () -> Void

    @State private var pressState: PressState?
    @State private var surfaceFrame: CGRect = .zero

    var body: some View {
        let spaceName = drag.spaceName
        Color.clear
            .contentShape(Rectangle())
            .pointerStyle(isEnabled ? (drag.activeSource == item ? .grabActive : .grabIdle) : .default)
            .help(isEnabled ? help : "")
            .allowsHitTesting(isEnabled)
            .onGeometryChange(for: CGRect.self) { geometry in
                geometry.frame(in: .named(spaceName))
            } action: { rect in
                surfaceFrame = rect
            }
            .highPriorityGesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .named(spaceName))
                    .onChanged { value in
                        guard isEnabled else { return }
                        var state = pressState ?? PressState()
                        if !state.didDrag {
                            guard hypot(value.translation.width, value.translation.height) >= 5 else {
                                pressState = state
                                return
                            }
                            state.didDrag = true
                            pressState = state
                            drag.begin(item, session: state.session)
                        }
                        drag.track(item, session: state.session, at: value.location)
                    }
                    .onEnded { value in
                        let state = pressState
                        pressState = nil
                        guard isEnabled else { return }
                        if let state, state.didDrag {
                            drag.finish(item, session: state.session, at: value.location)
                        } else if surfaceFrame.isEmpty || surfaceFrame.contains(value.location) {
                            onClick()
                        }
                    }
            )
            .onChange(of: isEnabled) { _, enabled in
                if !enabled {
                    pressState = nil
                    drag.cancel(ifSource: item)
                }
            }
            .onDisappear {
                pressState = nil
                drag.cancel(ifSource: item)
            }
    }
}
