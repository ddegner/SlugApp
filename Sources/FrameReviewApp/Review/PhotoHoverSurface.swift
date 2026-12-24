import AppKit
import SwiftUI

/// Share pointer tracking between collection items, the Light Table's pointer
/// surface and the filmstrip. Resolve the file list only after the pointer rests.
class PhotoHoverSurface: NSView {
    var photoHelp: (() -> PhotoToolTip?)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [
            .inVisibleRect, .activeInKeyWindow, .mouseEnteredAndExited, .mouseMoved
        ], owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { nil }

    func photoToolTip(at point: NSPoint) -> PhotoToolTip? { photoHelp?() }

    override func mouseEntered(with event: NSEvent) {
        PhotoHoverPresenter.shared.track(self, at: event.locationInWindow)
    }

    override func mouseMoved(with event: NSEvent) {
        PhotoHoverPresenter.shared.track(self, at: event.locationInWindow)
    }

    override func mouseExited(with event: NSEvent) { endPhotoHover() }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if window !== newWindow { endPhotoHover() }
        super.viewWillMove(toWindow: newWindow)
    }

    func endPhotoHover() {
        let hover = PhotoHoverPresenter.shared
        if hover.source === self { hover.dismiss() }
    }
}

/// The native tracking view sits behind SwiftUI's existing hit targets.
struct FilmstripPhotoHover: NSViewRepresentable {
    let help: () -> PhotoToolTip?

    final class Surface: PhotoHoverSurface {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> Surface { Surface(frame: .zero) }
    func updateNSView(_ view: Surface, context: Context) { view.photoHelp = help }
}

/// One nonactivating, click-through panel for the app. Keyboard and pointer
/// input dismiss it without consuming the event that the photographer sent.
@MainActor
final class PhotoHoverPresenter: NSObject {
    static let shared = PhotoHoverPresenter()
    private(set) weak var source: PhotoHoverSurface?
    private var origin = NSPoint.zero
    private var timer: Timer?
    private var monitor: Any?
    private var panel: NSPanel?

    func track(_ view: PhotoHoverSurface, at point: NSPoint) {
        guard let window = view.window, window.isKeyWindow, NSEvent.pressedMouseButtons == 0 else { return }
        if source === view {
            guard hypot(point.x - origin.x, point.y - origin.y) > 4 else { return }
            hidePanel()
        } else {
            dismiss()
            source = view
            monitor = NSEvent.addLocalMonitorForEvents(matching: [
                .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel, .magnify, .swipe
            ]) { [weak self] event in
                self?.dismiss()
                return event
            }
            for name in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification,
                         NSWindow.willMoveNotification, NSWindow.didResizeNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(dismiss), name: name, object: window)
            }
        }
        origin = point
        if let timer {
            timer.fireDate = Date(timeIntervalSinceNow: 0.55)
        } else {
            timer = Timer.scheduledTimer(timeInterval: 0.55, target: self, selector: #selector(show), userInfo: nil, repeats: false)
        }
    }

    @objc private func show() {
        timer = nil
        guard let source, let window = source.window, window.isKeyWindow, window.attachedSheet == nil,
              NSEvent.pressedMouseButtons == 0, !source.isHiddenOrHasHiddenAncestor else { dismiss(); return }
        let point = window.mouseLocationOutsideOfEventStream
        let local = source.convert(point, from: nil)
        let pointer = window.convertPoint(toScreen: point)
        guard source.visibleRect.contains(local), let info = source.photoToolTip(at: local),
              let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) }) ?? window.screen
        else { dismiss(); return }

        let panel = Self.makePanel(info, appearance: source.effectiveAppearance,
                                   pointer: pointer, visible: screen.visibleFrame.insetBy(dx: 6, dy: 6))
        self.panel = panel
        window.addChildWindow(panel, ordered: .above)
    }

    static func makePanel(_ info: PhotoToolTip, appearance: NSAppearance, pointer: NSPoint, visible: NSRect) -> NSPanel {
        let host = NSHostingView(rootView: PhotoToolTipView(info: info, width: min(416, visible.width)))
        host.appearance = appearance
        let frame = Self.frame(size: host.fittingSize, pointer: pointer, visible: visible)
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.animationBehavior = .none
        panel.ignoresMouseEvents = true
        panel.isExcludedFromWindowsMenu = true
        panel.setAccessibilityElement(false)
        panel.contentView = host
        return panel
    }

    static func frame(size: NSSize, pointer: NSPoint, visible: NSRect) -> NSRect {
        let x = min(pointer.x + 10, visible.maxX - size.width)
        let below = pointer.y - 20 - size.height
        let y = below >= visible.minY ? below : min(pointer.y + 12, visible.maxY - size.height)
        return NSRect(origin: NSPoint(x: max(visible.minX, x), y: max(visible.minY, y)), size: size)
    }

    private func hidePanel() {
        guard let panel else { return }
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        self.panel = nil
    }

    @objc func dismiss() {
        timer?.invalidate()
        timer = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        NotificationCenter.default.removeObserver(self)
        hidePanel()
        source = nil
    }
}
