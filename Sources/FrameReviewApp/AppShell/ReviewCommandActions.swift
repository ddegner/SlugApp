import AppKit
import FrameReviewCore
import Observation
import SwiftUI

/// Snapshot only at a command boundary that can outlive the current event.
@MainActor
struct ReviewCommandContext {
    let mode: ReviewMode
    var window: ReviewWindow { mode == .grid ? .contactSheet : .preview }
    let tabID: UUID?
    let lease: FolderLease?
    let focus: PhotoCapture?
    let selection: [PhotoCapture]

    init(_ tab: ReviewTab?, mode: ReviewMode) {
        self.mode = mode
        tabID = tab?.id
        lease = tab?.lease
        focus = tab?.focused(in: mode)
        selection = tab?.selectedCaptures(in: mode) ?? []
    }

    func matches(_ tab: ReviewTab?, mode: ReviewMode) -> Bool {
        self.mode == mode && tabID == tab?.id && lease === tab?.lease && focus == tab?.focused(in: mode)
            && selection == (tab?.selectedCaptures(in: mode) ?? [])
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
    // Each window has one metadata editor. Its shortcuts take precedence over the scene's commands.
    private struct Registration {
        let owner: UUID
        let actions: [ShortcutCommand: ReviewCommandAction]
        let acceptsTextEditingShortcuts: Bool
    }

    @ObservationIgnored private var registrations: [ReviewWindow: Registration] = [:]
    @ObservationIgnored private var refreshScheduled = false
    private var revision = 0

    func update(window: ReviewWindow, owner: UUID, actions: [ShortcutCommand: ReviewCommandAction],
                acceptsTextEditingShortcuts: Bool) {
        let previous = registrations[window]
        registrations[window] = Registration(
            owner: owner, actions: actions, acceptsTextEditingShortcuts: acceptsTextEditingShortcuts
        )
        if previous?.actions.mapValues(\.presentation) != actions.mapValues(\.presentation)
            || previous?.acceptsTextEditingShortcuts != acceptsTextEditingShortcuts {
            scheduleRefresh()
        }
    }

    func remove(window: ReviewWindow, owner: UUID) {
        guard registrations[window]?.owner == owner else { return }
        registrations[window] = nil
        scheduleRefresh()
    }

    func action(_ command: ShortcutCommand, in window: ReviewWindow) -> ReviewCommandAction? {
        _ = revision
        return registrations[window]?.actions[command]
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

    func makeNSView(context: Context) -> RegistrationView {
        RegistrationView(workspace: workspace, role: window)
    }

    func updateNSView(_ view: RegistrationView, context: Context) {
        view.actions = actions
        view.acceptsTextEditingShortcuts = acceptsTextEditingShortcuts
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
                window: role, owner: owner, actions: actions, acceptsTextEditingShortcuts: acceptsTextEditingShortcuts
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

    /// Scoped shortcuts stay out of native menu key-equivalent lookup, which can consume even a
    /// disabled item's key. Only these modifier-based commands have a native registration.
    func usesNativeShortcut(_ chord: ShortcutChord) -> Bool {
        guard !chord.modifiers.intersection([.command, .control]).isEmpty else { return false }
        if scope == .application { return true }
        switch self {
        case .findByFilename, .findCommands, .recheckFolder, .rename, .untagAll,
             .copyPhotos, .exportPhotos, .exportSecondaryDestination, .exportThirdDestination, .exportFourthDestination, .printPhotos,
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
        guard (surfaceMode ?? activeTab?.mode) != .grid else { return true }
        if let window = previewWindow, let tab = activeTab, let capture, let current = tab.previewFocused,
           previewPresentation.window === window,
           let target = previewPresentation.readyTarget,
           target == PreviewMarkTarget(tab: tab, capture: current),
           target == PreviewMarkTarget(tab: tab, capture: capture) {
            previewMarkNotice = nil
            return true
        }
        if previewMarkNotice == nil { previewMarkNotice = UUID() }
        return false
    }

    func handleMetadataEditorShortcut(_ event: NSEvent, in window: NSWindow, role: ReviewWindow, owner: UUID) -> Bool {
        let owningWindow = role == .contactSheet ? contactSheetWindow : previewWindow
        guard window === owningWindow, permitsReviewInteraction(in: window),
              (window.firstResponder as? NSTextView)?.hasMarkedText() != true,
              batchEditor.window != role || batchEditor.tabNavigation.containsResponder(in: window),
              reviewShortcutSurfaces.acceptsMetadataTextShortcuts(in: role, owner: owner),
              let chord = ShortcutChord(event: event)
        else { return false }
        let mode: ReviewMode = role == .contactSheet ? .grid : activeTab?.previewMode ?? .preview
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
            let parent = reviewCommandAction(result.command, surfaceMode: surfaceMode)
            guard parent.isEnabled else { return parent }
            return action { self.beginExport(in: surfaceMode, destinationID: id) }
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
            result.isChecked = result.isEnabled && !canSetReviewTag(true, surfaceMode: surfaceMode)
            result.title = result.isChecked ? "Untag" : "Tag"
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
            else if command == .pasteMetadata && editorialClipboard == nil { result.disabledReason = "Copy metadata first." }
            else if command == .importPairedJPEG { result.disabledReason = "Select a writable RAW and JPEG pair." }
            else if let format = command.embed { result.disabledReason = "Select writable \(format.rawValue) files with saved metadata." }
            else if command.scope == .preview && surfaceMode == .grid { result.disabledReason = "Open Preview first." }
            else if tab?.isLoading == true { result.disabledReason = "Wait for this folder to finish loading." }
            else if tab?.hasSelection(in: surfaceMode) == false { result.disabledReason = "Select a photo in this view." }
            if result.disabledReason == nil { result.disabledReason = "Unavailable in the current view." }
        }
        return result
    }

    private func resolveReviewCommand(_ command: ShortcutCommand, surfaceMode: ReviewMode) -> ReviewCommandAction {
        guard !isQuitting else { return .unavailable }
        switch command {
        case .showLog: return action { self.openJobLog() }
        case .showShortcutHelp:
            return action(presentShortcutHelp != nil) { self.presentShortcutHelp?() }
        case .printKeyboardShortcuts:
            return action { self.openShortcutGuide() }
        case .customizeExportPlugins:
            return action { self.openExportPluginSource() }
        default: break
        }
        guard !hasReviewModal, !transferReconnectIsKey else { return .unavailable }
        let window: ReviewWindow = surfaceMode == .grid ? .contactSheet : .preview
        if command == .findCommands {
            guard commandPalette == nil, let owner = windowRouter.keyWindow,
                  windowRouter.window(for: window) === owner, permitsReviewCommands(in: owner) else { return .unavailable }
            return action { self.commandPalette = .manual(window) }
        }
        if window == .preview, command == .selectAllPhotos || command == .deselectPhotos,
           windowRouter.previewFocus.target == .filmstrip { return .unavailable }
        if command.scope == .preview, window != .preview { return .unavailable }
        if command.scope == .contactSheet, window != .contactSheet { return .unavailable }
        if let override = reviewShortcutSurfaces.action(command, in: window) { return override }
        if let override = windowCommands(for: window)?.action(command) { return override }

        let tab = activeTab
        var canReview: Bool { tab?.canReviewPhotos == true }
        var capture: PhotoCapture? { tab?.focused(in: surfaceMode) }
        if let filter = command.filter {
            return filterAction(filter, in: tab)
        }
        if command.rating != nil || command.color != nil {
            guard let tab else { return .unavailable }
            let targets = tab.markingTargets(in: surfaceMode)
            let displayed = surfaceMode == .grid ? nil : capture
            return markCommand(command, targets: targets, tab: tab) {
                guard self.activeTab === tab, self.permitsPreviewMark(in: surfaceMode, for: displayed) else { return }
                if let rating = command.rating {
                    self.submitReviewMark(.rating(rating), surfaceMode: surfaceMode, expecting: targets)
                } else if let color = command.color {
                    self.submitReviewMark(.label(color), surfaceMode: surfaceMode, expecting: targets)
                }
            }
        }
        if let sort = command.sort, let tab, canReview {
            return action { self.reviewSetting(\.sort, in: tab).wrappedValue = sort }
        }
        if let format = command.embed {
            return action(canEmbedMetadata(in: format, surfaceMode: surfaceMode)) {
                self.requestMetadataEmbedding(in: format, surfaceMode: surfaceMode)
            }
        }

        if let slot = ExportDestinationSlot.allCases.first(where: { $0.command == command }) {
            return exportAction(for: fileTargets(in: surfaceMode), mode: surfaceMode, slot: slot)
        }

        switch command {
        case .systemPreview:
            guard let tab else { return .unavailable }
            return systemPreviewAction(for: fileTargets(in: surfaceMode), in: tab)
        case .importPairedJPEG:
            return action(canBeginPairedJPEGMetadataImport(in: surfaceMode)) { self.beginPairedJPEGMetadataImport(in: window) }
        case .lightTableRows, .lightTableColumns:
            return action { self.setLightTableOrientation(command == .lightTableRows ? .rows : .columns) }
        case .resetLightTable:
            return action(tab?.mode == .survey && tab?.survey.grouping.rows != nil && tab?.arrangementLoading == false) {
                self.resetSurveyRows()
            }
        case .openFolder: return action { self.openFolder() }
        case .jumpToNewest:
            guard let tab else { return .unavailable }
            return arrivalAction(in: tab, arrivals: tab.visibleArrivals)
        case .duplicateFolder, .renameFolder, .trashFolder, .folderInfo, .openFolderInFinder, .copyFolderPath:
            guard let tab else { return .unavailable }
            return folderAction(command, url: tab.lease.url, in: window, unavailable: isSidebarFolderUnavailable(tab)) {
                self.browserLocation(for: tab.lease)
            }
        case .folderBack:
            return action(browser.backDestination != nil) { self.navigateFolderBack() }
        case .folderForward:
            return action(browser.forwardDestination != nil) { self.navigateFolderForward() }
        case .showContactSheet: return action { self.showGrid() }
        case .showPreview:
            return action(previewWindow?.isVisible == true || canReview && tab?.visible.isEmpty == false) {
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
        case .copyPhotos:
            return action(canBeginCopyPhotos(in: surfaceMode)) { self.beginCopyPhotos(in: surfaceMode) }
        case .printPhotos:
            return action(canBeginPrintLayout(in: surfaceMode)) { self.beginPrintLayout(in: surfaceMode) }
        case .revealInFinder:
            let photos = fileTargets(in: surfaceMode, scope: .copyOrReveal)
            return action(!photos.isEmpty) { self.revealPhotos(photos) }
        case .moveToTrash:
            guard let tab else { return .unavailable }
            return photoTrashAction(for: photoTrashTargets(in: surfaceMode), in: tab, window: window)
        case .copyToClipboard:
            let photos = fileTargets(in: surfaceMode, scope: .copyOrReveal)
            return action(!photos.isEmpty && !photos.contains(where: \.hasAmbiguousCompanions)) {
                self.copyToClipboard(photos)
            }
        case .selectAllPhotos:
            return action(canReview && tab?.visible.isEmpty == false) { self.selectAll(surfaceMode: surfaceMode) }
        case .undoReview, .redoReview:
            let direction: ReviewHistoryDirection = command == .undoReview ? .undo : .redo
            return action(reviewUndoTask == nil && reviewUndoHistory.next(direction) != nil) {
                self.runReviewHistory(direction)
            }
        case .openParentFolder:
            guard let root = tab?.lease.url else { return .unavailable }
            let parent = root.deletingLastPathComponent()
            return action(parent.path != root.path) { self.navigateFolderAncestor(parent, from: window) }
        case .editFieldLayout:
            return action(canReview) { self.fieldLayoutWindow = window }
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
            return action(canReview && tab?.selectionSize != .empty) { self.clearSelection(surfaceMode: surfaceMode) }
        case .findByFilename: return action(canReview) { self.findFilename() }
        case .survey: return comparisonAction(.survey, from: window)
        case .surveyOnSecondDisplay:
            return action(canReview) { self.showSurvey(onSecondDisplay: true) }
        case .untagAll:
            return action(canUntagAll) { self.untagAll() }
        case .removeFromSurvey:
            guard let tab, tab.mode == .survey, let capture, tab.selection.contains(capture.id),
                  tab.survey.position[capture.id] != nil else { return .unavailable }
            return markAction(canReview && canWriteMetadata(for: capture, in: tab), in: surfaceMode, for: capture) {
                self.removeSurveyPhoto(capture)
            }
        case .singlePhoto:
            return action(canReview && (surfaceMode == .compare || capture != nil)) { self.setPreviewLayout(.single) }
        case .compareHorizontally: return comparisonAction(.horizontal, from: window)
        case .compareVertically: return comparisonAction(.vertical, from: window)
        case .pinReference:
            return action(surfaceMode == .compare && canPinComparisonReference) { self.pinReference() }
        case .zoomIn, .zoomOut:
            guard surfaceMode == .grid, canReview else { return .unavailable }
            let direction = command == .zoomIn ? 1 : -1
            let range = ReviewPreferences.thumbnailSizeRange
            let size = contactSheetZoomSize
            let canStep = direction > 0 ? size < range.upperBound : size > range.lowerBound
            return action(canStep) { self.adjustContactSheetZoom(by: direction) }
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
        case .toggleTag:
            return markAction(canToggleReviewTag(surfaceMode: surfaceMode), in: surfaceMode, for: capture) {
                self.toggleReviewTag(surfaceMode: surfaceMode)
            }
        case .tag, .untag:
            let tagged = command == .tag
            return markAction(canSetReviewTag(tagged, surfaceMode: surfaceMode), in: surfaceMode, for: capture) {
                self.setReviewTag(tagged, surfaceMode: surfaceMode)
            }
        case .focusCaption:
            guard canReview, capture != nil || (tab?.selectedCaptures(in: surfaceMode).count ?? 0) > 1,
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
            guard let revealDetails = windowCommands(for: window)?.revealDetails else { return .unavailable }
            return action(canPasteEditorialMetadata(in: surfaceMode)) {
                revealDetails()
                self.pasteEditorialMetadata(surface: surfaceMode)
            }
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
    func exportAction(for photos: [PhotoCapture], mode: ReviewMode, slot: ExportDestinationSlot = .primary) -> ReviewCommandAction {
        .init(isEnabled: canBeginExport(for: photos), reason: "Choose photos available to export.") {
            self.beginExport(in: mode, selecting: slot, targets: photos)
        }
    }

    func systemPreviewAction(for photos: [PhotoCapture], in tab: ReviewTab) -> ReviewCommandAction {
        let lease = tab.lease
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
        .init(isEnabled: canMovePhotosToTrash(photos, in: tab), reason: "Select writable photos.") {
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
        return .init(isEnabled: ready && !arrivals.isEmpty, reason: "No new photos in this view.") {
            guard self.activeTab === tab, let newest = arrivals.last, tab.visibleArrivals.contains(newest) else { return }
            self.select(newest) { tab.revealArrivals(arrivals) }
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

    func markCommand(_ command: ShortcutCommand, targets: [PhotoCapture], tab: ReviewTab,
                     perform: @escaping () -> Void) -> ReviewCommandAction {
        let blocked = targets.first { !canWriteMetadata(for: $0, in: tab) || selectionMetadataWriteInProgress(for: $0) }
        let checked = !targets.isEmpty && targets.allSatisfy { capture in
            let entry = marksStore.entry(for: capture.id)
            if let rating = command.rating { return (requestedRating(for: capture.id) ?? entry.rating) == rating }
            return LocalLabel.effectiveClass(portable: entry.displayedLabel, local: entry.localMark?.label ?? .none) == command.color
        }
        let reason = blocked.map { transferBlock(for: $0) ?? sidecarWriteProblem(for: $0)
            ?? ($0.hasAmbiguousCompanions ? "Check ambiguous companion files." : "Metadata is unavailable for \($0.filename).") }
        return .init(isEnabled: !targets.isEmpty && blocked == nil, isChecked: checked, reason: reason, perform: perform)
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
    func comparisonAction(_ layout: ReviewPreviewLayout, from window: ReviewWindow) -> ReviewCommandAction {
        guard let tab = activeTab, tab.canReviewPhotos, !isQuitting, !hasReviewModal, !transferReconnectIsKey else {
            return .unavailable
        }
        let rotating = window == .preview && tab.mode == .compare
        let selected = layout == .survey ? tab.mode == .survey : rotating && tab.previewLayout == layout
        return .init(isEnabled: layout == .survey || rotating || canOpenComparison, isChecked: selected,
                     reason: "Choose two photos to compare.") {
            guard self.activeTab === tab else { return }
            self.setPreviewLayout(layout, from: window)
        }
    }

    func customSortAction(_ preset: ReviewCustomSortPreset, in tab: ReviewTab) -> ReviewCommandAction {
        let enabled = activeTab === tab && tab.canReviewPhotos && !isQuitting && !hasReviewModal && !transferReconnectIsKey
        return .init(isEnabled: enabled, isChecked: tab.sort == .custom && tab.customSortSlot == preset.slot,
                     reason: "Return to the open folder to sort photos.") {
            self.selectCustomSort(preset, in: tab)
        }
    }

    func metadataSaveAction(
        in mode: ReviewMode, displayed: PhotoCapture? = nil, advance: (@MainActor () -> Void)? = nil
    ) -> ReviewCommandAction {
        if let scope = selectionMetadataScope(in: mode) {
            guard displayed == nil, advance == nil, let session = selectionMetadataSession(for: scope) else {
                return .unavailable
            }
            if needsHiddenReview(session.draft) { return .init(isEnabled: false, reason: "Review hidden changes.") {} }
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
        guard let tab = activeTab, let photo = tab.focused(in: mode),
              displayed == nil || displayed == photo else { return .unavailable }
        let draft = inspectorDraft(for: photo)
        let marks = marksStore.entry(for: photo.id)
        let paste = editorialPastes[photo.id]
        let canAdvance = advance != nil && paste == nil && draft != nil && marks.error == nil
        let problem: String?
        if let paste, needsHiddenReview(paste.draft) { problem = "Review hidden changes." }
        else if draft?.invalidKeywordInput != nil { problem = "Check keyword quotes." }
        else if photo.hasAmbiguousCompanions { problem = "Check ambiguous companion files." }
        else if !canWriteMetadata(for: photo, in: tab) {
            problem = transferBlock(for: photo) ?? sidecarWriteProblem(for: photo) ?? "Metadata needs a writable folder."
        } else if marks.isPending && !(canAdvance && hasScheduledMetadataAutosave(for: photo)) {
            problem = "A save is in progress."
        } else if !canAdvance && !(paste?.draft.canApply ?? (draft?.isDirty == true)) {
            if let paste {
                problem = paste.draft.hasInvalidKeywords ? "Check keyword quotes." : "Check a field to apply."
            } else { problem = "No metadata changes to save." }
        } else { problem = nil }
        return .init(isEnabled: problem == nil, reason: problem) {
            guard self.activeTab === tab, tab.focused(in: mode) == photo, self.selectionMetadataScope(in: mode) == nil else { return }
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

    private func markAction(_ enabled: Bool, in surfaceMode: ReviewMode, for capture: PhotoCapture?,
                            _ perform: @escaping () -> Void) -> ReviewCommandAction {
        let tab = activeTab
        let usesSelection = tab?.marksSelection(in: surfaceMode)
        return action(enabled) {
            guard self.activeTab === tab, tab?.marksSelection(in: surfaceMode) == usesSelection,
                  self.permitsPreviewMark(in: surfaceMode, for: capture) else { return }
            perform()
        }
    }
}
