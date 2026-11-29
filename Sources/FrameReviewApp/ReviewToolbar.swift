import AppKit
import SwiftUI

enum ReviewToolbarLayout: String, CaseIterable {
    case standard = "Standard"
    case compact = "Compact"

    @MainActor
    func apply(to window: NSWindow) {
        let style: NSWindow.ToolbarStyle = self == .compact ? .unifiedCompact : .unified
        if window.toolbarStyle != style { window.toolbarStyle = style }
        if window.titleVisibility != .hidden { window.titleVisibility = .hidden }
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

    var buttonHeight: CGFloat { self == .small ? 28 : 32 }
}

@MainActor
func reviewToolbarItem<Content: View>(_ id: String, in colorScheme: ColorScheme,
                                      @ViewBuilder content: () -> Content) -> some CustomizableToolbarContent {
    ToolbarItem(id: id, placement: .secondaryAction, content: content)
        .sharedBackgroundVisibility(colorScheme == .dark ? .hidden : .automatic)
}

extension ReviewWindow {
    var toolbarLayoutKey: String { "reviewToolbar.\(rawValue).layout" }
    var toolbarSizeKey: String { "reviewToolbar.\(rawValue).size" }
    var toolbarLabelStyleKey: String { "reviewToolbar.\(rawValue).labels" }

    var toolbarTitleIdentifier: NSToolbarItem.Identifier {
        .init(self == .contactSheet ? "contact-sheet.folder-name" : "preview.filename")
    }

    var toolbarTitleLabel: String { self == .contactSheet ? "Folder Name" : "Filename" }
}

@MainActor
final class ReviewToolbarCustomization: NSObject, NSToolbarDelegate {
    private static let filters = NSToolbarItem.Identifier("contact-sheet.filter")
    private static let legacyContactSheetItems: [NSToolbarItem.Identifier] = [
        filters, .space, .init("contact-sheet.sort"), .init("contact-sheet.find-filename"),
        .space, .init("contact-sheet.ingest"), .init("contact-sheet.export-photos")
    ]
    private static let spacedContactSheetItems: [NSToolbarItem.Identifier] = [
        filters, .space, .init("contact-sheet.sort"), .init("contact-sheet.find-filename"),
        .flexibleSpace, .init("contact-sheet.ingest"), .space, .init("contact-sheet.export-photos")
    ]
    private static let contactSheetItems: [NSToolbarItem.Identifier] = [
        ReviewWindow.contactSheet.toolbarTitleIdentifier, .flexibleSpace,
        filters, .space, .init("contact-sheet.sort"), .flexibleSpace,
        .init("contact-sheet.ingest"), .space, .init("contact-sheet.export-photos"),
        .space, .init("contact-sheet.find-filename")
    ]

    private let role: ReviewWindow
    private let preferences: UserDefaults
    private weak var toolbar: NSToolbar?
    private var source: (any NSToolbarDelegate)?
    private var itemObservation: NSKeyValueObservation?
    private var title: String
    private var renameTitle: ((String) -> Void)?

    private var previousItemsKey: String { "reviewToolbar.\(role.rawValue).customItems" }
    private var savedItemsKey: String { previousItemsKey + ".v2" }
    private var defaultItems: [NSToolbarItem.Identifier] {
        role == .contactSheet ? Self.contactSheetItems : [role.toolbarTitleIdentifier]
    }
    var windowTitle: String? { role == .contactSheet ? title : nil }

    init(role: ReviewWindow, title: String, preferences: UserDefaults = .standard) {
        self.role = role
        self.title = title
        self.preferences = preferences
    }

