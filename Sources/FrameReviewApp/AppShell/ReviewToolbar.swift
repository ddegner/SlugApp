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
    ToolbarItem(id: id, placement: .automatic, content: content)
        .sharedBackgroundVisibility(colorScheme == .dark ? .hidden : .automatic)
}

extension ReviewWindow {
    var toolbarItemPrefix: String { self == .contactSheet ? "contact-sheet" : "preview" }
    var toolbarIdentifier: String { "frame-review.\(toolbarItemPrefix)" }
    var toolbarLayoutKey: String { "reviewToolbar.\(rawValue).layout" }
    var toolbarSizeKey: String { "reviewToolbar.\(rawValue).size" }
    var toolbarLabelStyleKey: String { "reviewToolbar.\(rawValue).labels" }

    var toolbarTitleIdentifier: NSToolbarItem.Identifier {
        .init(self == .contactSheet ? "contact-sheet.folder-name" : "preview.filename")
    }

    var toolbarTitleLabel: String { self == .contactSheet ? "Folder Name" : "Filename" }
}

// SwiftUI lists every default spacer in the palette. Each kind is reusable, so
// offer it once while leaving the default layout and item creation to SwiftUI.
final class ReviewToolbarPalette: NSObject, NSToolbarDelegate {
    private weak var toolbar: NSToolbar?
    private weak var original: (any NSToolbarDelegate)?

    @MainActor
    func attach(to toolbar: NSToolbar?) {
        if let current = self.toolbar, current.delegate === self {
            guard current !== toolbar else { return }
            current.delegate = original
        }
        self.toolbar = toolbar
        original = toolbar?.delegate
        if original != nil { toolbar?.delegate = self }
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        let allowed = original?.toolbarAllowedItemIdentifiers?(toolbar) ?? []
        var spacers = Set<NSToolbarItem.Identifier>()
        return allowed.filter { id in
            guard id == .space || id == .flexibleSpace else { return true }
            return spacers.insert(id).inserted
        }
    }

    override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || original?.responds(to: selector) == true
    }

    override func forwardingTarget(for selector: Selector!) -> Any? { original }
}

enum ReviewToolbarFilter: String, CaseIterable {
    case tag, stars, colors

    func identifier(in window: ReviewWindow) -> String {
        "\(window.toolbarItemPrefix).filter-\(rawValue)"
    }
}

extension ReviewWindow {
    // Migrate before AppKit reconciles the saved toolbar against the new defaults.
    static func migrateSavedToolbarLayouts(in defaults: UserDefaults) {
        for window in [ReviewWindow.contactSheet, .preview] {
            let key = "NSToolbar Configuration \(window.toolbarIdentifier)"
            guard var configuration = defaults.dictionary(forKey: key) else { continue }
            let oldItem = "\(window.toolbarItemPrefix).filter"
            let newItems = ReviewToolbarFilter.allCases.map { $0.identifier(in: window) }
            var changed = false
            for field in ["TB Item Identifiers", "TB Default Item Identifiers"] {
                guard let items = configuration[field] as? [String], items.contains(oldItem) else { continue }
                configuration[field] = items.flatMap { $0 == oldItem ? newItems : [$0] }
                changed = true
            }
            // Teach AppKit the new defaults without inserting items into custom layouts.
            if let previous = configuration["TB Default Item Identifiers"] as? [String] {
                var updated = previous
                if window == .contactSheet, previous.contains(newItems) {
                    let space = NSToolbarItem.Identifier.space.rawValue
                    updated = previous.replacing(newItems, with: [newItems[0], space, newItems[1], space, newItems[2]])
                }
                let commands = ReviewToolbarAction.findCommands.identifier(in: window)
                if !updated.contains(commands) { updated.append(commands) }
                if updated != previous {
                    if configuration["TB Item Identifiers"] as? [String] == previous {
                        configuration["TB Item Identifiers"] = updated
                    }
                    configuration["TB Default Item Identifiers"] = updated
                    changed = true
                }
            }
            if changed { defaults.set(configuration, forKey: key) }
        }
    }
}

@MainActor
func reviewToolbarFilterItems(
    in window: ReviewWindow, workspace: Workspace, colorScheme: ColorScheme
) -> some CustomizableToolbarContent {
    let tab = workspace.activeTab
    let disabled = workspace.hasReviewModal || workspace.isQuitting || tab?.canReviewPhotos != true
    return ForEach(ReviewToolbarFilter.allCases, id: \.self) { filter in
        if window == .contactSheet && filter != .tag {
            ToolbarSpacer(.fixed, placement: .automatic)
        }
        reviewToolbarItem(filter.identifier(in: window), in: colorScheme) {
            ReviewToolbarFilterControl(filter: filter, workspace: workspace, tab: tab)
                .disabled(disabled)
        }
        .visibilityPriority(.high)
        .defaultCustomization(window == .contactSheet ? .automatic : .hidden)
    }
}

