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
    @State private var commandContext = ReviewWindowCommandContext()

    init(workspace: Workspace) {
        self.workspace = workspace
        _showsSources = AppStorage(wrappedValue: true, "reviewContactSheetShowsSources", store: workspace.defaults)
        paneSizes = ReviewPaneSizes(window: .contactSheet, defaults: workspace.defaults)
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
            applyDetailsVisible(false)
        }) { return }
        applyDetailsVisible(visible)
    }

    private func applyDetailsVisible(_ visible: Bool) {
        if !visible { workspace.prepareFocusForHiding([.details], in: .contactSheet) }
        workspace.preferences.showInspector = visible
        workspace.savePreferences()
    }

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
                onHidePanes: relinquishFocusIfOwned(whenHiding:previousFrames:),
                sizeChanged: { pane, extent in paneSizes[pane] = extent }
            )
            .equatable()
            .overlay(alignment: .top) { ReviewToolbarShadow() }
            WorkspaceStatusBar(workspace: workspace)
        }
        .foregroundStyle(ReviewTheme.text(in: colorScheme))
        .background(ReviewTheme.background(ReviewTheme.canvas, in: colorScheme, light: .background))
        .background {
            ReviewWindowKeyMonitor(workspace: workspace, role: .contactSheet)
                .allowsHitTesting(false).accessibilityHidden(true)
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

    private func relinquishFocusIfOwned(
        whenHiding hidden: Set<ReviewResizablePane>,
        previousFrames: [ReviewResizablePane: CGRect]
    ) {
        guard !hidden.isEmpty, let window = workspace.contactSheetWindow else { return }
        let owner = workspace.focusCoordinator(for: .contactSheet).actualTarget(in: window)
        let mustMove: Bool = switch owner {
        case .folders: hidden.contains(.folders)
        case .metadata: hidden.contains(.details)
        default: false
        }
        guard mustMove else { return }
        window.makeFirstResponder(nil)
        workspace.focusPhoto(in: .contactSheet)
    }

    private func resetLayout() {
        let apply: @MainActor () -> Void = {
            showsSources = true
            applyDetailsVisible(false)
            paneSizes[.folders] = ReviewResizablePane.folders.defaultSize
            paneSizes[.details] = ReviewResizablePane.details.defaultSize
        }
        if details.wrappedValue, workspace.deferSelectionMetadataDeparture(window: .contactSheet, resume: apply) {
            return
        }
        apply()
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
        reviewToolbarActionItem(.openFolder, in: .contactSheet, workspace: workspace, colorScheme: colorScheme)
            .defaultCustomization(.hidden)
        reviewToolbarActionItem(.ingest, in: .contactSheet, workspace: workspace, colorScheme: colorScheme)
            .defaultCustomization(.hidden)
    }

    @ToolbarContentBuilder
    private var browsingActions: some CustomizableToolbarContent {
        reviewToolbarFilterItems(in: .contactSheet, workspace: workspace, colorScheme: colorScheme)
        ToolbarSpacer(.fixed, placement: .automatic)
        reviewToolbarItem("contact-sheet.sort", in: colorScheme) {
            ReviewToolbarSortMenu(workspace: workspace, window: .contactSheet)
        }
        .visibilityPriority(.high)
    }

    @ToolbarContentBuilder
    private var reviewActions: some CustomizableToolbarContent {
        reviewToolbarItem("contact-sheet.preview", in: colorScheme) {
            ContactSheetPreviewToolbarButton(workspace: workspace)
        }
        .defaultCustomization(.hidden)
        reviewToolbarItem("contact-sheet.compare", in: colorScheme) {
            ReviewComparisonMenu(workspace: workspace, window: .contactSheet)
        }
        .defaultCustomization(.hidden)
        reviewToolbarItem("contact-sheet.tag", in: colorScheme) {
            ContactSheetTagToolbarButton(workspace: workspace)
        }
        .defaultCustomization(.hidden)
    }

    @ToolbarContentBuilder
    private var fileActions: some CustomizableToolbarContent {
        reviewToolbarActionItem(.rename, in: .contactSheet, workspace: workspace, colorScheme: colorScheme)
            .defaultCustomization(.hidden)
        reviewToolbarActionItem(.copyPhotos, in: .contactSheet, workspace: workspace, colorScheme: colorScheme)
            .defaultCustomization(.hidden)
        reviewToolbarActionItem(.exportPhotos, in: .contactSheet, workspace: workspace, colorScheme: colorScheme)
            .defaultCustomization(.hidden)
        reviewToolbarActionItem(.externalEditor, in: .contactSheet, workspace: workspace, colorScheme: colorScheme)
            .defaultCustomization(.hidden)
        reviewToolbarActionItem(.findFilename, in: .contactSheet, workspace: workspace, colorScheme: colorScheme)
            .defaultCustomization(.hidden)
        reviewToolbarActionItem(.findCommands, in: .contactSheet, workspace: workspace, colorScheme: colorScheme)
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
    let onHidePanes: (Set<ReviewResizablePane>, [ReviewResizablePane: CGRect]) -> Void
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
                    .background(ReviewTheme.sidebarBackground(in: colorScheme))
            },
            canvas: {
                centerPane(tab)
                    .foregroundStyle(ReviewTheme.text(in: colorScheme))
                    .reviewPhotoDrop(workspace: workspace, into: workspace.activeTab?.lease.url, opensFolders: true)
            },
            details: { detailsPane },
            onHidePanes: { hidden, previousFrames, _ in
                input.onHidePanes(hidden, previousFrames)
            },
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

    private var detailsPane: some View {
        ReviewDetailsPane {
            if input.presentation.visible.contains(.details), workspace.windowRouter.isPresented(.contactSheet) {
                if workspace.batchEditor.window == .contactSheet {
                    TemplateEditor(workspace: workspace, mode: .grid)
                } else if let tab = workspace.activeTab, tab.canReviewPhotos {
                    MetadataInspector(workspace: workspace, tab: tab, surfaceMode: .grid,
                                      coalescesBackgroundPresentation: input.fastContactInspector)
                }
            }
        }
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
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.bar)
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
            ContactSheetFolderDrawerView(workspace: workspace, tab: tab)
                .frame(height: tab.folderDrawer.isOpen ? ContactSheetFolderShelfStyle.cards.height : 0)
                .clipped()
                .allowsHitTesting(tab.folderDrawer.isOpen)
                .accessibilityHidden(!tab.folderDrawer.isOpen)
        ZStack {
            ReviewGrid(
                workspace: workspace, tab: tab, lease: tab.lease, surfaceMode: .grid, layout: tab.layoutGeneration,
                selected: tab.selection, focus: tab.focus, revealRequest: tab.contactSheetReveal,
                marks: workspace.marksStore.tileRevision,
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
                .disabled(workspace.hasReviewModal || workspace.isQuitting)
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

    private func photoCount(_ tab: ReviewTab) -> some View {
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
        .disabled(workspace.hasReviewModal || workspace.isQuitting)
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
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.reviewToolbarSize) private var size

    // SwiftUI can retain a toolbar item from before the first folder opened.
    // Observe the active folder and availability in the mounted control.
    private var tab: ReviewTab? { workspace.activeTab }

    var body: some View {
        Group {
            switch filter {
            case .tag: scopeButton
            case .stars: ratingStrip
            case .colors: colorStrip
            }
        }
        .padding(.horizontal, 6)
        .controlSize(.small)
        .font(.caption)
        .modifier(ReviewToolbarCapsule())
        .fixedSize(horizontal: true, vertical: false)
        .disabled(workspace.hasReviewModal || workspace.isQuitting || tab?.canReviewPhotos != true)
    }

    private var controlHeight: CGFloat { size.symbolSize + 9 }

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
                let isolation = included && enabled.count == 1 ? "all ratings" : "only this rating"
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
                                 command: command, isolation: isolation))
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
        let swatches = LocalLabel.allCases.filter { $0 != .none } + [.none]
        return HStack(spacing: 0) {
            ForEach(swatches) { label in
                colorButton(label, enabled: enabled)
            }
        }
        .background {
            ReviewFilterCommandClickArea(
                workspace: workspace, tabID: tab?.id, commands: swatches.map(ReviewFilterCommand.label)
            )
            .accessibilityHidden(true)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Color Class Filter")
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
                    if option == .none {
                        noColorPattern.clipShape(Circle()).opacity(included ? 1 : 0.18)
                    }
                }
                .overlay { Circle().strokeBorder(included ? .white : unfilledRing, lineWidth: 1) }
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

    private func filterHelp(_ title: String, command: ReviewFilterCommand, isolation: String) -> String {
        let bindings = ShortcutCommand.filterScopeCommands + ShortcutCommand.filterRatingCommands
            + ShortcutCommand.filterColorCommands
        let help = bindings.first { $0.filter == command }.map { workspace.shortcutHelp(title, for: $0) } ?? title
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
        case .review, .creatorDefaults: 530
        case .metadata: 390
        case .locationData: 590
        case .shortcuts: 520
        }
    }
}

