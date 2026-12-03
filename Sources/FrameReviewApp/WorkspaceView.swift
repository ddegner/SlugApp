import AppKit
import FrameReviewCore
import SwiftUI
import UniformTypeIdentifiers

struct WorkspaceView: View {
    @Bindable var workspace: Workspace
    @Environment(\.colorScheme) private var colorScheme
    @State private var filenameFocus: (tabID: UUID, request: UUID)?
    @AppStorage("reviewContactSheetShowsSources") private var showsSources = true
    private var paneSizes = ReviewPaneSizes(window: .contactSheet)
    @State private var splitPresentation = ReviewSplitPresentation()
    @State private var editsCustomSorts = false

    private var sidebarBackground: AnyShapeStyle {
        ReviewTheme.background(ReviewTheme.sidebar, in: colorScheme, light: .regularMaterial)
    }

    private var details: Binding<Bool> {
        Binding(
            get: { workspace.preferences.showInspector },
            set: { setDetailsVisible($0) }
        )
    }

    private func setDetailsVisible(_ visible: Bool) {
        guard visible != workspace.preferences.showInspector else { return }
        if !visible, workspace.deferSelectionMetadataDeparture(window: .contactSheet, resume: {
            setDetailsVisible(false)
        }) { return }
        workspace.preferences.showInspector = visible
        workspace.savePreferences()
    }

    var body: some View {
        VStack(spacing: 0) {
            ReviewSplitHost(
                configuration: .init(folders: showsSources ? paneSizes[.folders] : nil,
                                     details: details.wrappedValue ? paneSizes[.details] : nil),
                presentation: splitPresentation,
                folders: AnyView(sidebar),
                canvas: AnyView(centerPane.foregroundStyle(ReviewTheme.text(in: colorScheme))
                    .reviewPhotoDrop(workspace: workspace, into: workspace.activeTab?.lease.url, opensFolders: true)),
                details: AnyView(detailsPane.foregroundStyle(ReviewTheme.text(in: colorScheme))),
                sizeChanged: { pane, extent in paneSizes[pane] = extent }
            )
            .overlay(alignment: .top) { ReviewToolbarShadow() }
            WorkspaceStatusBar(workspace: workspace)
        }
        .foregroundStyle(ReviewTheme.text(in: colorScheme))
        .background(ReviewTheme.background(ReviewTheme.canvas, in: colorScheme, light: .background))
        .background {
            ReviewShortcutRegistration(workspace: workspace, window: .contactSheet, kind: .canvas, actions: [
                .toggleFolders: ReviewCommandAction(isEnabled: true) { showsSources.toggle() },
                .toggleDetails: ReviewCommandAction(isEnabled: true) { details.wrappedValue.toggle() },
                .resetLayout: ReviewCommandAction(isEnabled: true, perform: resetLayout),
                .editCustomSorts: ReviewCommandAction(isEnabled: workspace.activeTab?.canReviewPhotos == true) {
                    editsCustomSorts = true
                }
            ], revealDetails: { details.wrappedValue = true })
            .accessibilityHidden(true)
            .allowsHitTesting(false)
        }
        .focusedSceneValue(\.reviewSidePanes, ReviewSidePaneBindings(folders: $showsSources, details: details))
        .focusedSceneValue(\.reviewLayoutCommands, ReviewLayoutCommands(
            panelsAreHidden: false, togglePanels: nil, resetLayout: resetLayout
        ))
        .onChange(of: workspace.filenameFindRequest) { _, request in
            guard let tabID = workspace.activeID else { return }
            filenameFocus = (tabID, request)
        }
        .onChange(of: workspace.activeID) { _, tabID in
            if filenameFocus?.tabID != tabID { filenameFocus = nil }
        }
        .sheet(isPresented: $editsCustomSorts) {
            CustomReviewSortEditor(workspace: workspace)
                .modifier(ReviewWindowSurface())
        }
        .navigationTitle(workspace.activeTab?.title ?? "Contact Sheet")
        .toolbar(id: "frame-review.contact-sheet") {
            reviewToolbarItem("contact-sheet.folder-name", in: colorScheme) {
                ReviewToolbarTitle(title: workspace.activeTab?.title ?? "Contact Sheet", label: "Folder Name",
                                   representedURL: workspace.activeTab?.lease.url,
                                   icon: .folder(includesSubfolders: workspace.activeTab?.includesSubfolders == true),
                                   rename: workspace.activeTab.flatMap { tab in
                    tab.canWrite ? { name in workspace.renameFolderInline(tab, name: name) } : nil
                })
                .fixedSize()
            }
            ToolbarSpacer(.flexible, placement: .automatic)
            browsingActions
            ToolbarSpacer(.flexible, placement: .automatic)
            sourceActions
            ToolbarSpacer(.fixed, placement: .automatic)
            fileActions
            reviewActions
            reviewToolbarItem("contact-sheet.details", in: colorScheme) {
                ReviewSidePaneToggle(workspace: workspace, pane: .details, isOn: details)
                    .disabled(workspace.hasReviewModal || workspace.isQuitting)
            }
            .visibilityPriority(.high)
            .defaultCustomization(.hidden)
        }
        .modifier(ReviewToolbarTheme())
    }

    @ViewBuilder
    private var centerPane: some View {
        if let tab = workspace.activeTab {
            if tab.canReviewPhotos {
                reviewArea(tab).id(tab.id)
            } else {
                ReviewFolderUnavailableView(workspace: workspace, tab: tab)
            }
        } else {
            landing
        }
    }

