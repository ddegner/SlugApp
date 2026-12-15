import AppKit
import SwiftUI

/// Handle modified clicks inside the filter cells before the native toolbar
/// takes them for item dragging or its customization menu.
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
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .rightMouseDown]) { [weak self] event in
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
            if let menu = menu(for: event) {
                NSMenu.popUpContextMenu(menu, with: event, for: self)
                return nil
            }
            let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
            guard event.type == .leftMouseDown || pressed != nil,
                  modifiers == .option || modifiers == .command, window?.isKeyWindow == true,
                  let (workspace, _, index) = target(for: event) else { return event }
            if event.type == .leftMouseDown {
                pressedIndex = index
            } else if pressed == index {
                workspace.applyReviewFilter(commands[index], isolate: true)
            }
            return nil
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            guard event.type == .rightMouseDown || (event.type == .leftMouseDown && event.modifierFlags.contains(.control)),
                  let (workspace, tab, index) = target(for: event) else { return nil }
            let command = commands[index]
            let name: String
            switch command {
            case .rating(let rating): name = String(rating)
            case .label(let label): name = label.title
            default: return nil
            }
            return NSHostingMenu(rootView: ReviewFilterContextMenu(name: name) { [weak workspace, weak tab] operation in
                guard let workspace, let tab, workspace.activeTab === tab else { return }
                workspace.applyReviewFilter(command, operation: operation)
            })
        }

        private func target(for event: NSEvent) -> (Workspace, ReviewTab, Int)? {
            guard let window, event.window === window,
                  window.toolbar?.isVisible == true, window.toolbar?.customizationPaletteIsRunning != true,
                  enabled, !isHiddenOrHasHiddenAncestor,
                  let workspace, let tab = workspace.activeTab, tab.id == tabID, tab.canReviewPhotos,
                  !workspace.isQuitting, workspace.permitsReviewInteraction(in: window),
                  let index = cellIndex(at: convert(event.locationInWindow, from: nil)) else { return nil }
            return (workspace, tab, index)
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

private struct ReviewFilterContextMenu: View {
    let name: String
    let apply: (ReviewFilterCommand.Operation) -> Void

    var body: some View {
        Button("Turn all On") { apply(.allOn) }
        Button("Turn all Off") { apply(.allOff) }
        Button("Turn On all but \(name)") { apply(.allExcept) }
        Button("Turn Off all but \(name)") { apply(.only) }
    }
}
