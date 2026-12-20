import AppKit
import FrameReviewCore
import SwiftUI

/// Frozen menu targets survive metadata departure prompts without retargeting a different photo.
@MainActor
struct FrozenMenuTarget {
    let workspace: Workspace
    let tab: ReviewTab
    let target: PreviewMarkTarget
    let lease: FolderLease

    init(workspace: Workspace, tab: ReviewTab, target: PreviewMarkTarget, lease: FolderLease) {
        self.workspace = workspace
        self.tab = tab
        self.target = target
        self.lease = lease
    }

    init(workspace: Workspace, tab: ReviewTab, capture: PhotoCapture) {
        self.init(workspace: workspace, tab: tab, target: PreviewMarkTarget(tab: tab, capture: capture), lease: tab.lease)
    }

    func resolveVisible(noticeOnMissing: String? = nil) -> PhotoCapture? {
        guard !workspace.hasReviewModal, workspace.activeTab === tab, tab.lease === lease else { return nil }
        guard let capture = target.captureIfVisible(in: tab) else {
            if let noticeOnMissing { workspace.notice = noticeOnMissing }
            return nil
        }
        return capture
    }

    func isStillFocused(_ capture: PhotoCapture, in window: ReviewWindow = .preview) -> Bool {
        let focused = window == .preview ? tab.previewFocused : tab.focused
        return workspace.activeTab === tab && tab.lease === lease
            && focused?.id == capture.id && focused?.primary.url == capture.primary.url
    }

    func choosePreviewFrame(opensReference: Bool = false, modifiers: NSEvent.ModifierFlags = []) {
        guard let capture = resolveVisible() else { return }
        let extendsSelection = !modifiers.intersection([.shift, .command]).isEmpty
        let opensPin = opensReference && !extendsSelection && tab.mode == .compare && tab.reference == capture.id
        guard opensPin || tab.isCandidate(capture, in: tab.previewMode) else { return }
        if opensPin { workspace.setPreviewLayout(.single) }
        tab.inspect(capture.id, in: tab.previewMode)
        workspace.loadFocusedMetadata()
    }
}

@MainActor
struct PhotoContextActions {
    enum Action {
        case preview, survey, tag, rate(Int), color(LocalLabel), resetSurveyRows
        case copyMetadata, pasteMetadata, batchTemplate
        case export, systemPreview, rename, reveal, trash
    }

    struct Item {
        let title: String
        let action: Action
        let command: ReviewCommandAction
        var enabled: Bool { command.isEnabled }
        var checked: Bool? {
            switch action {
            case .rate, .color: command.isChecked
            default: nil
            }
        }

        var systemImage: String? {
            if case .trash = action { return "trash" }
            return nil
        }
    }

    enum Entry {
        case item(Item)
        case submenu(String, [Item])
        case separator
    }

    let workspace: Workspace
    let tab: ReviewTab
    let capture: PhotoCapture
    let window: ReviewWindow
    let captures: [PhotoCapture]
    let revealTargets: [PhotoCapture]
    private let frozen: FrozenMenuTarget
    private let marksSelection: Bool
    private let tagPhotos: Bool
    private let mode: ReviewMode
    private var markTargetReady: Bool {
        if marksSelection || mode == .grid { return true }
        return frozen.isStillFocused(capture, in: window)
            && (mode != .compare || tab.reference != capture.id)
            && workspace.previewWindow != nil
            && workspace.previewPresentation.window === workspace.previewWindow
            && workspace.previewPresentation.readyTarget == frozen.target
    }

    private var markingTargets: [PhotoCapture] { marksSelection ? captures : [capture] }

    init(workspace: Workspace, tab: ReviewTab, capture: PhotoCapture, window: ReviewWindow = .preview) {
        self.workspace = workspace
        self.tab = tab
        self.capture = capture
        self.window = window
        frozen = FrozenMenuTarget(workspace: workspace, tab: tab, capture: capture)
        mode = window == .preview ? tab.previewMode : .grid
        let positions = window == .preview ? tab.previewPosition : tab.position
        captures = positions[capture.id] == nil ? [capture] : workspace.capturesForDragging(capture, in: mode)
        revealTargets = workspace.fileTargets(in: mode, scope: .copyOrReveal, clicked: capture)
        marksSelection = tab.marksSelection(in: mode)
        tagPhotos = (marksSelection ? captures : [capture]).contains { workspace.marksStore.entry(for: $0.id).isTagged == false }
    }

