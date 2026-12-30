import AppKit
import FrameReviewCore
import Observation
import SwiftUI

/// Editors opening after dismissal must still have the same targets.
/// An action that already captured its photos must keep them across dismissal.
@MainActor
struct ReviewCommandContext {
    let mode: ReviewMode
    let tabID: UUID?
    let lease: FolderLease?
    let scope: MetadataBatchInput.Scope
    let targets: [PhotoCapture]

    init?(_ command: ShortcutCommand, tab: ReviewTab?, mode: ReviewMode) {
        guard command == .importPairedJPEG || command == .pasteMetadata
            || command == .batchTemplate || command == .focusCaption else { return nil }
        self.mode = mode
        tabID = tab?.id
        lease = tab?.lease
        let scope: MetadataBatchInput.Scope = command == .batchTemplate ? .selection : .editing
        self.scope = scope
        targets = tab.map { scope.photos(in: $0, surface: mode) } ?? []
    }

    func matches(_ tab: ReviewTab?, mode: ReviewMode) -> Bool {
        guard self.mode == mode, tabID == tab?.id, lease === tab?.lease, let tab else { return false }
        return targets == scope.photos(in: tab, surface: mode)
    }
}

struct ReviewCommandState: Equatable {
    let title: String?
    let disabledReason: String?
    let isEnabled: Bool
    let isChecked: Bool
}

@MainActor
struct ReviewCommandAction {
    var title: String?
    var disabledReason: String?
    let isEnabled: Bool
    var isChecked: Bool
    let perform: () -> Void
    var onDisabledKey: (() -> Void)?

    init(isEnabled: Bool, isChecked: Bool = false, reason: String? = nil, perform: @escaping () -> Void) {
        self.isEnabled = isEnabled
        self.isChecked = isChecked
        self.disabledReason = isEnabled ? nil : reason
        self.perform = isEnabled ? perform : {}
    }

    var presentation: ReviewCommandState { .init(title: title, disabledReason: disabledReason, isEnabled: isEnabled, isChecked: isChecked) }

    static func toggle(_ binding: Binding<Bool>, isEnabled: Bool = true) -> Self {
        Self(isEnabled: isEnabled, isChecked: binding.wrappedValue) { binding.wrappedValue.toggle() }
    }

    static let unavailable = Self(isEnabled: false, perform: {})
}

@MainActor @Observable
final class ReviewShortcutSurfaces {
    typealias AdvanceAction = @MainActor (ReviewMode, Int) -> ReviewCommandAction

    // Each window has one metadata editor. Its shortcuts take precedence over the scene's commands.
    private struct Registration {
        let owner: UUID
        let actions: [ShortcutCommand: ReviewCommandAction]
        let acceptsTextEditingShortcuts: Bool
        let advance: AdvanceAction?
    }

    @ObservationIgnored private var registrations: [ReviewWindow: Registration] = [:]
    @ObservationIgnored private var refreshScheduled = false
    private var revision = 0

    func update(window: ReviewWindow, owner: UUID, actions: [ShortcutCommand: ReviewCommandAction],
                acceptsTextEditingShortcuts: Bool, advance: AdvanceAction? = nil) {
        let previous = registrations[window]
        registrations[window] = Registration(
            owner: owner, actions: actions, acceptsTextEditingShortcuts: acceptsTextEditingShortcuts, advance: advance
        )
        if previous?.actions.mapValues(\.presentation) != actions.mapValues(\.presentation)
            || (previous?.advance == nil) != (advance == nil)
            || previous?.acceptsTextEditingShortcuts != acceptsTextEditingShortcuts {
            scheduleRefresh()
        }
    }

    func remove(window: ReviewWindow, owner: UUID) {
        guard registrations[window]?.owner == owner else { return }
        registrations[window] = nil
        scheduleRefresh()
    }

    func action(_ command: ShortcutCommand, in window: ReviewWindow, mode: ReviewMode) -> ReviewCommandAction? {
        _ = revision
        guard let editor = registrations[window] else { return nil }
        if let action = editor.actions[command] { return action }
        switch command {
        case .saveAndNext: return editor.advance?(mode, 1)
        case .saveAndPrevious: return editor.advance?(mode, -1)
        default: return nil
        }
    }

    func acceptsMetadataTextShortcuts(in window: ReviewWindow, owner: UUID? = nil) -> Bool {
        _ = revision
        guard let registration = registrations[window],
              owner == nil || registration.owner == owner
        else { return false }
        return registration.acceptsTextEditingShortcuts
    }

    private func scheduleRefresh() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            refreshScheduled = false
            revision += 1
        }
    }
}

struct ReviewShortcutRegistration: NSViewRepresentable {
    let workspace: Workspace
    let window: ReviewWindow
    let actions: [ShortcutCommand: ReviewCommandAction]
    let acceptsTextEditingShortcuts: Bool
    var advance: ReviewShortcutSurfaces.AdvanceAction? = nil

    func makeNSView(context: Context) -> RegistrationView {
        RegistrationView(workspace: workspace, role: window)
    }

    func updateNSView(_ view: RegistrationView, context: Context) {
        view.actions = actions
        view.acceptsTextEditingShortcuts = acceptsTextEditingShortcuts
        view.advance = advance
        view.registerIfAttached()
    }

    static func dismantleNSView(_ view: RegistrationView, coordinator: ()) {
        view.unregister()
    }

    final class RegistrationView: NSView {
        private weak var workspace: Workspace?
        private let role: ReviewWindow
        private let owner = UUID()
        private var keyMonitor: Any?
        var actions: [ShortcutCommand: ReviewCommandAction] = [:]
        var acceptsTextEditingShortcuts = false
        var advance: ReviewShortcutSurfaces.AdvanceAction?

        init(workspace: Workspace, role: ReviewWindow) {
            self.workspace = workspace
            self.role = role
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { unregister() }
            else { registerIfAttached() }
        }

