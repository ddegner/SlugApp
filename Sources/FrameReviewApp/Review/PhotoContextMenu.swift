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

    func choosePreviewFrame(opensReference: Bool = false, modifiers: NSEvent.ModifierFlags = [],
                            afterChoice: (@MainActor () -> Void)? = nil) {
        guard let capture = resolveVisible() else { return }
        let extendsSelection = !modifiers.intersection([.shift, .command]).isEmpty
        let opensPin = opensReference && !extendsSelection && tab.mode == .compare && tab.reference == capture.id
        guard opensPin || tab.isCandidate(capture, in: tab.previewMode) else { return }
        if workspace.deferPhotoCommand(retaining: [capture], in: tab,
            when: tab.previewFocus != capture.id || opensPin || afterChoice != nil,
            resume: { [weak workspace, weak tab] photos in
                guard let workspace, let tab else { return }
                FrozenMenuTarget(workspace: workspace, tab: tab, capture: photos[0])
                    .choosePreviewFrame(opensReference: opensReference, modifiers: modifiers, afterChoice: afterChoice)
            }
        ) { return }
        if opensPin { workspace.setPreviewLayout(.single) }
        tab.inspect(capture.id, in: tab.previewMode)
        workspace.loadFocusedMetadata()
        afterChoice?()
    }
}

@MainActor
struct PhotoContextActions {
    struct Item {
        let title: String
        let action: ShortcutCommand
        let command: ReviewCommandAction
        var enabled: Bool { command.isEnabled }
        var checked: Bool? { action.rating != nil || action.color != nil ? command.isChecked : nil }
        var systemImage: String? { action == .moveToTrash ? "trash" : nil }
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
    private let frozen: FrozenMenuTarget
    private let usesThumbnailSelection: Bool
    private let filmstrip: Bool
    private let mode: ReviewMode
    private let markingTargets: [PhotoCapture]

    init(workspace: Workspace, tab: ReviewTab, capture: PhotoCapture, window: ReviewWindow = .preview, filmstrip: Bool = false) {
        self.workspace = workspace
        self.tab = tab
        self.capture = capture
        self.window = window
        frozen = FrozenMenuTarget(workspace: workspace, tab: tab, capture: capture)
        mode = window == .preview ? tab.previewMode : .grid
        self.filmstrip = filmstrip
        captures = filmstrip ? [capture] : workspace.fileTargets(in: mode, clicked: capture)
        usesThumbnailSelection = tab.usesThumbnailSelection(in: mode)
        markingTargets = tab.isCandidate(capture, in: mode) ? captures : []
    }

    var entries: [Entry] {
        let count = captures.count
        let subject = count == 1 ? "Photo" : "\(count) Photos"
        let editSubject = markingTargets.count == 1 ? "Photo" : subject
        let mark: (ShortcutCommand) -> ReviewCommandAction = canSelect
            ? workspace.markCommands(targets: markingTargets, tab: tab, mode: mode) : { _ in .unavailable }
        let tag = mark(.toggleTag)
        func markItem(_ command: ShortcutCommand) -> Item {
            Item(title: command.title, action: command, command: mark(command))
        }
        let export = command(for: .exportPhotos)
        let preview = command(for: .systemPreview)
        let reveal = command(for: .revealInFinder)
        let tagTitle = "\(tag.isChecked ? "Untag" : "Tag") \(editSubject)"
        func item(_ title: String, _ action: ShortcutCommand) -> Item {
            Item(title: title, action: action, command: command(for: action))
        }
        var layout: [Entry] = [.item(item("Preview", .showPreview))]
        if window == .contactSheet || tab.mode != .survey {
            layout.append(.item(item(ShortcutCommand.survey.title, .survey)))
        } else if tab.survey.grouping.rows != nil {
            layout.append(.item(item(workspace.resetLightTableGroupsTitle, .resetLightTable)))
        }
        layout.append(contentsOf: [
            .item(Item(title: export.title ?? ShortcutCommand.exportPhotos.title, action: .exportPhotos, command: export)),
            .item(Item(title: preview.title ?? ShortcutCommand.systemPreview.title, action: .systemPreview, command: preview)),
            .item(Item(title: reveal.title ?? ShortcutCommand.revealInFinder.title, action: .revealInFinder, command: reveal)),
            .separator,
            .item(item("Rename \(editSubject)…", .rename)),
            .item(item(count == 1 ? "Copy Metadata" : "Copy Metadata from This Photo", .copyMetadata)),
            .item(item(count == 1 ? "Paste Metadata" : "Paste Metadata to \(subject)", .pasteMetadata)),
        ])
        if usesThumbnailSelection && !filmstrip { layout.append(.item(item("Batch Template…", .batchTemplate))) }
        return layout + [
            .separator,
            .item(Item(title: tagTitle, action: .toggleTag, command: tag)),
            .submenu("Set Rating", ShortcutCommand.ratingCommands.map(markItem)),
            .submenu("Set Color Label", ShortcutCommand.colorCommands.map(markItem)),
            .separator,
            .item(item(tab.isRemote ? RemoteFileJobKind.trash.title :
                markingTargets.count == 1 ? "Move to Trash" : "Move \(subject) to Trash", .moveToTrash)),
        ]
    }