    func install(on toolbar: NSToolbar) {
        if toolbar.delegate === self {
            toolbar.autosavesConfiguration = false
            clearCenteredItems(in: toolbar)
            return
        }
        guard let source = toolbar.delegate,
              let nativeDefaults = source.toolbarDefaultItemIdentifiers?(toolbar),
              let nativeAllowed = source.toolbarAllowedItemIdentifiers?(toolbar) else { return }
        let allowed = Set(allowedItems(nativeAllowed))
        let defaults = defaultItems
        guard Set(defaults).isSubset(of: allowed) else { return }

        // SwiftUI supplies its own defaults before this delegate is installed. AppKit may
        // merge those into its saved configuration at launch, so keep the chosen items here.
        let desired: [NSToolbarItem.Identifier]
        if let saved = savedItems(forKey: savedItemsKey) {
            desired = saved.filter(allowed.contains)
        } else if let previous = savedItems(forKey: previousItemsKey) {
            let previousDefaults = addingTitle(to: role == .contactSheet ? Self.spacedContactSheetItems : nativeDefaults)
            desired = previous == previousDefaults ? defaults : previous.filter(allowed.contains)
        } else {
            let legacy = role == .contactSheet ? savedItems(forKey: "reviewToolbar.review.items") : nil
            let active = legacy ?? toolbar.itemIdentifiers
            let wasStock = active == nativeDefaults || (role == .contactSheet &&
                (active == Self.legacyContactSheetItems || active == Self.spacedContactSheetItems))
            desired = wasStock ? defaults : addingTitle(to: active.filter(allowed.contains))
        }
        detach()
        self.toolbar = toolbar
        self.source = source
        // Restore through the saved item list so SwiftUI and AppKit do not replay
        // a second configuration before the custom title and spacing items exist.
        toolbar.autosavesConfiguration = false
        toolbar.delegate = self
        clearCenteredItems(in: toolbar)
        if toolbar.itemIdentifiers != desired { toolbar.itemIdentifiers = desired }
        saveItems(of: toolbar)
        itemObservation = toolbar.observe(\.itemIdentifiers, options: .new) { [weak self] toolbar, _ in
            MainActor.assumeIsolated {
                guard let self, self.toolbar === toolbar, toolbar.delegate === self else { return }
                self.saveItems(of: toolbar)
            }
        }
    }

    func detach() {
        itemObservation = nil
        if let toolbar, toolbar.delegate === self { toolbar.delegate = source }
        toolbar = nil
        source = nil
    }

    func updateTitle(_ title: String, rename: ((String) -> Void)? = nil) {
        self.title = title
        renameTitle = rename
        if let item = toolbar?.items.first(where: { $0.itemIdentifier == role.toolbarTitleIdentifier }) {
            updateTitleItem(item, text: title, canRename: rename != nil)
        }
    }

    private func clearCenteredItems(in toolbar: NSToolbar) {
        // A centered group prevents items from being dragged to either side of it.
        if !toolbar.centeredItemIdentifiers.isEmpty { toolbar.centeredItemIdentifiers = [] }
    }

    private func addingTitle(to items: [NSToolbarItem.Identifier]) -> [NSToolbarItem.Identifier] {
        guard !items.contains(role.toolbarTitleIdentifier) else { return items }
        return [role.toolbarTitleIdentifier] + (items.isEmpty ? [] : [.space]) + items
    }

    private func savedItems(forKey key: String) -> [NSToolbarItem.Identifier]? {
        preferences.stringArray(forKey: key)?.map(NSToolbarItem.Identifier.init(rawValue:))
    }

    private func saveItems(of toolbar: NSToolbar) {
        preferences.set(toolbar.itemIdentifiers.map(\.rawValue), forKey: savedItemsKey)
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { defaultItems }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        allowedItems(source?.toolbarAllowedItemIdentifiers?(toolbar) ?? [])
    }