        func registerIfAttached() {
            guard window != nil else { return }
            workspace?.reviewShortcutSurfaces.update(
                window: role, owner: owner, actions: actions, acceptsTextEditingShortcuts: acceptsTextEditingShortcuts,
                advance: advance
            )
            if keyMonitor == nil {
                keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                    self?.routeMetadataTextShortcut(event) == true ? nil : event
                }
            }
        }

        func unregister() {
            if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
            keyMonitor = nil
            workspace?.reviewShortcutSurfaces.remove(window: role, owner: owner)
        }

        private func routeMetadataTextShortcut(_ event: NSEvent) -> Bool {
            // Escape reaches the native editor first, allowing composition/completion to consume it.
            // The field's onExitCommand forwards an unclaimed cancel command to the focus owner.
            guard event.keyCode != 53, acceptsTextEditingShortcuts, let window, window === NSApp?.keyWindow,
                  (event.window ?? window) === window,
                  let workspace else { return false }
            let ownsMetadataFocus: Bool
            if case .metadata = workspace.focusCoordinator(for: role).actualTarget(in: window) { ownsMetadataFocus = true }
            else { ownsMetadataFocus = false }
            guard window.firstResponder is NSTextView || ownsMetadataFocus else { return false }
            return workspace.handleMetadataEditorShortcut(event, in: window, role: role, owner: owner)
        }
    }
}

extension ShortcutCommand {
    var allowsRepeat: Bool {
        switch self {
        case .previousFrame, .nextFrame, .zoomIn, .zoomOut: true
        default: false
        }
    }

    var requiresPhotoSelection: Bool {
        switch self {
        case .rename, .moveToTrash, .copyToClipboard, .revealInFinder, .systemPreview,
             .copyPhotos, .copyOnServer, .duplicatePhotos, .printPhotos,
             .exportPhotos, .exportPrimaryDestination, .exportSecondaryDestination,
             .exportThirdDestination, .exportFourthDestination,
             .deselectPhotos, .removeFromSurvey:
            true
        default:
            false
        }
    }

    /// Scoped shortcuts stay out of native menu key-equivalent lookup, which can consume even a
    /// disabled item's key. Only these modifier-based commands have a native registration.
    func usesNativeShortcut(_ chord: ShortcutChord) -> Bool {
        guard !chord.modifiers.intersection([.command, .control]).isEmpty else { return false }
        if scope == .application { return true }
        switch self {
        case .findByFilename, .findCommands, .recheckFolder, .rename, .untagAll,
             .copyPhotos, .copyOnServer, .exportPhotos, .printPhotos,
             .exportPrimaryDestination, .exportSecondaryDestination, .exportThirdDestination, .exportFourthDestination,
             .batchTemplate, .toggleFolders, .toggleDetails, .togglePanels, .folderBack, .folderForward:
            return true
        default:
            return false
        }
    }

}

extension ShortcutChord {
    var swiftUIShortcut: KeyboardShortcut? {
        guard let character = keyEquivalent.first else { return nil }
        var flags: EventModifiers = []
        if modifiers.contains(.command) { flags.insert(.command) }
        if modifiers.contains(.option) { flags.insert(.option) }
        if modifiers.contains(.control) { flags.insert(.control) }
        if modifiers.contains(.shift) { flags.insert(.shift) }
        return KeyboardShortcut(KeyEquivalent(character), modifiers: flags, localization: .custom)
    }
}

extension Workspace {
    func shortcutHelp(_ title: String, for command: ShortcutCommand, in scope: ShortcutScope? = nil) -> String {
        let bindings = shortcutLibrary.activePreset.bindings
        guard let chord = bindings[command] else { return title }
        if let scope, !command.shortcutScope(in: bindings).isAvailable(in: scope) { return title }
        return "\(title) (\(chord.displayLabel))"
    }

    func permitsPreviewMark(in surfaceMode: ReviewMode?, for capture: PhotoCapture?) -> Bool {
        let mode = surfaceMode ?? activeReviewMode
        guard let tab = activeTab, let capture, let current = tab.previewFocused,
              tab.isCandidate(current, in: mode), let ready = previewPresentation.readyTarget,
              let window = previewWindow, previewPresentation.window === window else { return false }
        return ready == PreviewMarkTarget(tab: tab, capture: current)
            && ready == PreviewMarkTarget(tab: tab, capture: capture)
    }

    func handleMetadataEditorShortcut(_ event: NSEvent, in window: NSWindow, role: ReviewWindow, owner: UUID) -> Bool {
        #if FRAME_REVIEW_UI_TEST_HOST
        ReviewUITestInputRecorder.record(event)
        #endif
        let owningWindow = role == .contactSheet ? contactSheetWindow : previewWindow
        guard commandPalette?.window != role, window === owningWindow, permitsReviewInteraction(in: window),
              (window.firstResponder as? NSTextView)?.hasMarkedText() != true,
              batchEditor.window != role || batchEditor.tabNavigation.containsResponder(in: window),
              reviewShortcutSurfaces.acceptsMetadataTextShortcuts(in: role, owner: owner),
              let chord = ShortcutChord(event: event)
        else { return false }
        let mode = reviewMode(for: role)
        return routeReviewKey(ReviewKeyEvent(chord: chord, repeating: event.isARepeat),
                              surface: .metadata, mode: mode)
    }

    func paletteAction(_ result: CommandSearch.Result, surfaceMode: ReviewMode) -> ReviewCommandAction {
        switch result.choice {
        case .option(let option): return optionAction(option, in: surfaceMode)
        case .sort(let preset):
            guard let tab = activeTab, saved.reviewSortPresets.contains(preset) else {
                return .init(isEnabled: false, reason: "Open a folder with this sort available.") {}
            }
            return customSortAction(preset, in: tab)
        case .recent(let folder, _):
            guard recents.contains(folder) else { return .unavailable }
            let open = reviewCommandAction(.openFolder, surfaceMode: surfaceMode)
            guard open.isEnabled else { return open }
            return action { self.openRecentFolder(folder) }
        case .destination(let id, _):
            return exportAction(in: surfaceMode, destinationID: id)
        case .instruction, nil:
            return reviewCommandAction(result.command, surfaceMode: surfaceMode)
        }
    }

