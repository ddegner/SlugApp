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
            setDetailsVisible(false)
        }) { return }
        if !visible { workspace.prepareFocusForHiding([.details], in: .contactSheet) }
        workspace.preferences.showInspector = visible
        workspace.savePreferences()
    }

    var body: some View {
        let canvasActions: [ShortcutCommand: ReviewCommandAction] = [
            .toggleFolders: ReviewCommandAction(isEnabled: true) { showsSources.toggle() },
            .toggleDetails: ReviewCommandAction(isEnabled: true) { details.wrappedValue.toggle() },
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
        .onDisappear {
            workspace.clearWindowCommands(commandContext, for: .contactSheet)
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
        reviewToolbarActionItem(.openFolder, in: .contactSheet, workspace: workspace, colorScheme: colorScheme)
            .defaultCustomization(.hidden)
        reviewToolbarActionItem(.ingest, in: .contactSheet, workspace: workspace, colorScheme: colorScheme)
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
            ReviewToolbarSortMenu(workspace: workspace, tab: tab, surfaceMode: .grid)
                .disabled(commandsBlocked)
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
        reviewToolbarActionItem(.externalEditor, in: .contactSheet, workspace: workspace, colorScheme: colorScheme)
            .defaultCustomization(.hidden)
        ToolbarSpacer(.fixed, placement: .automatic)
        reviewToolbarActionItem(.findFilename, in: .contactSheet, workspace: workspace, colorScheme: colorScheme)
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
            Label("Drop a photo folder here", systemImage: "folder")
        } actions: {
            if !input.presentation.visible.contains(.folders) {
                Button("Open Folder…", action: workspace.openFolder)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var detailsPane: some View {
        ReviewDetailsPane {
            if input.configuration.details != nil, workspace.windowRouter.isPresented(.contactSheet),
               let tab = workspace.activeTab, tab.canReviewPhotos {
                MetadataInspector(workspace: workspace, tab: tab, surfaceMode: .grid,
                                  coalescesBackgroundPresentation: input.fastContactInspector)
            } else {
                ReviewDetailsPlaceholder()
            }
        }
    }
}

private struct ContactSheetReviewArea: View {
    let workspace: Workspace
    let tab: ReviewTab
    @Binding var filenameFocus: (tabID: UUID, request: UUID)?
    let restoreFocus: (ReviewTab) -> Void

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
                marks: workspace.marksStore.localSnapshot, ratings: workspace.ratings,
                labels: workspace.portableLabels,
                thumbnailSize: workspace.preferences.thumbnailSize, preferPairedJPEG: workspace.preferences.preferPairedJPEG,
                ingestPresentation: tab.ingestGridPresentation
            )
            .id(tab.id)
            if tab.visible.isEmpty && !tab.showsPlannedIngestSlots {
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
        }
        .onChange(of: workspace.preferences.thumbnailSize) { _, _ in workspace.savePreferences() }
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
                FolderBrowserNavigationBar(workspace: workspace, window: .contactSheet)
                if let tab, tab.canReviewPhotos {
                    HStack(spacing: 10) {
                        findCount(findStatus)
                        browseOnly(tab)
                        thumbnailSizeControl
                        photoCounts(tab)
                    }
                    .layoutPriority(1)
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
                if let status = workspace.reviewStatusMessage.text {
                    Text(verbatim: status)
                        .font(.caption)
                        .foregroundStyle(ReviewTheme.secondaryText(in: colorScheme))
                        .lineLimit(1)
                        .help(status)
                        .accessibilityIdentifier("reviewFooterStatusMessage")
                }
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
            if ReviewFooterIssues(workspace: workspace).hasIssue {
                ReviewIssueControl(workspace: workspace) { workspace.presentActivityDetails(in: window) }
            }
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
        let warningColor: Color = colorScheme == .dark ? .yellow : Color(red: 0.52, green: 0.34, blue: 0.02)
        Button(action: showDetails) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(warningColor)
                .frame(width: 28, height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Issues and Log")
        .accessibilityValue("Needs attention")
        .accessibilityIdentifier("reviewFooterLog")
        .help(workspace.shortcutHelp("Issues and Log", for: .showLog))
    }
}

private struct ReviewProgressControl: View {
    let workspace: Workspace
    let showDetails: () -> Void

    var body: some View {
        let statuses = workspace.displayedJobStatuses
        let visible = statuses.filter {
            $0.phase.active && ($0.showsProgressImmediately || workspace.jobActivityClock.visibleIDs.contains($0.id))
        }
        let first = visible.first { $0.workflow == .ingest } ?? visible.first
        Button(action: showDetails) {
            HStack(spacing: 4) {
                ReviewActivityBar(status: first)
                    .frame(width: 48, height: 26)
                if let first, first.workflow == .ingest {
                    Text(first.progressLabel.map { "\(first.headline) · \($0)" } ?? first.headline)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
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
        if let error = workspace.marksStore.entry(for: id).error { return error }
        if workspace.marksStore.entry(for: id).isPending { return "Saving metadata…" }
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
                ReviewPasteboard.copy(lines.joined(separator: "\n"))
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
                if status.phase != .preparing || ![.export, .ingest].contains(status.workflow) {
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
    case review, creatorDefaults, locationData, shortcuts

    var height: CGFloat {
        switch self {
        case .review, .creatorDefaults: 530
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
            Tab("Creator Defaults", systemImage: "person.text.rectangle", value: .creatorDefaults) {
                CreatorDefaultsSettings(workspace: workspace)
            }
            Tab("Keyboard Shortcuts", systemImage: "keyboard", value: .shortcuts) {
                ShortcutSettingsView(library: workspace.shortcutLibrary)
            }
        }
        .frame(width: workspace.settingsPane == .shortcuts || workspace.settingsPane == .creatorDefaults ? 720 : 535,
               height: workspace.settingsPane.height)
        .modifier(ExternalEditorFileImporter(workspace: workspace, owner: .settings))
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