    var entries: [Entry] {
        let count = captures.count
        let subject = count == 1 ? "Photo" : "\(count) Photos"
        func item(_ title: String, _ action: Action) -> Item {
            Item(title: title, action: action, command: command(for: action))
        }
        var layout: [Entry] = [.item(item("Preview", .preview))]
        if window == .contactSheet || tab.mode != .survey {
            layout.append(.item(item(ShortcutCommand.survey.title, .survey)))
        } else if tab.survey.grouping.rows != nil {
            layout.append(.item(item(workspace.resetLightTableGroupsTitle, .resetSurveyRows)))
        }
        return layout + [
            .item(item(ShortcutCommand.exportPhotos.title, .export)),
            .item(item(ShortcutCommand.systemPreview.title, .systemPreview)),
            .item(item(ShortcutCommand.revealInFinder.title, .reveal)),
            .separator,
            .item(item("Rename \(subject)…", .rename)),
            .item(item(count == 1 ? "Copy Metadata" : "Copy Metadata from This Photo", .copyMetadata)),
            .item(item(count == 1 ? "Paste Metadata" : "Paste Metadata to \(subject)", .pasteMetadata)),
            .item(item("Batch Template…", .batchTemplate)),
            .separator,
            .item(item("\(tagPhotos ? "Tag" : "Untag") \(markingTargets.count == 1 ? "Frame" : subject)", .tag)),
            .submenu("Set Rating", ShortcutCommand.ratingCommands.compactMap { command in
                command.rating.map { item(command.title, .rate($0)) }
            }),
            .submenu("Set Color Label", ShortcutCommand.colorCommands.compactMap { command in
                command.color.map { item(command.title, .color($0)) }
            }),
            .separator,
            .item(item(count == 1 ? "Move to Trash" : "Move \(subject) to Trash", .trash)),
        ]
    }

    // Resolve the clicked group without changing the live selection just to validate the menu.
    private func command(for action: Action) -> ReviewCommandAction {
        let canSelect = (window == .preview ? tab.previewPosition : tab.position)[capture.id] != nil
        let enabled: Bool
        switch action {
        case .survey: return surveyAction
        case .resetSurveyRows: return workspace.reviewCommandAction(.resetLightTable, surfaceMode: mode)
        case .export: return canSelect ? workspace.exportAction(for: captures, mode: mode) : .unavailable
        case .rename: return canSelect ? workspace.renameAction(for: captures, in: tab, window: window) : .unavailable
        case .copyMetadata: return workspace.copyMetadataAction(for: capture)
        case .pasteMetadata:
            enabled = canSelect && workspace.editorialClipboard != nil
                && captures.allSatisfy { workspace.canWriteMetadata(for: $0, in: tab) }
        case .batchTemplate: enabled = canSelect && tab.canWrite && workspace.windowCommands(for: window)?.revealDetails != nil
        case .tag: enabled = markTargetReady && canSelect && markingTargets.allSatisfy { workspace.canWriteMetadata(for: $0, in: tab) }
        case .preview: enabled = canSelect
        case .trash: return workspace.photoTrashAction(for: captures, in: tab, window: window)
        case .systemPreview: return workspace.systemPreviewAction(for: captures, in: tab)
        case .reveal: enabled = !revealTargets.isEmpty
        case .rate, .color:
            let command: ShortcutCommand?
            if case .rate(let rating) = action { command = ShortcutCommand.ratingCommands.first { $0.rating == rating } }
            else if case .color(let label) = action { command = ShortcutCommand.colorCommands.first { $0.color == label } }
            else { command = nil }
            guard markTargetReady, canSelect, let command else { return .unavailable }
            return workspace.markCommand(command, targets: markingTargets, tab: tab) { execute(action) }
        }
        let reason: String?
        if enabled { reason = nil }
        else if !canSelect { reason = "Select an editable photo in this view." }
        else {
            reason = switch action {
            case .pasteMetadata: workspace.editorialClipboard == nil ? "Copy metadata first." : "Select writable photos."
            case .batchTemplate: "Select writable photos."
            case .tag: "Tags need a writable folder."
            default: "Unavailable in the current view."
            }
        }
        return ReviewCommandAction(isEnabled: enabled, reason: reason) { execute(action) }
    }

    func perform(_ action: Action) {
        guard targetsAreCurrent else { return }
        command(for: action).perform()
    }

    private func execute(_ action: Action) {
        switch action {
        case .survey:
            let command = surveyAction
            if command.isEnabled { command.perform() }
        case .resetSurveyRows: workspace.resetSurveyRows()
        case .copyMetadata, .systemPreview, .trash, .export, .rename: return
        case .reveal: workspace.revealPhotos(revealTargets)
        case .tag: mark(.tag(tagPhotos))
        case .rate(let rating): mark(.rating(rating))
        case .color(let label): mark(.label(label))
        case .preview:
            frozen.choosePreviewFrame(opensReference: true)
            if mode == .survey { workspace.inspectSurvey() } else { workspace.openPreview() }
        case .pasteMetadata, .batchTemplate:
            // These editors display a live selection. Presenting one intentionally navigates.
            withEditorSelection {
                switch action {
                case .pasteMetadata: pasteMetadata()
                case .batchTemplate:
                    if tab.canWrite { workspace.showBatchTemplate(in: window) }
                default: break
                }
            }
        }
    }

