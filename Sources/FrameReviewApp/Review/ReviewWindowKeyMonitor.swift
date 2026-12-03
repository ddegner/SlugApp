import AppKit
import FrameReviewCore
import SwiftUI

/// Native event receipt feeds the shared policy before the next SwiftUI render turn.
/// Text editors, outlines, menus, and dialogs retain their responder handling.
struct ReviewWindowKeyMonitor: NSViewRepresentable {
    let workspace: Workspace

    func makeNSView(context: Context) -> Monitor { Monitor() }
    func updateNSView(_ view: Monitor, context: Context) { view.workspace = workspace }
    static func dismantleNSView(_ view: Monitor, coordinator: ()) { view.disconnect() }

    final class Monitor: NSView {
        weak var workspace: Workspace?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            disconnect()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let workspace, let window,
                      window === workspace.previewWindow, window === NSApp.keyWindow,
                      (event.window ?? window) === window else { return event }
                let id = ReviewTrace.nextID()
                ReviewTrace.record("native_event_received", id: id)
                let mode: ReviewMode = workspace.activeTab?.mode == .compare ? .compare : .preview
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