    func reviewCommandAction(_ command: ShortcutCommand, surfaceMode: ReviewMode) -> ReviewCommandAction {
        var result = resolveReviewCommand(command, surfaceMode: surfaceMode)
        let tab = activeTab
        result.title = result.title ?? command.title
        if let sort = command.sort { result.isChecked = tab?.sort == sort }
        switch command {
        case .includeSubfolders: result.isChecked = tab?.includesSubfolders == true
        case .favoriteFolder: result.title = activeFolderIsFavorite ? "Remove Folder from Favorites" : "Add Folder to Favorites"
        case .singlePhoto: result.isChecked = surfaceMode == .preview
        case .reverseSort: result.isChecked = tab?.reverse == true
        case .lightTableRows: result.isChecked = preferences.lightTableOrientation == .rows
        case .lightTableColumns: result.isChecked = preferences.lightTableOrientation == .columns
        case .resetLightTable: result.title = resetLightTableGroupsTitle
        case .toggleFolders: result.title = ReviewSidePane.folders.actionTitle(visible: result.isChecked)
        case .toggleDetails: result.title = ReviewSidePane.details.actionTitle(visible: result.isChecked)
        case .toggleFilmstrip: result.title = result.isChecked ? "Hide Filmstrip" : "Show Filmstrip"
        case .togglePanels: result.title = result.isChecked ? "Show Preview Panels" : "Hide Preview Panels"
        case .toggleTag:
            result.title = result.isChecked ? "Untag" : "Tag"
        case .untagAll:
            if let tab, let count = knownTagCount(in: tab), count > 0 {
                result.title = "\(ShortcutCommand.untagAll.title) (\(count.formatted()))"
            }
        default: break
        }
        if !result.isEnabled, result.disabledReason == nil {
            if isQuitting { result.disabledReason = "The application is closing." }
            else if hasReviewModal || transferReconnectIsKey { result.disabledReason = "Finish the open dialog first." }
            else if command == .folderBack || command == .folderForward { result.disabledReason = "No folder in this direction." }
            else if command == .undoReview || command == .redoReview { result.disabledReason = "No available history step." }
            else if command == .clearFilters { result.disabledReason = "No active filters." }
            else if command == .reconnectFolder { result.disabledReason = "Choose a disconnected folder." }
            else if command == .rename { result.disabledReason = renameSelectionProblem(in: surfaceMode) }
            else if tab == nil { result.disabledReason = "Open a folder first." }
            else if command == .pinReference { result.disabledReason = "Open Compare and choose a candidate." }
            else if command == .importPairedJPEG { result.disabledReason = "Select a writable \(MetadataReadOrder.Source.raw.title) file paired with a JPEG." }
            else if let format = command.embed { result.disabledReason = "Select writable \(format.rawValue) files with saved metadata." }
            else if command.scope == .preview && surfaceMode == .grid { result.disabledReason = "Open Preview first." }
            else if tab?.isLoading == true { result.disabledReason = "Wait for this folder to finish loading." }
            else if command == .toggleFocusedSelection { result.disabledReason = "Focus a thumbnail in Contact Sheet or Light Table." }
            else if command == .showPreview { result.disabledReason = "Focus a photo to inspect it." }
            else if command == .deselectPhotos { result.disabledReason = "No selected photos." }
            else if command == .untagAll {
                result.disabledReason = tab?.canWrite == false ? "This folder can’t be edited." : "No photos in this folder."
            } else if command == .focusCaption {
                result.disabledReason = tab?.canWrite == false ? "This folder can’t be edited." : "Focus or select a photo first."
            } else if command == .copyMetadata {
                result.disabledReason = "Focus or select a photo first."
            } else if command.requiresPhotoSelection, tab?.hasSelection(in: surfaceMode) == false {
                result.disabledReason = "Select a photo in this view."
            }
            if result.disabledReason == nil { result.disabledReason = "Unavailable in the current view." }
        }
        return result
    }