    private func mark(_ value: ReviewMarkValue) {
        guard markTargetReady, marksSelection == tab.marksSelection(in: mode) else { return }
        if mode == .grid {
            // A contextual edit is independent of the live selection, including a pinned reference.
            workspace.registerReviewMark(value, for: markingTargets, in: tab, mode: mode)
        } else {
            workspace.submitReviewMark(value, surfaceMode: mode, expecting: markingTargets)
        }
    }

    private var surveyAction: ReviewCommandAction {
        workspace.reviewCommandAction(.survey, surfaceMode: mode)
    }

    private var targetsAreCurrent: Bool {
        guard !workspace.hasReviewModal, !workspace.isQuitting, workspace.activeTab === tab,
              tab.lease === frozen.lease, tab.canReviewPhotos, !captures.isEmpty else { return false }
        guard window != .preview || tab.previewMode == mode else { return false }
        let positions = mode == .survey ? tab.survey.position : tab.position
        let visibleTargets = captures.allSatisfy {
            tab.byID[$0.id] == $0 && (positions[$0.id] != nil || mode == .compare && tab.reference == $0.id)
        }
        let ids = Set(captures.map(\.id))
        guard visibleTargets, captures.count == 1 || tab.selectedIDs(in: mode) == ids else {
            workspace.notice = "The photos changed. Open their menu and try again."
            return false
        }
        return true
    }

    private func withEditorSelection(_ perform: @escaping @MainActor () -> Void) {
        let inSurvey = window == .preview && tab.mode == .survey
        guard (inSurvey ? tab.survey.position : tab.position)[capture.id] != nil else { return }
        let opensPin = window == .preview && tab.mode == .compare && tab.reference == capture.id
        let complete: @MainActor () -> Void = {
            guard self.targetsAreCurrent, self.marksSelection == self.tab.marksSelection(in: self.mode),
                  self.frozen.isStillFocused(self.capture, in: self.window),
                  self.tab.selectedIDs(in: self.mode) == Set(self.captures.map(\.id)) else { return }
            if opensPin { self.workspace.setPreviewLayout(.single) }
            perform()
        }
        if tab.selectedIDs(in: mode) == Set(captures.map(\.id)) {
            tab.cancelPendingReviewPosition()
            if inSurvey { tab.survey.focus = capture.id }
            if tab.position[capture.id] != nil { tab.focus = capture.id }
            workspace.loadFocusedMetadata()
            complete()
        } else {
            workspace.select(capture.id, modifiers: [], surfaceMode: inSurvey ? .survey : .grid, afterSelection: complete)
        }
    }

    private func pasteMetadata() {
        workspace.windowCommands(for: window)?.revealDetails?()
        Task { @MainActor in
            if captures.count == 1 { await workspace.focusedMetadataTask?.value }
            guard targetsAreCurrent, frozen.isStillFocused(capture, in: window),
                  tab.selectedIDs(in: mode) == Set(captures.map(\.id)) else { return }
            if workspace.canPasteEditorialMetadata(in: mode) {
                workspace.pasteEditorialMetadata(surface: mode)
            } else {
                workspace.notice = "The selected photos aren’t ready to receive metadata. Check their metadata in Details."
            }
        }
    }
}

struct PhotoContextMenu: View {
    let actions: PhotoContextActions

    var body: some View {
        let entries = actions.entries
        ForEach(entries.indices, id: \.self) { index in
            switch entries[index] {
            case .item(let item): button(item)
            case .separator: Divider()
            case .submenu(let title, let items):
                Menu(title) {
                    ForEach(items, id: \.title) { button($0) }
                }
                .disabled(!items.contains(where: \.enabled))
            }
        }
    }

    @ViewBuilder private func button(_ item: PhotoContextActions.Item) -> some View {
        Group {
            if let checked = item.checked {
                Toggle(item.title, isOn: Binding(get: { checked }, set: { _ in actions.perform(item.action) }))
            } else if let symbol = item.systemImage {
                Button(item.title, systemImage: symbol) { actions.perform(item.action) }
                    .labelStyle(.titleAndIcon)
            } else {
                Button(item.title) { actions.perform(item.action) }
            }
        }
        .help(item.command.disabledReason ?? item.title)
        .accessibilityHint(item.command.disabledReason ?? "")
        .disabled(!item.enabled)
    }
}
