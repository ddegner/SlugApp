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
    @State private var isFolderDropTarget = false
    @State private var editsCustomSorts = false

    private var sidebarBackground: AnyShapeStyle {
        ReviewTheme.background(ReviewTheme.sidebar, in: colorScheme, light: .regularMaterial)
    }

    private var details: Binding<Bool> {
        Binding(
            get: { workspace.preferences.showInspector },
            set: { visible in
                workspace.preferences.showInspector = visible
                workspace.savePreferences()
            }
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            ReviewSplitHost(
                configuration: .init(folders: showsSources ? paneSizes[.folders] : nil,
                                     details: details.wrappedValue ? paneSizes[.details] : nil),
                presentation: splitPresentation,
                folders: AnyView(sidebar),
                canvas: AnyView(centerPane.foregroundStyle(ReviewTheme.text(in: colorScheme))),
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
        .onDrop(of: [.fileURL], isTargeted: $isFolderDropTarget, perform: workspace.receiveFolderDrop)
        .overlay {
            if isFolderDropTarget, !workspace.hasReviewModal {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.accentColor, lineWidth: 3)
                    .padding(4)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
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
        .background {
            ReviewToolbarRegistration(role: .contactSheet, title: workspace.activeTab?.title ?? "Contact Sheet")
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .toolbar(id: "frame-review.contact-sheet.v2") {
            sourceActions
            ToolbarSpacer(.fixed, placement: .secondaryAction)
            browsingActions
            ToolbarSpacer(.fixed, placement: .secondaryAction)
            reviewActions
            ToolbarSpacer(.fixed, placement: .secondaryAction)
            fileActions
            reviewToolbarItem("contact-sheet.details", in: colorScheme) {
                ReviewSidePaneToggle(workspace: workspace, pane: .details, isOn: details)
                    .disabled(workspace.hasReviewModal || workspace.isQuitting)
            }
            .visibilityPriority(.high)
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
        reviewToolbarItem("contact-sheet.open-folder", in: colorScheme) {
            ReviewToolbarButton("Open Folder", systemImage: "folder", help: workspace.shortcutHelp("Open Folder", for: .openFolder), action: workspace.openFolder)
                .disabled(commandsBlocked)
        }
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
        reviewToolbarItem("contact-sheet.sort", in: colorScheme) {
            sortMenu(tab).disabled(commandsBlocked)
        }
        .visibilityPriority(.high)
        reviewToolbarItem("contact-sheet.find-filename", in: colorScheme) {
            ReviewToolbarButton("Find", systemImage: "magnifyingglass", help: workspace.shortcutHelp("Find by Filename", for: .findByFilename), action: workspace.findFilename)
                .disabled(commandsBlocked)
        }
    }

    @ToolbarContentBuilder
    private var reviewActions: some CustomizableToolbarContent {
        let commandsBlocked = workspace.hasReviewModal || workspace.isQuitting
        reviewToolbarItem("contact-sheet.preview", in: colorScheme) {
            ReviewToolbarButton("Preview", systemImage: "photo", help: workspace.shortcutHelp("Show Preview", for: .showPreview),
                                action: workspace.showPreview)
                .disabled(commandsBlocked || workspace.focusedCapture == nil)
        }
        reviewToolbarItem("contact-sheet.compare", in: colorScheme) {
            ReviewComparisonMenu(workspace: workspace, window: .contactSheet)
        }
        reviewToolbarItem("contact-sheet.tag", in: colorScheme) {
            let action = workspace.reviewCommandAction(.toggleTag, surfaceMode: .grid)
            let tags = workspace.canSetReviewTag(true, surfaceMode: .grid)
            ReviewToolbarButton(tags ? "Tag" : "Untag", systemImage: tags ? "tag" : "tag.fill",
                                help: workspace.shortcutHelp("Toggle Tag", for: .toggleTag),
                                action: action.perform)
            .disabled(commandsBlocked || !action.isEnabled)
        }
    }

    @ToolbarContentBuilder
    private var fileActions: some CustomizableToolbarContent {
        let commandsBlocked = workspace.hasReviewModal || workspace.isQuitting
        reviewToolbarItem("contact-sheet.rename", in: colorScheme) {
            ReviewToolbarButton("Rename", systemImage: "pencil.and.outline", help: workspace.shortcutHelp("Rename Selection", for: .rename), action: workspace.beginRename)
                .disabled(commandsBlocked || !workspace.canRename)
        }
        reviewToolbarItem("contact-sheet.copy-photos", in: colorScheme) {
            ReviewToolbarButton("Copy Photos", systemImage: "document.on.document", help: workspace.shortcutHelp("Copy the selected photos in view", for: .copyPhotos), action: workspace.beginCopyPhotos)
                .disabled(commandsBlocked || !workspace.canBeginCopyPhotos)
        }
        reviewToolbarItem("contact-sheet.export-photos", in: colorScheme) {
            ReviewToolbarButton("Export Photos", systemImage: "square.and.arrow.up", help: workspace.shortcutHelp("Export the selected photos in view", for: .exportPhotos), action: workspace.beginExport)
                .disabled(!workspace.canBeginExport)
        }
        reviewToolbarItem("contact-sheet.external-editor", in: colorScheme) {
            ReviewToolbarButton("Open in Editor", systemImage: "arrow.up.right.square", help: workspace.shortcutHelp("Open in Editor", for: .openInEditor), action: workspace.openInEditor)
                .disabled(!workspace.canOpenInEditor)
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
                if !tab.captures.isEmpty {
                    ReviewGrid(
                        workspace: workspace, tab: tab, lease: tab.lease, filmstrip: false, surfaceMode: .grid, layout: tab.layoutGeneration,
                        selected: tab.selection, focus: tab.focus, revealRequest: tab.contactSheetReveal,
                        marks: workspace.saved.marks, ratings: workspace.ratings,
                        labels: workspace.portableLabels,
                        thumbnailSize: workspace.preferences.thumbnailSize, preferPairedJPEG: workspace.preferences.preferPairedJPEG
                    )
                    .allowsHitTesting(!tab.visible.isEmpty)
                    .accessibilityHidden(tab.visible.isEmpty)
                }
                if tab.visible.isEmpty {
                    if tab.isLoading || tab.metadataLoading {
                        VStack(spacing: 12) {
                            ProgressView()
                            if tab.isLoading {
                                Text("Reading folder…")
                            } else {
                                Text("Reading ratings and labels…")
                            }
                        }
                    } else {
                        ContentUnavailableView(
                            tab.captures.isEmpty ? "No supported photos" : "No frames match",
                            systemImage: "photo.on.rectangle.angled",
                            description: Text(tab.captures.isEmpty ? "Choose a folder containing images." : "Change or clear the filters to see more frames.")
                        )
                    }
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
        return Menu {
            if let tab { sortChoices(tab) }
        } label: {
            ReviewToolbarLabel("Sort", systemImage: "arrow.up.and.down.text.horizontal")
        }
        .modifier(ReviewToolbarMenuAppearance())
        .menuIndicator(.hidden)
        .accessibilityLabel("Sort")
        .accessibilityValue(activeOrder ?? "")
        .help(activeOrder.map { "Sort by \($0)" } ?? "Sort photos")
    }

    @ViewBuilder
    private func sortChoices(_ tab: ReviewTab) -> some View {
        Section("Sort By") {
            ForEach(ReviewSort.builtInChoices) { sort in
                Toggle(sort.rawValue, isOn: Binding(
                    get: { tab.sort == sort },
                    set: { enabled in
                        if enabled { workspace.reviewSetting(\.sort, in: tab).wrappedValue = sort }
                    }
                ))
            }
        }
        Menu("Custom Sorts") {
            ForEach(workspace.saved.reviewSortPresets) { preset in
                Toggle(preset.name, isOn: Binding(
                    get: { tab.sort == .custom && tab.customSortSlot == preset.slot },
                    set: { _ in workspace.selectCustomSort(preset, in: tab) }
                ))
            }
        }
        Button("Edit Custom Sorts…") { editsCustomSorts = true }
        Divider()
        Button("Make Arrangement") { workspace.makeArrangement(in: tab) }
            .disabled(!workspace.canMakeArrangement(in: tab))
        Toggle("Reverse Order", isOn: workspace.reviewSetting(\.reverse, in: tab))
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
        let tab = workspace.activeTab.flatMap { $0.canReviewPhotos ? $0 : nil }
        let findStatus = tab.flatMap { $0.showsFilenameFind ? $0.filenameFindStatus : nil }
        ReviewFooter(workspace: workspace, height: 29) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    if let tab {
                        ReviewFolderPath(url: tab.lease.url)
                    } else {
                        Spacer(minLength: 0)
                    }
                    findCount(findStatus)
                    if let tab {
                        ReviewFilterProgress(tab: tab)
                        browseOnly(tab)
                    }
                    operationStatus
                    if let tab {
                        thumbnailSizeControl
                        photoCounts(tab)
                    }
                }
                HStack(spacing: 8) {
                    if let tab {
                        ReviewFooterInfo {
                            ReviewFolderPath(url: tab.lease.url)
                            ReviewFilterProgress(tab: tab)
                            browseOnly(tab)
                            photoCounts(tab)
                        }
                    }
                    findCount(findStatus)
                    Spacer(minLength: 0)
                    operationStatus
                    if tab != nil { thumbnailSizeControl }
                }
            }
            .font(.caption)
            .foregroundStyle(ReviewTheme.secondaryText(in: colorScheme))
        }
    }

    private var operationStatus: some View {
        WorkspaceOperationStatus(workspace: workspace)
            .lineLimit(1)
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
            Slider(value: $workspace.preferences.thumbnailSize, in: ReviewPreferences.thumbnailSizeRange,
                   step: ReviewPreferences.thumbnailSizeStep) {
                Text("Thumbnail Size")
            }
            .labelsHidden()
            .tint(ReviewTheme.zoomTint(in: colorScheme))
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

struct ReviewFooter<Content: View>: View {
    let workspace: Workspace
    let height: CGFloat
    @ViewBuilder let content: () -> Content
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 8) {
                PaneIconButton(title: "Log", symbol: "list.bullet.rectangle", help: workspace.shortcutHelp("Log", for: .showLog)) {
                    workspace.openJobLog()
                }
                .accessibilityIdentifier("reviewFooterLog")
                .disabled(workspace.isQuitting)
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

struct ReviewFooterInfo<Content: View>: View {
    @ViewBuilder let content: () -> Content
    @State private var isPresented = false

    var body: some View {
        Button("Review Information", systemImage: "info.circle") { isPresented.toggle() }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .help("Show folder and selection information")
            .popover(isPresented: $isPresented) {
                VStack(alignment: .leading, spacing: 8, content: content)
                    .padding(12)
                    .frame(idealWidth: 340)
            }
    }
}

struct ReviewFolderPath: View {
    let url: URL
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let path = url.path
        let breadcrumb = url.pathComponents.filter { $0 != "/" }.suffix(2).joined(separator: " › ")
        Text(verbatim: breadcrumb.isEmpty ? path : breadcrumb)
            .font(.caption)
            .foregroundStyle(ReviewTheme.secondaryText(in: colorScheme))
            .lineLimit(1)
            .truncationMode(.head)
            .accessibilityLabel("Folder Path")
            .accessibilityValue(path)
            .accessibilityIdentifier("review-folder-path")
            .help(path)
            .frame(minWidth: 96, maxWidth: .infinity, alignment: .leading)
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
        let stars = 1...5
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
                    Image(systemName: included ? "star.fill" : "star")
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

struct ReviewFilterProgress: View {
    let tab: ReviewTab

    var body: some View {
        if tab.customSortPending {
            ProgressView().controlSize(.small)
                .accessibilityLabel("Sorting photos")
                .help("Sorting photos…")
        } else if tab.metadataLoading {
            ProgressView().controlSize(.small)
                .accessibilityLabel("Reading ratings and labels")
                .help("Reading ratings and labels…")
        }
    }
}

struct WorkspaceOperationStatus: View {
    let workspace: Workspace
    @State private var showsDetails = false

    var body: some View {
        let statuses = workspace.displayedJobStatuses
        let message = workspace.currentJobSummary?.isComplete == true ? nil : workspace.operationMessage
        control(statuses, fallback: message)
            .font(.caption)
            .foregroundStyle(.secondary)
            .onChange(of: statuses.isEmpty) { _, empty in
                if empty { showsDetails = false }
            }
    }

    @ViewBuilder
    private func control(_ statuses: [JobStatus], fallback: String?) -> some View {
        if let status = statuses.first {
            let additional = statuses.dropFirst()
            let showsOnlyProgress = status.workflow == .saveMetadata && status.phase.active
            Button { showsDetails.toggle() } label: {
                HStack(spacing: 6) {
                    if status.phase.active {
                        if let count = status.progress, count.total > 0 {
                            ProgressView(value: Double(count.completed), total: Double(count.total)).frame(width: 58)
                        } else if showsOnlyProgress {
                            ProgressView()
                                .progressViewStyle(.linear)
                                .frame(width: 58)
                                .accessibilityLabel(status.headline)
                        } else {
                            ProgressView().controlSize(.small)
                        }
                    }
                    if !showsOnlyProgress { Text(status.headline).lineLimit(1) }
                    if !showsOnlyProgress, status.phase.active, let label = status.progressLabel {
                        Text(label).monospacedDigit().lineLimit(1)
                    } else if status.phase.showsError,
                              let reason = status.message?.split(whereSeparator: \.isNewline).first {
                        Text(String(reason)).lineLimit(1)
                    }
                    if !additional.isEmpty {
                        Text("+\(additional.count)")
                            .monospacedDigit()
                            .foregroundStyle(additional.contains {
                                $0.phase.showsError || $0.phase == .awaitingResult || $0.phase == .awaitingVerification
                            }
                                             ? Color.orange : Color.secondary)
                            .accessibilityLabel(additional.count == 1 ? "1 more job" : "\(additional.count) more jobs")
                    }
                }
                .foregroundStyle(status.phase.showsError ? Color.orange : Color.secondary)
            }
            .buttonStyle(.plain)
            .help(status.message ?? status.progressLabel ?? status.headline)
            .popover(isPresented: $showsDetails, arrowEdge: .bottom) {
                JobStatusPopover(workspace: workspace)
            }
        } else if let fallback {
            Button(fallback) { workspace.openJobLog(jobID: workspace.currentJobSummary?.id) }
                .buttonStyle(.plain)
                .lineLimit(1)
                .help(fallback)
        }
    }
}

private struct JobStatusPopover: View {
    let workspace: Workspace

    var body: some View {
        let statuses = workspace.displayedJobStatuses
        if statuses.count > 1 {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(statuses) { status in
                        if status.id != statuses.first?.id { Divider() }
                        JobStatusDetails(status: status, workspace: workspace)
                    }
                }
            }
            .frame(width: 338, height: min(CGFloat(statuses.count) * 140, 420))
        } else if let status = statuses.first {
            JobStatusDetails(status: status, workspace: workspace)
                .frame(width: 338)
        }
    }
}

private struct JobStatusDetails: View {
    let status: JobStatus
    let workspace: Workspace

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
                    Button("View Log") { workspace.openJobLog(jobID: status.id) }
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
    case review, autoIngest, locationData, shortcuts

    var height: CGFloat {
        switch self {
        case .review: 530
        case .autoIngest, .locationData: 350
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
                LocationDataSettings(library: workspace.locationPackLibrary) {
                    if let draft = workspace.dialog, draft.purpose == .ingest {
                        workspace.refreshIngestGPSLocations(draft)
                    }
                }
            }
            Tab("Auto Ingest", systemImage: "externaldrive.badge.plus", value: .autoIngest) {
                Form {
                    AutoIngestSettings(
                        rules: workspace.saved.autoIngestRules ?? [], presets: workspace.saved.ingestPresets ?? [],
                        activeRuleID: workspace.activeAutoIngestRuleID,
                        chooseSource: { workspace.prepareAutoIngestRule(from: $0, completion: $1) },
                        save: workspace.saveAutoIngestRule,
                        setEnabled: { workspace.setAutoIngestRuleEnabled($0, enabled: $1) },
                        remove: workspace.removeAutoIngestRule,
                        reenable: { _ = workspace.reenablePausedAutoIngestRule($0) },
                        startManualIngest: workspace.beginIngest,
                        openLog: { workspace.openJobLog(jobID: $0) }
                    )
                    if let status = workspace.autoIngestStatus {
                        Text(status).foregroundStyle(.secondary)
                    }
                }
                .formStyle(.grouped)
                .scrollContentBackground(colorScheme == .dark ? .hidden : .automatic)
            }
            Tab("Keyboard Shortcuts", systemImage: "keyboard", value: .shortcuts) {
                ShortcutSettingsView(library: workspace.shortcutLibrary)
            }
        }
        .frame(width: workspace.settingsPane == .shortcuts ? 720 : 535, height: workspace.settingsPane.height)
    }

    private var reviewSettings: some View {
        Form {
            Section("Review") {
                Toggle("Advance after rating or tagging in Preview", isOn: $workspace.preferences.autoAdvance)
                Toggle("Use paired JPEG for fit previews and thumbnails", isOn: $workspace.preferences.preferPairedJPEG)
                Toggle("Show Details in the Contact Sheet", isOn: $workspace.preferences.showInspector)
            }
            Section("Metadata") {
                LabeledContent("XMP sidecar", value: "Always saved")
                Toggle("Embed in JPEGs", isOn: $workspace.preferences.embedInJPEGs)
                    .accessibilityIdentifier("metadataEmbedJPEG")
                    .help("Applies to paired and standalone JPEGs when saving edits or applying a transfer template.")
                Toggle("Embed in supported RAWs", isOn: $workspace.preferences.embedInRAWs)
                    .accessibilityIdentifier("metadataEmbedRAW")
                    .help("Embedding changes RAW file checksums, including DNG. Support depends on the camera layout.")
            }
            externalEditorSetting
            Section("Preview Zoom") {
                Text("Double-click a detail to view it at 100%. Double-click again to fit the image. Drag to pan while zoomed in.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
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
            } else {
                Picker("Photos to Open", selection: $workspace.externalEditorScope) {
                    ForEach(ExternalEditorScope.allCases) { scope in
                        Text(scope.title).tag(scope)
                    }
                }
                .accessibilityIdentifier("externalEditorScope")
            }
        }
    }
}