    private func resolveReviewCommand(_ command: ShortcutCommand, surfaceMode: ReviewMode) -> ReviewCommandAction {
        guard !isQuitting else { return .unavailable }
        switch command {
        case .showLog: return action { self.openJobLog() }
        #if SLUG_GITHUB
        case .checkForUpdates:
            return action(presentSettings != nil) {
                self.settingsPane = .review
                self.presentSettings?()
                self.updates.check()
            }
        #endif
        case .showShortcutHelp:
            return action(presentShortcutHelp != nil) { self.presentShortcutHelp?() }
        case .printKeyboardShortcuts:
            return action { self.openShortcutGuide() }
        case .customizeExportPlugins:
            return action { self.openExportPluginSource() }
        default: break
        }
        guard !reviewInteractionBlocked else { return .unavailable }
        let window = surfaceMode.window
        if command == .findCommands {
            if let commandPalette {
                guard commandPalette.window == window else {
                    return .init(isEnabled: false, reason: "Find Commands is already open.") {}
                }
                return action { self.dismissCommandPalette() }
            }
            guard let owner = windowRouter.keyWindow,
                  windowRouter.window(for: window) === owner, permitsReviewCommands(in: owner) else {
                return .init(isEnabled: false, reason: "Activate this window to open Find Commands.") {}
            }
            return action { self.commandPalette = .manual(window) }
        }
        if command == .selectAllPhotos || command == .deselectPhotos,
           activeTab?.usesThumbnailSelection(in: surfaceMode) != true {
            return .init(isEnabled: false, reason: "Focus a thumbnail in Contact Sheet or Light Table.") {}
        }
        if command.scope == .preview, window != .preview { return .unavailable }
        if let server = serverReview {
            if let format = command.embed { return server.embeddingAction(format, in: surfaceMode) }
            switch command {
            case .batchTemplate:
                guard server.canEdit else {
                    return .init(isEnabled: false, reason: "Connect to a writable Slug Server to apply templates.") {}
                }
            case .importPairedJPEG:
                return pairedJPEGImportAction(in: surfaceMode)
            case .copyPhotos:
                return server.downloadAction
            case .renameFolder, .duplicateFolder, .moveServerFolder, .trashFolder:
                return server.folderEdit(command, at: server.path, in: window)
            case .copyOnServer:
                return server.copyAction(in: surfaceMode)
            case .moveToTrash:
                return server.trashAction(fileTargets(in: surfaceMode))
            case .duplicatePhotos:
                return server.duplicateAction(in: surfaceMode)
            case .rename:
                return renameAction(for: fileTargets(in: surfaceMode), in: server.tab, window: window)
            case .copyFolderPath:
                return ServerFolder.copyPathAction(server.path)
            case .includeSubfolders:
                return server.subfolderAction(for: server.path)
            case .folderInfo:
                return server.infoAction(for: server.path, in: window)
            case .untagAll:
                return action(canUntagAll) { [weak server, weak tab = server.tab] in
                    guard let server, server.tab === tab else { return }
                    server.untagFolder(in: surfaceMode)
                }
            case .undoReview, .redoReview:
                return workspaceHistoryAction(command == .undoReview ? .undo : .redo)
            case .saveMetadata:
                return metadataSaveAction(in: surfaceMode)
            case .focusCaption:
                return action(server.canEdit && !server.draft.isPaste && !server.tab.editingTargets(in: surfaceMode).isEmpty) {
                    self.windowCommands(for: window)?.revealDetails?()
                    self.captionFocusRequest = (window, UUID())
                }
            case .sortCaptureTime:
                guard server.hasSession else {
                    return .init(isEnabled: false, reason: "Connect to Slug Server to sort by capture time.") {}
                }
            case .closeFolder: return action { self.disconnectServer() }
            case .reconnectFolder, .recheckFolder:
                return action(!server.loading && !server.busy) { server.open(server.path) }
            case .openParentFolder, .folderBack, .folderForward:
                return server.folderAction(command)
            case .openSlugServer, .addServerFolder, .openFolder, .printPhotos, .systemPreview, .showPreview, .showContactSheet, .findByFilename, .jumpToNewest,
                 .revealInFinder, .copyToClipboard,
                 .settings, .reviewSettings, .metadataSettings, .locationSettings, .shortcutSettings, .editFieldLayout, .setCreatorDetails,
                 .saveAndNext, .saveAndPrevious, .copyMetadata, .pasteMetadata,
                 .exportPhotos, .exportPrimaryDestination, .exportSecondaryDestination, .exportThirdDestination, .exportFourthDestination,
                 .selectAllPhotos, .deselectPhotos, .toggleFocusedSelection, .singlePhoto,
                 .compareHorizontally, .compareVertically, .zoomIn, .zoomOut, .toggleFit, .fit, .actualSize, .zoomToEye, .linkZoom, .pinReference,
                 .sortFilename, .sortModifiedTime, .sortColor, .sortRating, .sortArrangement, .makeArrangement,
                 .resetLightTable, .reverseSort, .editCustomSorts,
                 .toggleFolders, .toggleDetails, .toggleFilmstrip, .filmstripBottom, .filmstripLeft,
                 .togglePanels, .resetLayout, .previousFrame, .nextFrame, .toggleTag, .tag, .untag,
                 .survey, .surveyOnSecondDisplay, .lightTableRows, .lightTableColumns, .removeFromSurvey, .clearFilters:
                break
            default:
                guard command.rating != nil || command.color != nil || command.filter != nil else {
                    return .init(isEnabled: false, reason: "Download the selected originals to use this command locally.") {}
                }
            }
        }
        if let override = reviewShortcutSurfaces.action(command, in: window, mode: surfaceMode) { return override }
        if let override = windowCommands(for: window)?.action(command) { return override }

        let tab = activeTab
        var canReview: Bool { tab?.canReviewPhotos == true }
        var capture: PhotoCapture? { tab?.focused(in: surfaceMode) }
        if let filter = command.filter {
            return filterAction(filter, in: tab)
        }
        if command.rating != nil || command.color != nil || command == .tag || command == .untag || command == .toggleTag {
            guard let tab else { return .unavailable }
            return markCommand(command, targets: tab.editingTargets(in: surfaceMode), tab: tab, mode: surfaceMode)
        }
        if let sort = command.sort, let tab, canReview {
            return action { self.reviewSetting(\.sort, in: tab).wrappedValue = sort }
        }
        if let format = command.embed {
            guard let request = embeddingRequest(in: format, surfaceMode: surfaceMode) else { return .unavailable }
            return action { self.embedMetadata(request) }
        }

        switch command {
        case .exportPhotos, .exportPrimaryDestination, .exportSecondaryDestination, .exportThirdDestination, .exportFourthDestination:
            let slot = ExportDestinationSlot.allCases.first { $0.command == command }
            return exportAction(in: surfaceMode, slot: slot)
        case .systemPreview:
            guard let tab else { return .unavailable }
            return systemPreviewAction(for: fileTargets(in: surfaceMode), in: tab)
        case .importPairedJPEG:
            return pairedJPEGImportAction(in: surfaceMode)
        case .lightTableRows, .lightTableColumns:
            return action { self.setLightTableOrientation(command == .lightTableRows ? .rows : .columns) }
        case .resetLightTable:
            return action(surfaceMode == .survey && tab?.mode == .survey && tab?.survey.grouping.rows != nil && tab?.arrangementLoading == false) {
                self.resetSurveyRows()
            }
        case .openFolder: return action { self.openFolder() }
        case .openSlugServer: return action { self.openSlugServer() }
        case .addServerFolder: return action { self.presentAddServerFolder() }
        case .jumpToNewest:
            guard let tab else { return .unavailable }
            return arrivalAction(in: tab, arrivals: tab.visibleArrivals)
        case .duplicateFolder, .renameFolder, .trashFolder, .folderInfo, .openFolderInFinder, .copyFolderPath:
            guard let tab else { return .unavailable }
            return folderAction(command, url: tab.lease.url, in: window, unavailable: isSidebarFolderUnavailable(tab)) {
                self.browserLocation(for: self.folderReference(for: tab.lease))
            }
        case .folderBack:
            return action(browser.backDestination != nil) { self.navigateFolderBack() }
        case .folderForward:
            return action(browser.forwardDestination != nil) { self.navigateFolderForward() }
        case .showContactSheet: return action { self.showGrid() }
        case .showPreview:
            return action(previewWindow != nil || canReview && tab?.focused != nil) {
                self.showPreview()
            }
        case .closeFolder:
            guard let tab else { return .unavailable }
            return action { self.close(tab) }
        case .recheckFolder: return action(tab != nil) { self.refresh() }
        case .reconnectFolder:
            guard let tab, isSidebarFolderUnavailable(tab) else { return .unavailable }
            return action { self.reconnectSidebarFolder(at: tab.lease.url.path) }
        case .includeSubfolders:
            guard let url = tab?.lease.url else { return .unavailable }
            return action { self.setFolderIncludesSubfolders(!self.folderIncludesSubfolders(at: url), at: url) }
        case .favoriteFolder: return action(tab != nil) { self.toggleFavorite() }
        case .ingest: return action(canBeginIngest) { self.beginIngest() }
        case .rename:
            guard let tab else { return .unavailable }
            return renameAction(for: fileTargets(in: surfaceMode), in: tab, window: window)
        case .duplicatePhotos: return duplicatePhotosAction(in: surfaceMode)
        case .copyOnServer, .moveServerFolder: return .unavailable
        case .copyPhotos: return copyPhotosAction(in: surfaceMode)
        case .printPhotos: return printPhotosAction(in: surfaceMode)
        case .revealInFinder, .copyToClipboard:
            guard let tab else { return .unavailable }
            return finderAction(command == .revealInFinder ? .reveal : .copy, photos: fileTargets(in: surfaceMode), in: tab)
        case .moveToTrash:
            guard let tab else { return .unavailable }
            return photoTrashAction(for: fileTargets(in: surfaceMode), in: tab, window: window)
        case .selectAllPhotos:
            guard let tab, canReview else { return .unavailable }
            let photos = tab.results(in: surfaceMode)
            return action(!photos.isEmpty) {
                self.selectAll(photos, in: tab, surfaceMode: surfaceMode)
            }
        case .toggleFocusedSelection:
            guard let tab, let id = tab.thumbnailFocus(in: surfaceMode) else { return .unavailable }
            return action { self.toggleFocusedSelection(id, in: tab, mode: surfaceMode) }
        case .undoReview, .redoReview:
            let direction: ReviewHistoryDirection = command == .undoReview ? .undo : .redo
            return workspaceHistoryAction(direction)
        case .openParentFolder:
            guard let root = tab?.lease.url else { return .unavailable }
            let parent = root.deletingLastPathComponent()
            return action(parent.path != root.path) { self.navigateFolderAncestor(parent, from: window) }
        case .editFieldLayout:
            return action(canReview) { self.fieldLayoutWindow = window }
        case .settings:
            return action(presentSettings != nil) { self.presentSettings?() }
        case .reviewSettings, .metadataSettings, .locationSettings, .shortcutSettings, .setCreatorDetails:
            return action(presentSettings != nil) {
                self.settingsPane = switch command {
                case .reviewSettings: .review
                case .metadataSettings: .metadata
                case .locationSettings: .locationData
                case .setCreatorDetails: .creatorDefaults
                default: .shortcuts
                }
                self.presentSettings?()
            }
        case .deselectPhotos:
            guard let tab else { return .unavailable }
            let targets = tab.selectedIDs(in: surfaceMode)
            guard tab.canReviewPhotos, !targets.isEmpty || tab.hasAnchor(in: surfaceMode) else { return .unavailable }
            return action { [selection = tab.selection, anchor = tab.anchor] in
                guard self.activeTab === tab, tab.selection == selection, tab.anchor == anchor else { return }
                self.clearSelection(surfaceMode: surfaceMode, keepingFocus: true, removing: targets)
            }
        case .findByFilename: return action(canReview) { self.findFilename() }
        case .survey: return comparisonAction(.survey, from: window)
        case .surveyOnSecondDisplay:
            return action(canReview) { self.showSurvey(onSecondDisplay: true) }
        case .untagAll:
            guard let tab, canUntagAll else { return .unavailable }
            return action { [photos = tab.captures] in
                guard self.activeTab === tab, self.canUntagAll,
                      photos.allSatisfy({ tab.byID[$0.id] == $0 }) else { return }
                self.setPicked(false, for: photos, in: tab, surfaceMode: surfaceMode, clearingFolder: true)
            }
        case .removeFromSurvey:
            guard let tab, let capture, !tab.usesThumbnailSelection(in: surfaceMode) || tab.selection.contains(capture.id)
            else { return .unavailable }
            return removeSurveyAction(capture, in: surfaceMode)
        case .singlePhoto:
            return action(canReview && (surfaceMode == .compare || capture != nil)) { self.setPreviewLayout(.single) }
        case .compareHorizontally: return comparisonAction(.horizontal, from: window)
        case .compareVertically: return comparisonAction(.vertical, from: window)
        case .pinReference:
            guard surfaceMode == .compare, let tab, tab.mode == .compare else { return .unavailable }
            return comparisonAction(tab.previewLayout, from: window, pinning: true)
        case .zoomIn, .zoomOut:
            guard surfaceMode == .grid, canReview else { return .unavailable }
            let direction = command == .zoomIn ? 1 : -1
            let range = ReviewPreferences.thumbnailSizeRange
            let size = contactSheetZoomSize
            let canStep = direction > 0 ? size < range.upperBound : size > range.lowerBound
            let limit = direction > 0 ? "Already at the maximum thumbnail size." : "Already at the minimum thumbnail size."
            return .init(isEnabled: canStep, reason: limit) { self.adjustContactSheetZoom(by: direction) }
        case .clearFilters:
            guard let tab, canReview else { return .unavailable }
            return action(tab.filterSummary != nil) { self.clearReviewFilters(in: tab) }
        case .makeArrangement:
            guard let tab else { return .unavailable }
            return action(canMakeArrangement(in: tab)) { self.makeArrangement(in: tab) }
        case .reverseSort:
            guard let tab, canReview else { return .unavailable }
            return action { self.reviewSetting(\.reverse, in: tab).wrappedValue.toggle() }
        case .previousFrame, .nextFrame:
            guard let tab, canReview else { return .unavailable }
            let delta = command == .previousFrame ? -1 : 1
            if surfaceMode == .survey {
                return action(!tab.survey.frames.isEmpty) { self.moveFocus(by: delta, surfaceMode: .survey) }
            }
            return action(tab.navigationTarget(by: delta, surfaceMode: surfaceMode) != nil) {
                self.moveFocus(by: delta, surfaceMode: surfaceMode)
            }
        case .focusCaption:
            guard let tab, tab.canWrite, tab.editingTarget(in: surfaceMode) != .none,
                  let revealDetails = windowCommands(for: window)?.revealDetails
            else { return .unavailable }
            return action {
                if self.batchEditor.window == window { self.batchEditor.window = nil }
                revealDetails()
                self.captionFocusRequest = (window, UUID())
            }
        case .copyMetadata:
            guard let capture else { return .unavailable }
            return copyMetadataAction(for: capture)
        case .pasteMetadata:
            return pasteMetadataAction(in: surfaceMode)
        case .saveMetadata:
            return metadataSaveAction(in: surfaceMode)
        case .batchTemplate:
            return action(windowCommands(for: window)?.revealDetails != nil) { self.showBatchTemplate(in: window) }
        default:
            return .unavailable
        }
    }