    private func allowedItems(_ items: [NSToolbarItem.Identifier]) -> [NSToolbarItem.Identifier] {
        var seen: Set<NSToolbarItem.Identifier> = []
        return ([role.toolbarTitleIdentifier] + items + [.space, .flexibleSpace]).filter { seen.insert($0).inserted }
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar inserting: Bool) -> NSToolbarItem? {
        if identifier == role.toolbarTitleIdentifier {
            let item = NSToolbarItem(itemIdentifier: identifier)
            let field = ToolbarTitleField(labelWithString: "")
            field.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
            field.maximumNumberOfLines = 1
            field.lineBreakMode = .byTruncatingMiddle
            item.view = field
            item.label = role.toolbarTitleLabel
            item.paletteLabel = role.toolbarTitleLabel
            item.menuFormRepresentation = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            updateTitleItem(item, text: inserting ? title : role.toolbarTitleLabel, canRename: inserting && renameTitle != nil)
            return item
        }
        let item = source?.toolbar?(toolbar, itemForItemIdentifier: identifier, willBeInsertedIntoToolbar: inserting)
        if identifier == Self.filters || identifier.rawValue == "preview.filter" {
            item?.label = "Filters"
            item?.paletteLabel = "Filters"
        }
        return item
    }

    private func updateTitleItem(_ item: NSToolbarItem, text: String, canRename: Bool) {
        if let field = item.view as? ToolbarTitleField {
            field.update(title: text, rename: canRename ? renameTitle : nil)
        }
        item.menuFormRepresentation?.title = text
    }

    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        source?.toolbarSelectableItemIdentifiers?(toolbar) ?? []
    }

    func toolbarImmovableItemIdentifiers(_ toolbar: NSToolbar) -> Set<NSToolbarItem.Identifier> {
        source?.toolbarImmovableItemIdentifiers?(toolbar) ?? []
    }

    func toolbar(_ toolbar: NSToolbar, itemIdentifier: NSToolbarItem.Identifier, canBeInsertedAt index: Int) -> Bool {
        itemIdentifier == role.toolbarTitleIdentifier || itemIdentifier == .space || itemIdentifier == .flexibleSpace ||
            (source?.toolbar?(toolbar, itemIdentifier: itemIdentifier, canBeInsertedAt: index) ?? true)
    }

    func toolbarWillAddItem(_ notification: Notification) { source?.toolbarWillAddItem?(notification) }
    func toolbarDidRemoveItem(_ notification: Notification) { source?.toolbarDidRemoveItem?(notification) }
}

private final class ToolbarTitleField: NSTextField, NSTextFieldDelegate {
    private var rename: ((String) -> Void)?
    private var renameInProgress: ((String) -> Void)?
    private var currentTitle = ""

    func update(title: String, rename: ((String) -> Void)?) {
        currentTitle = title
        self.rename = rename
        delegate = self
        toolTip = rename == nil ? title : "\(title) · Click to rename"
        focusRingType = .none
        isEditable = rename != nil
        isSelectable = rename != nil
        if currentEditor() == nil, stringValue != title { stringValue = title }
    }

    func controlTextDidBeginEditing(_ notification: Notification) {
        renameInProgress = rename
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        renameInProgress = nil
        stringValue = currentTitle
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.cancelOperation(_:)) {
            window?.makeFirstResponder(nil)
            return true
        }
        if selector == #selector(NSResponder.insertNewline(_:)) {
            let action = renameInProgress ?? rename
            let name = textView.string
            window?.makeFirstResponder(nil)
            action?(name)
            return true
        }
        return false
    }

    override var intrinsicContentSize: NSSize {
        let size = super.intrinsicContentSize
        return NSSize(width: min(size.width, 220), height: size.height)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateTextColor()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateTextColor()
    }

    private func updateTextColor() {
        textColor = ReviewTheme.isDark(effectiveAppearance) ? ReviewTheme.inactiveText : .labelColor
    }
}

struct ReviewToolbarRegistration: NSViewRepresentable {
    let role: ReviewWindow
    let title: String
    var rename: ((String) -> Void)?

    func makeNSView(context: Context) -> RegistrationView {
        RegistrationView(defaults: ReviewToolbarCustomization(role: role, title: title))
    }

    func updateNSView(_ view: RegistrationView, context: Context) {
        view.defaults.updateTitle(title, rename: rename)
        view.updateToolbar()
    }

    final class RegistrationView: NSView {
        let defaults: ReviewToolbarCustomization
        private var toolbarObservation: NSKeyValueObservation?

