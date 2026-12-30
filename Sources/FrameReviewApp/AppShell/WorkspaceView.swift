import AppKit
import FrameReviewCore
import SwiftUI
import UniformTypeIdentifiers

extension Workspace {
    var showsContactSheetDetails: Bool {
        get { preferences.showInspector }
        set { setContactSheetDetails(newValue) }
    }

    fileprivate func setContactSheetDetails(_ visible: Bool, afterChange: @escaping @MainActor () -> Void = {}) {
        guard visible != preferences.showInspector else { afterChange(); return }
        let apply: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            if !visible { prepareFocusForHiding([.details], in: .contactSheet) }
            preferences.showInspector = visible
            savePreferences()
            afterChange()
        }
        if !visible, deferSelectionMetadataDeparture(window: .contactSheet, resume: apply) { return }
        apply()
    }
}

struct WorkspaceView: View {
    @Bindable var workspace: Workspace
    @Environment(\.colorScheme) private var colorScheme
    @State private var filenameFocus: (tabID: UUID, request: UUID)?
    @AppStorage("reviewContactSheetShowsSources") private var showsSources = true
    private var paneSizes = ReviewPaneSizes(window: .contactSheet)
    @State private var splitPresentation = ReviewSplitPresentation()
    @State private var commandContext = ReviewWindowCommandContext()

    init(workspace: Workspace) {
        self.workspace = workspace
        _showsSources = AppStorage(wrappedValue: true, "reviewContactSheetShowsSources", store: workspace.defaults)
        paneSizes = ReviewPaneSizes(window: .contactSheet, defaults: workspace.defaults)
    }

    private var details: Binding<Bool> { $workspace.showsContactSheetDetails }

    var body: some View {
        let canvasActions: [ShortcutCommand: ReviewCommandAction] = [
            .toggleFolders: .toggle($showsSources),
            .toggleDetails: .toggle(details),
            .resetLayout: ReviewCommandAction(isEnabled: true, perform: resetLayout),
            .editCustomSorts: ReviewCommandAction(isEnabled: workspace.activeTab?.canReviewPhotos == true) {
                workspace.customSortEditorWindow = .contactSheet
            }
        ]
        let commandRegistration = ReviewWindowCommandRegistration(
            tabID: workspace.activeID, presentation: canvasActions.mapValues(\.presentation)
        )
        VStack(spacing: 0) {
            ContactSheetPaneHost(
                workspace: workspace, tabID: workspace.activeID,
                configuration: .init(folders: showsSources ? paneSizes[.folders] : nil,
                                     details: details.wrappedValue ? paneSizes[.details] : nil),
                presentation: splitPresentation,
                fastContactInspector: Self.fastContactInspector,
                filenameFocusRequest: filenameFocus,
                filenameFocus: $filenameFocus,
                restoreFocus: restoreContactSheetFocus(afterClosingFindIn:),
                sizeChanged: { pane, extent in paneSizes[pane] = extent }
            )
            .equatable()
            WorkspaceStatusBar(workspace: workspace)
        }
        .foregroundStyle(ReviewTheme.text(in: colorScheme))
        .background { ReviewSheetBackground() }
        .background {
            ReviewWindowKeyMonitor(workspace: workspace, role: .contactSheet)
                .allowsHitTesting(false).accessibilityHidden(true)
        }
        .sheet(item: $workspace.serverTrash) { browser in
            ServerTrashSheet(browser: browser)
        }
        .sheet(item: $workspace.serverCopyDraft) { draft in
            ServerCopySheet(draft: draft)
        }
        .sheet(isPresented: $workspace.addingServerFolder) {
            AddServerFolderView(workspace: workspace) { folder in
                showsSources = true
                workspace.addingServerFolder = false
                workspace.openServerFolder(folder)
            }
        }
        .environment(\.reviewDefaults, workspace.defaults)
        .environment(\.reviewFocusCoordinator, workspace.focusCoordinator(for: .contactSheet))
        .focusedSceneValue(\.reviewWindowCommands, commandContext)
        .onChange(of: commandRegistration, initial: true) { _, _ in
            commandContext.update(actions: canvasActions, revealDetails: { details.wrappedValue = true })
            workspace.setWindowCommands(commandContext, for: .contactSheet)
        }
        .onAppear {
            workspace.contactSheetPanes = splitPresentation
        }
        .onDisappear {
            workspace.clearWindowCommands(commandContext, for: .contactSheet)
            if workspace.contactSheetPanes === splitPresentation { workspace.contactSheetPanes = nil }
        }
        .onChange(of: workspace.filenameFindRequest) { _, request in
            guard let tabID = workspace.activeID else { return }
            filenameFocus = (tabID, request)
        }
        .onChange(of: workspace.activeID) { _, tabID in
            if filenameFocus?.tabID != tabID { filenameFocus = nil }
        }
        .navigationTitle(workspace.activeTab?.title ?? "Contact Sheet")
        .toolbar(id: ReviewWindow.contactSheet.toolbarIdentifier) {
            reviewToolbarItem("contact-sheet.folder-name") {
                ReviewToolbarTitle(title: workspace.activeTab?.title ?? "Contact Sheet", label: "Folder Name",
                                   dragTarget: workspace.activeTab.flatMap { $0.isRemote ? nil : .folder($0.lease.url) },
                                   icon: .folder(includesSubfolders: workspace.activeTab?.includesSubfolders == true),
                                   rename: workspace.activeTab.flatMap { tab in
                    tab.canWrite && workspace.reviewCommandAction(.renameFolder, surfaceMode: .grid).isEnabled
                        ? { name in workspace.renameFolderInline(tab, name: name) } : nil
                })
                .fixedSize()
            }
            ToolbarSpacer(.flexible, placement: .automatic)
            browsingActions
            ToolbarSpacer(.flexible, placement: .automatic)
            sourceActions
            fileActions
            reviewActions
            reviewToolbarItem("contact-sheet.details") {
                ReviewSidePaneToggle(workspace: workspace, pane: .details, isOn: details)
                    .disabled(workspace.reviewInteractionBlocked)
            }
            .visibilityPriority(.high)
            .defaultCustomization(.hidden)
        }
        .modifier(ReviewToolbarTheme())
    }