    // Menu, shortcut and contextual callers resolve the scope once. Never
    // consult a later selection when executing an action built for these photos.
    func exportAction(in mode: ReviewMode, slot: ExportDestinationSlot? = nil, destinationID: UUID? = nil,
                      clicked: PhotoCapture? = nil) -> ReviewCommandAction {
        let photos = selection(in: mode)
        if let server = serverReview, exports.draft == nil, !exports.isWorking {
            guard server.hasSession else {
                return .init(isEnabled: false, reason: "Connect to Slug Server to export photos.") {}
            }
            if !photos.isEmpty, let issue = server.imageReadProblem(for: photos) {
                return .init(isEnabled: false, reason: issue) {}
            }
        }
        if let clicked, !photos.contains(clicked) {
            return .init(isEnabled: false, reason: "Select this photo to export it.") {}
        }
        let source = activeTab?.lease
        var action = ReviewCommandAction(isEnabled: canBeginExport(for: photos), reason: "Select photos to export.") {
            self.beginExport(in: mode, selecting: slot, destinationID: destinationID, targets: photos, source: source)
        }
        // Only a new export uses the current selection. A draft keeps its original photos.
        if slot == nil, destinationID == nil, exports.draft == nil, !exports.isWorking, !photos.isEmpty {
            action.title = photos.count == 1 ? "Export 1 Selected Photo…" : "Export \(photos.count.formatted()) Selected Photos…"
        }
        return action
    }

