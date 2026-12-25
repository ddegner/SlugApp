import AppKit
import SwiftUI

enum IngestTabSection: Int {
    case source, destination, name, template, metadata
}

/// Ingest has a short Tab path. Other controls retain their native click and shortcut behavior.
@MainActor
final class IngestTabNavigation {
    private struct Stop {
        let order: [Int]
        weak var control: NSView?
    }

    private var stops: [UUID: Stop] = [:]

    func attach(_ control: NSView, owner: UUID, order: [Int]) {
        stops[owner] = Stop(order: order, control: control)
    }

    func remove(_ owner: UUID) { stops[owner] = nil }

    func containsResponder(in window: NSWindow) -> Bool {
        guard let current = window.firstResponder as? NSView else { return false }
        return stops.values.contains { entry in
            guard let control = entry.control, control.window === window else { return false }
            return owns(current, in: control)
        }
    }

    func owns(_ responder: NSView, in control: NSView) -> Bool {
        responder === control || (control as? NSTextField)?.currentEditor() === responder || responder.isDescendant(of: control)
    }

    func orderedControls(in window: NSWindow) -> [(order: [Int], control: NSView)] {
        var seen = Set<ObjectIdentifier>()
        return stops.values.sorted {
            $0.order.lexicographicallyPrecedes($1.order)
        }.compactMap { stop in
            guard let control = stop.control, control.window === window, !control.isHiddenOrHasHiddenAncestor,
                  control.acceptsFirstResponder, (control as? NSControl)?.isEnabled != false,
                  seen.insert(ObjectIdentifier(control)).inserted else { return nil }
            return (stop.order, control)
        }
    }

    func focusMetadata(at index: Int?) {
        guard let window = stops.values.compactMap({ $0.control?.window }).first(where: \.isKeyWindow) else { return }
        let controls = orderedControls(in: window).filter { $0.order.first == IngestTabSection.metadata.rawValue }
        let match = controls.filter { $0.order.dropFirst().first == index }
        let target = match.first(where: { $0.control is NSTextField }) ?? match.first ?? controls.first
        if let target, window.makeFirstResponder(target.control) { target.control.scrollToVisible(target.control.bounds) }
    }

    func advance(in window: NSWindow, backwards: Bool, focus: FocusState<IngestFocus?>.Binding?) -> Bool {
        // SwiftUI owns both lists. Their key views can change or be proxies as rows load.
        typealias Target = (order: [Int], control: NSView?, list: IngestFocus?)
        let lists: [Target] = focus == nil ? [] : [
            ([IngestTabSection.source.rawValue], nil, .sources),
            ([IngestTabSection.destination.rawValue], nil, .destinations)
        ]
        let ordered: [Target] = lists + orderedControls(in: window).map { ($0.order, $0.control, nil) }

        guard !ordered.isEmpty else { return false }
        let index = (window.firstResponder as? NSView).flatMap { current in
            ordered.firstIndex { _, control, _ in
                guard let control else { return false }
                return owns(current, in: control)
            }
        } ?? lists.firstIndex { $0.list == focus?.wrappedValue }
        let next: Int
        if let index {
            next = (index + (backwards ? -1 : 1) + ordered.count) % ordered.count
        } else if focus?.wrappedValue == .sequence || focus?.wrappedValue == .folderName || focus?.wrappedValue == .fileNames {
            let template = IngestTabSection.template.rawValue
            next = backwards
                ? ordered.lastIndex { $0.order[0] < template } ?? 0
                : ordered.firstIndex { $0.order[0] >= template } ?? 0
        } else {
            next = backwards ? ordered.count - 1 : 0
        }
        if let control = ordered[next].control {
            if window.makeFirstResponder(control) { control.scrollToVisible(control.bounds) }
        } else {
            focus?.wrappedValue = ordered[next].list
        }
        return true
    }
}

