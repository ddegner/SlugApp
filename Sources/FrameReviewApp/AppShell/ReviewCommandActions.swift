import AppKit
import FrameReviewCore
import Observation
import SwiftUI

@MainActor
struct ReviewCommandAction {
    let isEnabled: Bool
    let isChecked: Bool
    let perform: () -> Void

    init(isEnabled: Bool, isChecked: Bool = false, perform: @escaping () -> Void) {
        self.isEnabled = isEnabled
        self.isChecked = isChecked
        self.perform = perform
    }

    var presentation: [Bool] { [isEnabled, isChecked] }

    static let unavailable = Self(isEnabled: false, perform: {})
}

@MainActor @Observable
final class ReviewShortcutSurfaces {
    enum Kind: Hashable {
        case canvas, metadata
    }

    private struct Registration {
        let owner: UUID
        let actions: [ShortcutCommand: ReviewCommandAction]
        let acceptsTextEditingShortcuts: Bool
        let revealDetails: (() -> Void)?
    }

    @ObservationIgnored private var registrations: [ReviewWindow: [Kind: Registration]] = [:]
    @ObservationIgnored private var refreshScheduled = false
    private var revision = 0

    func update(window: ReviewWindow, kind: Kind, owner: UUID, actions: [ShortcutCommand: ReviewCommandAction],
                acceptsTextEditingShortcuts: Bool = false, revealDetails: (() -> Void)? = nil) {
        let previous = registrations[window]?[kind]
        registrations[window, default: [:]][kind] = Registration(
            owner: owner, actions: actions, acceptsTextEditingShortcuts: acceptsTextEditingShortcuts,
            revealDetails: revealDetails
        )
        if previous?.actions.mapValues(\.presentation) != actions.mapValues(\.presentation)
            || previous?.acceptsTextEditingShortcuts != acceptsTextEditingShortcuts
            || (previous?.revealDetails == nil) != (revealDetails == nil) {
            scheduleRefresh()
        }
    }

    func remove(window: ReviewWindow, kind: Kind, owner: UUID) {
        guard registrations[window]?[kind]?.owner == owner else { return }
        registrations[window]?[kind] = nil
        scheduleRefresh()
    }

    func action(_ command: ShortcutCommand, in window: ReviewWindow) -> ReviewCommandAction? {
        _ = revision
        return registrations[window]?[.metadata]?.actions[command]
            ?? registrations[window]?[.canvas]?.actions[command]
    }

    func isChecked(_ command: ShortcutCommand, in window: ReviewWindow) -> Bool {
        action(command, in: window)?.isChecked == true
    }

    func acceptsMetadataTextShortcuts(in window: ReviewWindow, owner: UUID? = nil) -> Bool {
        _ = revision
        guard let registration = registrations[window]?[.metadata],
              owner == nil || registration.owner == owner
        else { return false }
        return registration.acceptsTextEditingShortcuts
    }

    func revealDetails(in window: ReviewWindow) -> (() -> Void)? {
        _ = revision
        return registrations[window]?[.canvas]?.revealDetails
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
    let kind: ReviewShortcutSurfaces.Kind
    let actions: [ShortcutCommand: ReviewCommandAction]
    var acceptsTextEditingShortcuts = false
    var revealDetails: (() -> Void)? = nil

    func makeNSView(context: Context) -> RegistrationView {
        RegistrationView(workspace: workspace, role: window, kind: kind)
    }

    func updateNSView(_ view: RegistrationView, context: Context) {
        view.actions = actions
        view.acceptsTextEditingShortcuts = acceptsTextEditingShortcuts
        view.revealDetails = revealDetails
        view.registerIfAttached()
    }

    static func dismantleNSView(_ view: RegistrationView, coordinator: ()) {
        view.unregister()
    }

    final class RegistrationView: NSView {
        private weak var workspace: Workspace?
        private let role: ReviewWindow
        private let kind: ReviewShortcutSurfaces.Kind
        private let owner = UUID()
        private var keyMonitor: Any?
        var actions: [ShortcutCommand: ReviewCommandAction] = [:]
        var acceptsTextEditingShortcuts = false
        var revealDetails: (() -> Void)?

        init(workspace: Workspace, role: ReviewWindow, kind: ReviewShortcutSurfaces.Kind) {
            self.workspace = workspace
            self.role = role
            self.kind = kind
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
                window: role, kind: kind, owner: owner, actions: actions,
                acceptsTextEditingShortcuts: acceptsTextEditingShortcuts, revealDetails: revealDetails
            )
            if kind == .metadata, keyMonitor == nil {
                keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                    self?.routeMetadataTextShortcut(event) == true ? nil : event
                }
            }
        }