    func systemPreviewAction(for photos: [PhotoCapture], in tab: ReviewTab) -> ReviewCommandAction {
        let lease = tab.lease
        if tab.isRemote {
            guard let server = serverReview, server.tab === tab else { return .unavailable }
            let problem = server.previewProblem(for: photos)
            var action = ReviewCommandAction(isEnabled: problem == nil, reason: problem) {
                self.openPhotosInPreview(photos, lease: lease)
            }
            action.title = ShortcutCommand.systemPreview.title + "…"
            return action
        }
        return .init(isEnabled: !photos.isEmpty, reason: "Select a photo in this view.") {
            self.openPhotosInPreview(photos, lease: lease)
        }
    }

    func renameAction(for photos: [PhotoCapture], in tab: ReviewTab, window: ReviewWindow) -> ReviewCommandAction {
        let problem = renameProblem(for: photos, in: tab)
        return .init(isEnabled: problem == nil, reason: problem) {
            self.beginRename(in: window, targets: photos)
        }
    }

    func photoTrashAction(for photos: [PhotoCapture], in tab: ReviewTab, window: ReviewWindow) -> ReviewCommandAction {
        if tab.isRemote {
            guard let serverReview, serverReview.tab === tab else { return .unavailable }
            return serverReview.trashAction(photos)
        }
        return .init(isEnabled: canMovePhotosToTrash(photos, in: tab), reason: "Select writable photos.") {
            self.requestPhotoTrash(photos, in: tab, window: window)
        }
    }

    func copyMetadataAction(for capture: PhotoCapture) -> ReviewCommandAction {
        .init(isEnabled: canCopyEditorialMetadata(from: capture), reason: "Wait for the photo’s metadata to load.") {
            self.copyEditorialMetadata(from: capture)
        }
    }

    func arrivalAction(in tab: ReviewTab, arrivals: [String]) -> ReviewCommandAction {
        let ready = activeTab === tab && tab.canReviewPhotos && tab.mode != .survey && !isQuitting && !hasReviewModal
        return .init(isEnabled: ready && !arrivals.isEmpty, reason: "No new photos in this view.") { [weak self, weak tab] in
            guard let self, let tab, self.activeTab === tab, let newest = arrivals.last, tab.visibleArrivals.contains(newest) else { return }
            if self.deferPhotoCommand(retaining: arrivals.compactMap { tab.byID[$0] }, in: tab, resume: { [weak self, weak tab] photos in
                if let tab { self?.arrivalAction(in: tab, arrivals: photos.map(\.id)).perform() }
            }) { return }
            tab.inspect(newest, in: tab.mode)
            tab.revealArrivals(arrivals)
            self.loadFocusedMetadata()
        }
    }