enum ReviewToolbarTitleIcon {
    case folder(includesSubfolders: Bool)
    case image
}

struct ReviewToolbarTitle: View {
    let title: String
    let label: String
    let representedURL: URL?
    let icon: ReviewToolbarTitleIcon
    var rename: ((String) -> Void)?
    @State private var renameSession: RenameSession?
    @State private var isHovered = false

    private struct RenameSession {
        let originalTitle: String
        let action: (String) -> Void
    }

    init(title: String, label: String, representedURL: URL? = nil,
         icon: ReviewToolbarTitleIcon = .image, rename: ((String) -> Void)? = nil) {
        self.title = title
        self.label = label
        self.representedURL = representedURL
        self.icon = icon
        self.rename = rename
    }

    var body: some View {
        HStack(spacing: 6) {
            switch icon {
            case .folder(let includesSubfolders):
                FolderSidebarIcon(includesSubfolders: includesSubfolders, isHovered: isHovered)
            case .image:
                Image(systemName: "photo")
                    .font(.system(size: 16))
                    .foregroundStyle(.secondary)
                    .frame(width: 18, height: 18)
                    .accessibilityHidden(true)
            }
            titleLabel
                .opacity(renameSession == nil ? 1 : 0)
                .accessibilityHidden(renameSession != nil)
                .overlay {
                    if let session = renameSession {
                        InlineNameEditor(
                            title: session.originalTitle,
                            label: label,
                            selectionMode: .all,
                            style: .toolbar,
                            commit: { proposed in
                                renameSession = nil
                                session.action(proposed)
                            },
                            cancel: { renameSession = nil }
                        )
                    }
                }
        }
        .font(.body.weight(.semibold))
        .contentShape(.rect)
        .overlay {
            if renameSession == nil {
                ReviewToolbarTitleDragSource(url: representedURL, doubleClick: doubleClickAction)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityActions {
            if rename != nil {
                Button("Rename", action: beginRename)
            }
        }
        .onHover { isHovered = $0 }
        .help([title, representedURL == nil ? nil : "Drag to Finder or another app",
               rename == nil ? nil : "Double-click to rename"].compactMap { $0 }.joined(separator: " · "))
    }

    private var titleLabel: some View {
        Text(title)
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(minWidth: 44, maxWidth: 220, alignment: .leading)
            .contentShape(.rect)
            .accessibilityLabel(label)
            .accessibilityValue(title)
    }

    private var doubleClickAction: (() -> Void)? {
        guard rename != nil else { return nil }
        return { beginRename() }
    }

    private func beginRename() {
        guard renameSession == nil, let rename else { return }
        renameSession = RenameSession(originalTitle: title, action: rename)
    }
}

// SwiftUI stages file drags in its cache, including file representations that allow
// opening in place. A native pasteboard writer preserves the original file URL.
private struct ReviewToolbarTitleDragSource: NSViewRepresentable {
    let url: URL?
    let doubleClick: (() -> Void)?

    func makeNSView(context: Context) -> DragView { DragView() }

    func updateNSView(_ view: DragView, context: Context) {
        view.url = url
        view.doubleClick = doubleClick
    }

    final class DragView: NSView, NSDraggingSource {
        var url: URL?
        var doubleClick: (() -> Void)?
        private var start: (event: NSEvent, url: URL)?

        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            start = nil
            if event.clickCount == 2, let doubleClick {
                doubleClick()
            } else if let url {
                start = (event, url)
            }
        }

        override func mouseDragged(with event: NSEvent) {
            guard let start,
                  hypot(event.locationInWindow.x - start.event.locationInWindow.x,
                        event.locationInWindow.y - start.event.locationInWindow.y) >= 3 else { return }
            self.start = nil
            let item = NSDraggingItem(pasteboardWriter: start.url as NSURL)
            let point = convert(event.locationInWindow, from: nil)
            item.setDraggingFrame(NSRect(x: point.x - 16, y: point.y - 16, width: 32, height: 32),
                                  contents: NSWorkspace.shared.icon(forFile: start.url.path))
            beginDraggingSession(with: [item], event: event, source: self)
        }

        override func mouseUp(with event: NSEvent) { start = nil }

        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
            ReviewFileDrag.sourceOperations(in: context)
        }
    }
}

extension EnvironmentValues {
    @Entry var reviewToolbarSize = ReviewToolbarSize.small
}

extension FocusedValues {
    @Entry var reviewToolbarWindow: ReviewWindow?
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
                .clipShape(Capsule())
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
    let value: String?
    let action: () -> Void

