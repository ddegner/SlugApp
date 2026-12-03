import AppKit
import SwiftUI

/// Native toolbars reserve Command-drag for moving items. Handle Command-click
/// before the toolbar gets it, limited to the equal-width filter cells.
struct ReviewFilterCommandClickArea: NSViewRepresentable {
    let workspace: Workspace
    let tabID: UUID?
    let commands: [ReviewFilterCommand]
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection

    func makeNSView(context: Context) -> EventView {
        let view = EventView(frame: .zero)
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: EventView, context: Context) {
        let ordered = layoutDirection == .leftToRight ? commands : Array(commands.reversed())
        view.configure(workspace: workspace, tabID: tabID, commands: ordered, enabled: isEnabled)
    }

    static func dismantleNSView(_ view: EventView, coordinator: ()) {
        view.stopMonitoring()
    }

    final class EventView: NSView {
        private weak var workspace: Workspace?
        private var tabID: UUID?
        private var commands: [ReviewFilterCommand] = []
        private var enabled = false
        private var monitor: Any?
        private var pressedIndex: Int?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func configure(workspace: Workspace, tabID: UUID?, commands: [ReviewFilterCommand], enabled: Bool) {
            if self.workspace !== workspace || self.tabID != tabID || self.commands.count != commands.count || !enabled {
                pressedIndex = nil
            }
            self.workspace = workspace
            self.tabID = tabID
            self.commands = commands
            self.enabled = enabled
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopMonitoring()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
                guard let self else { return event }
                return self.route(event)
            }
        }

        func stopMonitoring() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            pressedIndex = nil
        }

        private func route(_ event: NSEvent) -> NSEvent? {
            let pressed = pressedIndex
            pressedIndex = nil
            guard event.type == .leftMouseDown || pressed != nil,
                  event.modifierFlags.intersection([.command, .control, .option, .shift]) == [.command],
                  let window, event.window === window, window.isKeyWindow,
                  window.toolbar?.isVisible == true, window.toolbar?.customizationPaletteIsRunning != true,
                  enabled, !isHiddenOrHasHiddenAncestor,
                  let workspace, let tab = workspace.activeTab, tab.id == tabID, tab.canReviewPhotos,
                  !workspace.isQuitting, workspace.permitsReviewInteraction(in: window),
                  let index = cellIndex(at: convert(event.locationInWindow, from: nil)) else { return event }
            if event.type == .leftMouseDown {
                pressedIndex = index
            } else if pressed == index {
                workspace.applyReviewFilter(commands[index], isolate: true)
            }
            return nil
        }

        private func cellIndex(at location: NSPoint) -> Int? {
            guard !commands.isEmpty, bounds.width > 0, bounds.contains(location), visibleRect.contains(location) else {
                return nil
            }
            let unit = (location.x - bounds.minX) / bounds.width
            let index = Int(unit * CGFloat(commands.count))
            return commands.indices.contains(index) ? index : nil
        }
    }
}