    /// Menu validation must not create security bookmarks. Resolve the authorization only on invocation.
    func folderAction(_ command: ShortcutCommand, url: URL, in window: ReviewWindow, unavailable: Bool,
                      location: @escaping () -> FolderBrowserLocation) -> ReviewCommandAction {
        if command == .copyFolderPath { return action { ReviewPasteboard.copy(url.path) } }
        guard !isQuitting, !hasReviewModal, !unavailable else {
            return .init(isEnabled: false, reason: "Choose an available folder.") {}
        }
        let mutation: FolderMutation
        switch command {
        case .openFolderInFinder:
            return action {
                let folder = location()
                self.openFolderInFinder(folder.reference, within: folder.authorization ?? folder.reference)
            }
        case .folderInfo: return action { self.showFolderInfo(location(), in: window) }
        case .duplicateFolder: mutation = .duplicate
        case .renameFolder: mutation = .rename
        case .trashFolder: mutation = .trash
        default: return .unavailable
        }
        let path = url.pathComponents
        let root = path.count <= 1 || (path.count <= 3 && path.dropFirst().first == "Volumes")
        let writable = mutation == .trash || tabs.first { $0.lease.url.path == url.path }?.canWrite != false
        return .init(isEnabled: canAcceptFolderTransfer && !root && writable, reason: root || !writable
                     ? "Choose a writable folder inside a volume." : "Wait for the current file operation.") {
            self.requestFolderMutation(mutation, at: location(), in: window)
        }
    }

    /// Controls showing one photo must never redirect their click to a different selection.
    func markButtonAction(_ command: ShortcutCommand, for displayed: PhotoCapture, in mode: ReviewMode) -> ReviewCommandAction {
        guard let tab = activeTab else { return .unavailable }
        let targets = tab.editingTargets(in: mode)
        guard targets.contains(displayed) else { return .unavailable }
        let resolve = markCommands(targets: targets, tab: tab, mode: mode)
        let action = resolve(command)
        return command.rating != nil && action.isChecked ? resolve(.rate0) : action
    }

    func markCommand(_ command: ShortcutCommand, targets: [PhotoCapture], tab: ReviewTab,
                     mode: ReviewMode) -> ReviewCommandAction {
        markCommands(targets: targets, tab: tab, mode: mode)(command)
    }

    /// One eligibility check per target set. Each command still has its own checkmark.
    func markCommands(targets: [PhotoCapture], tab: ReviewTab, mode: ReviewMode) -> (ShortcutCommand) -> ReviewCommandAction {
        guard activeTab === tab, !hasReviewModal, !isQuitting, !transferReconnectIsKey else { return { _ in .unavailable } }
        guard !targets.isEmpty else {
            let reason = "Use the arrow keys to focus a photo."
            return { _ in .init(isEnabled: false, reason: reason) {} }
        }
        if !tab.usesThumbnailSelection(in: mode), !permitsPreviewMark(in: mode, for: targets.first) {
            var waiting = ReviewCommandAction(isEnabled: false, reason: "Wait for the photo to appear.") {}
            waiting.onDisabledKey = { [weak self] in
                if self?.previewMarkNotice == nil { self?.previewMarkNotice = UUID() }
            }
            return { _ in waiting }
        }
        if let reason = targets.lazy.compactMap({ self.markWriteProblem(for: $0, in: tab) }).first {
            return { _ in .init(isEnabled: false, reason: reason) {} }
        }
        return { command in self.availableMark(command, targets: targets, tab: tab, mode: mode) }
    }

    private func availableMark(_ command: ShortcutCommand, targets: [PhotoCapture], tab: ReviewTab,
                               mode: ReviewMode) -> ReviewCommandAction {
        let checked: Bool
        let value: ReviewMarkValue?
        if let rating = command.rating {
            checked = targets.allSatisfy { marksStore.entry(for: $0.id).displayedRating == rating }
            value = .rating(rating)
        } else if let color = command.color {
            checked = targets.allSatisfy { marksStore.entry(for: $0.id).displayedColor == color }
            value = .label(color)
        } else {
            checked = targets.allSatisfy { marksStore.entry(for: $0.id).displayedTag }
            // The worker determines which files need the requested tag state.
            value = command == .toggleTag ? nil : .tag(command == .tag)
        }
        let inspecting = !tab.usesThumbnailSelection(in: mode)
        return .init(isEnabled: true, isChecked: checked) {
            guard self.activeTab === tab, inspecting == !tab.usesThumbnailSelection(in: mode),
                  !inspecting || self.permitsPreviewMark(in: mode, for: targets.first) else { return }
            if inspecting { self.previewMarkNotice = nil }
            self.registerReviewMark(value, for: targets, in: tab, mode: mode)
        }
    }

    func filterAction(_ filter: ReviewFilterCommand, in tab: ReviewTab?) -> ReviewCommandAction {
        guard let tab, activeTab === tab, tab.canReviewPhotos, !isQuitting, !hasReviewModal, !transferReconnectIsKey else {
            return .unavailable
        }
        return .init(isEnabled: true, isChecked: tab.isFilterEnabled(filter)) {
            guard self.activeTab === tab else { return }
            self.applyReviewFilter(filter)
        }
    }

    // The Contact Sheet opens a comparison. Preview can also rotate an existing pair.
    func comparisonAction(_ layout: ReviewPreviewLayout, from window: ReviewWindow, pinning: Bool = false) -> ReviewCommandAction {
        guard let tab = activeTab, tab.canReviewPhotos, !isQuitting, !hasReviewModal, !transferReconnectIsKey else {
            return .unavailable
        }
        if layout == .survey {
            return .init(isEnabled: true, isChecked: tab.mode == .survey) {
                if self.activeTab === tab { self.showSurvey() }
            }
        }
        if !pinning, window == .preview, tab.mode == .compare {
            return .init(isEnabled: true, isChecked: tab.previewLayout == layout) {
                guard self.activeTab === tab, tab.mode == .compare else { return }
                tab.comparisonIsVertical = layout == .vertical
            }
        }
        guard let frames = tab.comparisonFrames(usingCurrentAsReference: pinning) else {
            return .init(isEnabled: false, reason: "Choose two photos to compare.") {}
        }
        return .init(isEnabled: true) {
            self.showComparison(reference: frames.reference, candidate: frames.candidate, in: tab, layout: layout, from: window)
        }
    }