    init(_ title: String, systemImage: String, help: String? = nil, value: String? = nil, action: @escaping () -> Void) {
        self.title = title
        self.systemImage = systemImage
        self.help = help
        self.value = value
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Group {
                if let value {
                    HStack(spacing: 5) {
                        ReviewToolbarLabel(title, systemImage: systemImage)
                            .labelStyle(.iconOnly)
                        Text(verbatim: value)
                            .font(.caption)
                            .lineLimit(1)
                            .frame(maxWidth: 82)
                    }
                    .fixedSize()
                } else {
                    ReviewToolbarLabel(title, systemImage: systemImage)
                }
            }
            .modifier(ReviewToolbarCapsule(inset: 7))
        }
        .modifier(ReviewToolbarButtonAppearance())
        .accessibilityLabel(title)
        .accessibilityValue(value ?? "")
        .help(help ?? title)
    }
}

enum ReviewToolbarAction: CaseIterable {
    case openFolder
    case ingest
    case rename
    case copyPhotos
    case exportPhotos
    case externalEditor
    case findFilename
    case findCommands

    func identifier(in window: ReviewWindow) -> String {
        "\(window.toolbarItemPrefix).\(itemSuffix)"
    }

    var itemSuffix: String {
        switch self {
        case .openFolder: "open-folder"
        case .ingest: "ingest"
        case .rename: "rename"
        case .copyPhotos: "copy-photos"
        case .exportPhotos: "export-photos"
        case .externalEditor: "external-editor"
        case .findFilename: "find-filename"
        case .findCommands: "find-commands"
        }
    }

    var command: ShortcutCommand {
        switch self {
        case .openFolder: .openFolder
        case .ingest: .ingest
        case .rename: .rename
        case .copyPhotos: .copyPhotos
        case .exportPhotos: .exportPhotos
        case .externalEditor: .openInEditor
        case .findFilename: .findByFilename
        case .findCommands: .findCommands
        }
    }

    @MainActor
    func isEnabled(in workspace: Workspace, window: ReviewWindow = .contactSheet) -> Bool {
        workspace.reviewCommandAction(command, surfaceMode: workspace.reviewMode(for: window)).isEnabled
    }
}

struct ReviewToolbarActionButton: View {
    let workspace: Workspace
    let action: ReviewToolbarAction
    var window: ReviewWindow = .contactSheet

    var body: some View {
        button
            .disabled(!commandAction.isEnabled)
    }

    private var commandAction: ReviewCommandAction {
        workspace.reviewCommandAction(action.command, surfaceMode: workspace.reviewMode(for: window))
    }

    @ViewBuilder
    private var button: some View {
        switch action {
        case .openFolder:
            ReviewToolbarButton("Open Folder", systemImage: "folder",
                                help: workspace.shortcutHelp("Open Folder", for: .openFolder),
                                action: commandAction.perform)
        case .ingest:
            ReviewToolbarButton("Ingest", systemImage: "sdcard",
                                help: workspace.shortcutHelp("Ingest", for: .ingest),
                                action: commandAction.perform)
        case .rename:
            ReviewToolbarButton("Rename", systemImage: "pencil.and.outline",
                                help: workspace.renameSelectionProblem(in: workspace.reviewMode(for: window))
                                    ?? workspace.shortcutHelp("Rename Selection", for: .rename),
                                action: commandAction.perform)
        case .copyPhotos:
            ReviewToolbarButton("Copy Photos", systemImage: "document.on.document",
                                help: workspace.shortcutHelp("Copy the selected photos in view", for: .copyPhotos),
                                action: commandAction.perform)
        case .exportPhotos:
            ReviewToolbarButton("Export Photos", systemImage: "square.and.arrow.up",
                                help: workspace.shortcutHelp("Export the selected photos in view", for: .exportPhotos),
                                action: commandAction.perform)
        case .externalEditor:
            ReviewToolbarButton("Open in Editor", systemImage: "arrow.up.right.square",
                                help: workspace.shortcutHelp("Open in Editor", for: .openInEditor),
                                action: commandAction.perform)
        case .findFilename:
            let query = workspace.activeTab.flatMap { $0.hasFilenameQuery ? $0.filenameQuery : nil }
            ReviewToolbarButton("Find", systemImage: "magnifyingglass",
                                help: workspace.shortcutHelp(query.map { "Find filter (\($0))" } ?? "Find by Filename",
                                                             for: .findByFilename),
                                value: query, action: commandAction.perform)
        case .findCommands:
            ReviewToolbarButton("Find Commands", systemImage: "command",
                                help: workspace.shortcutHelp("Find Commands", for: .findCommands),
                                action: commandAction.perform)
        }
    }
}

@MainActor
func reviewToolbarActionItem(
    _ action: ReviewToolbarAction, in window: ReviewWindow,
    workspace: Workspace, colorScheme: ColorScheme
) -> some CustomizableToolbarContent {
    reviewToolbarItem(action.identifier(in: window), in: colorScheme) {
        ReviewToolbarActionButton(workspace: workspace, action: action, window: window)
    }
}