        init(defaults: ReviewToolbarCustomization) {
            self.defaults = defaults
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            toolbarObservation = nil
            defaults.detach()
            toolbarObservation = window?.observe(\.toolbar, options: [.initial, .new]) { [weak self] _, _ in
                DispatchQueue.main.async { [weak self] in self?.updateToolbar() }
            }
        }

        func updateToolbar() {
            guard let window else { return }
            if let title = defaults.windowTitle, window.title != title { window.title = title }
            if let toolbar = window.toolbar { defaults.install(on: toolbar) }
        }
    }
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

    var command: ShortcutCommand { self == .folders ? .toggleFolders : .toggleDetails }

    func actionTitle(visible: Bool) -> String {
        "\(visible ? "Hide" : "Show") \(title)"
    }

}

struct ReviewSidePaneBindings {
    let folders: Binding<Bool>
    let details: Binding<Bool>

    subscript(pane: ReviewSidePane) -> Binding<Bool> {
        pane == .folders ? folders : details
    }
}

struct ReviewSidePaneToggle: View {
    let workspace: Workspace
    let pane: ReviewSidePane
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            ReviewToolbarLabel(pane.title, systemImage: pane.symbol)
                .modifier(ReviewToolbarCapsule(inset: 7, selected: isOn))
        }
        .toggleStyle(.button)
        .modifier(ReviewToolbarButtonAppearance())
        .accessibilityLabel(pane.actionTitle(visible: isOn))
        .help(workspace.shortcutHelp(pane.actionTitle(visible: isOn), for: pane.command))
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
    @Environment(\.colorScheme) private var colorScheme
    let title: String
    let systemImage: String

    init(_ title: String, systemImage: String) {
        self.title = title
        self.systemImage = systemImage
    }

    var body: some View {
        Label {
            Text(title)
                .foregroundStyle(ReviewTheme.text(in: colorScheme))
        } icon: {
            Image(systemName: systemImage)
                .resizable()
                .scaledToFit()
                .symbolRenderingMode(.monochrome)
                .frame(width: size.symbolSize, height: size.symbolSize)
        }
    }
}

struct ReviewToolbarCapsule: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.reviewToolbarSize) private var size
    var inset: CGFloat = 0
    var selected = false

    func body(content: Content) -> some View {
        if colorScheme == .dark {
            content
                .padding(.horizontal, inset)
                .frame(minWidth: size.buttonHeight, minHeight: size.buttonHeight)
                .background {
                    Capsule()
                        .fill(LinearGradient(
                            colors: [.white.opacity(selected ? 0.16 : 0.07), .white.opacity(selected ? 0.10 : 0.027)],
                            startPoint: .top, endPoint: .bottom
                        ))
                        .overlay { Capsule().strokeBorder(.white.opacity(selected ? 0.30 : 0.15)) }
                }
                .contentShape(Capsule())
        } else {
            content
        }
    }
}

struct ReviewToolbarButtonAppearance: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        if colorScheme == .dark {
            content.buttonStyle(ReviewToolbarPressStyle())
        } else {
            content
        }
    }
}

struct ReviewToolbarPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background {
                if configuration.isPressed { Capsule().fill(.white.opacity(0.22)) }
            }
            .opacity(configuration.isPressed ? 0.8 : 1)
    }
}

struct ReviewToolbarMenuAppearance: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @State private var hovering = false

    func body(content: Content) -> some View {
        if colorScheme == .dark {
            content.menuStyle(.borderlessButton).menuIndicator(.hidden)
                .modifier(ReviewToolbarCapsule(selected: hovering))
                .onHover { hovering = $0 }
        } else {
            content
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
                .modifier(ReviewToolbarCapsule(inset: 7))
        }
        .modifier(ReviewToolbarButtonAppearance())
        .accessibilityLabel(title)
        .help(help ?? title)
    }
}

struct ReviewComparisonMenu: View {
    let workspace: Workspace
    let window: ReviewWindow