    func customSortAction(_ preset: ReviewCustomSortPreset, in tab: ReviewTab) -> ReviewCommandAction {
        let enabled = activeTab === tab && tab.canReviewPhotos && !isQuitting && !hasReviewModal && !transferReconnectIsKey
        if enabled, tab.isRemote, let sort = try? preset.compiled(), let problem = remoteSortProblem(sort) {
            return .init(isEnabled: false, reason: problem) {}
        }
        return .init(isEnabled: enabled, isChecked: tab.sort == .custom && tab.customSortSlot == preset.slot,
                     reason: "Return to the open folder to sort photos.") {
            self.selectCustomSort(preset, in: tab)
        }
    }

    func metadataSaveAction(
        in mode: ReviewMode, displayed: PhotoCapture? = nil, advance: (@MainActor () -> Void)? = nil
    ) -> ReviewCommandAction {
        if let server = serverReview {
            guard let advance else {
                guard !server.draft.isPaste || server.matchesDraft(server.tab.editingTargets(in: mode).map(\.id)) else {
                    return .init(isEnabled: false, reason: "Apply the paste in its original selection.") {}
                }
                return server.applyAction
            }
            guard let photo = server.tab.editingTarget(in: mode).photo, displayed == nil || displayed == photo else {
                return .init(isEnabled: false, reason: "Edit one photo to save and advance.") {}
            }
            let reason = server.draft.hasInvalidKeywords ? "Check keyword quotes." : "Wait for an editable photo."
            return .init(isEnabled: server.canSaveAndAdvance(photo, in: mode), reason: reason) {
                guard self.serverReview === server, server.canSaveAndAdvance(photo, in: mode) else { return }
                advance()
            }
        }
        if let scope = selectionMetadataScope(in: mode) {
            guard displayed == nil, advance == nil, let session = selectionMetadataSession(for: scope) else {
                return .unavailable
            }
            if needsHiddenReview(session.draft) { return .init(isEnabled: false, reason: "Review hidden changes.") {} }
            if let problem = selectionMetadataWriteProblem(session) { return .init(isEnabled: false, reason: problem) {} }
            return ReviewCommandAction(
                isEnabled: session.canSave,
                reason: session.hasInvalidKeywords ? "Check keyword quotes." : session.message
                    ?? (session.isSaving ? "A save is in progress." : "Check a field to apply.")
            ) {
                guard self.selectionMetadataScope(in: mode) == scope,
                      self.selectionMetadataSession(for: scope) === session else { return }
                self.saveSelectionMetadata(in: scope)
            }
        }
        guard let tab = activeTab, let photo = tab.editingTarget(in: mode).photo,
              displayed == nil || displayed == photo else { return .unavailable }
        let draft = inspectorDraft(for: photo)
        let marks = marksStore.entry(for: photo.id)
        let paste = editorialPastes[photo.id]
        let session = draftStore.session(for: photo.id)
        let canAdvance = advance != nil && paste == nil && draft != nil && (marks.error == nil || !session.unsent.isEmpty)
        let problem: String?
        if let paste, needsHiddenReview(paste.draft) { problem = "Review hidden changes." }
        else if session.isDirty && draft == nil { problem = XMPStoreError.sourceChanged.localizedDescription }
        else if draft?.invalidKeywordInput != nil { problem = "Check keyword quotes." }
        else if let blocked = metadataWriteProblem(for: photo, in: tab) { problem = blocked }
        else if marks.isPending && paste?.canFollowMark(in: marksStore) != true && !(paste == nil && (hasScheduledMetadataAutosave(for: photo)
                    || (canAdvance && session.editsToSave.isEmpty))) {
            problem = "A save is in progress."
        } else if !canAdvance && !(paste?.draft.canApply ?? (!session.editsToSave.isEmpty || retryableInspectorWrite(for: photo) != nil)) {
            if let paste {
                problem = paste.draft.hasInvalidKeywords ? "Check keyword quotes." : "Check a field to apply."
            } else { problem = "No metadata changes to save." }
        } else { problem = nil }
        return .init(isEnabled: problem == nil, reason: problem) {
            guard self.activeTab === tab, tab.editingTarget(in: mode).photo == photo else { return }
            if let advance { advance() }
            else { self.saveMetadata(photo, surfaceMode: mode) }
        }
    }

    func openExportPluginSource() {
        let url = URL(string: "https://github.com/ddegner/SlugApp/tree/main/Examples/ExportExtensions")!
        if !NSWorkspace.shared.open(url) {
            notice = "Couldn’t open the export plugin examples on GitHub."
        }
    }

    func makeShortcutGuide() throws -> URL {
        let destinations = exports.draft?.destinations ?? .load(from: saved)
        return try ShortcutGuidePDF(preset: shortcutLibrary.activePreset, destinations: destinations).render()
    }

    private func openShortcutGuide() {
        guard let preview = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Preview") else {
            notice = "Preview is unavailable. Open Help → Keyboard Shortcuts to see your current keys."
            return
        }
        let snapshot = ShortcutGuidePDF(preset: shortcutLibrary.activePreset,
                                        destinations: exports.draft?.destinations ?? .load(from: saved))
        Task {
            let url: URL
            do {
                url = try await Task.detached(priority: .userInitiated) { try snapshot.render() }.value
            } catch {
                notice = "Couldn’t create the shortcut PDF. \(error.localizedDescription) Open Help → Keyboard Shortcuts to see your current keys."
                return
            }
            do {
                _ = try await NSWorkspace.shared.open([url], withApplicationAt: preview, configuration: .init())
                didOpenShortcutGuide()
            } catch {
                try? FileManager.default.removeItem(at: url)
                notice = "Couldn’t open the shortcut PDF in Preview. \(error.localizedDescription)"
            }
        }
    }

    private func action(_ enabled: Bool = true, _ perform: @escaping () -> Void) -> ReviewCommandAction {
        ReviewCommandAction(isEnabled: enabled, perform: perform)
    }
}
