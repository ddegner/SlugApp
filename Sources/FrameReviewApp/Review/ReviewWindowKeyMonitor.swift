import AppKit
import FrameReviewCore
import SwiftUI

/// Native event receipt feeds the shared policy before the next SwiftUI render turn.
/// Tab follows visible folders, photos and metadata. Other keys retain their native ownership.
struct ReviewWindowKeyMonitor: NSViewRepresentable {
    let workspace: Workspace
    var role: ReviewWindow = .preview

    func makeNSView(context: Context) -> Monitor { Monitor() }
    func updateNSView(_ view: Monitor, context: Context) {
        view.workspace = workspace
        view.role = role
    }
    static func dismantleNSView(_ view: Monitor, coordinator: ()) { view.disconnect() }

    final class Monitor: NSView {
        weak var workspace: Workspace?
        var role = ReviewWindow.preview
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            disconnect()
            guard window != nil else { return }
            let events: NSEvent.EventTypeMask = [.keyDown, .keyUp, .leftMouseDown, .rightMouseDown, .otherMouseDown]
            monitor = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
                if event.type != .keyUp { self?.workspace?.windowRouter.thumbnailClick.finish(before: event) }
                guard let self, let workspace, let window,
                      window === workspace.windowRouter.window(for: role), window === NSApp.keyWindow,
                      (event.window ?? window) === window else { return event }
                if role == .preview, event.type != .keyDown || !event.isARepeat {
                    workspace.previewSession?.navigationKeys.end()
                }
                guard event.type == .keyDown else { return event }
                if workspace.handleReviewTab(event, in: window, role: role) {
                    return nil
                }
                // GridSurface supplies the current row geometry when handling its arrow keys.
                guard role == .preview else { return event }
                let id = ReviewTrace.nextID()
                ReviewTrace.record("native_event_received", id: id)
                let mode = workspace.reviewMode(for: role)
                let handled = ReviewTrace.$interaction.withValue(id) {
                    workspace.handleKey(event, surfaceMode: mode)
                }
                return handled ? nil : event
            }
        }

        func disconnect() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}

extension Workspace {
    /// All review-window Tab routing passes through the same interaction policy.
    func handleReviewTab(_ event: NSEvent, in window: NSWindow, role: ReviewWindow) -> Bool {
        guard window === windowRouter.window(for: role), !isQuitting, commandPalette == nil,
              permitsReviewInteraction(in: window) else { return false }
        let template = batchEditor.window == role ? batchEditor.tabNavigation : nil
        return focusCoordinator(for: role).handleTab(event, in: window, template: template)
    }
}
