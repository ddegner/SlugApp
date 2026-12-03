import AppKit
import FrameReviewCore
import Observation
import SwiftUI

/// A photo becomes markable only after the display has passed its submission time.
/// Ownership and generation checks prevent a detached observer or old decode from authorizing it.
@MainActor @Observable
final class PreviewPresentation {
    private(set) var target: PreviewMarkTarget?
    private(set) var readyTarget: PreviewMarkTarget?
    private(set) var generation = UUID()
    var isActive = true
    @ObservationIgnored private(set) var image: CGImage?
    @ObservationIgnored private(set) weak var window: NSWindow?
    @ObservationIgnored private(set) var owner: UUID?
    @ObservationIgnored private var submittedAt: CFTimeInterval = 0

    @discardableResult
    func submit(
        _ target: PreviewMarkTarget?, image: CGImage?, owner: UUID, window: NSWindow?,
        at timestamp: CFTimeInterval = CACurrentMediaTime()
    ) -> UUID {
        if self.owner != owner || self.target != target || self.window !== window {
            generation = UUID()
            readyTarget = nil
            submittedAt = timestamp
        }
        self.owner = owner
        self.target = target
        self.image = image
        self.window = window
        return generation
    }

    @discardableResult
    func acknowledge(owner: UUID, generation: UUID, at timestamp: CFTimeInterval)
        -> PreviewMarkTarget?
    {
        guard isActive, self.owner == owner, self.generation == generation, timestamp >= submittedAt,
            window != nil, image != nil, let target
        else { return nil }
        readyTarget = target
        return target
    }

    func detach(owner: UUID) {
        guard self.owner == owner else { return }
        let active = isActive
        reset()
        isActive = active
    }

    func reset() {
        self.owner = nil
        window = nil
        target = nil
        image = nil
        readyTarget = nil
        generation = UUID()
        isActive = false
    }
}

/// Native display acknowledgment only; the image, scrolling, gestures, and focus belong to SwiftUI.
struct PreviewDisplayObserver: NSViewRepresentable {
    let workspace: Workspace
    let target: PreviewMarkTarget?
    let image: CGImage?

    func makeNSView(context: Context) -> Observer { Observer(workspace: workspace) }

    func updateNSView(_ view: Observer, context: Context) {
        view.target = target
        view.image = image
        view.submit()
    }

    static func dismantleNSView(_ view: Observer, coordinator: ()) { view.detach() }

    final class Observer: NSView {
        weak var workspace: Workspace?
        var target: PreviewMarkTarget?
        var image: CGImage?
        private let owner = UUID()
        private var generation = UUID()
        private var link: CADisplayLink?
        private var traceGeneration: UUID?
        private var traceID: UInt64 = 0

        init(workspace: Workspace) {
            self.workspace = workspace
            super.init(frame: .zero)
        }
        @available(*, unavailable) required init?(coder: NSCoder) { nil }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func layout() {
            super.layout()
            submit()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            guard let window else {
                detach()
                return
            }
            NotificationCenter.default.addObserver(
                self, selector: #selector(visibilityChanged),
                name: NSWindow.didChangeOcclusionStateNotification, object: window)
            NotificationCenter.default.addObserver(
                self, selector: #selector(becameKey),
                name: NSWindow.didBecomeKeyNotification, object: window)
            submit()
        }

        @objc private func becameKey() { submit() }

        func submit() {
            guard let workspace, let window, workspace.previewWindow === window, !bounds.isEmpty else { return }
            let current = workspace.activeTab.flatMap { tab in
                tab.focused.map { PreviewMarkTarget(tab: tab, capture: $0) }
            }
            guard target == current else { return }
            let presentation = workspace.previewPresentation
            generation = presentation.submit(target, image: image, owner: owner, window: window)
            if image != nil, traceGeneration != generation {
                traceGeneration = generation
                traceID = workspace.activeTab?.navigationTraceID ?? 0
                ReviewTrace.record("image_submitted", id: traceID,
                                   capture: workspace.activeTab?.focused?.filename ?? "")
            }
            visibilityChanged()
            guard presentation.isActive, target != nil, image != nil, presentation.readyTarget != target else { return }
            if link == nil {
                link = displayLink(target: self, selector: #selector(displayed(_:)))
                link?.add(to: .main, forMode: .common)
            }
            link?.isPaused = false
        }

        @objc private func visibilityChanged() {
            guard let window, workspace?.previewPresentation.owner == owner else { return }
            let active =
                workspace?.previewWindow === window && window.isVisible && !window.isMiniaturized
                && !NSApplication.shared.isHidden
            let wasActive = workspace?.previewPresentation.isActive == true
            if workspace?.previewPresentation.isActive != active {
                workspace?.previewPresentation.isActive = active
            }
            if !active { link?.isPaused = true } else if !wasActive { submit() }
        }

        @objc private func displayed(_ link: CADisplayLink) {
            guard let workspace, window != nil,
                let target = workspace.previewPresentation.acknowledge(
                    owner: owner, generation: generation,
                    at: link.timestamp)
            else { return }
            workspace.lastPresentedPreviewTarget = target
            // This is a display-link acknowledgment, not a measurement of observed screen pixels.
            ReviewTrace.record("display_acknowledged", id: traceID,
                               capture: workspace.activeTab?.focused?.filename ?? "")
            link.isPaused = true
        }

        func detach() {
            link?.invalidate()
            link = nil
            image = nil
            workspace?.previewPresentation.detach(owner: owner)
            NotificationCenter.default.removeObserver(self)
        }
    }
}