struct ContactSheetPreviewToolbarButton: View {
    let workspace: Workspace

    var body: some View {
        let commandsBlocked = workspace.hasReviewModal || workspace.isQuitting
        ReviewToolbarButton("Preview", systemImage: "photo",
                            help: workspace.shortcutHelp("Show Preview", for: .showPreview),
                            action: workspace.showPreview)
            .disabled(commandsBlocked || workspace.focusedCapture == nil)
    }
}

struct ContactSheetTagToolbarButton: View {
    let workspace: Workspace

    var body: some View {
        let commandsBlocked = workspace.hasReviewModal || workspace.isQuitting
        let action = workspace.reviewCommandAction(.toggleTag, surfaceMode: .grid)
        let tags = workspace.canSetReviewTag(true, surfaceMode: .grid)
        ReviewToolbarButton(tags ? "Tag" : "Untag", systemImage: tags ? "tag" : "tag.fill",
                            help: workspace.shortcutHelp("Toggle Tag", for: .toggleTag),
                            action: action.perform)
            .disabled(commandsBlocked || !action.isEnabled)
    }
}

struct PreviewTagToolbarButton: View {
    let workspace: Workspace

    var body: some View {
        let tab = workspace.activeTab
        let mode: ReviewMode = tab?.previewMode ?? .preview
        let capture = tab?.previewFocused
        let tagged = capture.flatMap { workspace.marksStore.entry(for: $0.id).localMark?.picked } == true
        let disabled = workspace.hasReviewModal || workspace.isQuitting || capture == nil
        ReviewToolbarButton(
            tagged ? "Untag" : "Tag", systemImage: tagged ? "tag.fill" : "tag",
            help: workspace.shortcutHelp(tagged ? "Untag Frame" : "Tag Frame", for: .toggleTag)
        ) {
            guard workspace.permitsPreviewMark(in: mode, for: capture) else { return }
            workspace.toggleReviewTag(surfaceMode: mode)
        }
        .disabled(disabled)
    }
}

struct ReviewComparisonMenu: View {
    let workspace: Workspace
    let window: ReviewWindow

    var body: some View {
        let tab = workspace.activeTab
        let layout = window == .preview ? tab?.previewLayout ?? .single : .single
        let lightTableHelp = workspace.shortcutHelp("Open \(ShortcutCommand.survey.title) for tagged photos", for: .survey)
        let horizontalHelp = workspace.shortcutHelp("Compare side by side", for: .compareHorizontally)
        let verticalHelp = workspace.shortcutHelp("stacked", for: .compareVertically)
        let pairHelp = window == .preview
            ? "\(horizontalHelp) or \(verticalHelp)"
            : "Compare two photos side by side or stacked"
        Menu {
            choice(.survey, command: .survey, symbol: "rectangle.grid.2x2", selected: layout)
            choice(.horizontal, command: .compareHorizontally, symbol: "rectangle.split.2x1", selected: layout)
            choice(.vertical, command: .compareVertically, symbol: "rectangle.split.1x2", selected: layout)
        } label: {
            ReviewToolbarLabel("Compare", systemImage: layout == .vertical ? "rectangle.split.1x2" : "rectangle.split.2x1")
        }
        .modifier(ReviewToolbarMenuAppearance())
        .accessibilityLabel("Compare")
        .help("\(lightTableHelp). \(pairHelp).")
        .disabled(workspace.hasReviewModal || workspace.isQuitting || tab?.canReviewPhotos != true)
    }

    private func choice(_ layout: ReviewPreviewLayout, command: ShortcutCommand, symbol: String,
                        selected: ReviewPreviewLayout) -> some View {
        Toggle(isOn: Binding(get: { selected == layout }, set: { _ in
            workspace.setPreviewLayout(layout, from: window)
        })) {
            Label(command.title, systemImage: symbol)
        }
        .disabled(layout != .survey && !workspace.canOpenComparison && selected != .horizontal && selected != .vertical)
    }
}

struct ReviewToolbarCommands: Commands {
    let workspace: Workspace
    @FocusedValue(\.reviewToolbarWindow) private var reviewWindow
    @Binding var contactSheetLayout: ReviewToolbarLayout
    @Binding var previewLayout: ReviewToolbarLayout
    @Binding var contactSheetSize: ReviewToolbarSize
    @Binding var previewSize: ReviewToolbarSize

    private var toolbar: NSToolbar? {
        guard let window = NSApp?.keyWindow, workspace.permitsReviewCommands(in: window) else { return nil }
        return window.toolbar
    }

    var body: some Commands {
        CommandGroup(after: .toolbar) {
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