struct IngestTabKeyMonitor: NSViewRepresentable {
    let navigation: IngestTabNavigation
    var focus: FocusState<IngestFocus?>.Binding? = nil
    @Environment(\.isEnabled) private var enabled

    func makeNSView(context: Context) -> Monitor { Monitor() }

    func updateNSView(_ view: Monitor, context: Context) {
        view.navigation = enabled ? navigation : nil
        view.focus = focus
    }

    static func dismantleNSView(_ view: Monitor, coordinator: ()) { view.disconnect() }

    final class Monitor: NSView {
        weak var navigation: IngestTabNavigation?
        var focus: FocusState<IngestFocus?>.Binding?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            disconnect()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window, window === NSApp.keyWindow else { return event }
                return handleTab(event, in: window) ? nil : event
            }
        }

        func handleTab(_ event: NSEvent, in window: NSWindow) -> Bool {
            guard let navigation else { return false }
            return ReviewFocusCoordinator.routeTab(event, in: window) { backwards in
                navigation.advance(in: window, backwards: backwards, focus: focus)
            }
        }

        func disconnect() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}

extension EnvironmentValues {
    @Entry var ingestTabNavigation: IngestTabNavigation?
    @Entry var ingestMetadataTabIndex: Int?
}

extension View {
    func ingestTabStop(_ section: IngestTabSection, when included: Bool = true) -> some View {
        modifier(IngestTabStop(section: section, included: included))
    }

    func ingestMetadataTabStop(_ position: [Int] = [1]) -> some View {
        modifier(IngestTabStop(section: .metadata, position: position))
    }
}

struct IngestMetadataPicker<Selection: Hashable>: View {
    let title: String
    @Binding var selection: Selection
    let choices: [(value: Selection, label: String)]
    var position = [1]
    var separatesLastChoice = false
    @Environment(\.ingestMetadataTabIndex) private var fieldIndex

    var body: some View {
        if let fieldIndex {
            IngestTabPopUp(title: title, selection: $selection, choices: choices,
                           order: [IngestTabSection.metadata.rawValue, fieldIndex] + position,
                           separatorsBefore: separatesLastChoice ? [choices.count - 1] : [])
        } else {
            Picker(title, selection: $selection) {
                ForEach(choices.indices, id: \.self) { index in
                    if separatesLastChoice, index == choices.count - 1 { Divider() }
                    Text(verbatim: choices[index].label).tag(choices[index].value)
                }
            }
            .pickerStyle(.menu)
        }
    }
}

/// Register the actual popup so it participates even with system keyboard navigation off.
struct IngestTabPopUp<Selection: Hashable>: NSViewRepresentable {
    let title: String
    @Binding var selection: Selection
    let choices: [(value: Selection, label: String)]
    let order: [Int]
    let separatorsBefore: Set<Int>
    var placeholder: String?
    var submenu: (title: String, items: [(value: Selection, label: String)])?
    @Environment(\.ingestTabNavigation) private var navigation
    @Environment(\.isEnabled) private var enabled

    func makeCoordinator() -> Coordinator { Coordinator(selection: $selection) }

    func makeNSView(context: Context) -> PopUpButton {
        let button = PopUpButton(frame: .zero, pullsDown: false)
        button.target = context.coordinator
        button.action = #selector(Coordinator.choose(_:))
        button.setAccessibilityLabel(title)
        button.cell?.lineBreakMode = .byTruncatingTail
        return button
    }