private struct EditorPickerAnchor: NSViewRepresentable {
    let view: NSView
    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ view: NSView, context: Context) {}
}

struct SettingsView: View {
    @Bindable var workspace: Workspace
    @State private var editorPickerAnchor = NSView()
    @Environment(\.colorScheme) private var colorScheme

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
        .frame(width: workspace.settingsPane == .shortcuts || workspace.settingsPane == .creatorDefaults ? 720 : 535,
               height: workspace.settingsPane.height)
    }

    private var reviewSettings: some View {
        Form {
            Section("Review") {
                Toggle("Auto-advance after rating or tagging", isOn: $workspace.preferences.autoAdvance)
                Toggle("Use paired JPEG for fit previews and thumbnails", isOn: $workspace.preferences.preferPairedJPEG)
                Toggle("Show Details in the Contact Sheet", isOn: $workspace.preferences.showInspector)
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

    private var metadataSettings: some View {
        Form {
            Section("Metadata Read Order") {
                Picker("Priority", selection: Binding(
                    get: { workspace.preferences.metadataReadOrder }, set: workspace.setMetadataReadOrder
                )) {
                    ForEach(MetadataReadOrder.allCases, id: \.self) { order in
                        Text(order.title).tag(order)
                    }
                }
                .accessibilityIdentifier("metadataReadOrder")
                Text("Each field comes from the first source that contains it. An explicit clear takes priority over older values.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("Save Metadata To") {
                Toggle("XMP Sidecar", isOn: $workspace.preferences.writeXMPSidecars)
                    .toggleStyle(.checkbox)
                    .disabled(!workspace.preferences.embedInJPEGs && !workspace.preferences.embedInRAWs)
                    .accessibilityIdentifier("metadataWriteXMPSidecar")
                    .help("Save edits to a separate .xmp file alongside each photo.")
                Toggle("RAW", isOn: $workspace.preferences.embedInRAWs)
                    .toggleStyle(.checkbox)
                    .disabled(!workspace.preferences.writeXMPSidecars && !workspace.preferences.embedInJPEGs)
                    .accessibilityIdentifier("metadataEmbedRAW")
                    .help("Save inside supported RAW originals. Embedding changes the RAW file checksum.")
                Toggle("JPEG", isOn: $workspace.preferences.embedInJPEGs)
                    .toggleStyle(.checkbox)
                    .disabled(!workspace.preferences.writeXMPSidecars && !workspace.preferences.embedInRAWs)
                    .accessibilityIdentifier("metadataEmbedJPEG")
                    .help("Save inside standalone JPEGs and JPEGs paired with a RAW.")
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
                        Button(editor == nil ? "Choose…" : "Change…") { workspace.chooseExternalEditor(in: editorPickerAnchor.window) }
                            .background { EditorPickerAnchor(view: editorPickerAnchor).allowsHitTesting(false) }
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
