import AppKit
import SwiftUI

/// Track a press across the whole strip before individual buttons or the
/// native toolbar can take over the drag.
struct ReviewFilterCommandClickArea: NSViewRepresentable {
    let workspace: Workspace
    let tabID: UUID?
    let commands: [ReviewFilterCommand]
    let inStatusBar: Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection

    func makeNSView(context: Context) -> EventView {
        let view = EventView(frame: .zero)
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: EventView, context: Context) {
        let ordered = layoutDirection == .leftToRight ? commands : Array(commands.reversed())
        view.configure(workspace: workspace, tabID: tabID, commands: ordered, enabled: isEnabled, inStatusBar: inStatusBar)
    }

    static func dismantleNSView(_ view: EventView, coordinator: ()) {
        view.stopMonitoring()
    }

    final class EventView: NSView {
        private weak var workspace: Workspace?
        private var tabID: UUID?
        private var commands: [ReviewFilterCommand] = []
        private var enabled = false
        private var inStatusBar = false
        private var monitor: Any?
        private enum Press {
            case isolate(Int)
            case sweep(last: Int, include: Bool)
        }
        private var press: Press?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func configure(workspace: Workspace, tabID: UUID?, commands: [ReviewFilterCommand], enabled: Bool, inStatusBar: Bool) {
            if self.workspace !== workspace || self.tabID != tabID || self.commands != commands
                || self.inStatusBar != inStatusBar || !enabled {
                press = nil
            }
            self.workspace = workspace
            self.tabID = tabID
            self.commands = commands
            self.enabled = enabled
            self.inStatusBar = inStatusBar
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopMonitoring()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(
                matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .rightMouseDown]
            ) { [weak self] event in
                guard let self else { return event }
                return self.route(event)
            }
        }

        func stopMonitoring() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            press = nil
        }

        private func route(_ event: NSEvent) -> NSEvent? {
            let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
            // Command-click leaves the other review window key. Capture it here
            // before AppKit starts moving the toolbar item.
            let canTrack = modifiers == .command || window?.isKeyWindow == true
            if event.type == .leftMouseDown || event.type == .rightMouseDown {
                press = nil
                if let menu = menu(for: event) {
                    NSMenu.popUpContextMenu(menu, with: event, for: self)
                    return nil
                }
                guard event.type == .leftMouseDown, canTrack,
                      let (_, tab, index) = target(for: event) else { return event }
                if modifiers.isEmpty {
                    press = .sweep(last: index, include: !tab.isFilterEnabled(commands[index]))
                } else if modifiers == .option || modifiers == .command {
                    press = .isolate(index)
                } else {
                    return event
                }
                return nil
            }

            guard let press else { return event }
            let released = event.type == .leftMouseUp
            if released { self.press = nil }
            guard canTrack, event.window === window else {
                self.press = nil
                return event
            }
            guard let (workspace, _, index) = target(for: event) else { return nil }
            switch press {
            case .isolate(let start):
                if released, start == index, modifiers == .option || modifiers == .command {
                    workspace.applyReviewFilter(commands[index], isolate: true)
                }
            case .sweep(let last, let include):
                // A click commits on release. A drag applies the starting choice
                // to every crossed cell, including those skipped by fast motion.
                guard released || last != index else { return nil }
                if !released { self.press = .sweep(last: index, include: include) }
                let range = min(last, index)...max(last, index)
                workspace.applyReviewFilters(Array(commands[range]), operation: .setIncluded(include))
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
            case .label: name = command.title
            default: return nil
            }
            return NSHostingMenu(rootView: ReviewFilterContextMenu(name: name) { [weak workspace, weak tab] operation in
                guard let workspace, let tab, workspace.activeTab === tab else { return }
                workspace.applyReviewFilters([command], operation: operation)
            })
        }

        private func target(for event: NSEvent) -> (Workspace, ReviewTab, Int)? {
            guard let window, event.window === window,
                  inStatusBar || window.toolbar?.isVisible == true, window.toolbar?.customizationPaletteIsRunning != true,
                  enabled, !isHiddenOrHasHiddenAncestor,
                  let workspace, let tab = workspace.activeTab, tab.id == tabID, tab.canReviewPhotos,
                  !workspace.isQuitting, !workspace.transferReconnectIsKey,
                  workspace.permitsReviewInteraction(in: window) else { return nil }
            var point = convert(event.locationInWindow, from: nil)
            if event.type == .leftMouseDragged, case .sweep = press {
                // A fast horizontal drag may already be past the final swatch.
                point.x = min(max(point.x, bounds.minX), bounds.maxX - 0.5)
            }
            guard let index = cellIndex(at: point) else { return nil }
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