    private func resetLayout() {
        workspace.setContactSheetDetails(false) {
            showsSources = true
            paneSizes[.folders] = ReviewResizablePane.folders.defaultSize
            paneSizes[.details] = ReviewResizablePane.details.defaultSize
        }
    }

    #if FRAME_REVIEW_PROFILE_PREVIEW
    private static let fastContactInspector = ProcessInfo.processInfo.arguments.contains("--fast-contact-inspector")
    #else
    private static let fastContactInspector = true
    #endif

    @ToolbarContentBuilder
    private var sourceActions: some CustomizableToolbarContent {
        let commandsBlocked = workspace.reviewInteractionBlocked
        reviewToolbarItem("contact-sheet.folders") {
            ReviewSidePaneToggle(workspace: workspace, pane: .folders, isOn: $showsSources)
                .disabled(commandsBlocked)
        }
        .visibilityPriority(.high)
        .defaultCustomization(.hidden)
        reviewToolbarActionItem(.openFolder, in: .contactSheet, workspace: workspace)
            .defaultCustomization(.hidden)
        reviewToolbarActionItem(.ingest, in: .contactSheet, workspace: workspace)
            .defaultCustomization(.hidden)
    }

    @ToolbarContentBuilder
    private var browsingActions: some CustomizableToolbarContent {
        reviewToolbarFilterItems(in: .contactSheet, workspace: workspace)
        ToolbarSpacer(.fixed, placement: .automatic)
        reviewToolbarItem("contact-sheet.sort") {
            ReviewToolbarSortMenu(workspace: workspace, window: .contactSheet)
        }
        .visibilityPriority(.high)
    }

    @ToolbarContentBuilder
    private var reviewActions: some CustomizableToolbarContent {
        reviewToolbarItem("contact-sheet.preview") {
            ContactSheetPreviewToolbarButton(workspace: workspace)
        }
        .defaultCustomization(.hidden)
        reviewToolbarItem("contact-sheet.compare") {
            ReviewComparisonMenu(workspace: workspace, window: .contactSheet)
        }
        .defaultCustomization(.hidden)
    }

