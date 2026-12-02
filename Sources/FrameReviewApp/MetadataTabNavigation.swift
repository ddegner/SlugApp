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

    func makeNSView(context: Context) -> NavigationView { NavigationView() }

    func updateNSView(_ view: NavigationView, context: Context) {
        view.isEnabled = isEnabled
    }

    static func dismantleNSView(_ view: NavigationView, coordinator: ()) { view.disconnect() }

    final class NavigationView: NSView {
        var isEnabled = true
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
                  !isHiddenOrHasHiddenAncestor,
                  let root = enclosingScrollView?.documentView ?? window.contentView else { return false }
            let controls = editingControls(in: root)
            guard let index = controls.firstIndex(where: {
                $0 === responder || ($0 as? NSTextField)?.currentEditor() === responder
                    || responder.isDescendant(of: $0)
            }) else { return false }
            let direction = modifiers == .shift ? -1 : 1
            let target = controls[(index + direction + controls.count) % controls.count]
            guard window.makeFirstResponder(target) else { return false }
            target.scrollToVisible(target.bounds)
            return true
        }

        private func editingControls(in root: NSView) -> [NSView] {
            let region = convert(bounds, to: nil)
            var controls: [(view: NSView, frame: CGRect)] = []
            func visit(_ view: NSView) {
                guard !view.isHiddenOrHasHiddenAncestor else { return }
                let editable: Bool
                if let field = view as? NSTextField {
                    editable = field.isEditable && field.isEnabled
                } else if let editor = view as? NSTextView {
                    editable = editor.isEditable && !editor.isFieldEditor
                } else {
                    editable = false
                }
                if editable, view.acceptsFirstResponder {
                    let frame = view.convert(view.bounds, to: nil)
                    if !frame.isEmpty, region.contains(CGPoint(x: frame.midX, y: frame.midY)) {
                        controls.append((view, frame))
                    }
                    return
                }
                for child in view.subviews { visit(child) }
            }
            visit(root)
            // Match the displayed field order, including customized and nested IPTC fields.
            return controls.sorted {
                if $0.frame.maxY != $1.frame.maxY { return $0.frame.maxY > $1.frame.maxY }
                return $0.frame.minX < $1.frame.minX
            }.map(\.view)
        }

        func disconnect() {
            if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
            keyMonitor = nil
        }
    }
}