    private var detailsPane: some View {
        Group {
            if let tab = workspace.activeTab, tab.canReviewPhotos {
                MetadataInspector(workspace: workspace, tab: tab, surfaceMode: .grid,
                                  coalescesBackgroundPresentation: Self.fastContactInspector)
            } else {
                ReviewDetailsPlaceholder()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(sidebarBackground)
    }

    private func resetLayout() {
        if details.wrappedValue, workspace.deferSelectionMetadataDeparture(window: .contactSheet, resume: resetLayout) { return }
        showsSources = true
        details.wrappedValue = false
        paneSizes[.folders] = ReviewResizablePane.folders.defaultSize
        paneSizes[.details] = ReviewResizablePane.details.defaultSize
    }

    #if FRAME_REVIEW_PROFILE_PREVIEW
    private static let fastContactInspector = ProcessInfo.processInfo.arguments.contains("--fast-contact-inspector")
    #else
    private static let fastContactInspector = true
    #endif

    @ToolbarContentBuilder
    private var sourceActions: some CustomizableToolbarContent {
        let commandsBlocked = workspace.hasReviewModal || workspace.isQuitting
        reviewToolbarItem("contact-sheet.folders", in: colorScheme) {
            ReviewSidePaneToggle(workspace: workspace, pane: .folders, isOn: $showsSources)
                .disabled(commandsBlocked)
        }
        .visibilityPriority(.high)
        .defaultCustomization(.hidden)
        reviewToolbarItem("contact-sheet.open-folder", in: colorScheme) {
            ReviewToolbarButton("Open Folder", systemImage: "folder", help: workspace.shortcutHelp("Open Folder", for: .openFolder), action: workspace.openFolder)
                .disabled(commandsBlocked)
        }
        .defaultCustomization(.hidden)
        reviewToolbarItem("contact-sheet.ingest", in: colorScheme) {
            ReviewToolbarButton("Ingest", systemImage: "sdcard", help: workspace.shortcutHelp("Ingest", for: .ingest), action: workspace.beginIngest)
                .disabled(commandsBlocked || workspace.runningTransfer || workspace.exports.isWorking
                          || workspace.captureOneCatalogStatus != nil)
        }
    }

    @ToolbarContentBuilder
    private var browsingActions: some CustomizableToolbarContent {
        let tab = workspace.activeTab
        let commandsBlocked = workspace.hasReviewModal || workspace.isQuitting || tab?.canReviewPhotos != true
        reviewToolbarItem("contact-sheet.filter", in: colorScheme) {
            ReviewToolbarFilters(workspace: workspace, tab: tab)
                .disabled(commandsBlocked)
        }
        .visibilityPriority(.high)
        ToolbarSpacer(.fixed, placement: .automatic)
        reviewToolbarItem("contact-sheet.sort", in: colorScheme) {
            sortMenu(tab).disabled(commandsBlocked)
        }
        .visibilityPriority(.high)
    }

    @ToolbarContentBuilder
    private var reviewActions: some CustomizableToolbarContent {
        let commandsBlocked = workspace.hasReviewModal || workspace.isQuitting
        reviewToolbarItem("contact-sheet.preview", in: colorScheme) {
            ReviewToolbarButton("Preview", systemImage: "photo", help: workspace.shortcutHelp("Show Preview", for: .showPreview),
                                action: workspace.showPreview)
                .disabled(commandsBlocked || workspace.focusedCapture == nil)
        }
        .defaultCustomization(.hidden)
        reviewToolbarItem("contact-sheet.compare", in: colorScheme) {
            ReviewComparisonMenu(workspace: workspace, window: .contactSheet)
        }
        .defaultCustomization(.hidden)
        reviewToolbarItem("contact-sheet.tag", in: colorScheme) {
            let action = workspace.reviewCommandAction(.toggleTag, surfaceMode: .grid)
            let tags = workspace.canSetReviewTag(true, surfaceMode: .grid)
            ReviewToolbarButton(tags ? "Tag" : "Untag", systemImage: tags ? "tag" : "tag.fill",
                                help: workspace.shortcutHelp("Toggle Tag", for: .toggleTag),
                                action: action.perform)
            .disabled(commandsBlocked || !action.isEnabled)
        }
        .defaultCustomization(.hidden)
    }

    @ToolbarContentBuilder
    private var fileActions: some CustomizableToolbarContent {
        let commandsBlocked = workspace.hasReviewModal || workspace.isQuitting
        reviewToolbarItem("contact-sheet.rename", in: colorScheme) {
            ReviewToolbarButton("Rename", systemImage: "pencil.and.outline", help: workspace.renameSelectionProblem ?? workspace.shortcutHelp("Rename Selection", for: .rename), action: workspace.beginRename)
                .disabled(commandsBlocked || !workspace.canRename)
        }
        .defaultCustomization(.hidden)
        reviewToolbarItem("contact-sheet.copy-photos", in: colorScheme) {
            ReviewToolbarButton("Copy Photos", systemImage: "document.on.document", help: workspace.shortcutHelp("Copy the selected photos in view", for: .copyPhotos), action: workspace.beginCopyPhotos)
                .disabled(commandsBlocked || !workspace.canBeginCopyPhotos)
        }
        .defaultCustomization(.hidden)
        reviewToolbarItem("contact-sheet.export-photos", in: colorScheme) {
            ReviewToolbarButton("Export Photos", systemImage: "square.and.arrow.up", help: workspace.shortcutHelp("Export the selected photos in view", for: .exportPhotos), action: workspace.beginExport)
                .disabled(!workspace.canBeginExport)
        }
        reviewToolbarItem("contact-sheet.external-editor", in: colorScheme) {
            ReviewToolbarButton("Open in Editor", systemImage: "arrow.up.right.square", help: workspace.shortcutHelp("Open in Editor", for: .openInEditor), action: workspace.openInEditor)
                .disabled(!workspace.canOpenInEditor)
        }
        .defaultCustomization(.hidden)
        ToolbarSpacer(.fixed, placement: .automatic)
        reviewToolbarItem("contact-sheet.find-filename", in: colorScheme) {
            ReviewToolbarButton("Find", systemImage: "magnifyingglass", help: workspace.shortcutHelp("Find by Filename", for: .findByFilename), action: workspace.findFilename)
                .disabled(commandsBlocked)
        }
    }

    private var sidebar: some View {
        FolderSidebarView(workspace: workspace)
            .background(sidebarBackground)
    }

    private var landing: some View {
        ContentUnavailableView {
            Label("Drop a photo folder here", systemImage: "folder")
        } actions: {
            if !splitPresentation.visible.contains(.folders) {
                Button("Open Folder…", action: workspace.openFolder)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func reviewArea(_ tab: ReviewTab) -> some View {
        VStack(spacing: 0) {
            if tab.showsFilenameFind {
                filenameFind(tab)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.bar)
                Divider()
            }
            ZStack {
                ReviewGrid(
                    workspace: workspace, tab: tab, lease: tab.lease, filmstrip: false, surfaceMode: .grid, layout: tab.layoutGeneration,
                    selected: tab.selection, focus: tab.focus, revealRequest: tab.contactSheetReveal,
                    marks: workspace.saved.marks, ratings: workspace.ratings,
                    labels: workspace.portableLabels,
                    thumbnailSize: workspace.preferences.thumbnailSize, preferPairedJPEG: workspace.preferences.preferPairedJPEG
                )
                if tab.visible.isEmpty {
                    Group {
                        if tab.isLoading || tab.metadataLoading {
                            Text(tab.isLoading ? "Reading folder…" : "Reading ratings and labels…")
                        } else {
                            ContentUnavailableView(
                                tab.captures.isEmpty ? "No supported photos" : "No frames match",
                                systemImage: "photo.on.rectangle.angled",
                                description: Text(tab.captures.isEmpty ? "Choose a folder containing images." : "Change or clear the filters to see more frames.")
                            )
                        }
                    }
                    .allowsHitTesting(false)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: tab.showsFilenameFind) { wasOpen, isOpen in
            guard wasOpen, !isOpen, workspace.activeID == tab.id else { return }
            restoreContactSheetFocus(afterClosingFindIn: tab)
        }
        .onChange(of: workspace.preferences.thumbnailSize) { _, _ in workspace.savePreferences() }
    }

    private func sortMenu(_ tab: ReviewTab?) -> some View {
        let activeOrder = tab.map {
            let title = workspace.reviewSortTitle(for: $0)
            return $0.reverse ? "\(title), reversed" : title
        }
        return ReviewSortControl { anchor in
            guard let tab, workspace.activeTab === tab, anchor.window != nil else { return }
            let menu = NSMenu()
            menu.autoenablesItems = false
            for (index, group) in workspace.sortMenuGroups.enumerated() {
                if index > 0 { menu.addItem(.separator()) }
                for choice in group {
                    let action: ReviewCommandAction
                    let shortcut: ShortcutChord?
                    if let command = choice.command {
                        action = workspace.reviewCommandAction(command, surfaceMode: .grid)
                        shortcut = workspace.shortcutLibrary.binding(for: command)
                    } else if let preset = choice.preset {
                        action = ReviewCommandAction(isEnabled: tab.canReviewPhotos) {
                            workspace.selectCustomSort(preset, in: tab)
                        }
                        shortcut = nil
                    } else {
                        continue
                    }
                    let item = NSMenuItem(
                        title: choice.title, action: #selector(ReviewSortControl.Anchor.performChoice(_:)),
                        keyEquivalent: shortcut?.keyEquivalent ?? ""
                    )
                    item.keyEquivalentModifierMask = shortcut?.modifiers.nsEventFlags ?? []
                    item.target = anchor
                    item.representedObject = {
                        guard workspace.activeTab === tab, !workspace.hasReviewModal else { return }
                        action.perform()
                    }
                    item.state = choice.isChecked(in: tab) == true ? .on : .off
                    item.isEnabled = action.isEnabled
                    menu.addItem(item)
                }
            }
            menu.popUp(positioning: nil, at: .zero, in: anchor)
        }
        .accessibilityLabel("Sort")
        .accessibilityValue(activeOrder ?? "")
        .help(activeOrder.map { "Sort by \($0)" } ?? "Sort photos")
    }

    private func filenameFind(_ tab: ReviewTab) -> some View {
        HStack(spacing: 12) {
            FilenameFindField(
                query: Binding(
                    get: { tab.filenameQuery },
                    set: { workspace.setFilenameQuery($0, in: tab) }
                ),
                focusRequest: filenameFocus?.tabID == tab.id ? filenameFocus?.request : nil,
                onCancel: { workspace.closeFilenameFind(in: tab) }
            )
            .frame(minWidth: 100, maxWidth: .infinity)

            Button("Close Find", systemImage: "xmark") { workspace.closeFilenameFind(in: tab) }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .onExitCommand { workspace.closeFilenameFind(in: tab) }
    }

    private func restoreContactSheetFocus(afterClosingFindIn tab: ReviewTab) {
        filenameFocus = nil
        guard let window = workspace.contactSheetWindow else { return }
        FilenameFindField.endEditing(in: window)
        DispatchQueue.main.async { [weak window] in
            guard workspace.activeID == tab.id, !tab.showsFilenameFind,
                  let window, window.isKeyWindow, !(window.firstResponder is NSTextView),
                  let grid = GridSurface.find(in: window.contentView, for: tab) else { return }
            window.makeFirstResponder(grid)
        }
    }
}

struct ReviewFolderUnavailableView: View {
    let workspace: Workspace
    let tab: ReviewTab

    var body: some View {
        Group {
            if tab.isDriveDisconnected {
                Text("Drive disconnected.").font(.headline)
            } else {
                ContentUnavailableView {
                    Label("Folder unavailable", systemImage: "externaldrive.badge.exclamationmark")
                } description: {
                    if let error = tab.scanError { Text(error) }
                } actions: {
                    Button("Reconnect Folder…") { workspace.reconnectSidebarFolder(at: tab.lease.url.path) }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct WorkspaceStatusBar: View {
    @Bindable var workspace: Workspace
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let tab = workspace.activeTab
        let findStatus = tab.flatMap { $0.showsFilenameFind ? $0.filenameFindStatus : nil }
        ReviewFooter(workspace: workspace, window: .contactSheet, height: 32) {
            HStack(spacing: 10) {
                if let tab {
                    ReviewFolderPath(url: tab.lease.url)
                    if tab.canReviewPhotos {
                        findCount(findStatus)
                        browseOnly(tab)
                        thumbnailSizeControl
                        photoCounts(tab)
                    }
                } else {
                    Spacer(minLength: 0)
                }
            }
            .font(.caption)
            .foregroundStyle(ReviewTheme.secondaryText(in: colorScheme))
        }
    }

    @ViewBuilder
    private func findCount(_ status: String?) -> some View {
        if let status {
            Text(verbatim: status)
                .font(.callout.weight(.semibold))
                .foregroundStyle(ReviewTheme.text(in: colorScheme))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .layoutPriority(1)
                .help(status)
                .accessibilityIdentifier("filenameFindMatchCount")
        }
    }

    @ViewBuilder
    private func browseOnly(_ tab: ReviewTab) -> some View {
        if !tab.canWrite { Label("Browse only", systemImage: "lock").fixedSize() }
    }

    @ViewBuilder
    private func photoCounts(_ tab: ReviewTab) -> some View {
        ReviewFooterCount(
            number: tab.visible.count, total: tab.captures.count,
            label: "Photos in View",
            explanation: "\(tab.visible.count) of \(tab.captures.count) photos in view"
        )
        ReviewFooterSelection(tab: tab)
    }

    private var thumbnailSizeControl: some View {
        HStack(spacing: 6) {
            Image(systemName: "photo")
                .font(.system(size: 9))
                .accessibilityHidden(true)
            ReviewZoomSlider(value: $workspace.preferences.thumbnailSize, range: ReviewPreferences.thumbnailSizeRange,
                             step: ReviewPreferences.thumbnailSizeStep, label: "Thumbnail Size")
            .frame(width: 80)
            .accessibilityLabel("Thumbnail Size")
            Image(systemName: "photo")
                .font(.system(size: 12))
                .accessibilityHidden(true)
        }
        .controlSize(.small)
        .help("Resize Contact Sheet photos")
        .disabled(workspace.hasReviewModal || workspace.isQuitting)
    }
}

struct ReviewZoomSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double?
    let label: LocalizedStringKey
    @Environment(\.colorScheme) private var colorScheme

    private var tickValues: [Double] {
        let sizes = ReviewPreferences.thumbnailSizeRange
        let count = Int(((sizes.upperBound - sizes.lowerBound) / ReviewPreferences.thumbnailSizeStep).rounded())
        let interval = (range.upperBound - range.lowerBound) / Double(count)
        return (0...count).map { range.lowerBound + Double($0) * interval }
    }

    var body: some View {
        Group {
            if let step {
                Slider(value: $value, in: range, step: step) { Text(label) }
            } else {
                // The ticked native slider has the narrow thumb. Preview retains a continuous binding.
                Slider(value: $value, in: range) {
                    EmptyView()
                } ticks: {
                    SliderTickContentForEach(tickValues, id: \.self) { (tick: Double) in
                        SliderTick<Double>(tick)
                    }
                }
            }
        }
        .labelsHidden()
        .controlSize(.small)
        .tint(ReviewTheme.zoomTint(in: colorScheme))
    }
}

struct ReviewFooter<Content: View>: View {
    let workspace: Workspace
    let window: ReviewWindow
    let height: CGFloat
    @ViewBuilder let content: () -> Content
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 8) {
                ReviewActivityControls(workspace: workspace, window: window)
                content()
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .padding(.leading, 6)
            .padding(.trailing, 12)
            .frame(height: height)
            .background(ReviewTheme.background(ReviewTheme.sidebar, in: colorScheme, light: .bar))
        }
    }
}

struct ReviewFolderPath: View {
    let url: URL
    @Environment(\.colorScheme) private var colorScheme
    @State private var showsFullPath = false
    @State private var showsPathPopover = false
    @State private var width: CGFloat = 0
    @State private var fullPathWidth: CGFloat = 0

    var body: some View {
        let path = url.path
        let breadcrumb = url.pathComponents.filter { $0 != "/" }.suffix(2).joined(separator: " › ")
        Button {
            showsFullPath.toggle()
            showsPathPopover = showsFullPath && fullPathWidth > width
        } label: {
            Text(verbatim: showsFullPath || breadcrumb.isEmpty ? path : breadcrumb)
                .font(.caption)
                .foregroundStyle(ReviewTheme.secondaryText(in: colorScheme))
                .lineLimit(1)
                .truncationMode(showsFullPath ? .middle : .head)
                .frame(minWidth: 45, maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { width = $0 }
        .background {
            Text(verbatim: path).font(.caption)
                .fixedSize(horizontal: true, vertical: false)
                .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { fullPathWidth = $0 }
                .hidden()
                .accessibilityHidden(true)
        }
        .popover(isPresented: $showsPathPopover, arrowEdge: .bottom) {
            Text(verbatim: path)
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(idealWidth: 400, maxWidth: 500, alignment: .leading)
                .padding(14)
        }
        .accessibilityLabel("Folder Path")
        .accessibilityValue(path)
        .accessibilityIdentifier("review-folder-path")
        .help(path)
        .contextMenu {
            Button("Copy Full Folder Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(path, forType: .string)
            }
        }
    }
}

@MainActor
private struct ReviewSortControl: View {
    let showMenu: (Anchor) -> Void
    @State private var anchor = Anchor()
    @State private var isPresented = false

    var body: some View {
        Button {
            guard !isPresented else { return }
            isPresented = true
            DispatchQueue.main.async {
                showMenu(anchor)
                isPresented = false
            }
        } label: {
            ReviewToolbarLabel("Sort", systemImage: "arrow.up.and.down.text.horizontal")
                .modifier(ReviewToolbarCapsule(inset: 7, selected: isPresented))
        }
        .modifier(ReviewToolbarButtonAppearance())
        .background(AnchorBridge(anchor: anchor).allowsHitTesting(false).accessibilityHidden(true))
    }

    final class Anchor: NSView {
        @objc func performChoice(_ sender: NSMenuItem) {
            (sender.representedObject as? () -> Void)?()
        }
    }

    private struct AnchorBridge: NSViewRepresentable {
        let anchor: Anchor
        func makeNSView(context: Context) -> Anchor { anchor }
        func updateNSView(_ view: Anchor, context: Context) {}
    }
}

struct ReviewFooterCount: View {
    let number: Int
    let total: Int
    let label: LocalizedStringKey
    let explanation: String
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Text("\(number) / \(total)")
            .font(.caption)
            .monospacedDigit()
            .foregroundStyle(ReviewTheme.secondaryText(in: colorScheme))
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityLabel(label)
            .accessibilityValue(explanation)
            .help(explanation)
    }
}

struct ReviewFooterSelection: View {
    let tab: ReviewTab
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if !tab.selection.isEmpty {
            // The position index changes with the visible layout and is not itself observed.
            let _ = tab.layoutGeneration
            let selected = tab.selection.count { tab.position[$0] != nil }
            let hidden = tab.selection.count - selected
            let summary = hidden == 0 ? "\(selected) selected" : "\(selected) selected in view, \(hidden) selected outside view"
            Label {
                Text(hidden == 0 ? "\(selected)" : "\(selected) / \(tab.selection.count)")
                    .monospacedDigit()
            } icon: {
                Image(systemName: "checkmark.square")
            }
            .labelStyle(.titleAndIcon)
            .font(.caption)
            .foregroundStyle(ReviewTheme.secondaryText(in: colorScheme))
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityLabel("Selection")
            .accessibilityValue(summary)
            .help(summary)
        }
    }
}

struct ReviewToolbarFilters: View {
    let workspace: Workspace
    let tab: ReviewTab?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.reviewToolbarSize) private var size

    var body: some View {
        HStack(spacing: 6) {
            scopeButton
            separator
            ratingStrip
            separator
            colorStrip
            if let tab, !tab.filenameQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                separator
                Button(action: workspace.findFilename) {
                    Label(tab.filenameQuery, systemImage: "magnifyingglass")
                        .labelStyle(.titleAndIcon)
                        .foregroundStyle(ReviewTheme.text(in: colorScheme))
                        .lineLimit(1)
                        .frame(maxWidth: 82)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Find Filter")
                .accessibilityValue(tab.filenameQuery)
                .help("Find filter (\(tab.filenameQuery))")
            }
        }
        .padding(.horizontal, 8)
        .controlSize(.small)
        .font(.caption)
        .modifier(ReviewToolbarCapsule())
        .fixedSize(horizontal: true, vertical: false)
    }

    private var controlHeight: CGFloat { size.symbolSize + 9 }

    private var separator: some View {
        Divider()
            .frame(height: size.symbolSize)
            .accessibilityHidden(true)
    }

    private var scopeButton: some View {
        let scope = tab?.scope ?? .all
        return Button {
            apply(.scope(scope == .all ? .picks : .all))
        } label: {
            Image(systemName: scope == .picks ? "tag.fill" : "tag")
                .font(.system(size: size.symbolSize, weight: .medium))
                .foregroundStyle(scope == .all ? Color.primary : Color.accentColor)
                .frame(width: size.symbolSize + 4, height: controlHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("View Scope Filter")
        .accessibilityValue(scope.title)
        .accessibilityAddTraits(scope == .picks ? .isSelected : [])
        .help(scope == .all ? workspace.shortcutHelp("Show tagged photos", for: .showTagged)
              : workspace.shortcutHelp("Show all photos", for: .showAll))
    }

    private var ratingStrip: some View {
        let stars = 0...5
        let enabled = tab?.enabledRatings ?? ReviewTab.allRatings
        let allEnabled = tab?.hasRatingFilter != true
        return HStack(spacing: 0) {
            ForEach(stars, id: \.self) { rating in
                let included = enabled.contains(rating)
                let command = ReviewFilterCommand.rating(rating)
                let commandClick = included && enabled.count == 1 ? "⌘-click for all ratings" : "⌘-click for only this rating"
                Button {
                    apply(command)
                } label: {
                    Group {
                        if rating == 0 { Text("0").monospacedDigit() }
                        else { Image(systemName: included ? "star.fill" : "star") }
                    }
                        .font(.system(size: size.symbolSize - 1, weight: .medium))
                        .foregroundStyle(included ? (allEnabled ? Color.primary : Color.accentColor) : Color.secondary)
                        .frame(width: size.symbolSize + 2, height: controlHeight)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(command.title)
                .accessibilityValue(included ? "On" : "Off")
                .accessibilityAddTraits(included ? .isSelected : [])
                .help(filterHelp("\(included ? "Hide" : "Show") \(rating)-star photos",
                                 command: command) + ". " + commandClick + ".")
            }
        }
        .background {
            ReviewFilterCommandClickArea(workspace: workspace, tabID: tab?.id, commands: stars.map(ReviewFilterCommand.rating))
                .accessibilityHidden(true)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Rating Filter")
        .accessibilityValue(tab?.ratingFilterSummary ?? ReviewFilterCommand.allRatings.title)
    }

    private var colorStrip: some View {
        let enabled = tab?.enabledColors ?? ReviewTab.allColors
        let swatches = LocalLabel.allCases.compactMap { label in
            label.swatchColor.map { (label: label, color: $0) }
        }
        return HStack(spacing: 0) {
            ForEach(swatches, id: \.label) { swatch in
                colorButton(swatch.label, color: swatch.color, enabled: enabled)
            }
        }
        .background {
            ReviewFilterCommandClickArea(
                workspace: workspace, tabID: tab?.id, commands: swatches.map { .label($0.label) }
            )
            .accessibilityHidden(true)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Color Class Filter")
        .accessibilityValue(tab?.colorFilterSummary ?? ReviewFilterCommand.allColors.title)
    }

    private func colorButton(_ option: LocalLabel, color: NSColor, enabled: Set<LocalLabel>) -> some View {
        let included = enabled.contains(option)
        let title = ReviewFilterCommand.label(option).title
        let photos = "\(title.lowercased())-labeled photos"
        let commandClick = included && enabled.count == 1 ? "⌘-click for all colors" : "⌘-click for only this color"
        let diameter = size.symbolSize - 2
        let swatch = Color(nsColor: color)
        let unfilledRing = option == .trash && colorScheme == .dark ? Color(nsColor: ReviewTheme.zoom) : swatch
        return Button {
            apply(.label(option))
        } label: {
            Circle()
                .fill(included ? swatch : .clear)
                .overlay { Circle().strokeBorder(included ? .white : unfilledRing, lineWidth: 1) }
                .frame(width: diameter, height: diameter)
                .frame(width: size.symbolSize + 1, height: controlHeight)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(title)
        .accessibilityValue(included ? "On" : "Off")
        .accessibilityAddTraits(included ? .isSelected : [])
        .help(filterHelp("\(included ? "Hide" : "Show") \(photos)", command: .label(option))
              + ". " + commandClick + ".")
    }

    private func filterHelp(_ title: String, command: ReviewFilterCommand) -> String {
        let bindings = ShortcutCommand.filterScopeCommands + ShortcutCommand.filterRatingCommands
            + ShortcutCommand.filterColorCommands
        guard let binding = bindings.first(where: { $0.filter == command }) else { return title }
        return workspace.shortcutHelp(title, for: binding)
    }

    private func apply(_ command: ReviewFilterCommand) {
        guard let tab, tab.id == workspace.activeID else { return }
        workspace.applyReviewFilter(command)
    }
}

extension Workspace {
    func reviewSetting<Value: Equatable>(_ keyPath: ReferenceWritableKeyPath<ReviewTab, Value>, in tab: ReviewTab) -> Binding<Value> {
        Binding(get: { tab[keyPath: keyPath] }, set: { value in
            guard tab.id == self.activeID, tab[keyPath: keyPath] != value else { return }
            tab[keyPath: keyPath] = value
            self.changeFilters()
        })
    }
}

private struct ReviewActivityControls: View {
    let workspace: Workspace
    let window: ReviewWindow

    private func dismissDetails() {
        if workspace.activityDetailsWindow == window { workspace.activityDetailsWindow = nil }
    }

    var body: some View {
        let presented = Binding(
            get: { workspace.activityDetailsWindow == window },
            set: { if $0 { workspace.presentActivityDetails(in: window) } else { dismissDetails() } }
        )
        HStack(spacing: 8) {
            ReviewIssueControl(workspace: workspace) { workspace.presentActivityDetails(in: window) }
            ReviewProgressControl(workspace: workspace) { workspace.presentActivityDetails(in: window) }
        }
        .popover(isPresented: presented, arrowEdge: .bottom) {
            ReviewActivityDetails(workspace: workspace) { jobID in
                dismissDetails()
                workspace.openJobLog(jobID: jobID)
            }
            .onDisappear { workspace.restoreActivityFocusAfterClose(in: window) }
        }
        .onDisappear { dismissDetails() }
    }
}

@MainActor
private struct ReviewFooterIssues {
    let workspace: Workspace
    var errors: [JobLogEvent] { workspace.footerErrors }

    var recoveryMessages: [String] {
        var messages = [
            workspace.footerLogStorageError,
            workspace.tagSaveIssue,
            workspace.previewMarkNotice == nil ? nil : "Mark skipped. Wait for the photo, then try again."
        ].compactMap { $0 }
        let loggedJobs = Set(errors.compactMap(\.jobID))
        messages += workspace.jobOutcomes.compactMap { outcome in
            guard !loggedJobs.contains(outcome.id),
                  outcome.phase.showsError || outcome.phase == .awaitingVerification
                    || outcome.phase == .awaitingResult else { return nil }
            return outcome.message ?? outcome.headline
        }
        return messages
    }

    var hasIssue: Bool { !errors.isEmpty || !recoveryMessages.isEmpty }
}

private struct ReviewIssueControl: View {
    let workspace: Workspace
    let showDetails: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let hasIssue = ReviewFooterIssues(workspace: workspace).hasIssue
        let warningColor: Color = colorScheme == .dark ? .yellow : Color(red: 0.52, green: 0.34, blue: 0.02)
        Button(action: showDetails) {
            Image(systemName: hasIssue ? "exclamationmark.triangle.fill" : "text.book.closed")
                .foregroundStyle(hasIssue ? warningColor : Color.secondary)
                .frame(width: 28, height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Issues and Log")
        .accessibilityValue(hasIssue ? "Needs attention" : "No issues")
        .accessibilityIdentifier("reviewFooterLog")
        .help(workspace.shortcutHelp("Issues and Log", for: .showLog))
    }
}

private struct ReviewProgressControl: View {
    let workspace: Workspace
    let showDetails: () -> Void

    var body: some View {
        let statuses = workspace.displayedJobStatuses
        let visible = statuses.filter { $0.phase.active && workspace.jobActivityClock.visibleIDs.contains($0.id) }
        let first = visible.first
        Button(action: showDetails) {
            ReviewActivityBar(status: first)
                .frame(width: 48, height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityRepresentation {
            Button("Activity", action: showDetails)
                .accessibilityValue(first.map { "\(visible.count) in progress, \($0.progressLabel ?? $0.headline)" } ?? "Idle")
                .accessibilityIdentifier("reviewFooterActivity")
        }
        .help("Show activity and issues")
    }
}

private struct ReviewActivityBar: View {
    let status: JobStatus?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let width: CGFloat = 40
    private let segmentWidth: CGFloat = 14

    var body: some View {
        ZStack(alignment: .leading) {
            Capsule().fill(status == nil ? Color.gray.opacity(0.55) : Color.blue.opacity(0.22))
            if let status {
                if let count = status.progress, count.total > 0 {
                    let fraction = min(max(CGFloat(count.completed) / CGFloat(count.total), 0), 1)
                    Capsule().fill(.blue).frame(width: width * fraction)
                } else if reduceMotion {
                    segment.offset(x: (width - segmentWidth) / 2)
                } else {
                    segment.phaseAnimator([false, true]) { content, atEnd in
                        content.offset(x: atEnd ? width - segmentWidth : 0)
                    } animation: { _ in .easeInOut(duration: 0.9) }
                }
            }
        }
        .frame(width: width, height: 4)
    }

    private var segment: some View {
        Capsule().fill(.blue).frame(width: segmentWidth)
    }
}

private struct ReviewActivityDetails: View {
    let workspace: Workspace
    let openLog: (UUID?) -> Void

    var body: some View {
        let statuses = workspace.jobStatuses(includingBriefMetadataJobs: true)
        let issues = ReviewFooterIssues(workspace: workspace)
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Activity").font(.headline)
                Spacer()
                Button("Open Job Log") { openLog(nil) }
                    .accessibilityIdentifier("reviewFooterOpenLog")
            }
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if let capture = workspace.focusedCapture, let state = saveState(for: capture) {
                        Text(verbatim: "Focused photo · \(capture.filename) · \(state)")
                            .font(.callout)
                            .textSelection(.enabled)
                    }
                    if statuses.isEmpty {
                        Text("No activity in progress.").foregroundStyle(.secondary)
                    }
                    jobDetails(statuses.filter { $0.phase.active })
                    if issues.hasIssue { issueDetails(issues) }
                    jobDetails(statuses.filter { !$0.phase.active })
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 340)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(width: 380)
    }

    private func jobDetails(_ statuses: [JobStatus]) -> some View {
        ForEach(statuses) { status in
            JobStatusDetails(status: status, workspace: workspace, openLog: openLog)
            Divider()
        }
    }

    private func saveState(for capture: PhotoCapture) -> String? {
        let id = capture.id
        if workspace.interruptedSidecarWrites[id] != nil { return InterruptedSidecarWrite.message }
        if let issues = workspace.metadataEmbeddingIssues[id], !issues.isEmpty {
            return issues.sorted { $0.key.path < $1.key.path }.map(\.value.message).joined(separator: " ")
        }
        if let error = workspace.metadataErrors[id] { return error }
        if workspace.metadataPending.contains(id) { return "Saving metadata…" }
        if workspace.hasScheduledMetadataAutosave(for: capture) { return "Metadata save queued" }
        if let draft = workspace.inspectorDraft(for: capture), draft.isDirty { return "Unsaved metadata edits" }
        return nil
    }

    @ViewBuilder
    private func issueDetails(_ issues: ReviewFooterIssues) -> some View {
        HStack {
            Label("Needs attention", systemImage: "exclamationmark.triangle")
                .font(.subheadline.weight(.semibold))
            Spacer()
            Button("Copy Errors") {
                let lines = [JobLogEvent.encodedRows(issues.errors)].compactMap { $0 } + issues.recoveryMessages
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
            }
        }
        ForEach(Array(issues.recoveryMessages.enumerated()), id: \.offset) { _, message in
            Text(verbatim: message).textSelection(.enabled)
        }
        ForEach(issues.errors) { issue in
            VStack(alignment: .leading, spacing: 3) {
                Text(issue.workflow.rawValue + " · " + issue.step).font(.subheadline.weight(.semibold))
                Text(verbatim: issue.message).fixedSize(horizontal: false, vertical: true)
                if let path = issue.affectedPath {
                    Text(verbatim: path).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).help(path)
                }
            }
            .textSelection(.enabled)
        }
        Divider()
    }
}

private struct JobStatusDetails: View {
    let status: JobStatus
    let workspace: Workspace
    let openLog: (UUID?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(status.headline).font(.headline)
            if let destination = status.destination {
                Text(verbatim: destination).lineLimit(1).truncationMode(.middle).help(destination)
            }
            if let backupDestination = status.backupDestination {
                Text(verbatim: backupDestination).lineLimit(1).truncationMode(.middle).help(backupDestination)
            }
            if let label = status.progressLabel { Text(label).monospacedDigit() }
            if let primary = status.primary, let backup = status.backup {
                Text("Primary \(primary.completed) / \(primary.total) · Backup \(backup.completed) / \(backup.total)")
                    .monospacedDigit()
            }
            if let message = status.message { Text(verbatim: message).fixedSize(horizontal: false, vertical: true) }
            HStack {
                if status.workflow == .captureOneCatalog, !status.phase.active,
                   let receipt = workspace.captureOneCatalogReceipts[status.id], receipt.phase != .verified {
                    Button("Check Result") { workspace.checkCaptureOneResult(status.id) }
                        .disabled(!workspace.canCheckCaptureOneResult)
                }
                if status.canStop {
                    Button("Stop") { workspace.stopJob(status) }
                        .accessibilityLabel("Stop \(status.workflow.rawValue)")
                }
                if !status.phase.active && status.phase != .done {
                    Button("Dismiss") { workspace.dismissJobOutcome(status.id) }
                }
                Spacer()
                if status.workflow != .export || status.phase != .preparing {
                    Button("View Log") { openLog(status.id) }
                        .accessibilityLabel("View \(status.workflow.rawValue) Log")
                }
            }
        }
        .lineLimit(nil)
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

enum WorkspaceSettingsPane {
    case review, defaultIngestMetadata, locationData, shortcuts

    var height: CGFloat {
        switch self {
        case .review, .defaultIngestMetadata: 530
        case .locationData: 590
        case .shortcuts: 520
        }
    }
}

struct SettingsView: View {
    @Bindable var workspace: Workspace
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        TabView(selection: $workspace.settingsPane) {
            Tab("Review", systemImage: "photo.on.rectangle", value: WorkspaceSettingsPane.review) {
                reviewSettings
            }
            Tab("Location Data", systemImage: "map", value: .locationData) {
                LocationDataSettings(
                    library: workspace.locationPackLibrary,
                    automaticallyLooksUpLocation: Binding(
                        get: { workspace.preferences.automaticLocationLookupEnabled },
                        set: workspace.setAutomaticLocationLookup
                    )
                ) {
                    if let draft = workspace.dialog, draft.purpose == .ingest {
                        workspace.refreshIngestGPSLocations(draft)
                    }
                }
            }
            Tab("Default Ingest Metadata", systemImage: "person.text.rectangle", value: .defaultIngestMetadata) {
                DefaultIngestMetadataSettings(workspace: workspace)
            }
            Tab("Keyboard Shortcuts", systemImage: "keyboard", value: .shortcuts) {
                ShortcutSettingsView(library: workspace.shortcutLibrary)
            }
        }
        .frame(width: workspace.settingsPane == .shortcuts || workspace.settingsPane == .defaultIngestMetadata ? 720 : 535,
               height: workspace.settingsPane.height)
    }

    private var reviewSettings: some View {
        Form {
            Section("Review") {
                Toggle("Advance after rating or tagging in Preview", isOn: $workspace.preferences.autoAdvance)
                Toggle("Use paired JPEG for fit previews and thumbnails", isOn: $workspace.preferences.preferPairedJPEG)
                Toggle("Show Details in the Contact Sheet", isOn: $workspace.preferences.showInspector)
            }
            Section("Metadata") {
                Toggle("Write XMP Sidecars", isOn: $workspace.preferences.writeXMPSidecars)
                    .disabled(!workspace.preferences.embedInJPEGs && !workspace.preferences.embedInRAWs)
                    .accessibilityIdentifier("metadataWriteXMPSidecar")
                    .help("Turn off to require verified embedding. Existing sidecars are preserved and may block edits.")
                Toggle("Embed in JPEGs", isOn: $workspace.preferences.embedInJPEGs)
                    .disabled(!workspace.preferences.writeXMPSidecars && !workspace.preferences.embedInRAWs)
                    .accessibilityIdentifier("metadataEmbedJPEG")
                    .help("Applies to paired and standalone JPEGs when saving edits or applying a transfer template.")
                Toggle("Embed in supported RAWs", isOn: $workspace.preferences.embedInRAWs)
                    .disabled(!workspace.preferences.writeXMPSidecars && !workspace.preferences.embedInJPEGs)
                    .accessibilityIdentifier("metadataEmbedRAW")
                    .help("Embedding changes RAW file checksums, including DNG. Support depends on the camera layout.")
            }
            Section("Ingest") {
                Toggle("Open Ingest when a memory card is connected", isOn: $workspace.preferences.opensIngestForMemoryCards)
            }
            externalEditorSetting

        }
        .formStyle(.grouped)
        .scrollContentBackground(colorScheme == .dark ? .hidden : .automatic)
        .onChange(of: workspace.preferences) { _, _ in workspace.savePreferences() }
    }

    private var externalEditorSetting: some View {
        let target = workspace.externalEditorTarget
        let editor = workspace.externalEditor
        return Section("External Editor") {
            Picker("App", selection: $workspace.externalEditorTarget) {
                ForEach(ExternalEditorTarget.allCases) { target in
                    Text(target.title).tag(target)
                }
            }
            .accessibilityIdentifier("externalEditorApp")

            if target == .other {
                LabeledContent("Other Application") {
                    HStack(spacing: 10) {
                        if let editor {
                            VStack(alignment: .trailing, spacing: 2) {
                                Text(verbatim: editor.displayName).lineLimit(1).truncationMode(.middle)
                                if editor.availableURL == nil {
                                    Text("Unavailable").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            .help(editor.url.path)
                        }
                        Button(editor == nil ? "Choose…" : "Change…", action: workspace.chooseExternalEditor)
                            .fixedSize()
                            .accessibilityLabel(editor == nil ? "Choose External Editor" : "Change External Editor")
                            .disabled(!workspace.canChooseExternalEditor)
                    }
                }
            } else if editor?.availableURL == nil {
                Text("\(target.title) is unavailable.").foregroundStyle(.secondary)
            }

            Picker("Files to Send", selection: $workspace.externalEditorFiles) {
                ForEach(ExternalEditorFiles.allCases) { files in
                    Text(files.title).tag(files)
                }
            }
            .accessibilityIdentifier("externalEditorFiles")
            .help("Primary Original uses the RAW from a pair. RAW Only and JPEG Only skip photos without a matching file.")

            if target == .captureOne {
                Text("Selected photos open in a new catalog in the photo folder.")
                    .foregroundStyle(.secondary)
            }
        }
    }
}