    private var canSelect: Bool {
        tab.positions(in: mode)[capture.id] != nil || (mode == .compare && tab.reference == capture.id)
    }

    // Resolve the clicked group without changing the live selection just to validate the menu.
    private func command(for action: ShortcutCommand) -> ReviewCommandAction {
        if tab.isRemote && ![.showPreview, .survey, .systemPreview, .rename, .moveToTrash, .copyMetadata, .pasteMetadata, .batchTemplate, .exportPhotos, .revealInFinder].contains(action) { return .unavailable }
        switch action {
        case .survey, .resetLightTable: return workspace.reviewCommandAction(action, surfaceMode: mode)
        case .exportPhotos: return canSelect ? workspace.exportAction(in: mode, clicked: capture) : .unavailable
        case .rename: return canSelect ? workspace.renameAction(for: markingTargets, in: tab, window: window) : .unavailable
        case .moveToTrash: return canSelect ? workspace.photoTrashAction(for: markingTargets, in: tab, window: window) : .unavailable
        case .copyMetadata: return workspace.copyMetadataAction(for: capture)
        case .systemPreview: return workspace.systemPreviewAction(for: captures, in: tab)
        case .revealInFinder:
            return workspace.finderAction(.reveal, photos: captures, in: tab)
        case .showPreview:
            return .init(isEnabled: canSelect) {
                if mode == .survey { frozen.choosePreviewFrame { [weak owner = workspace] in owner?.inspectSurvey() } }
                else { workspace.presentOnePhoto(capture, in: tab) }
            }
        case .pasteMetadata:
            guard canSelect else { return .unavailable }
            return workspace.pasteMetadataAction(in: mode, clicked: captures) { clipboard in
                let current = tab.selectedIDs(in: mode)
                let keepSelection = filmstrip || !usesThumbnailSelection || current.isEmpty
                let selection: Set<String> = keepSelection ? current : [capture.id]
                withEditorSelection(selection) { actions, selection, editor in
                    actions.pasteMetadata(clipboard, selection: selection, in: editor)
                }
            }
        case .batchTemplate:
            let writable = tab.isRemote
                ? workspace.serverReview?.canEdit == true && workspace.serverReview?.supportsBatchTemplates == true
                : tab.canWrite
            let canEdit = canSelect && writable && workspace.windowCommands(for: window)?.revealDetails != nil
            return .init(isEnabled: canEdit, reason: "Select writable photos.") {
                withEditorSelection(Set(captures.map(\.id))) { actions, _, _ in
                    actions.workspace.showBatchTemplate(in: actions.window)
                }
            }
        default: return .unavailable
        }
    }

    func perform(_ item: Item) {
        guard targetsAreCurrent(in: mode) else { return }
        item.command.perform()
    }