    @ToolbarContentBuilder
    private var fileActions: some CustomizableToolbarContent {
        reviewToolbarActionItem(.rename, in: .contactSheet, workspace: workspace)
            .defaultCustomization(.hidden)
        reviewToolbarActionItem(.copyPhotos, in: .contactSheet, workspace: workspace)
            .defaultCustomization(.hidden)
        reviewToolbarActionItem(.exportPhotos, in: .contactSheet, workspace: workspace)
            .defaultCustomization(.hidden)
        reviewToolbarActionItem(.findFilename, in: .contactSheet, workspace: workspace)
            .defaultCustomization(.hidden)
        reviewToolbarActionItem(.findCommands, in: .contactSheet, workspace: workspace)
            .visibilityPriority(.high)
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

private struct ContactSheetPaneHost: View, Equatable {
    let workspace: Workspace
    let tabID: UUID?
    let configuration: ReviewSplitConfiguration
    let presentation: ReviewSplitPresentation
    let fastContactInspector: Bool
    let filenameFocusRequest: (tabID: UUID, request: UUID)?
    @Binding var filenameFocus: (tabID: UUID, request: UUID)?
    let restoreFocus: (ReviewTab) -> Void
    let sizeChanged: (ReviewResizablePane, CGFloat) -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.workspace === rhs.workspace && lhs.tabID == rhs.tabID && lhs.configuration == rhs.configuration
            && lhs.presentation === rhs.presentation && lhs.fastContactInspector == rhs.fastContactInspector
            && lhs.filenameFocusRequest?.tabID == rhs.filenameFocusRequest?.tabID
            && lhs.filenameFocusRequest?.request == rhs.filenameFocusRequest?.request
    }

    var body: some View {
        ReviewPhotoDropHost { ContactSheetPaneContents(input: self) }
    }
}

private struct ContactSheetPaneContents: View {
    let input: ContactSheetPaneHost
    @Environment(\.colorScheme) private var colorScheme
    private var workspace: Workspace { input.workspace }

    var body: some View {
        let tab = workspace.activeTab
        return ReviewPanes(
            configuration: input.configuration,
            presentation: input.presentation,
            folders: {
                FolderSidebarView(workspace: workspace)
            },
            canvas: {
                centerPane(tab)
                    .foregroundStyle(ReviewTheme.text(in: colorScheme))
                    .reviewPhotoDrop(workspace: workspace, into: workspace.activeTab?.lease.url, opensFolders: true)
            },
            details: {
                ReviewDetailsPane(workspace: workspace, window: .contactSheet,
                                  coalescesBackgroundPresentation: input.fastContactInspector)
            },
            onHidePanes: { hidden, _, _ in workspace.prepareFocusForHiding(hidden, in: .contactSheet) },
            sizeChanged: input.sizeChanged
        )
        .foregroundStyle(ReviewTheme.text(in: colorScheme))
    }

    @ViewBuilder
    private func centerPane(_ tab: ReviewTab?) -> some View {
        if let tab {
            if tab.canReviewPhotos {
                ContactSheetReviewArea(
                    workspace: workspace, tab: tab, filenameFocus: input.$filenameFocus,
                    restoreFocus: input.restoreFocus
                )
                .id(tab.id)
            } else {
                ReviewFolderUnavailableView(workspace: workspace, tab: tab)
            }
        } else {
            landing
        }
    }

