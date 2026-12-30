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
        workspace.reviewMode(for: activeReviewWindow ?? .contactSheet)
    }

    private func historyItem(_ direction: ReviewHistoryDirection) -> some View {
        let window = menuFocus.keyWindow
        let native = window?.firstResponder?.undoManager ?? window?.undoManager
        let ownsReviewHistory = window.map { workspace.usesWorkspaceHistory(direction, in: $0) } == true
        let action = ownsReviewHistory ? workspace.workspaceHistoryAction(direction) : nil
        let available = action?.isEnabled ?? (direction == .undo ? native?.canUndo == true : native?.canRedo == true)
        let title = action?.title ?? (direction == .undo ? native?.undoMenuItemTitle : native?.redoMenuItemTitle) ?? direction.name
        return Button(title) {
            guard let current = menuFocus.keyWindow, window === current, !workspace.isQuitting else { return }
            if let action {
                if workspace.usesWorkspaceHistory(direction, in: current) { action.perform() }
                return
            }
            if workspace.handleReviewHistoryShortcut(direction, in: current) { return }
            if let manager = current.firstResponder?.undoManager ?? current.undoManager {
                if direction == .undo, manager.canUndo { manager.undo() }
                else if direction == .redo, manager.canRedo { manager.redo() }
                else { NSSound.beep() }
            }
        }
        .keyboardShortcut("z", modifiers: direction == .undo ? .command : [.command, .shift])
        .disabled(workspace.isQuitting || !available)
    }

    var body: some Commands {
        CommandGroup(replacing: .undoRedo) {
            historyItem(.undo)
            historyItem(.redo)
        }
        CommandGroup(replacing: .appInfo) {
            Button("About \(AppMetadata.displayName)", action: AppMetadata.showAboutPanel)
            #if SLUG_GITHUB
            item(.checkForUpdates)
            #endif
        }
        // These are single-window scenes. macOS can omit the document File
        // menu and all its key equivalents when no WindowGroup owns it.
        CommandMenu("File") {
            item(.openFolder)
            item(.openSlugServer)
            item(.addServerFolder)
            item(.openParentFolder)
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
            if workspace.serverReview != nil { item(.copyOnServer) }
            item(.duplicatePhotos)
            item(.exportPhotos)
            ForEach(ExportDestinationSlot.allCases, id: \.self) { item($0.command) }
            item(.systemPreview)
            item(.revealInFinder)
            Divider()
            item(.moveToTrash)
            if let server = workspace.serverReview {
                Button("Server Trash…") { server.showTrash() }
                    .disabled(!server.canShowTrash)
            }
            Divider()
            item(.printPhotos)
        }
        CommandGroup(after: .pasteboard) {
            item(.toggleFocusedSelection)
            item(.deselectPhotos)
            item(.findByFilename)
            item(.findCommands)
        }
        CommandGroup(before: .toolbar) {
            checked(.survey)
            item(.surveyOnSecondDisplay)
            Menu(ShortcutCommand.Submenu.layout.rawValue) {
                checked(.lightTableRows, title: LightTableOrientation.rows.title)
                checked(.lightTableColumns, title: LightTableOrientation.columns.title)
            }
            .disabled(!canUseReviewCommands)
            Divider()
            item(.folderBack)
            item(.folderForward)
            item(.jumpToNewest)
            Divider()
            Menu(ShortcutCommand.Submenu.preview.rawValue) {
                checked(.singlePhoto)
                checked(.compareHorizontally)
                checked(.compareVertically)
            }
            Menu(ShortcutCommand.Submenu.zoom.rawValue) {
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
            item(.toggleFolders)
            item(.toggleDetails)
            item(.toggleFilmstrip)
            Menu(ShortcutCommand.Submenu.filmstrip.rawValue) {
                checked(.filmstripBottom)
                checked(.filmstripLeft)
            }
            .disabled(activeReviewWindow != .preview)
            item(.togglePanels)
            item(.resetLayout)
        }
        CommandMenu("Review") {
            item(.previousFrame)
            item(.nextFrame)
            Divider()
            item(.toggleTag)
            item(.removeFromSurvey)
            if surfaceMode == .survey {
                item(.resetLightTable)
            }
            item(.untagAll)
            Menu(ShortcutCommand.Submenu.rating.rawValue) {
                ForEach(ShortcutCommand.ratingCommands, id: \.self) { checked($0) }
            }
            Menu(ShortcutCommand.Submenu.label.rawValue) {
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
            Menu(ShortcutCommand.Submenu.embed.rawValue) {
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
            Divider()
            Link("Privacy Policy", destination: URL(string: "https://ddegner.github.io/slug/privacy/")!)
        }
    }

    private var filterMenu: some View {
        Menu(ShortcutCommand.Submenu.filter.rawValue) {
            Menu(ShortcutCommand.Submenu.filterScope.rawValue) {
                ForEach(ShortcutCommand.filterScopeCommands, id: \.self) { checked($0) }
            }
            Menu(ShortcutCommand.Submenu.stars.rawValue) {
                ForEach(ShortcutCommand.filterRatingCommands, id: \.self) { checked($0) }
            }
            Menu(ShortcutCommand.Submenu.colors.rawValue) {
                ForEach(ShortcutCommand.filterColorCommands, id: \.self) { checked($0) }
            }
            Divider()
            item(.clearFilters)
        }
    }

    private var sortMenu: some View {
        let groups = workspace.sortMenuGroups
        return Menu(ShortcutCommand.Submenu.sort.rawValue) {
            ForEach(groups.indices, id: \.self) { index in
                if index > 0 { Divider() }
                ForEach(groups[index]) { choice in
                    if let command = choice.command {
                        if choice.isToggle {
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

    private var canUseReviewCommands: Bool {
        guard let window = menuFocus.keyWindow else { return false }
        return workspace.permitsReviewCommands(in: window)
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
        if command != .findCommands { workspace.dismissCommandPalette() }
        if NSApp?.currentEvent?.type != .keyDown { workspace.recordCommandChoice(command) }
        action.perform()
    }

    private func canUse(_ command: ShortcutCommand) -> Bool {
        if command.scope == .application || command == .openFolder { return true }
        guard canUseReviewCommands, let window = activeReviewWindow else { return false }
        // Native key equivalents already exclude unmodified typing. A
        // mouse click on the menu is an explicit command in this window.
        if command.usesMetadataEditor && NSApp?.keyWindow?.firstResponder is NSTextView {
            return workspace.reviewShortcutSurfaces.acceptsMetadataTextShortcuts(in: window)
        }
        return true
    }

    private func menuShortcut(_ command: ShortcutCommand) -> KeyboardShortcut? {
        let bindings = workspace.shortcutLibrary.activePreset.bindings
        switch command.shortcutScope(in: bindings) {
        case .application: break
        case .contactSheet: guard activeReviewWindow == .contactSheet else { return nil }
        case .preview: guard activeReviewWindow == .preview else { return nil }
        case .review, .metadata:
            guard activeReviewWindow != nil || command == .openFolder else { return nil }
        }
        guard let chord = bindings[command], command.usesNativeShortcut(chord) else {
            return nil
        }
        return chord.swiftUIShortcut
    }

    private func item(_ command: ShortcutCommand, title override: String? = nil) -> some View {
        let action = commandAction(command)
        let title = override ?? action.title ?? command.title
        return Button(title, action: { invoke(command) })
            .keyboardShortcut(menuShortcut(command))
            .help(action.disabledReason ?? title)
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
    let workspace: Workspace

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Choose File → Open Folder to browse a shoot, or File → Ingest to copy a card to a work drive.")
                Text("Use Compare in the Contact Sheet or Preview toolbar to view two photos side by side or stacked.")
                Text("Choose View → Filter Photos to narrow the results. Use Review to tag, rate, or label photos.")
                Text("Use the arrows to browse thumbnails in Contact Sheet or Light Table. \(workspace.shortcutHelp("Toggle Selection", for: .toggleFocusedSelection)) changes just the current photo. Return inspects it.")
                Text("Return starts a new line in Caption. For batch edits and pasted metadata, choose Apply or \(workspace.shortcutHelp("Save Metadata", for: .saveMetadata)) to write the checked fields.")
                Text("Tab and Shift-Tab move between fields. Escape returns to the photo. Before you leave a batch edit or paste, press Return in the dialog to apply the changes or choose Discard to continue without saving.")
                Text("Pull down at the top of the Contact Sheet to show subfolder icons and Up One Folder.")
                Text("Folders and Favorites share one browser. Select a folder to show its photos. Use Back, Forward, or the path in the status bar to navigate. Removing a sidebar location keeps its photos open.")
                Text("Choose File → Copy Photos to copy the selection to a folder. \(workspace.shortcutHelp("Export", for: .exportPhotos)) opens with no destination selected. Press Return to use the highlighted destination. Window → Log shows the job history.")
                ForEach(ExportDestinationSlot.allCases, id: \.command) { slot in
                    Text(verbatim: workspace.shortcutHelp(slot.command.title, for: slot.command))
                }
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

    var isToggle: Bool { preset != nil || command == .reverseSort || command?.sort != nil }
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
