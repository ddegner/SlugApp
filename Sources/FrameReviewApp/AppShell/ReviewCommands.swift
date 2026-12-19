import AppKit
import FrameReviewCore
import SwiftUI

struct ReviewCommands: Commands {
    let workspace: Workspace
    let menuFocus: WindowRouter
    @Environment(\.openWindow) private var openWindow
    @FocusedValue(\.reviewToolbarWindow) private var focusedReviewWindow
    @FocusedValue(\.reviewWindowCommands) private var windowCommands

    private var activeReviewWindow: ReviewWindow? {
        guard let key = menuFocus.keyWindow else { return nil }
        if let focusedReviewWindow { return focusedReviewWindow }
        if key === workspace.previewWindow { return .preview }
        if key === workspace.contactSheetWindow { return .contactSheet }
        return nil
    }

    private var surfaceMode: ReviewMode {
        if activeReviewWindow != .preview { return .grid }
        return workspace.activeTab?.previewMode ?? .preview
    }

    private func historyItem(_ direction: ReviewHistoryDirection) -> some View {
        let window = menuFocus.keyWindow
        let native = window?.firstResponder?.undoManager ?? window?.undoManager
        let ownsReviewHistory = window.map { workspace.usesWorkspaceHistory(direction, in: $0) } == true
        let action = ownsReviewHistory ? workspace.reviewUndoHistory.next(direction) : nil
        let available = ownsReviewHistory ? action != nil && workspace.reviewUndoTask == nil
            : (direction == .undo ? native?.canUndo == true : native?.canRedo == true)
        let title: String
        if ownsReviewHistory {
            title = action.map { "\(direction.name) \($0.name)" } ?? direction.name
        } else {
            title = (direction == .undo ? native?.undoMenuItemTitle : native?.redoMenuItemTitle) ?? direction.name
        }
        return Button(title) {
            guard let current = menuFocus.keyWindow else { return }
            if workspace.handleReviewHistoryShortcut(direction, in: current) { return }
            if let manager = current.firstResponder?.undoManager ?? current.undoManager {
                if direction == .undo, manager.canUndo { manager.undo() }
                else if direction == .redo, manager.canRedo { manager.redo() }
                else { NSSound.beep() }
            }
        }
        .keyboardShortcut("z", modifiers: direction == .undo ? .command : [.command, .shift])
        .disabled(!available)
    }

