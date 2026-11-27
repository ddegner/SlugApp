import AppKit
import SwiftUI

enum ReviewToolbarLayout: String, CaseIterable {
    case standard = "Standard"
    case compact = "Compact"

    @MainActor
    func apply(to window: NSWindow, role: ReviewWindow) {
        let style: NSWindow.ToolbarStyle = self == .compact ? .unifiedCompact : .unified
        if window.toolbarStyle != style { window.toolbarStyle = style }

        let titleVisibility: NSWindow.TitleVisibility = role == .preview ? .hidden : .visible
        if window.titleVisibility != titleVisibility { window.titleVisibility = titleVisibility }
    }
}

enum ReviewToolbarSize: String {
    case small = "Small"
    case large = "Large"

    var symbolSize: CGFloat {
        switch self {
        case .small: 13
        case .large: 17
        }
    }
}

extension ReviewWindow {
    var toolbarLayoutKey: String { "reviewToolbar.\(rawValue).layout" }
    var toolbarSizeKey: String { "reviewToolbar.\(rawValue).size" }
    var toolbarLabelStyleKey: String { "reviewToolbar.\(rawValue).labels" }
}

extension EnvironmentValues {
    @Entry var reviewToolbarSize = ReviewToolbarSize.small
}

extension FocusedValues {
    @Entry var reviewToolbarWindow: ReviewWindow?
    @Entry var reviewSidePanes: ReviewSidePaneBindings?
}

enum ReviewSidePane: CaseIterable {
    case folders, details

    var title: String {
        switch self {
        case .folders: "Folders"
        case .details: "Details"
        }
    }

    var symbol: String {
        switch self {
        case .folders: "sidebar.leading"
        case .details: "sidebar.trailing"
        }
    }

    private var shortcutLetter: String { self == .folders ? "S" : "I" }

    var shortcut: KeyboardShortcut {
        KeyboardShortcut(self == .folders ? "s" : "i", modifiers: [.control, .command])
    }

    func actionTitle(visible: Bool) -> String {
        "\(visible ? "Hide" : "Show") \(title)"
    }

    func help(visible: Bool) -> String { "\(actionTitle(visible: visible)) (⌃⌘\(shortcutLetter))" }
}

struct ReviewSidePaneBindings {
    let folders: Binding<Bool>
    let details: Binding<Bool>

    subscript(pane: ReviewSidePane) -> Binding<Bool> {
        pane == .folders ? folders : details
    }
}

struct ReviewSidePaneToggle: View {
    let pane: ReviewSidePane
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            ReviewToolbarLabel(pane.title, systemImage: pane.symbol)
        }
        .toggleStyle(.button)
        .accessibilityLabel(pane.actionTitle(visible: isOn))
        .help(pane.help(visible: isOn))
    }
}

struct ReviewDetailsPlaceholder: View {
    var body: some View {
        Text("Select a frame to see its metadata.")
            .font(.callout)
            .foregroundStyle(.secondary)
            .padding(8)
    }
}

struct ReviewToolbarLabel: View {
    @Environment(\.reviewToolbarSize) private var size
    let title: String
    let systemImage: String

    init(_ title: String, systemImage: String) {
        self.title = title
        self.systemImage = systemImage
    }

    var body: some View {
        Label {
            Text(title)
        } icon: {
            Image(systemName: systemImage)
                .resizable()
                .scaledToFit()
                .symbolRenderingMode(.monochrome)
                .frame(width: size.symbolSize, height: size.symbolSize)
        }
    }
}

struct ReviewToolbarButton: View {
    let title: String
    let systemImage: String
    let help: String?
    let action: () -> Void

    init(_ title: String, systemImage: String, help: String? = nil, action: @escaping () -> Void) {
        self.title = title
        self.systemImage = systemImage
        self.help = help
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            ReviewToolbarLabel(title, systemImage: systemImage)
        }
        .accessibilityLabel(title)
        .help(help ?? title)
    }
}

struct ReviewToolbarCommands: Commands {
    @FocusedValue(\.reviewToolbarWindow) private var reviewWindow
    @AppStorage(ReviewWindow.contactSheet.toolbarLayoutKey) private var contactSheetLayout = ReviewToolbarLayout.standard
    @AppStorage(ReviewWindow.preview.toolbarLayoutKey) private var previewLayout = ReviewToolbarLayout.standard
    @AppStorage(ReviewWindow.contactSheet.toolbarSizeKey) private var contactSheetSize = ReviewToolbarSize.small
    @AppStorage(ReviewWindow.preview.toolbarSizeKey) private var previewSize = ReviewToolbarSize.small

    var body: some Commands {
        CommandGroup(after: .toolbar) {
            Menu("Toolbar Layout") {
                Picker("Toolbar Layout", selection: reviewWindow == .preview ? $previewLayout : $contactSheetLayout) {
                    ForEach(ReviewToolbarLayout.allCases, id: \.self) { layout in
                        Text(layout.rawValue).tag(layout)
                    }
                }
                .labelsHidden()
            }
            .disabled(reviewWindow == nil)
            Toggle("Large Toolbar Icons", isOn: largeIcons)
                .disabled(reviewWindow == nil)
        }
    }

    private var largeIcons: Binding<Bool> {
        let size = reviewWindow == .preview ? $previewSize : $contactSheetSize
        return Binding(get: { size.wrappedValue == .large }, set: { size.wrappedValue = $0 ? .large : .small })
    }
}
