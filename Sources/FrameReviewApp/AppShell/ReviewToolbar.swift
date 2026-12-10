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
    var toolbarLayoutKey: String { "reviewToolbar.\(rawValue).layout" }
    var toolbarSizeKey: String { "reviewToolbar.\(rawValue).size" }
    var toolbarLabelStyleKey: String { "reviewToolbar.\(rawValue).labels" }

    var toolbarTitleIdentifier: NSToolbarItem.Identifier {
        .init(self == .contactSheet ? "contact-sheet.folder-name" : "preview.filename")
    }

    var toolbarTitleLabel: String { self == .contactSheet ? "Folder Name" : "Filename" }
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
                        ReviewToolbarNameEditor(title: session.originalTitle, label: label) { proposed in
                            renameSession = nil
                            session.action(proposed)
                        } cancel: {
                            renameSession = nil
                        }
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

// A toolbar needs to hand keyboard focus to the attached native field. SwiftUI's
// onAppear focus request can run before that field is ready in the toolbar host.
private struct ReviewToolbarNameEditor: NSViewRepresentable {
    let title: String
    let label: String
    let commit: (String) -> Void
    let cancel: () -> Void

    func makeNSView(context: Context) -> NameField {
        let field = NameField()
        field.stringValue = title
        field.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        field.textColor = .labelColor
        field.isBezeled = false
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.maximumNumberOfLines = 1
        field.usesSingleLineMode = true
        field.delegate = field
        return field
    }

    func updateNSView(_ field: NameField, context: Context) {
        field.commit = commit
        field.cancel = cancel
        field.setAccessibilityLabel(label)
        field.focusWhenReady()
    }

    final class NameField: NSTextField, NSTextFieldDelegate {
        var commit: ((String) -> Void)?
        var cancel: (() -> Void)?
        private var focusScheduled = false
        private var hasFocused = false
        private var finished = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            focusWhenReady()
        }

        func focusWhenReady() {
            guard window != nil, !hasFocused, !focusScheduled, !finished else { return }
            focusScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                focusScheduled = false
                guard let window, !hasFocused, !finished else { return }
                if !window.isKeyWindow { window.makeKeyAndOrderFront(nil) }
                guard window.makeFirstResponder(self), let editor = currentEditor() as? NSTextView else { return }
                hasFocused = true
                editor.selectAll(nil)
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            if selector == #selector(NSResponder.insertNewline(_:)) {
                finish(with: textView.string)
                return true
            }
            if selector == #selector(NSResponder.cancelOperation(_:)) {
                finish(with: nil)
                return true
            }
            return false
        }

        func controlTextDidEndEditing(_ notification: Notification) { finish(with: nil) }

        private func finish(with proposed: String?) {
            guard !finished else { return }
            finished = true
            // Capture and submit before resigning focus; end-editing must not cancel Return.
            if let proposed { commit?(proposed) }
            else { cancel?() }
            if let editor = currentEditor(), window?.firstResponder === editor {
                window?.makeFirstResponder(nil)
            }
        }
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

enum ReviewToolbarAction: CaseIterable {
    case openFolder
    case ingest
    case rename
    case copyPhotos
    case exportPhotos
    case externalEditor
    case findFilename

    var itemSuffix: String {
        switch self {
        case .openFolder: "open-folder"
        case .ingest: "ingest"
        case .rename: "rename"
        case .copyPhotos: "copy-photos"
        case .exportPhotos: "export-photos"
        case .externalEditor: "external-editor"
        case .findFilename: "find-filename"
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
        }
    }

    @MainActor
    func isEnabled(in workspace: Workspace, window: ReviewWindow = .contactSheet) -> Bool {
        workspace.reviewCommandAction(command, surfaceMode: window == .contactSheet ? .grid : .preview).isEnabled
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
        workspace.reviewCommandAction(action.command, surfaceMode: window == .contactSheet ? .grid : .preview)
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
                                help: workspace.renameSelectionProblem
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
            ReviewToolbarButton("Find", systemImage: "magnifyingglass",
                                help: workspace.shortcutHelp("Find by Filename", for: .findByFilename),
                                action: commandAction.perform)
        }
    }
}

@MainActor
func reviewToolbarActionItem(
    _ action: ReviewToolbarAction, in window: ReviewWindow,
    workspace: Workspace, colorScheme: ColorScheme
) -> some CustomizableToolbarContent {
    reviewToolbarItem("\(window.toolbarItemPrefix).\(action.itemSuffix)", in: colorScheme) {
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
        let mode: ReviewMode = tab?.mode == .compare ? .compare : .preview
        let capture = tab?.focused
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
