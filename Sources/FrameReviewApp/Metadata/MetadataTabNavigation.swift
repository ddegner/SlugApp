import AppKit
import SwiftUI

extension View {
    func metadataTabNavigation() -> some View {
        background {
            MetadataTabNavigation()
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

private struct MetadataTabNavigation: NSViewRepresentable {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.reviewFocusCoordinator) private var coordinator

    func makeNSView(context: Context) -> NavigationView { NavigationView() }

    func updateNSView(_ view: NavigationView, context: Context) {
        view.isEnabled = isEnabled
        view.coordinator = coordinator
    }

    static func dismantleNSView(_ view: NavigationView, coordinator: ()) { view.disconnect() }

    final class NavigationView: NSView {
        var isEnabled = true
        weak var coordinator: ReviewFocusCoordinator?
        private var keyMonitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            disconnect()
            guard window != nil else { return }
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                self?.advance(for: event) == true ? nil : event
            }
        }

        private func advance(for event: NSEvent) -> Bool {
            let modifiers = event.modifierFlags.intersection([.shift, .command, .control, .option])
            guard isEnabled, event.keyCode == 48, modifiers.isEmpty || modifiers == .shift,
                  let window, event.window === window, window.attachedSheet == nil,
                  let responder = window.firstResponder as? NSView,
                  (responder as? NSTextView)?.hasMarkedText() != true,
                  !isHiddenOrHasHiddenAncestor else { return false }
            return coordinator?.advanceField(backwards: modifiers == .shift, in: window) == true
        }

        func disconnect() {
            if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
            keyMonitor = nil
        }
    }
}