    var body: some View {
        let tab = workspace.activeTab
        let layout = window == .preview ? tab?.previewLayout ?? .single : .single
        let horizontalHelp = workspace.shortcutHelp("Compare side by side", for: .compareHorizontally)
        let verticalHelp = workspace.shortcutHelp("stacked", for: .compareVertically)
        Menu {
            choice(.horizontal, command: .compareHorizontally, symbol: "rectangle.split.2x1", selected: layout)
            choice(.vertical, command: .compareVertically, symbol: "rectangle.split.1x2", selected: layout)
        } label: {
            ReviewToolbarLabel("Compare", systemImage: layout == .vertical ? "rectangle.split.1x2" : "rectangle.split.2x1")
        }
        .modifier(ReviewToolbarMenuAppearance())
        .accessibilityLabel("Compare")
        .help(window == .preview ? "\(horizontalHelp) or \(verticalHelp)" : "Open Preview with two photos side by side or stacked")
        .disabled(workspace.hasReviewModal || workspace.isQuitting || tab?.canReviewPhotos != true
                  || (layout == .single && !workspace.canOpenComparison))
    }

    private func choice(_ layout: ReviewPreviewLayout, command: ShortcutCommand, symbol: String,
                        selected: ReviewPreviewLayout) -> some View {
        Toggle(isOn: Binding(get: { selected == layout }, set: { _ in
            workspace.setPreviewLayout(layout, from: window)
        })) {
            Label(command.title, systemImage: symbol)
        }
    }
}

struct ReviewToolbarCommands: Commands {
    let workspace: Workspace
    @FocusedValue(\.reviewToolbarWindow) private var reviewWindow
    @AppStorage(ReviewWindow.contactSheet.toolbarLayoutKey) private var contactSheetLayout = ReviewToolbarLayout.standard
    @AppStorage(ReviewWindow.preview.toolbarLayoutKey) private var previewLayout = ReviewToolbarLayout.compact
    @AppStorage(ReviewWindow.contactSheet.toolbarSizeKey) private var contactSheetSize = ReviewToolbarSize.small
    @AppStorage(ReviewWindow.preview.toolbarSizeKey) private var previewSize = ReviewToolbarSize.small

    private var toolbar: NSToolbar? {
        guard let window = NSApp?.keyWindow, workspace.permitsReviewCommands(in: window) else { return nil }
        return window.toolbar
    }

    var body: some Commands {
        CommandGroup(replacing: .toolbar) {
            Button(workspace.toolbarVisibility[activeRole] == false ? "Show Toolbar" : "Hide Toolbar") {
                guard let toolbar else { return }
                toolbar.isVisible.toggle()
                workspace.toolbarVisibility[activeRole] = toolbar.isVisible
            }
            .keyboardShortcut("t", modifiers: [.option, .command])
            .disabled(toolbar == nil)
            Button("Customize Toolbar…") { toolbar?.runCustomizationPalette(nil) }
                .disabled(toolbar?.isVisible != true)
            Menu("Toolbar Layout") {
                ForEach(ReviewToolbarLayout.allCases, id: \.self) { layout in
                    Toggle(layout.rawValue, isOn: Binding(
                        get: { currentLayout.wrappedValue == layout },
                        set: { _ in currentLayout.wrappedValue = layout }
                    ))
                }
            }
            .disabled(toolbar == nil)
            Toggle("Large Toolbar Icons", isOn: largeIcons)
                .disabled(toolbar == nil)
        }
    }

    private var activeRole: ReviewWindow { reviewWindow ?? workspace.keyReviewWindow }

    private var currentLayout: Binding<ReviewToolbarLayout> {
        activeRole == .preview ? $previewLayout : $contactSheetLayout
    }

    private var largeIcons: Binding<Bool> {
        let size = activeRole == .preview ? $previewSize : $contactSheetSize
        return Binding(get: { size.wrappedValue == .large }, set: { size.wrappedValue = $0 ? .large : .small })
    }
}
