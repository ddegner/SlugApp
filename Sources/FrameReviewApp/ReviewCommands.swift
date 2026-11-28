import AppKit
import SwiftUI

struct ReviewCommands: Commands {
    let workspace: Workspace
    @Environment(\.openWindow) private var openWindow
    @FocusedValue(\.reviewToolbarWindow) private var focusedReviewWindow
    @FocusedValue(\.reviewSidePanes) private var reviewSidePanes
    @FocusedValue(\.reviewLayoutCommands) private var reviewLayoutCommands
    @FocusedValue(\.previewFilmstrip) private var previewFilmstrip
    @FocusedValue(\.previewFilmstripPosition) private var previewFilmstripPosition

    private var surfaceMode: ReviewMode {
        if focusedReviewWindow != .preview { return .grid }
        return workspace.activeTab?.mode == .compare ? .compare : .preview
    }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            item(.openFolder)
            Menu("Open Recent") {
                let nameCounts = Dictionary(grouping: workspace.recents, by: \.name)
                ForEach(workspace.recents) { folder in
                    let title = (nameCounts[folder.name]?.count ?? 0) > 1 ? folder.path : folder.name
                    Button(title) { workspace.openRecentFolder(folder) }
                        .help(folder.path)
                }
            }
            .disabled(workspace.recents.isEmpty || !available(.openFolder))
            item(.closeFolder)
        }
        CommandGroup(after: .importExport) {
            item(.recheckFolder)
            item(.reconnectFolder)
            checked(.includeSubfolders, selected: workspace.activeTab?.includesSubfolders == true)
            item(.favoriteFolder, title: workspace.activeFolderIsFavorite ? "Remove Folder from Favorites" : "Add Folder to Favorites")
            Divider()
            item(.ingest)
            item(.rename)
            item(.copyPhotos)
            item(.exportPhotos)
            Button("Open Selects in Capture One…", action: workspace.beginCaptureOneCatalog)
                .disabled(!canUseReviewCommands || !workspace.canBeginCaptureOneCatalog)
            item(.openInEditor)
            item(.revealInFinder)
        }
        CommandGroup(after: .pasteboard) {
            item(.deselectPhotos)
            item(.findByFilename)
        }
        CommandGroup(before: .toolbar) {
            Menu("Preview Layout") {
                checked(.singlePhoto, selected: surfaceMode == .preview)
                checked(.compareHorizontally, selected: surfaceMode == .compare && workspace.activeTab?.previewLayout == .horizontal)
                checked(.compareVertically, selected: surfaceMode == .compare && workspace.activeTab?.previewLayout == .vertical)
            }
            .disabled(focusedReviewWindow != .preview)
            Menu("Zoom") {
                item(.zoomIn)
                item(.zoomOut)
                Divider()
                item(.toggleFit)
                item(.zoomToEye)
                item(.fit)
                item(.actualSize)
            }
            if surfaceMode == .compare {
                checked(.linkZoom, selected: workspace.reviewShortcutSurfaces.isChecked(.linkZoom, in: .preview))
            } else {
                item(.linkZoom)
            }
            item(.pinReference)
            Divider()
            filterMenu
            sortMenu
        }
        CommandGroup(after: .sidebar) {
            item(.toggleFolders, title: reviewSidePanes?[.folders].wrappedValue == true ? "Hide Folders" : "Show Folders")
            item(.toggleDetails, title: reviewSidePanes?[.details].wrappedValue == true ? "Hide Details" : "Show Details")
            item(.toggleFilmstrip, title: previewFilmstrip?.wrappedValue == true ? "Hide Filmstrip" : "Show Filmstrip")
            Menu("Filmstrip Position") {
                checked(.filmstripBottom, selected: previewFilmstripPosition?.wrappedValue == .bottom)
                checked(.filmstripLeft, selected: previewFilmstripPosition?.wrappedValue == .left)
            }
            .disabled(focusedReviewWindow != .preview)
            item(.togglePanels, title: reviewLayoutCommands?.panelsAreHidden == true ? "Show Preview Panels" : "Hide Preview Panels")
            item(.resetLayout)
        }
        CommandMenu("Review") {
            item(.previousFrame)
            item(.nextFrame)
            Divider()
            item(.toggleTag)
            item(.tag, title: surfaceMode == .grid ? "Tag Selected in View" : "Tag Frame")
            item(.untag, title: surfaceMode == .grid ? "Untag Selected in View" : "Untag Frame")
            Menu("Set Rating") {
                ForEach(ShortcutCommand.ratingCommands, id: \.self) { item($0) }
            }
            Menu("Set Color Label") {
                ForEach(ShortcutCommand.colorCommands, id: \.self) { item($0) }
            }
        }
        CommandMenu("Metadata") {
            item(.focusCaption)
            item(.saveMetadata)
            item(.saveAndNext)
            item(.saveAndPrevious)
            Divider()
            item(.copyMetadata)
            item(.pasteMetadata)
            Button("Import Metadata from Paired JPEG…") {
                if let focusedReviewWindow { workspace.beginPairedJPEGMetadataImport(in: focusedReviewWindow) }
            }
            .disabled(!canUseReviewCommands || !workspace.canBeginPairedJPEGMetadataImport)
            Divider()
            item(.batchTemplate)
            Menu("Embed Saved Metadata") {
                ForEach(ShortcutCommand.embedCommands, id: \.self) { item($0) }
            }
        }
        CommandGroup(after: .windowArrangement) {
            item(.showContactSheet)
            item(.showPreview)
            item(.showLog)
        }
        CommandGroup(replacing: .help) {
            Button("Frame Review Help") { openWindow(id: "frame-review-help") }
            item(.showShortcutHelp)
        }
    }

    private var filterMenu: some View {
        Menu("Filter Photos") {
            Menu("Show") {
                ForEach(ShortcutCommand.filterScopeCommands, id: \.self) { filterItem($0) }
            }
            Menu("Stars") {
                ForEach(ShortcutCommand.filterRatingCommands, id: \.self) { filterItem($0) }
            }
            Menu("Color Labels") {
                ForEach(ShortcutCommand.filterColorCommands, id: \.self) { filterItem($0) }
            }
            Divider()
            item(.clearFilters)
        }
    }

    private var sortMenu: some View {
        Menu("Sort By") {
            ForEach(ShortcutCommand.sortCommands, id: \.self) { command in
                checked(command, selected: command.sort == workspace.activeTab?.sort)
            }
            Menu("Custom Sorts") {
                if let tab = workspace.activeTab {
                    ForEach(workspace.saved.reviewSortPresets) { preset in
                        Toggle(preset.name, isOn: Binding(
                            get: { tab.sort == .custom && tab.customSortSlot == preset.slot },
                            set: { _ in workspace.selectCustomSort(preset, in: tab) }
                        ))
                    }
                }
            }
            .disabled(workspace.activeTab?.canReviewPhotos != true || !canUseReviewCommands)
            item(.editCustomSorts)
            item(.makeArrangement)
            checked(.reverseSort, selected: workspace.activeTab?.reverse == true)
        }
    }

    private func filterItem(_ command: ShortcutCommand) -> some View {
        let tab = workspace.activeTab
        let included: Bool
        switch command.filter {
        case .scope(let scope): included = tab?.scope == scope
        case .rating(let rating): included = tab?.enabledRatings.contains(rating) == true
        case .label(let label): included = tab?.enabledColors.contains(label) == true
        case .allRatings: included = tab?.hasRatingFilter == false
        case .allColors: included = tab?.hasColorFilter == false
        case nil: included = false
        }
        return checked(command, selected: included)
    }

    private var canUseReviewCommands: Bool {
        guard focusedReviewWindow != nil, let window = NSApp?.keyWindow else { return false }
        return workspace.permitsReviewCommands(in: window)
    }

    private func available(_ command: ShortcutCommand) -> Bool {
        canUse(command)
            && workspace.reviewCommandAction(command, surfaceMode: surfaceMode).isEnabled
    }

    private func invoke(_ command: ShortcutCommand) {
        guard canUse(command) else { return }
        if let event = NSApp?.currentEvent, event.type == .keyDown, event.isARepeat, !command.allowsRepeat { return }
        let action = workspace.reviewCommandAction(command, surfaceMode: surfaceMode)
        if action.isEnabled { action.perform() }
    }

    private func canUse(_ command: ShortcutCommand) -> Bool {
        if command.scope == .application { return true }
        guard canUseReviewCommands, let window = focusedReviewWindow else { return false }
        if command.usesMetadataEditor && NSApp?.keyWindow?.firstResponder is NSTextView {
            return workspace.reviewShortcutSurfaces.acceptsMetadataTextShortcuts(in: window)
        }
        return true
    }

    private func nativeShortcut(_ command: ShortcutCommand) -> KeyboardShortcut? {
        guard let chord = workspace.shortcutLibrary.binding(for: command), command.usesNativeShortcut(chord) else { return nil }
        switch command.scope {
        case .application: break
        case .contactSheet: guard focusedReviewWindow == .contactSheet else { return nil }
        case .preview: guard focusedReviewWindow == .preview else { return nil }
        case .review, .metadata: guard focusedReviewWindow != nil else { return nil }
        }
        return chord.swiftUIShortcut
    }

    private func title(_ command: ShortcutCommand, override: String?) -> String {
        let name = override ?? command.title
        guard let chord = workspace.shortcutLibrary.binding(for: command), nativeShortcut(command) == nil else { return name }
        return name + "  " + chord.displayLabel
    }

    private func item(_ command: ShortcutCommand, title override: String? = nil) -> some View {
        Button(title(command, override: override), action: { invoke(command) })
            .keyboardShortcut(nativeShortcut(command))
            .disabled(!available(command))
    }

    private func checked(_ command: ShortcutCommand, selected: Bool) -> some View {
        Toggle(title(command, override: nil), isOn: Binding(get: { selected }, set: { _ in invoke(command) }))
            .keyboardShortcut(nativeShortcut(command))
            .disabled(!available(command))
    }
}

struct FrameReviewHelpView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Frame Review Help").font(.title2.bold())
                Text("Choose File → Open Folder to browse a shoot, or File → Ingest to copy a card to a work drive.")
                Text("Use Compare in the Contact Sheet or Preview toolbar to view two frames side by side or stacked.")
                Text("Choose View → Filter Photos to narrow the results. Use Review to tag, rate, or label photos.")
                Text("Edit captions in Details. Choose Metadata → Save Metadata to write an XMP sidecar.")
                Text("Choose File → Copy Photos or Export Photos to hand off the selection. Window → Log shows the job history.")
                Text("Use Help → Keyboard Shortcuts to see the active set, or Settings → Keyboard Shortcuts to change it.")
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