    var body: some Commands {
        CommandGroup(replacing: .undoRedo) {
            historyItem(.undo)
            historyItem(.redo)
        }
        CommandGroup(replacing: .appInfo) {
            Button("About \(AppMetadata.displayName)", action: AppMetadata.showAboutPanel)
        }
        // These are single-window scenes. macOS can omit the document File
        // menu and all its key equivalents when no WindowGroup owns it.
        CommandMenu("File") {
            item(.openFolder)
            Menu("Open Recent") {
                ForEach(CommandSearch.recentFolders(workspace.recents), id: \.rowID) { result in
                    if case .recent(let folder, let title) = result.choice {
                        Button(title) { workspace.paletteAction(result, surfaceMode: surfaceMode).perform() }
                            .help(folder.path)
                    }
                }
            }
            .disabled(workspace.recents.isEmpty || !available(.openFolder))
            item(.closeFolder)
            Divider()
            item(.recheckFolder)
            item(.reconnectFolder)
            checked(.includeSubfolders)
            item(.favoriteFolder)
            Divider()
            item(.ingest)
            item(.rename)
            item(.copyPhotos)
            item(.exportPhotos)
            item(.exportSecondaryDestination)
            item(.exportThirdDestination)
            item(.exportFourthDestination)
            item(.revealInFinder)
            Divider()
            item(.moveToTrash)
            Divider()
            item(.printPhotos)
        }
        CommandGroup(after: .pasteboard) {
            item(.deselectPhotos)
            item(.findByFilename)
            item(.findCommands)
        }
        CommandGroup(before: .toolbar) {
            checked(.survey)
            item(.surveyOnSecondDisplay)
            Menu("Light Table Layout") {
                checked(.lightTableRows, title: LightTableOrientation.rows.title)
                checked(.lightTableColumns, title: LightTableOrientation.columns.title)
            }
            .disabled(!canUseReviewCommands)
            Divider()
            item(.folderBack)
            item(.folderForward)
            item(.jumpToNewest)
            Divider()
            Menu("Preview Layout") {
                checked(.singlePhoto)
                checked(.compareHorizontally)
                checked(.compareVertically)
            }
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
                checked(.linkZoom)
                item(.pinReference)
            }
            Divider()
            filterMenu
            sortMenu
        }
        CommandGroup(after: .sidebar) {
            item(.toggleFolders, title: ReviewSidePane.folders.actionTitle(visible: isChecked(.toggleFolders)))
            item(.toggleDetails, title: ReviewSidePane.details.actionTitle(visible: isChecked(.toggleDetails)))
            item(.toggleFilmstrip, title: isChecked(.toggleFilmstrip) ? "Hide Filmstrip" : "Show Filmstrip")
            Menu("Filmstrip Position") {
                checked(.filmstripBottom)
                checked(.filmstripLeft)
            }
            .disabled(activeReviewWindow != .preview)
            item(.togglePanels, title: isChecked(.togglePanels) ? "Show Preview Panels" : "Hide Preview Panels")
            item(.resetLayout)
        }
        CommandMenu("Review") {
            item(.previousFrame)
            item(.nextFrame)
            Divider()
            item(.toggleTag)
            item(.removeFromSurvey)
            if let tab = workspace.activeTab, tab.mode == .survey {
                item(.resetLightTable)
            }
            item(.untagAll)
            Menu("Set Rating") {
                ForEach(ShortcutCommand.ratingCommands, id: \.self) { checked($0) }
            }
            Menu("Set Color Label") {
                ForEach(ShortcutCommand.colorCommands, id: \.self) { checked($0) }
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
            item(.importPairedJPEG)
            Divider()
            item(.batchTemplate)
            item(.setCreatorDetails)
            Menu("Embed Saved Metadata") {
                ForEach(ShortcutCommand.embedCommands, id: \.self) { item($0) }
            }
        }
        CommandGroup(replacing: .windowSize) {
            let window = menuFocus.keyWindow
            let reviewWindow = window != nil && (window === workspace.contactSheetWindow || window === workspace.previewWindow)
            let renameUsesMinimizeKey = reviewWindow && workspace.shortcutLibrary.binding(for: .rename) == .windowMinimize
            Button("Minimize") { NSApp?.keyWindow?.performMiniaturize(nil) }
                .keyboardShortcut(renameUsesMinimizeKey ? nil : ShortcutChord.windowMinimize.swiftUIShortcut)
                .disabled(window?.standardWindowButton(.miniaturizeButton)?.isEnabled != true)
            Button("Zoom") { NSApp?.keyWindow?.performZoom(nil) }
                .disabled(window?.standardWindowButton(.zoomButton)?.isEnabled != true)
        }
        CommandGroup(after: .windowArrangement) {
            item(.showContactSheet)
            item(.showPreview)
            item(.showLog)
        }
        CommandGroup(replacing: .help) {
            Button(AppMetadata.helpTitle) { openWindow(id: "frame-review-help") }
            item(.showShortcutHelp)
            item(.printKeyboardShortcuts)
            item(.customizeExportPlugins)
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
        let groups = workspace.sortMenuGroups
        return Menu("Sort By") {
            ForEach(groups.indices, id: \.self) { index in
                if index > 0 { Divider() }
                ForEach(groups[index]) { choice in
                    if let command = choice.command {
                        if choice.isChecked(in: workspace.activeTab) != nil {
                            checked(command)
                        } else {
                            item(command)
                        }
                    } else if let tab = workspace.activeTab, let preset = choice.preset {
                        let action = workspace.customSortAction(preset, in: tab)
                        Toggle(choice.title, isOn: Binding(get: { action.isChecked }, set: { _ in action.perform() }))
                            .disabled(!action.isEnabled || !canUseReviewCommands)
                            .help(action.disabledReason ?? choice.title)
                            .accessibilityHint(action.disabledReason ?? "")
                    }
                }
            }
        }
    }

    private func filterItem(_ command: ShortcutCommand) -> some View {
        return checked(command)
    }

    private var canUseReviewCommands: Bool {
        guard let window = menuFocus.keyWindow else { return false }
        return workspace.permitsReviewCommands(in: window)
    }

    private func isChecked(_ command: ShortcutCommand) -> Bool {
        windowCommands?.presentation[command]?.isChecked == true
    }

    private func commandAction(_ command: ShortcutCommand) -> ReviewCommandAction {
        _ = windowCommands?.presentation[command]
        return workspace.reviewCommandAction(command, surfaceMode: surfaceMode)
    }

    private func available(_ command: ShortcutCommand) -> Bool {
        canUse(command)
            && commandAction(command).isEnabled
    }

    private func invoke(_ command: ShortcutCommand) {
        guard canUse(command) else { return }
        if let event = NSApp?.currentEvent, event.type == .keyDown, event.isARepeat, !command.allowsRepeat { return }
        let action = commandAction(command)
        guard action.isEnabled else { return }
        if NSApp?.currentEvent?.type != .keyDown { workspace.recordCommandChoice(command) }
        action.perform()
    }

    private func canUse(_ command: ShortcutCommand) -> Bool {
        if command.scope == .application || command == .openFolder { return true }
        guard canUseReviewCommands, let window = activeReviewWindow else { return false }
        if NSApp?.keyWindow?.firstResponder is NSTextView,
           let binding = workspace.shortcutLibrary.binding(for: command),
           binding.modifiers.intersection([.command, .control]).isEmpty {
            return false
        }
        if command.usesMetadataEditor && NSApp?.keyWindow?.firstResponder is NSTextView {
            return workspace.reviewShortcutSurfaces.acceptsMetadataTextShortcuts(in: window)
        }
        return true
    }

    private func menuShortcut(_ command: ShortcutCommand) -> KeyboardShortcut? {
        switch command.scope {
        case .application: break
        case .contactSheet: guard activeReviewWindow == .contactSheet else { return nil }
        case .preview: guard activeReviewWindow == .preview else { return nil }
        case .review, .metadata:
            guard activeReviewWindow != nil || command == .openFolder else { return nil }
        }
        guard let chord = workspace.shortcutLibrary.binding(for: command), command.usesNativeShortcut(chord) else {
            return nil
        }
        return chord.swiftUIShortcut
    }

    private func item(_ command: ShortcutCommand, title override: String? = nil) -> some View {
        let action = commandAction(command)
        return Button(override ?? action.title ?? command.title, action: { invoke(command) })
            .keyboardShortcut(menuShortcut(command))
            .help(action.disabledReason ?? command.title)
            .accessibilityHint(action.disabledReason ?? "")
            .disabled(!canUse(command) || !action.isEnabled)
    }

    private func checked(_ command: ShortcutCommand, title: String? = nil) -> some View {
        let action = commandAction(command)
        return Toggle(title ?? command.title, isOn: Binding(get: { action.isChecked }, set: { _ in invoke(command) }))
            .keyboardShortcut(menuShortcut(command))
            .help(action.disabledReason ?? command.title)
            .accessibilityHint(action.disabledReason ?? "")
            .disabled(!canUse(command) || !action.isEnabled)
    }
}

struct FrameReviewHelpView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Choose File → Open Folder to browse a shoot, or File → Ingest to copy a card to a work drive.")
                Text("Use Compare in the Contact Sheet or Preview toolbar to view two frames side by side or stacked.")
                Text("Choose View → Filter Photos to narrow the results. Use Review to tag, rate, or label photos.")
                Text("Edit captions in Details. Save Metadata uses the write destinations selected in Settings.")
                Text("While editing metadata, Escape returns keyboard control to the photo and keeps Details open. Composition, completion menus, and dialogs handle Escape first. Tab and Shift-Tab follow the displayed metadata fields.")
                Text("Pull down at the top of the Contact Sheet to show subfolder icons and Up One Folder.")
                Text("Folders and Favorites share one browser. Select a folder to show its photos. Use Back, Forward, or the path in the status bar to navigate. Removing a sidebar location keeps its photos open.")
                Text("Choose File → Copy Photos to copy the selection to a folder. With photos in focus, E, ⇧E, ⌘E and ⇧⌘E select the first four Export destinations in order in the built-in sets. Press Return to use the highlighted destination. Window → Log shows the job history.")
                Text("Use Help → Keyboard Shortcuts to see the active set, or Settings → Keyboard Shortcuts to change it.")
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}


struct ReviewSortMenuChoice: Identifiable {
    var command: ShortcutCommand? = nil
    var preset: ReviewCustomSortPreset? = nil

    var id: String { command.map { String(describing: $0) } ?? "custom-\(preset?.slot ?? 0)" }
    var title: String { command?.title ?? preset?.name ?? "" }

    @MainActor func isChecked(in tab: ReviewTab?) -> Bool? {
        if let preset { return tab?.sort == .custom && tab?.customSortSlot == preset.slot }
        if command == .reverseSort { return tab?.reverse == true }
        if let sort = command?.sort { return tab?.sort == sort }
        return nil
    }
}

extension Workspace {
    var sortMenuGroups: [[ReviewSortMenuChoice]] {
        [
            ShortcutCommand.sortCommands.map { ReviewSortMenuChoice(command: $0) },
            saved.reviewSortPresets.map { ReviewSortMenuChoice(preset: $0) },
            [.editCustomSorts, .makeArrangement, .reverseSort].map { ReviewSortMenuChoice(command: $0) }
        ].filter { !$0.isEmpty }
    }
}
