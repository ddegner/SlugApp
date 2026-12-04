import AppKit
import SwiftUI
@testable import FrameReviewApp

/// Offscreen tests drive native responders without requiring NSApp.keyWindow.
/// Shipping windows install ReviewWindowKeyMonitor once at their root.
extension View {
    func metadataTabNavigation(workspace: Workspace? = nil, role: ReviewWindow = .contactSheet) -> some View {
        background {
            MetadataTabNavigationFixture(workspace: workspace, role: role)
                .allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}

private struct MetadataTabNavigationFixture: NSViewRepresentable {
    let workspace: Workspace?
    let role: ReviewWindow
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.reviewFocusCoordinator) private var coordinator

    func makeNSView(context: Context) -> NavigationView { NavigationView() }
    func updateNSView(_ view: NavigationView, context: Context) {
        view.workspace = workspace
        view.role = role
        view.isEnabled = isEnabled
        view.coordinator = coordinator
    }
    static func dismantleNSView(_ view: NavigationView, coordinator: ()) { view.disconnect() }

    final class NavigationView: NSView {
        weak var workspace: Workspace?
        var role = ReviewWindow.contactSheet
        var isEnabled = true
        weak var coordinator: ReviewFocusCoordinator?
        private var keyMonitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            disconnect()
            guard window != nil else { return }
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, isEnabled, let window, event.window === window,
                      !isHiddenOrHasHiddenAncestor else { return event }
                let handled: Bool
                if let workspace { handled = workspace.handleReviewTab(event, in: window, role: role) }
                else { handled = coordinator?.handleTab(event, in: window) == true }
                return handled ? nil : event
            }
        }

        func disconnect() {
            if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
            keyMonitor = nil
        }
    }
}