    func updateNSView(_ button: PopUpButton, context: Context) {
        let coordinator = context.coordinator
        coordinator.selection = $selection
        coordinator.values = choices.map(\.value)
        coordinator.submenuValues = submenu?.items.map(\.value) ?? []
        coordinator.navigation = navigation
        let labels = choices.map(\.label)
        let submenuLabels = submenu.map { [$0.title] + $0.items.map(\.label) } ?? []
        if (labels != coordinator.labels || separatorsBefore != coordinator.separatorsBefore
            || placeholder != coordinator.placeholder || submenuLabels != coordinator.submenuLabels), let menu = button.menu {
            coordinator.labels = labels
            coordinator.submenuLabels = submenuLabels
            coordinator.separatorsBefore = separatorsBefore
            coordinator.placeholder = placeholder
            menu.removeAllItems()
            if let placeholder {
                let prompt = NSMenuItem(title: placeholder, action: nil, keyEquivalent: "")
                prompt.isEnabled = false
                menu.autoenablesItems = false
                menu.addItem(prompt)
            }
            for (index, label) in labels.enumerated() {
                if separatorsBefore.contains(index) { menu.addItem(.separator()) }
                let item = NSMenuItem(title: label, action: nil, keyEquivalent: "")
                item.tag = index + 1
                menu.addItem(item)
            }
            if let submenu, !submenu.items.isEmpty {
                menu.addItem(.separator())
                let parent = NSMenuItem(title: submenu.title, action: nil, keyEquivalent: "")
                let children = NSMenu(title: submenu.title)
                for (index, choice) in submenu.items.enumerated() {
                    let item = children.addItem(withTitle: choice.label, action: #selector(Coordinator.chooseSubitem(_:)), keyEquivalent: "")
                    item.target = coordinator
                    item.tag = index
                }
                parent.submenu = children
                menu.addItem(parent)
            }
            button.invalidateIntrinsicContentSize()
        }
        let selectionIndex = coordinator.values.firstIndex(of: selection)
        if placeholder != nil { button.item(at: 0)?.isHidden = selectionIndex != nil }
        if let index = selectionIndex {
            button.selectItem(withTag: index + 1)
        } else if placeholder != nil {
            button.selectItem(withTag: 0)
        } else {
            button.select(nil)
        }
        button.isEnabled = enabled
        navigation?.attach(button, owner: coordinator.id, order: order)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: PopUpButton, context: Context) -> CGSize? {
        var size = nsView.intrinsicContentSize
        if let width = proposal.width { size.width = min(size.width, width) }
        return size
    }

    static func dismantleNSView(_ button: PopUpButton, coordinator: Coordinator) {
        coordinator.navigation?.remove(coordinator.id)
    }

    final class PopUpButton: NSPopUpButton {
        override var acceptsFirstResponder: Bool { isEnabled }
    }

    @MainActor
    final class Coordinator: NSObject {
        let id = UUID()
        weak var navigation: IngestTabNavigation?
        var selection: Binding<Selection>
        var values: [Selection] = []
        var labels: [String] = []
        var submenuValues: [Selection] = []
        var submenuLabels: [String] = []
        var separatorsBefore: Set<Int> = []
        var placeholder: String?

        init(selection: Binding<Selection>) { self.selection = selection }

        @objc func choose(_ sender: NSPopUpButton) {
            let index = (sender.selectedItem?.tag ?? 0) - 1
            if values.indices.contains(index) { selection.wrappedValue = values[index] }
        }

        @objc func chooseSubitem(_ item: NSMenuItem) {
            if submenuValues.indices.contains(item.tag) { selection.wrappedValue = submenuValues[item.tag] }
        }
    }
}

private struct IngestTabStop: ViewModifier {
    let section: IngestTabSection
    var position: [Int] = []
    var included = true
    @Environment(\.ingestTabNavigation) private var navigation
    @Environment(\.ingestMetadataTabIndex) private var fieldIndex
    @Environment(\.isEnabled) private var enabled
    @State private var owner = UUID()

    private var order: [Int]? {
        if section == .metadata {
            return fieldIndex.map { [section.rawValue, $0] + position }
        }
        return [section.rawValue]
    }

    func body(content: Content) -> some View {
        content.background {
            if let navigation, let order, enabled, included {
                ReviewNativeFocusAttachment { [weak navigation] control in
                    navigation?.attach(control, owner: owner, order: order)
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .onDisappear { navigation.remove(owner) }
            }
        }
    }
}