        func unregister() {
            if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
            keyMonitor = nil
            workspace?.reviewShortcutSurfaces.remove(window: role, kind: kind, owner: owner)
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
        case .findByFilename, .recheckFolder, .rename,
             .copyPhotos, .exportPhotos, .openInEditor, .batchTemplate, .toggleFolders,
             .toggleDetails, .togglePanels, .folderBack, .folderForward:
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
    func shortcutHelp(_ title: String, for command: ShortcutCommand) -> String {
        guard let chord = shortcutLibrary.binding(for: command) else { return title }
        return "\(title) (\(chord.displayLabel))"
    }

    func permitsPreviewMark(in surfaceMode: ReviewMode?, for capture: PhotoCapture?) -> Bool {
        guard (surfaceMode ?? activeTab?.mode) != .grid else { return true }
        if let window = previewWindow, let tab = activeTab, let capture, let current = tab.focused,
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
              reviewShortcutSurfaces.acceptsMetadataTextShortcuts(in: role, owner: owner),
              let chord = ShortcutChord(event: event)
        else { return false }
        let mode: ReviewMode = role == .contactSheet ? .grid : activeTab?.mode == .compare ? .compare : .preview
        return routeReviewKey(ReviewKeyEvent(chord: chord, repeating: event.isARepeat),
                              surface: .metadata, mode: mode)
    }

    func reviewCommandAction(_ command: ShortcutCommand, surfaceMode: ReviewMode) -> ReviewCommandAction {
        guard !isQuitting else { return .unavailable }
        switch command {
        case .showLog: return action { self.openJobLog() }
        case .showShortcutHelp:
            return action(presentShortcutHelp != nil) { self.presentShortcutHelp?() }
        default: break
        }
        guard !hasReviewModal, !transferReconnectIsKey else { return .unavailable }
        let window: ReviewWindow = surfaceMode == .grid ? .contactSheet : .preview
        if command.scope == .preview, window != .preview { return .unavailable }
        if command.scope == .contactSheet, window != .contactSheet { return .unavailable }
        if let override = reviewShortcutSurfaces.action(command, in: window) { return override }
        if let override = windowCommands(for: window)?.action(command) { return override }

        let tab = activeTab
        let canReview = tab?.canReviewPhotos == true
        let capture = focusedCapture
        if let filter = command.filter {
            return action(canReview) { self.applyReviewFilter(filter) }
        }
        if let rating = command.rating {
            return markAction(canReview && capture != nil, in: surfaceMode, for: capture) {
                self.rate(rating, surfaceMode: surfaceMode)
            }
        }
        if let color = command.color {
            return markAction(canReview && capture != nil, in: surfaceMode, for: capture) {
                self.setLabel(color, surfaceMode: surfaceMode)
            }
        }
        if let sort = command.sort, let tab, canReview {
            return action { self.reviewSetting(\.sort, in: tab).wrappedValue = sort }
        }
        if let format = command.embed {
            return action(canEmbedMetadata(in: format)) { self.requestMetadataEmbedding(in: format) }
        }

        switch command {
        case .openFolder: return action { self.openFolder() }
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
        case .rename: return action(canRename) { self.beginRename(in: window) }
        case .copyPhotos: return action(canBeginCopyPhotos) { self.beginCopyPhotos() }
        case .exportPhotos: return action(canBeginExport) { self.beginExport() }
        case .openInEditor: return action(canOpenInEditor) { self.openInEditor() }
        case .revealInFinder:
            guard let capture, canReview else { return .unavailable }
            return action { NSWorkspace.shared.activateFileViewerSelecting([capture.primary.url]) }
        case .moveToTrash:
            guard let tab else { return .unavailable }
            let photos = photoTrashTargets(in: surfaceMode)
            return action(canMovePhotosToTrash(photos, in: tab)) {
                self.requestPhotoTrash(photos, in: tab, window: window)
            }
        case .deselectPhotos:
            return action(canReview && tab?.selection.isEmpty == false) { self.clearSelection(surfaceMode: surfaceMode) }
        case .findByFilename: return action(canReview) { self.findFilename() }
        case .singlePhoto:
            return action(canReview && (surfaceMode == .compare || capture != nil)) { self.setPreviewLayout(.single) }
        case .compareHorizontally:
            return action(canReview && (surfaceMode == .compare || canOpenComparison)) { self.setPreviewLayout(.horizontal) }
        case .compareVertically:
            return action(canReview && (surfaceMode == .compare || canOpenComparison)) { self.setPreviewLayout(.vertical) }
        case .pinReference:
            return action(surfaceMode == .compare && canPinComparisonReference) { self.pinReference() }
        case .zoomIn, .zoomOut:
            let direction = command == .zoomIn ? 1 : -1
            let range = ReviewPreferences.thumbnailSizeRange
            let canStep = direction > 0 ? preferences.thumbnailSize < range.upperBound
                : preferences.thumbnailSize > range.lowerBound
            return action(surfaceMode == .grid && canReview && canStep) { self.adjustContactSheetZoom(by: direction) }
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
            guard canReview, capture != nil || currentSelection.count > 1,
                  let revealDetails = windowCommands(for: window)?.revealDetails ?? reviewShortcutSurfaces.revealDetails(in: window)
            else { return .unavailable }
            return action {
                revealDetails()
                self.captionFocusRequest = (window, UUID())
            }
        case .copyMetadata:
            return action(canCopyEditorialMetadata) { self.copyEditorialMetadata() }
        case .pasteMetadata:
            guard let revealDetails = windowCommands(for: window)?.revealDetails ?? reviewShortcutSurfaces.revealDetails(in: window) else { return .unavailable }
            return action(canPasteEditorialMetadata) {
                revealDetails()
                self.pasteEditorialMetadata()
            }
        case .saveMetadata:
            guard selectionMetadataScope == nil, let capture, canReview, tab?.canWrite == true,
                  inspectorDraft(for: capture)?.isDirty == true || editorialPastes[capture.id] != nil,
                  !marksStore.entry(for: capture.id).isPending,
                  transferBlock(for: capture) == nil, sidecarWriteProblem(for: capture) == nil else { return .unavailable }
            return action { self.saveMetadata(capture, surfaceMode: surfaceMode) }
        case .batchTemplate:
            return action(tab?.canWrite == true && canReview && capture != nil) { self.templateEditorWindow = window }
        default:
            return .unavailable
        }
    }

    private func action(_ enabled: Bool = true, _ perform: @escaping () -> Void) -> ReviewCommandAction {
        ReviewCommandAction(isEnabled: enabled, perform: perform)
    }

    private func markAction(_ enabled: Bool, in surfaceMode: ReviewMode, for capture: PhotoCapture?,
                            _ perform: @escaping () -> Void) -> ReviewCommandAction {
        action(enabled) {
            guard self.permitsPreviewMark(in: surfaceMode, for: capture) else { return }
            perform()
        }
    }
}
