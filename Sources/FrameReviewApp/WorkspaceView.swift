import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct WorkspaceView: View {
    @Bindable var workspace: Workspace
    @FocusState private var filenameField: UUID?
    @AppStorage("reviewContactSheetShowsSources") private var showsSources = true
    @State private var isFolderDropTarget = false
    @State private var reordersInspector = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                if showsSources {
                    sidebar
                    Divider()
                }
                if let tab = workspace.activeTab {
                    if tab.canReviewPhotos {
                        reviewArea(tab).id(tab.id)
                        if workspace.preferences.showInspector {
                            Divider()
                            MetadataInspector(workspace: workspace, tab: tab, surfaceMode: .grid,
                                              onReordering: { reordersInspector = $0 })
                                .frame(width: 294)
                                .background(.regularMaterial)
                        }
                    } else {
                        ReviewFolderUnavailableView(workspace: workspace, tab: tab)
                    }
                } else {
                    landing
                }
            }
            if workspace.activeTab?.canReviewPhotos == true || workspace.metadataEmbeddingProgress != nil
                || workspace.runningTransfer || workspace.exports.isWorking || workspace.operationMessage != nil {
                Divider()
                WorkspaceStatusBar(workspace: workspace)
            }
        }
        .background(.background)
        .onDrop(of: reordersInspector ? [] : [.fileURL], isTargeted: $isFolderDropTarget, perform: workspace.receiveFolderDrop)
        .overlay {
            if isFolderDropTarget, !workspace.hasReviewModal, !reordersInspector {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.accentColor, lineWidth: 3)
                    .padding(4)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .onChange(of: workspace.filenameFindRequest) { _, _ in
            filenameField = workspace.activeID
        }
        .toolbar(id: "frame-review.contact-sheet.v1") {
            sourceActions
            ToolbarSpacer(.fixed, placement: .secondaryAction)
            browsingActions
            ToolbarSpacer(.fixed, placement: .secondaryAction)
            reviewActions
            ToolbarSpacer(.fixed, placement: .secondaryAction)
            fileActions
        }
    }

    @ToolbarContentBuilder
    private var sourceActions: some CustomizableToolbarContent {
        let commandsBlocked = workspace.hasReviewModal || workspace.isQuitting
        ToolbarItem(id: "contact-sheet.folders", placement: .secondaryAction) {
            Toggle(isOn: $showsSources) {
                ReviewToolbarLabel("Folders", systemImage: "sidebar.leading")
            }
            .toggleStyle(.button)
            .help(showsSources ? "Hide Folders" : "Show Folders")
            .disabled(commandsBlocked)
        }
        ToolbarItem(id: "contact-sheet.open-folder", placement: .secondaryAction) {
            ReviewToolbarButton("Open Folder", systemImage: "folder", help: "Open Folder (⌘O)", action: workspace.openFolder)
                .disabled(commandsBlocked)
        }
        ToolbarItem(id: "contact-sheet.ingest", placement: .secondaryAction) {
            ReviewToolbarButton("Ingest", systemImage: "sdcard", help: "Ingest (⌘G)", action: workspace.beginIngest)
                .disabled(commandsBlocked || workspace.runningTransfer || workspace.exports.isWorking)
        }
    }

    @ToolbarContentBuilder
    private var browsingActions: some CustomizableToolbarContent {
        let tab = workspace.activeTab
        let commandsBlocked = workspace.hasReviewModal || workspace.isQuitting || tab?.canReviewPhotos != true
        ToolbarItem(id: "contact-sheet.filter", placement: .secondaryAction) {
            ReviewToolbarFilters(workspace: workspace, tab: tab)
                .disabled(commandsBlocked)
        }
        .visibilityPriority(.high)
        ToolbarItem(id: "contact-sheet.sort", placement: .secondaryAction) {
            sortMenu(tab).disabled(commandsBlocked)
        }
        .visibilityPriority(.high)
        ToolbarItem(id: "contact-sheet.find-filename", placement: .secondaryAction) {
            ReviewToolbarButton("Find", systemImage: "magnifyingglass", help: "Find Filename (⌘F)", action: workspace.findFilename)
                .disabled(commandsBlocked)
        }
    }

    @ToolbarContentBuilder
    private var reviewActions: some CustomizableToolbarContent {
        let commandsBlocked = workspace.hasReviewModal || workspace.isQuitting
        ToolbarItem(id: "contact-sheet.preview", placement: .secondaryAction) {
            ReviewToolbarButton("Preview", systemImage: "photo", help: "Open Preview (Space or ⌥⌘2)", action: workspace.openPreview)
                .disabled(commandsBlocked || workspace.focusedCapture == nil)
        }
        ToolbarItem(id: "contact-sheet.compare", placement: .secondaryAction) {
            ReviewToolbarButton("Compare", systemImage: "rectangle.split.2x1", help: "Compare Frames (⌥⌘3)", action: workspace.openComparison)
                .disabled(commandsBlocked || workspace.focusedCapture == nil)
        }
        .defaultCustomization(.hidden)
        ToolbarItem(id: "contact-sheet.tag", placement: .secondaryAction) {
            let tagged = workspace.focusedCapture.flatMap { workspace.saved.marks[$0.id]?.picked } == true
            ReviewToolbarButton(tagged ? "Untag" : "Tag", systemImage: tagged ? "tag.fill" : "tag",
                                help: tagged ? "Untag Frame (T)" : "Tag Frame (T)") {
                workspace.togglePick(surfaceMode: .grid)
            }
            .disabled(commandsBlocked || workspace.focusedCapture == nil)
        }
        .defaultCustomization(.hidden)
        ToolbarItem(id: "contact-sheet.details", placement: .secondaryAction) {
            Toggle(isOn: Binding(
                get: { workspace.preferences.showInspector },
                set: { visible in
                    workspace.preferences.showInspector = visible
                    workspace.savePreferences()
                }
            )) {
                ReviewToolbarLabel("Details", systemImage: "sidebar.trailing")
            }
            .toggleStyle(.button)
            .help(workspace.preferences.showInspector ? "Hide Frame Details" : "Show Frame Details")
            .disabled(commandsBlocked || workspace.activeTab?.canReviewPhotos != true)
        }
    }

    @ToolbarContentBuilder
    private var fileActions: some CustomizableToolbarContent {
        let commandsBlocked = workspace.hasReviewModal || workspace.isQuitting
        ToolbarItem(id: "contact-sheet.rename", placement: .secondaryAction) {
            ReviewToolbarButton("Rename", systemImage: "pencil.and.outline", help: "Rename Selection (⇧⌘M)", action: workspace.beginRename)
                .disabled(commandsBlocked || !workspace.canRename)
        }
        ToolbarItem(id: "contact-sheet.copy-photos", placement: .secondaryAction) {
            ReviewToolbarButton("Copy Photos", systemImage: "document.on.document", help: "Copy the selected photos in view", action: workspace.beginCopyPhotos)
                .disabled(commandsBlocked || !workspace.canHandoff)
        }
        ToolbarItem(id: "contact-sheet.export-photos", placement: .secondaryAction) {
            ReviewToolbarButton("Export Photos", systemImage: "square.and.arrow.up", help: "Export the selected photos in view", action: workspace.beginExport)
                .disabled(!workspace.canBeginExport)
        }
        .defaultCustomization(.hidden)
        ToolbarItem(id: "contact-sheet.external-editor", placement: .secondaryAction) {
            ReviewToolbarButton("Open in Editor", systemImage: "arrow.up.right.square", help: "Open in Editor (⌘E)", action: workspace.openInEditor)
                .disabled(!workspace.canOpenInEditor)
        }
        .defaultCustomization(.hidden)
        ToolbarItem(id: "contact-sheet.transfer-history", placement: .secondaryAction) {
            ReviewToolbarButton("History", systemImage: "clock.arrow.circlepath", help: "Transfer History (⌘J)", action: workspace.showHistory)
                .disabled(commandsBlocked)
        }
        .defaultCustomization(.hidden)
    }

    private var sidebar: some View {
        FolderSidebarView(workspace: workspace)
    }

    private var landing: some View {
        ContentUnavailableView {
            Label("Drop a photo folder here", systemImage: "folder")
        } actions: {
            if !showsSources {
                Button("Open Folder…", action: workspace.openFolder)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func reviewArea(_ tab: ReviewTab) -> some View {
        VStack(spacing: 0) {
            if tab.showsFilenameFind {
                filenameFind(tab)
                    .frame(maxWidth: 250)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.bar)
                Divider()
            }
            if tab.visible.isEmpty {
                if tab.isLoading || tab.metadataLoading {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text(tab.isLoading ? "Reading folder…" : "Reading ratings and labels…")
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ContentUnavailableView(
                        tab.captures.isEmpty ? "No supported photos" : "No frames match",
                        systemImage: "photo.on.rectangle.angled",
                        description: Text(tab.captures.isEmpty ? "Choose a folder containing images." : "Change or clear the filters to see more frames.")
                    )
                }
            } else {
                ReviewGrid(
                    workspace: workspace, tab: tab, lease: tab.lease, filmstrip: false, surfaceMode: .grid, layout: tab.layoutGeneration,
                    selected: tab.selection, focus: tab.focus, marks: workspace.saved.marks, ratings: workspace.ratings,
                    labels: workspace.portableLabels,
                    thumbnailSize: workspace.preferences.thumbnailSize, preferPairedJPEG: workspace.preferences.preferPairedJPEG
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: workspace.preferences.thumbnailSize) { _, _ in workspace.savePreferences() }
        .onChange(of: tab.showsFilenameFind) { _, showing in
            guard showing else {
                if filenameField == tab.id { filenameField = nil }
                return
            }
            DispatchQueue.main.async {
                guard workspace.activeID == tab.id, tab.showsFilenameFind else { return }
                filenameField = tab.id
            }
        }
    }

    private func sortMenu(_ tab: ReviewTab?) -> some View {
        Menu {
            if let tab { sortChoices(tab) }
        } label: {
            ReviewToolbarLabel("Sort", systemImage: "arrow.up.arrow.down")
        }
        .help(tab.map { $0.reverse ? "\($0.sort.rawValue), reversed" : $0.sort.rawValue } ?? "Sort photos")
    }

    @ViewBuilder
    private func sortChoices(_ tab: ReviewTab) -> some View {
        Picker("Sort By", selection: workspace.reviewSetting(\.sort, in: tab)) {
            ForEach(ReviewSort.allCases) { Text($0.rawValue).tag($0) }
        }
        .pickerStyle(.inline)
        Divider()
        Toggle("Reverse Order", isOn: workspace.reviewSetting(\.reverse, in: tab))
    }

    private func filenameFind(_ tab: ReviewTab) -> some View {
        HStack(spacing: 8) {
            TextField("Filter by filename", text: Binding(
                get: { tab.filenameQuery },
                set: { workspace.setFilenameQuery($0, in: tab) }
            ))
            .textFieldStyle(.roundedBorder)
            .accessibilityIdentifier("filenameFilter")
            .focused($filenameField, equals: tab.id)
            .onExitCommand { closeFilenameFind(tab) }

            Button("Clear Filename Filter", systemImage: "xmark.circle.fill") {
                workspace.setFilenameQuery("", in: tab)
                filenameField = tab.id
            }
            .disabled(tab.filenameQuery.isEmpty)

            Button("Close Filename Find", systemImage: "xmark") { closeFilenameFind(tab) }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
    }

    private func closeFilenameFind(_ tab: ReviewTab) {
        filenameField = nil
        tab.showsFilenameFind = false
        workspace.setFilenameQuery("", in: tab)
        DispatchQueue.main.async {
            guard workspace.activeID == tab.id, !tab.showsFilenameFind,
                  let window = NSApp.keyWindow, !(window.firstResponder is NSTextView),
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

    var body: some View {
        HStack(spacing: 12) {
            if let tab = workspace.activeTab, tab.canReviewPhotos {
                ReviewFolderPath(url: tab.lease.url)
            } else {
                Spacer(minLength: 0)
            }
            HStack(spacing: 12) {
                if let tab = workspace.activeTab, tab.canReviewPhotos {
                    ReviewFilterProgress(tab: tab)
                    if !tab.canWrite {
                        Label("Browse only", systemImage: "lock")
                            .fixedSize()
                    }
                }
                WorkspaceOperationStatus(workspace: workspace)
                    .lineLimit(1)
                if let tab = workspace.activeTab, tab.canReviewPhotos {
                    thumbnailSizeControl
                    ReviewFooterCount(
                        number: tab.visible.count, total: tab.captures.count,
                        label: "Photos in View",
                        explanation: "\(tab.visible.count) of \(tab.captures.count) photos in view"
                    )
                    ReviewFooterSelection(tab: tab)
                }
            }
            .layoutPriority(1)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 13)
        .frame(height: 29)
        .background(.bar)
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

struct ReviewFolderPath: View {
    let url: URL

    var body: some View {
        let path = url.path
        Text(verbatim: path)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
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

    var body: some View {
        Text("\(number) / \(total)")
            .font(.caption)
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityLabel(label)
            .accessibilityValue(explanation)
            .help(explanation)
    }
}

struct ReviewFooterSelection: View {
    let tab: ReviewTab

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
            .foregroundStyle(.secondary)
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
    @Environment(\.reviewToolbarSize) private var size

    var body: some View {
        HStack(spacing: 5) {
            scopeMenu
            ratingMenu
            colorMenu
            if let tab, !tab.filenameQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button(action: workspace.findFilename) {
                    Label(tab.filenameQuery, systemImage: "magnifyingglass")
                        .labelStyle(.titleAndIcon)
                        .lineLimit(1)
                        .frame(maxWidth: 82)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Filename Filter")
                .accessibilityValue(tab.filenameQuery)
                .help("Filename filter (\(tab.filenameQuery))")
            }
            Button {
                if let tab { workspace.clearReviewFilters(in: tab) }
            } label: {
                Image(systemName: "xmark.circle")
            }
            .buttonStyle(.borderless)
            .disabled(tab?.filterSummary == nil)
            .accessibilityLabel("Clear Filters")
            .help(tab?.filterSummary.map { "Clear Filters (\($0))" } ?? "Clear Filters")
        }
        .controlSize(.small)
        .font(.caption)
        .fixedSize(horizontal: true, vertical: false)
    }

    private var scopeMenu: some View {
        let scope = tab?.scope ?? .all
        return Menu {
            if let tab {
                Picker("Show", selection: workspace.reviewSetting(\.scope, in: tab)) {
                    ForEach(ReviewScope.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.inline)
            }
        } label: {
            filterLabel(scope == .all ? "All" : scope.title,
                        symbol: scope == .all ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill")
                .foregroundStyle(scope == .all ? Color.primary : Color.accentColor)
        }
        .menuStyle(.borderlessButton)
        .accessibilityLabel("View Scope Filter")
        .accessibilityValue(scope.title)
        .help("Show \(scope.title.lowercased()) (F1–F4)")
    }

    private var ratingMenu: some View {
        let rating = tab?.minimumRating ?? 0
        let title = rating == 0 ? "Any rating" : "\(rating) stars and up"
        return Menu {
            if let tab {
                Picker("Rating", selection: workspace.reviewSetting(\.minimumRating, in: tab)) {
                    Text("Any rating").tag(0)
                    ForEach(1...5, id: \.self) { Text("\($0)★ and up").tag($0) }
                }
                .pickerStyle(.inline)
            }
        } label: {
            filterLabel(rating > 0 ? "\(rating)+" : nil, symbol: rating > 0 ? "star.fill" : "star")
                .foregroundStyle(rating > 0 ? Color.accentColor : Color.primary)
        }
        .menuStyle(.borderlessButton)
        .accessibilityLabel("Rating Filter")
        .accessibilityValue(title)
        .help("Rating filter (\(title)). ⇧⌘F1–F5")
    }

    private var colorMenu: some View {
        let label = tab?.label
        let title = label?.title ?? "All labels"
        return Menu {
            if let tab {
                Picker("Color Class", selection: workspace.reviewSetting(\.label, in: tab)) {
                    Text("All labels").tag(Optional<LocalLabel>.none)
                    ForEach(LocalLabel.allCases) { option in
                        Label {
                            Text(option.title)
                        } icon: {
                            if let color = option.swatchColor {
                                Image(systemName: "circle.fill").foregroundStyle(Color(nsColor: color))
                            } else {
                                Image(systemName: "circle.slash")
                            }
                        }
                        .tag(Optional(option))
                    }
                }
                .pickerStyle(.inline)
            }
        } label: {
            if let color = label?.swatchColor {
                Circle()
                    .fill(Color(nsColor: color))
                    .overlay { Circle().strokeBorder(Color.primary.opacity(0.25), lineWidth: 1) }
                    .frame(width: size.symbolSize, height: size.symbolSize)
            } else {
                filterLabel(nil, symbol: label == .some(.none) ? "circle.slash" : "paintpalette")
                    .foregroundStyle(label != nil ? Color.accentColor : Color.primary)
            }
        }
        .menuStyle(.borderlessButton)
        .accessibilityLabel("Color Class Filter")
        .accessibilityValue(title)
        .help("Color class filter (\(title)). ⌃⌘F1–F9")
    }

    private func filterLabel(_ title: String?, symbol: String) -> some View {
        HStack(spacing: 3) {
            Image(systemName: symbol)
                .font(.system(size: size.symbolSize))
            if let title {
                Text(title).fontWeight(.medium)
            }
        }
    }
}

private extension Workspace {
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
        if tab.metadataLoading {
            ProgressView().controlSize(.small)
                .accessibilityLabel("Reading ratings and labels")
                .help("Reading ratings and labels…")
        }
    }
}

struct WorkspaceOperationStatus: View {
    let workspace: Workspace

    var body: some View {
        HStack(spacing: 6) {
            if let embedding = workspace.metadataEmbeddingProgress {
                ProgressView(value: Double(embedding.processed), total: Double(embedding.total))
                    .frame(width: 58)
                Text("Embedding \(embedding.format.rawValue) metadata \(embedding.processed)/\(embedding.total)")
                    .monospacedDigit()
                    .lineLimit(1)
            } else if let export = workspace.exports.activity {
                Button { workspace.presentExportWindow?() } label: {
                    HStack(spacing: 6) {
                        switch export {
                        case let .preparing(_, completed, total):
                            ProgressView(value: Double(completed), total: Double(total)).frame(width: 58)
                            Text("Preparing export \(completed)/\(total)").monospacedDigit()
                        case .checkingRetry:
                            ProgressView().controlSize(.small)
                            Text("Checking export…")
                        case let .sending(_, stopRequested):
                            ProgressView().controlSize(.small)
                            Text(stopRequested ? "Export stop requested" : "Exporting…")
                        }
                    }
                }
                .buttonStyle(.plain)
            } else if workspace.runningTransfer {
                Button(action: workspace.showCurrentTransfer) {
                    HStack(spacing: 6) {
                        if let progress = workspace.liveTransferProgress {
                            ProgressView(value: Double(progress.completedCount), total: Double(max(1, progress.totalCount)))
                                .frame(width: 58)
                            if progress.backup.total > 0 {
                                Text("Primary \(progress.primary.completed)/\(progress.primary.total) · Backup \(progress.backup.completed)/\(progress.backup.total)")
                            } else {
                                Text("\(progress.completedCount)/\(progress.totalCount) verified")
                            }
                            if progress.failedCount > 0 {
                                Text("\(progress.failedCount) failed").foregroundStyle(.orange)
                            }
                        } else {
                            Text("Preparing transfer…")
                        }
                    }
                }
                .buttonStyle(.plain)
            } else if let message = workspace.operationMessage {
                if workspace.currentJob?.isPhotoCopy == true {
                    Text(message).lineLimit(1).help(message)
                } else {
                    Button(message, action: workspace.showHistory)
                        .buttonStyle(.plain)
                        .lineLimit(1)
                        .help(message)
                }
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }
}

struct SettingsView: View {
    @Bindable var workspace: Workspace

    var body: some View {
        TabView {
            Tab("Review", systemImage: "photo.on.rectangle") {
                reviewSettings
            }
            Tab("Auto Ingest", systemImage: "externaldrive.badge.plus") {
                Form {
                    AutoIngestSettings(
                        rules: workspace.saved.autoIngestRules ?? [], presets: workspace.saved.ingestPresets ?? [],
                        chooseSource: { workspace.prepareAutoIngestRule(from: $0, completion: $1) },
                        save: workspace.saveAutoIngestRule,
                        setEnabled: { workspace.setAutoIngestRuleEnabled($0, enabled: $1) },
                        remove: workspace.removeAutoIngestRule
                    )
                    if let status = workspace.autoIngestStatus {
                        Text(status).foregroundStyle(.secondary)
                    }
                }
                .formStyle(.grouped)
            }
        }
        .frame(width: 535, height: 350)
    }

    private var reviewSettings: some View {
        Form {
            Section("Review") {
                Toggle("Advance after rating or tagging in Preview", isOn: $workspace.preferences.autoAdvance)
                Toggle("Use paired JPEG for fit previews and thumbnails", isOn: $workspace.preferences.preferPairedJPEG)
                Toggle("Show the metadata inspector", isOn: $workspace.preferences.showInspector)
            }
            externalEditorSetting
            Section("Preview Zoom") {
                Text("Double-click a detail to view it at 100%. Double-click again to fit the image. Drag to pan while zoomed in.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
        .onChange(of: workspace.preferences) { _, _ in workspace.savePreferences() }
    }

    private var externalEditorSetting: some View {
        let editor = workspace.externalEditor
        return LabeledContent {
            HStack(spacing: 10) {
                if let editor {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(verbatim: editor.displayName).lineLimit(1).truncationMode(.middle)
                        if editor.availableURL == nil {
                            Text("Unavailable").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .help(editor.url.path)
                } else {
                    Text("None").foregroundStyle(.secondary)
                }
                Button(editor == nil ? "Choose…" : "Change…", action: workspace.chooseExternalEditor)
                    .fixedSize()
                    .accessibilityLabel(editor == nil ? "Choose External Editor" : "Change External Editor")
                    .disabled(!workspace.canChooseExternalEditor)
            }
        } label: {
            Label("External Editor", systemImage: "arrow.up.right.square")
        }
    }
}