    private func targetsAreCurrent(in mode: ReviewMode) -> Bool {
        guard !workspace.reviewInteractionBlocked, workspace.activeTab === tab,
              tab.lease === frozen.lease, tab.canReviewPhotos, !captures.isEmpty else { return false }
        guard window != .preview || tab.previewMode == mode else { return false }
        let positions = tab.positions(in: mode)
        let visibleTargets = captures.allSatisfy {
            tab.byID[$0.id] == $0 && (positions[$0.id] != nil || mode == .compare && tab.reference == $0.id)
        }
        guard visibleTargets else {
            workspace.notice = "The photos changed. Open their menu and try again."
            return false
        }
        return true
    }

    private func withEditorSelection(
        _ selection: Set<String>, perform: @escaping @MainActor (PhotoContextActions, Set<String>, ReviewMode) -> Void
    ) {
        guard canSelect else { return }
        let includesClick = selection.contains(capture.id)
        if workspace.deferPhotoCommand(
            retaining: [capture] + selection.subtracting([capture.id]).compactMap { tab.byID[$0] },
            in: tab, window: window,
            resume: { [weak workspace, weak tab, window, mode, usesThumbnailSelection, filmstrip] photos in
                guard let workspace, let tab else { return }
                let actions = PhotoContextActions(workspace: workspace, tab: tab, capture: photos[0], window: window, filmstrip: filmstrip)
                let updated = Set(photos.dropFirst(includesClick ? 0 : 1).map(\.id))
                guard actions.mode == mode, actions.usesThumbnailSelection == usesThumbnailSelection, updated.count == selection.count else { return }
                actions.withEditorSelection(updated, perform: perform)
            }
        ) { return }
        let inSurvey = mode == .survey
        if mode == .compare, tab.reference == capture.id {
            workspace.presentOnePhoto(capture, in: tab)
            guard tab.mode == .preview, tab.focused == capture else { return }
            perform(self, selection, .preview)
            return
        }
        if filmstrip && inSurvey {
            tab.inspect(capture.id, in: mode)
            workspace.inspectSurvey()
            guard tab.survey.isInspecting, tab.survey.focused == capture else { return }
            perform(self, selection, mode)
            return
        }
        let complete: @MainActor () -> Void = {
            guard self.targetsAreCurrent(in: self.mode), self.usesThumbnailSelection == self.tab.usesThumbnailSelection(in: self.mode),
                  self.frozen.isStillFocused(self.capture, in: self.window),
                  self.tab.selectedIDs(in: self.mode) == selection else { return }
            perform(self, selection, self.mode)
        }
        if tab.selectedIDs(in: mode) == selection {
            tab.cancelPendingReviewPosition()
            if inSurvey { tab.survey.focus = capture.id }
            if tab.position[capture.id] != nil { tab.focus = capture.id }
            workspace.loadFocusedMetadata()
            complete()
        } else if selection == [capture.id] {
            workspace.select(capture.id, modifiers: [], surfaceMode: inSurvey ? .survey : .grid, afterSelection: complete)
        }
    }

    private func pasteMetadata(_ clipboard: EditorialClipboard, selection: Set<String>, in mode: ReviewMode) {
        let generation = tab.navigationGeneration
        Task { @MainActor in
            await workspace.focusedMetadataTask?.value
            guard targetsAreCurrent(in: mode), tab.navigationGeneration == generation,
                  frozen.isStillFocused(capture, in: window),
                  tab.selectedIDs(in: mode) == selection else { return }
            workspace.pasteAfterFocus(clipboard, to: capture, in: mode, tab: tab)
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
                Toggle(item.title, isOn: Binding(get: { checked }, set: { _ in actions.perform(item) }))
            } else if let symbol = item.systemImage {
                Button(item.title, systemImage: symbol) { actions.perform(item) }
                    .labelStyle(.titleAndIcon)
            } else {
                Button(item.title) { actions.perform(item) }
            }
        }
        .help(item.command.disabledReason ?? item.title)
        .accessibilityHint(item.command.disabledReason ?? "")
        .disabled(!item.enabled)
    }
}