    private var landing: some View {
        ContentUnavailableView {
            Label {
                EmptyView()
            } icon: {
                Image(systemName: "folder")
            }
            .accessibilityHidden(true)
        } actions: {
            if !input.presentation.visible.contains(.folders) {
                Button("Open Folder…", action: workspace.openFolder)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct ContactSheetReviewArea: View {
    let workspace: Workspace
    let tab: ReviewTab
    @Binding var filenameFocus: (tabID: UUID, request: UUID)?
    let restoreFocus: (ReviewTab) -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 0) {
            if tab.showsFilenameFind {
                filenameFind
                    .reviewWindowControl()
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background { ReviewBarBackground() }
                Divider()
            }
            ContactSheetGridHost(workspace: workspace, tab: tab)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: tab.showsFilenameFind) { wasOpen, isOpen in
            guard wasOpen, !isOpen, workspace.activeID == tab.id else { return }
            restoreFocus(tab)
        }
    }

    private var filenameFind: some View {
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

            if let status = tab.filenameFindStatus {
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

            Button("Close Find", systemImage: "xmark") { workspace.closeFilenameFind(in: tab) }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .onExitCommand { workspace.closeFilenameFind(in: tab) }
    }
}

/// Keeps high-churn grid marks, ratings, selection, and focus observations isolated from WorkspaceView.
private struct ContactSheetGridHost: View {
    let workspace: Workspace
    let tab: ReviewTab

    var body: some View {
        VStack(spacing: 0) {
            if tab.folderDrawer.isOpen {
                ContactSheetFolderDrawerView(workspace: workspace, tab: tab)
                    .reviewWindowControl()
                    .frame(height: ContactSheetFolderShelf.height)
                    .clipped()
            }
            ZStack {
                ReviewGrid(
                    workspace: workspace, tab: tab, lease: tab.lease, layout: tab.layoutGeneration,
                    selected: tab.selection, focus: tab.focus, revealRequest: tab.contactSheetReveal,
                    marks: workspace.marksStore.tileRevision,
                    rename: workspace.transferWorkflow.renames,
                    thumbnailSize: workspace.preferences.thumbnailSize, preferPairedJPEG: workspace.preferences.preferPairedJPEG,
                    ingestPresentation: tab.ingestGridPresentation
                )
                .id(tab.id)
                if tab.visible.isEmpty && !tab.showsPlannedIngestSlots {
                    ReviewEmptyState(workspace: workspace, tab: tab, window: .contactSheet)
                }
            }
        }
    }
}

struct ReviewEmptyState: View {
    let workspace: Workspace
    let tab: ReviewTab
    let window: ReviewWindow

    var body: some View {
        if tab.isLoading || tab.metadataLoading {
            Text(tab.isLoading ? "Reading folder…" : "Reading photo marks…")
                .allowsHitTesting(false)
        } else if tab.captures.isEmpty {
            if window == .contactSheet {
                ContentUnavailableView("No supported photos", systemImage: "photo.on.rectangle.angled")
                    .allowsHitTesting(false)
            } else {
                Text("No supported photos")
            }
        } else if tab.filterSummary != nil {
            Button("Clear filter") { workspace.clearReviewFilters(in: tab) }
                .buttonStyle(.link)
                .disabled(workspace.reviewInteractionBlocked)
        }
    }
}

struct ReviewFolderUnavailableView: View {
    let workspace: Workspace
    let tab: ReviewTab

    var body: some View {
        Group {
            if let server = workspace.serverReview, server.tab === tab {
                ServerUnavailableView(server: server)
            } else if tab.isDriveDisconnected {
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
        ReviewFooter(workspace: workspace, window: .contactSheet, height: 32) { item in
            if let tab {
                statusBarItem(item, tab: tab)
                    .font(.caption)
                    .foregroundStyle(ReviewTheme.secondaryText(in: colorScheme))
            }
        }
    }

    @ViewBuilder
    private func statusBarItem(_ item: ReviewStatusBarItem, tab: ReviewTab) -> some View {
        switch item {
        case .thumbnailSize: thumbnailSizeControl
        case .photoCount: photoCount(tab)
        default: EmptyView()
        }
    }

    @ViewBuilder
    private func photoCount(_ tab: ReviewTab) -> some View {
        if let server = workspace.serverReview, server.tab === tab {
            if server.filterRemaining > 0 { Text("Reading metadata · \(server.filterRemaining) left") }
        }
        let arrivals = tab.visibleArrivals
        if tab.mode != .survey, !arrivals.isEmpty {
            let action = workspace.arrivalAction(in: tab, arrivals: arrivals)
            Button("\(arrivals.count) new", action: action.perform)
                .disabled(!action.isEnabled)
                .buttonStyle(.link)
                .accessibilityLabel("Jump to the latest of \(arrivals.count) new photos")
                .help(workspace.shortcutHelp("Jump to the latest new photo in view", for: .jumpToNewest))
        }
        ReviewFooterCount(
            number: tab.visible.count, total: tab.captures.count,
            label: "Photos in View",
            explanation: "\(tab.visible.count) of \(tab.captures.count) photos in view"
        )
    }

    private var thumbnailSizeControl: some View {
        HStack(spacing: 6) {
            Image(systemName: "photo")
                .font(.system(size: 9))
                .accessibilityHidden(true)
            ReviewZoomSlider(
                value: Binding(get: { workspace.preferences.thumbnailSize }, set: workspace.setContactSheetThumbnailSize),
                range: ReviewPreferences.thumbnailSizeRange, step: 1, label: "Thumbnail Size"
            )
            .frame(width: 80)
            .accessibilityLabel("Thumbnail Size")
            Image(systemName: "photo")
                .font(.system(size: 12))
                .accessibilityHidden(true)
        }
        .controlSize(.small)
        .help("Resize Contact Sheet photos")
        .disabled(workspace.reviewInteractionBlocked)
    }
}

struct ReviewZoomSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double?
    let label: LocalizedStringKey
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.isEnabled) private var isEnabled
    @State private var pointerX: CGFloat?
    @State private var isEditing = false

    private var sliderValue: Binding<Double> {
        guard let step else { return $value }
        return Binding(get: { value }, set: { proposed in
            let steps = ((proposed - range.lowerBound) / step).rounded()
            value = min(max(range.lowerBound + steps * step, range.lowerBound), range.upperBound)
        })
    }

    var body: some View {
        Slider(value: sliderValue, in: range) {
            Text(label)
        } onEditingChanged: { isEditing = $0 }
        // Keep the native thumb's drag behavior and draw the track separately.
        .mask(Color.clear)
        .background {
            Slider(value: .constant(value), in: range) { EmptyView() }
                .sliderThumbVisibility(.hidden)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .labelsHidden()
        .controlSize(.small)
        .tint(ReviewTheme.zoomTint(in: colorScheme))
        .onContinuousHover { phase in
            switch phase {
            case .active(let location): pointerX = location.x
            case .ended: pointerX = nil
            }
        }
        .overlay {
            GeometryReader { geometry in
                let width = geometry.size.width
                // Match the center travel of the small native thumb.
                let inset = min(9, width / 2)
                let fraction = (value - range.lowerBound) / (range.upperBound - range.lowerBound)
                let x = inset + (width - 2 * inset) * CGFloat(min(max(fraction, 0), 1))
                let pointerTargetX = layoutDirection == .rightToLeft ? width - x : x
                let isHovered = pointerX.map { abs($0 - pointerTargetX) <= 8 } ?? false
                let thumbColor = isEnabled && (isHovered || isEditing)
                    ? ReviewTheme.text(in: colorScheme, selected: true)
                    : Color(white: colorScheme == .dark ? 0.60 : 0.46)
                Capsule()
                    .fill(thumbColor)
                    .frame(width: 10, height: 18)
                    .opacity(isEnabled ? 1 : 0.45)
                    .position(x: x, y: geometry.size.height / 2)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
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

struct ReviewToolbarFilterControl: View {
    let filter: ReviewToolbarFilter
    let workspace: Workspace
    var inStatusBar = false
    @State private var expanded = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.reviewToolbarSize) private var size

    // SwiftUI can retain a toolbar item from before the first folder opened.
    // Observe the active folder and availability in the mounted control.
    private var tab: ReviewTab? { workspace.activeTab }
    private var unavailable: Bool { workspace.reviewInteractionBlocked || tab?.canReviewPhotos != true }

    var body: some View {
        if inStatusBar {
            // Keep warnings and the Log reachable even when every group is enabled.
            ViewThatFits(in: .horizontal) {
                controls
                Button(filter.title, systemImage: compactSymbol) { expanded = true }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help(filter.title)
                    .disabled(unavailable)
                    .popover(isPresented: $expanded) { controls.padding(10) }
            }
        } else {
            controls.padding(.horizontal, 6).modifier(ReviewToolbarCapsule())
        }
    }

    private var compactSymbol: String {
        switch filter {
        case .tag: "tag"
        case .stars: "star"
        case .colors: "paintpalette"
        }
    }

    private var controls: some View {
        Group {
            switch filter {
            case .tag: tagFilters
            case .stars: ratingStrip
            case .colors: colorStrip
            }
        }
        .controlSize(.small)
        .font(.caption)
        .fixedSize(horizontal: true, vertical: false)
        .disabled(unavailable)
    }

    private func clickArea(_ commands: [ReviewFilterCommand]) -> some View {
        ReviewFilterCommandClickArea(workspace: workspace, tabID: tab?.id, commands: commands, inStatusBar: inStatusBar)
            .accessibilityHidden(true)
    }

    private var controlHeight: CGFloat { size.symbolSize + 9 }

    private var tagFilters: some View {
        HStack(spacing: 0) {
            tagFilter(.picks, symbol: "tag")
            tagFilter(.untagged, symbol: "tag.slash")
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(filter.title)
    }

    private func tagFilter(_ scope: ReviewScope, symbol: String) -> some View {
        let active = tab?.scope == scope
        let next = active ? ReviewScope.all : scope
        let command = ReviewFilterCommand.scope(next)
        let title = next == .all ? "Show all photos" : "Show \(next.title.lowercased()) photos"
        return Button {
            apply(command)
        } label: {
            Image(systemName: active ? "\(symbol).fill" : symbol)
                .font(.system(size: size.symbolSize, weight: .medium))
                .frame(width: size.symbolSize + 8, height: controlHeight)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Show \(scope.title)")
        .accessibilityValue(active ? "On" : "Off")
        .accessibilityAddTraits(active ? .isSelected : [])
        .help(filterHelp(title, command: command))
    }

    private var ratingStrip: some View {
        let stars = 0...5
        let enabled = tab?.enabledRatings ?? ReviewTab.allRatings
        return HStack(spacing: 0) {
            ForEach(stars, id: \.self) { rating in
                let included = enabled.contains(rating)
                let command = ReviewFilterCommand.rating(rating)
                let isolation = included && enabled.count == 1 ? "all ratings" : "only this rating"
                Button {
                    apply(command)
                } label: {
                    Group {
                        if rating == 0 { Image(systemName: included ? "0.circle.fill" : "0.circle") }
                        else { Image(systemName: included ? "star.fill" : "star") }
                    }
                    .font(.system(size: size.symbolSize - 1, weight: .medium))
                    .frame(width: size.symbolSize + 2, height: controlHeight)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel(command.title)
                .accessibilityValue(included ? "On" : "Off")
                .accessibilityAddTraits(included ? .isSelected : [])
                .help(filterHelp("\(included ? "Hide" : "Show") \(rating)-star photos",
                                 command: command, isolation: isolation))
            }
        }
        .background { clickArea(stars.map(ReviewFilterCommand.rating)) }
        .buttonStyle(.plain)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(filter.title)
        .accessibilityValue(tab?.ratingFilterSummary ?? ReviewFilterCommand.allRatings.title)
    }

    private var colorStrip: some View {
        let enabled = tab?.enabledColors ?? ReviewTab.allColors
        let swatches = LocalLabel.allCases.filter { $0 != .none } + [.none]
        return HStack(spacing: 0) {
            ForEach(swatches) { label in
                colorButton(label, enabled: enabled)
            }
        }
        .background { clickArea(swatches.map(ReviewFilterCommand.label)) }
        .buttonStyle(.plain)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(filter.title)
        .accessibilityValue(tab?.colorFilterSummary ?? ReviewFilterCommand.allColors.title)
    }

    private func colorButton(_ option: LocalLabel, enabled: Set<LocalLabel>) -> some View {
        let included = enabled.contains(option)
        let command = ReviewFilterCommand.label(option)
        let photos = option == .none ? "photos without a color label" : "\(command.title.lowercased())-labeled photos"
        let only = option == .none ? "only unlabeled photos" : "only this color"
        let isolation = included && enabled.count == 1 ? "all colors" : only
        let diameter = size.symbolSize - 2
        let swatch = option.swatchColor.map { Color(nsColor: $0) } ?? .secondary
        let unfilledRing = option == .trash && colorScheme == .dark ? Color(nsColor: ReviewTheme.zoom) : swatch
        return Button {
            apply(command)
        } label: {
            Circle()
                .fill(included ? swatch : .clear)
                .overlay {
                    if option == .none { noColorPattern.mask { Circle().strokeBorder(lineWidth: included ? diameter / 2 : 2) } }
                }
                .overlay { Circle().strokeBorder(included ? .primary.opacity(0.28) : unfilledRing, lineWidth: 1) }
                .frame(width: diameter, height: diameter)
                .frame(width: size.symbolSize + 1, height: controlHeight)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(command.title)
        .accessibilityValue(included ? "On" : "Off")
        .accessibilityAddTraits(included ? .isSelected : [])
        .help(filterHelp("\(included ? "Hide" : "Show") \(photos)", command: command, isolation: isolation))
    }

    private var noColorPattern: some View {
        Canvas { context, size in
            let side = (size.width / 5).rounded()
            let inset = (size.width - 5 * side) / 2
            var checks = Path()
            for row in 0..<5 {
                for column in 0..<5 where (row + column).isMultiple(of: 2) {
                    checks.addRect(CGRect(x: inset + CGFloat(column) * side, y: inset + CGFloat(row) * side,
                                          width: side, height: side))
                }
            }
            context.fill(checks, with: .color(Color(white: 0.18)))
        }
        .background(Color.white)
    }

    private func filterHelp(_ title: String, command: ReviewFilterCommand, isolation: String? = nil) -> String {
        let bindings = ShortcutCommand.filterScopeCommands + ShortcutCommand.filterRatingCommands
            + ShortcutCommand.filterColorCommands
        let help = bindings.first { $0.filter == command }.map { workspace.shortcutHelp(title, for: $0) } ?? title
        guard let isolation else { return help }
        return "\(help). Drag across to toggle a range. ⌥-click or ⌘-click for \(isolation)."
    }

    private func apply(_ command: ReviewFilterCommand) {
        workspace.filterAction(command, in: tab).perform()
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

enum WorkspaceSettingsPane {
    case review, metadata, creatorDefaults, locationData, shortcuts

    var height: CGFloat {
        switch self {
        #if SLUG_GITHUB
        case .review: 516
        #else
        case .review: 352
        #endif
        case .metadata: 460
        case .locationData: 448
        case .creatorDefaults, .shortcuts: 612
        }
    }
}

struct SettingsView: View {
    @Bindable var workspace: Workspace
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        TabView(selection: $workspace.settingsPane) {
            Tab("Review", systemImage: "photo.on.rectangle", value: WorkspaceSettingsPane.review) {
                reviewSettings
            }
            Tab("Metadata", systemImage: "tag", value: .metadata) {
                metadataSettings
            }
            Tab("Location Data", systemImage: "map", value: .locationData) {
                LocationDataSettings(
                    library: workspace.locationPackLibrary,
                    automaticallyLooksUpLocation: Binding(
                        get: { workspace.preferences.automaticLocationLookupEnabled },
                        set: workspace.setAutomaticLocationLookup
                    )
                ) {
                    if let draft = workspace.ingestDraft {
                        workspace.refreshIngestGPSLocations(draft)
                    }
                }
            }
            Tab("Creator Details", systemImage: "person.text.rectangle", value: .creatorDefaults) {
                CreatorDefaultsSettings(workspace: workspace)
            }
            Tab("Keyboard Shortcuts", systemImage: "keyboard", value: .shortcuts) {
                ShortcutSettingsView(library: workspace.shortcutLibrary)
            }
        }
        .frame(width: 660, height: workspace.settingsPane.height)
        .onExitCommand { dismiss() }
        .background {
            // A toolbar tab can keep focus outside the SwiftUI pane. Let the
            // shortcut recorder and any attached sheet handle their own Escape.
            WindowKeyHandler(isEnabled: workspace.settingsPane != .shortcuts, onKeyDown: { event in
                guard ShortcutChord(event: event) == ShortcutChord(key: "escape"),
                      let window = event.window, (window.firstResponder as? NSTextView)?.hasMarkedText() != true
                else { return false }
                if !event.isARepeat { window.performClose(nil) }
                return true
            })
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    private var reviewSettings: some View {
        SettingsForm {
            Section("Browsing") {
                Toggle(CommandOption.reopenLastFolder.title, isOn: $workspace.preferences.reopensLastFolderOnLaunch)
                    .commandOption(.reopenLastFolder)
                Toggle("Auto-advance after rating or tagging", isOn: $workspace.preferences.autoAdvance)
                    .commandOption(.advance)
                Toggle(CommandOption.jpegPreview.title, isOn: $workspace.preferences.preferPairedJPEG)
                    .commandOption(.jpegPreview)
                Toggle("Show Details in the Contact Sheet", isOn: $workspace.showsContactSheetDetails)
                    .commandOption(.inspector)
                Picker("Light Table Layout", selection: Binding(
                    get: { workspace.preferences.lightTableOrientation },
                    set: workspace.setLightTableOrientation
                )) {
                    ForEach(LightTableOrientation.allCases, id: \.self) { orientation in
                        Text(orientation.title).tag(orientation)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("lightTableLayout")
                .commandOption(.table)
            }
            Section("Ingest") {
                Toggle("Open Ingest when a memory card is connected", isOn: $workspace.preferences.opensIngestForMemoryCards)
                    .commandOption(.card)
            }
            #if SLUG_GITHUB
            GitHubUpdateSettings(updates: workspace.updates)
            #endif
        }
        .onChange(of: workspace.preferences) { _, _ in workspace.savePreferences() }
    }

    private var metadataSettings: some View {
        SettingsForm {
            Section {
                Picker("Priority", selection: Binding(
                    get: { workspace.preferences.metadataReadOrder }, set: workspace.setMetadataReadOrder
                )) {
                    ForEach(MetadataReadOrder.allCases, id: \.self) { order in
                        Text(order.title).tag(order)
                    }
                }
                .accessibilityIdentifier("metadataReadOrder")
                .commandOption(.readOrder)
            } header: {
                Text("Metadata Read Order")
            } footer: {
                Text("Slug shows the first value it finds for each field. A deliberately cleared field stays empty.")
            }
            Section {
                destination(.raw, \.embedInRAWs, .raw, id: "metadataEmbedRAW")
                destination(.developedImage, \.embedInDevelopedImages, .developedImage, id: "metadataEmbedDevelopedImage")
                destination(.sidecar, \.writeXMPSidecars, .xmp, id: "metadataWriteXMPSidecar")
                if let warning = workspace.preferences.metadataWarning {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                            .accessibilityHidden(true)
                        Text(warning.message)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("metadataSettingsWarning")
                        if let order = warning.suggestedOrder {
                            Spacer(minLength: 0)
                            Button("Read saved files first") { workspace.setMetadataReadOrder(order) }
                                .fixedSize()
                                .help(order.title)
                                .accessibilityIdentifier("metadataReadSavedFirst")
                        }
                    }
                }
            } header: {
                Text(CommandOption.saveChangesTo)
            } footer: {
                Text("Slug can write directly to supported \(Self.embeddingFormats) files. Other formats and protected TIFFs need a \(MetadataReadOrder.Source.sidecar.title).")
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onChange(of: workspace.preferences) { _, _ in workspace.savePreferences() }
    }

    private static let embeddingFormats = MetadataEmbeddingFormat.allCases.map(\.rawValue).formatted(.list(type: .and))

    private func destination(_ source: MetadataReadOrder.Source, _ key: WritableKeyPath<ReviewPreferences, Bool>,
                             _ option: CommandOption, id: String) -> some View {
        let extensions = source.fileExtensions.joined(separator: ", ")
        return HStack(alignment: .firstTextBaseline, spacing: 16) {
            Toggle(source.title, isOn: $workspace.preferences[dynamicMember: key])
                .toggleStyle(.checkbox)
                .disabled(!workspace.preferences.canToggleDestination(key))
                .accessibilityIdentifier(id)
                .frame(width: 114, alignment: .leading)
            Text(extensions)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .commandOption(option)
        .help(source.destinationHelp)
    }
}

private extension MetadataReadOrder.Source {
    var destinationHelp: String {
        switch self {
        case .raw:
            "Save inside supported \(title) files. This changes the file’s checksum."
        case .developedImage:
            "Save inside supported \(title) files, including the \(title) file in a pair."
        case .sidecar:
            "Save a separate \(title) for \(Self.raw.title) files and pairs. Keep an existing \(title) in sync for standalone \(Self.developedImage.title) files."
        }
    }
}
