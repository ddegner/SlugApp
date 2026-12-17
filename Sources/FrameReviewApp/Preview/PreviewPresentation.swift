import AppKit
import FrameReviewCore
import Observation
import SwiftUI
import Synchronization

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
    @ObservationIgnored weak var surface: PreviewDisplayObserver.Observer?
    @ObservationIgnored private var submittedAt: CFTimeInterval = 0

    @discardableResult
    func submit(
        _ target: PreviewMarkTarget?, image: CGImage?, owner: UUID, window: NSWindow?,
        at timestamp: CFTimeInterval = CACurrentMediaTime()
    ) -> UUID {
        if self.owner != owner || self.target != target || self.window !== window || (self.image == nil) != (image == nil) {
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
        surface = nil
        window = nil
        target = nil
        image = nil
        readyTarget = nil
        generation = UUID()
        isActive = false
    }
}

/// SwiftUI owns the viewport. This standalone sublayer has one serial writer
/// for its pixels, independent of layout in the two windows.
private final class FitPhotoLayer: CALayer, @unchecked Sendable {
    private static let commits = DispatchQueue(label: "com.degner.framereview.fit", qos: .userInteractive)
    private let state: Mutex<(revision: UInt64, committedAt: CFTimeInterval)>

    @MainActor init(initialPixels: CGImage) {
        state = Mutex((revision: 0, committedAt: CACurrentMediaTime()))
        super.init()
        contentsGravity = .resizeAspect
        minificationFilter = .trilinear
        autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        contents = initialPixels
    }

    override init(layer: Any) {
        state = Mutex((revision: 0, committedAt: .infinity))
        super.init(layer: layer)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    @MainActor func display(_ pixels: CGImage) {
        let revision = state.withLock {
            $0.revision &+= 1
            $0.committedAt = .infinity
            return $0.revision
        }
        Self.commits.async { [self] in
            guard state.withLock({ $0.revision == revision }) else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            contents = pixels
            CATransaction.commit()
            let time = CACurrentMediaTime()
            state.withLock { if $0.revision == revision { $0.committedAt = time } }
        }
    }

    func hasCommitted(at time: CFTimeInterval) -> Bool {
        state.withLock { $0.committedAt <= time }
    }
}

/// The display observer hosts the Fit pixels within SwiftUI's viewport. At any other
/// zoom the SwiftUI scroll document draws the image, including its 1:1 pixel alignment.
struct PreviewDisplayObserver: NSViewRepresentable {
    let workspace: Workspace
    let target: PreviewMarkTarget?
    let image: CGImage?
    let fits: Bool

    func makeNSView(context: Context) -> Observer { Observer(workspace: workspace) }

    func updateNSView(_ view: Observer, context: Context) {
        view.target = target
        view.image = image
        view.fits = fits
        view.submit()
    }

    static func dismantleNSView(_ view: Observer, coordinator: ()) { view.detach() }

    final class Observer: NSView {
        weak var workspace: Workspace?
        var target: PreviewMarkTarget?
        var image: CGImage?
        var fits = false
        private var photo: FitPhotoLayer?
        private var requestedPixels: CGImage?
        private let owner = UUID()
        private var generation = UUID()
        private var link: CADisplayLink?
        private var traceGeneration: UUID?
        private var traceID: UInt64 = 0

        init(workspace: Workspace) {
            self.workspace = workspace
            super.init(frame: .zero)
            layer = CALayer()
            wantsLayer = true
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

        // Commit even a quick reversal through the same generation and display gate.
        // SwiftUI can coalesce A → B → A into a single update.
        func showCachedFit(_ frame: PreviewLoadedFrame, for capture: PhotoCapture, in tab: ReviewTab) {
            guard fits, let workspace, let window, workspace.previewWindow === window,
                  workspace.previewPresentation.owner == owner, !bounds.isEmpty,
                  workspace.activeTab === tab, tab.previewFocused == capture,
                  frame.leaseID == ObjectIdentifier(tab.lease), frame.belongs(to: capture),
                  frame.request.representation == .fit else { return }
            let next = PreviewMarkTarget(tab: tab, capture: capture)
            guard workspace.previewPresentation.target != next else { return }
            target = next
            image = frame.image.image
            submit()
        }

        private func setPixels(_ pixels: CGImage?) {
            guard let layer, requestedPixels !== pixels else { return }
            requestedPixels = pixels
            // Attach and remove in the viewport's transaction. A delayed Fit swap
            // can never cover the zoomed document or clear it before it is drawn.
            guard let pixels else {
                photo?.removeFromSuperlayer()
                photo = nil
                return
            }
            if photo == nil {
                let photo = FitPhotoLayer(initialPixels: pixels)
                photo.frame = layer.bounds
                layer.addSublayer(photo)
                self.photo = photo
                return
            }
            photo?.display(pixels)
        }

        func submit() {
            guard let workspace, let window, workspace.previewWindow === window, !bounds.isEmpty else { return }
            let current = workspace.activeTab.flatMap { tab in
                tab.previewFocused.map { PreviewMarkTarget(tab: tab, capture: $0) }
            }
            guard target == current else { return }
            let presentation = workspace.previewPresentation
            presentation.surface = self
            setPixels(fits ? image : nil)
            generation = presentation.submit(target, image: image, owner: owner, window: window)
            if image != nil, traceGeneration != generation {
                traceGeneration = generation
                traceID = workspace.activeTab?.navigationTraceID ?? 0
                ReviewTrace.record("image_submitted", id: traceID,
                                   capture: workspace.activeTab?.previewFocused?.filename ?? "")
            }
            visibilityChanged()
            guard presentation.isActive, target != nil, image != nil, presentation.readyTarget != target else {
                link?.isPaused = true
                return
            }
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
                workspace.previewPresentation.isActive,
                workspace.previewPresentation.owner == owner,
                workspace.previewPresentation.image != nil
            else {
                link.isPaused = true
                return
            }
            guard photo?.hasCommitted(at: link.timestamp) != false,
                let target = workspace.previewPresentation.acknowledge(
                    owner: owner, generation: generation,
                    at: link.timestamp)
            else { return }
            workspace.lastPresentedPreviewTarget = target
            // This is a display-link acknowledgment, not a measurement of observed screen pixels.
            ReviewTrace.record("display_acknowledged", id: traceID,
                               capture: workspace.activeTab?.previewFocused?.filename ?? "")
            link.isPaused = true
        }

        func detach() {
            link?.invalidate()
            link = nil
            image = nil
            setPixels(nil)
            workspace?.previewPresentation.detach(owner: owner)
            NotificationCenter.default.removeObserver(self)
        }
    }
}
