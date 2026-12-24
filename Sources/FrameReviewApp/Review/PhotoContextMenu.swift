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
        if workspace.deferSelectionMetadataDeparture(in: tab.id,
            when: tab.previewFocus != capture.id || opensPin || afterChoice != nil,
            resume: { choosePreviewFrame(opensReference: opensReference, modifiers: modifiers, afterChoice: afterChoice) }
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
    let revealTargets: [PhotoCapture]
    private let frozen: FrozenMenuTarget
    private let marksSelection: Bool
    private let mode: ReviewMode
    private var markTargetReady: Bool {
        if marksSelection || mode == .grid { return true }
        return frozen.isStillFocused(capture, in: window)
            && (mode != .compare || tab.reference != capture.id)
            && workspace.previewWindow != nil
            && workspace.previewPresentation.window === workspace.previewWindow
            && workspace.previewPresentation.readyTarget == frozen.target
    }

    private let markingTargets: [PhotoCapture]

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
        markingTargets = workspace.fileTargets(in: mode, scope: .marks, clicked: capture)
    }

    var entries: [Entry] {
        let count = captures.count
        let subject = count == 1 ? "Photo" : "\(count) Photos"
        let editSubject = markingTargets.count == 1 ? "Photo" : subject
        let tag = command(for: .toggleTag)
        let export = command(for: .exportPhotos)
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
        return layout + [
            .item(Item(title: export.title ?? ShortcutCommand.exportPhotos.title, action: .exportPhotos, command: export)),
            .item(item(ShortcutCommand.systemPreview.title, .systemPreview)),
            .item(item(ShortcutCommand.revealInFinder.title, .revealInFinder)),
            .separator,
            .item(item("Rename \(editSubject)…", .rename)),
            .item(item(count == 1 ? "Copy Metadata" : "Copy Metadata from This Photo", .copyMetadata)),
            .item(item(count == 1 ? "Paste Metadata" : "Paste Metadata to \(subject)", .pasteMetadata)),
            .item(item("Batch Template…", .batchTemplate)),
            .separator,
            .item(Item(title: tagTitle, action: .toggleTag, command: tag)),
            .submenu("Set Rating", ShortcutCommand.ratingCommands.map { item($0.title, $0) }),
            .submenu("Set Color Label", ShortcutCommand.colorCommands.map { item($0.title, $0) }),
            .separator,
            .item(item(markingTargets.count == 1 ? "Move to Trash" : "Move \(subject) to Trash", .moveToTrash)),
        ]
    }

    // Resolve the clicked group without changing the live selection just to validate the menu.
    private func command(for action: ShortcutCommand) -> ReviewCommandAction {
        let canSelect = (window == .preview ? tab.previewPosition : tab.position)[capture.id] != nil
        switch action {
        case .survey, .resetLightTable: return workspace.reviewCommandAction(action, surfaceMode: mode)
        case .exportPhotos: return canSelect ? workspace.exportAction(in: mode, clicked: capture) : .unavailable
        case .rename: return canSelect ? workspace.renameAction(for: markingTargets, in: tab, window: window) : .unavailable
        case .moveToTrash: return canSelect ? workspace.photoTrashAction(for: markingTargets, in: tab, window: window) : .unavailable
        case .copyMetadata: return workspace.copyMetadataAction(for: capture)
        case .systemPreview: return workspace.systemPreviewAction(for: captures, in: tab)
        case .revealInFinder:
            return .init(isEnabled: !revealTargets.isEmpty) { workspace.revealPhotos(revealTargets) }
        case .showPreview:
            return .init(isEnabled: canSelect) {
                frozen.choosePreviewFrame(opensReference: true) {
                    if mode == .survey { workspace.inspectSurvey() } else { workspace.openPreview() }
                }
            }
        case .pasteMetadata:
            let canPaste = canSelect && workspace.editorialClipboard != nil
                && captures.allSatisfy { workspace.canWriteMetadata(for: $0, in: tab) }
            return .init(isEnabled: canPaste, reason: workspace.editorialClipboard == nil
                         ? "Copy metadata first." : "Select writable photos.") {
                withEditorSelection(pasteMetadata)
            }
        case .batchTemplate:
            let canEdit = canSelect && tab.canWrite && workspace.windowCommands(for: window)?.revealDetails != nil
            return .init(isEnabled: canEdit, reason: "Select writable photos.") {
                withEditorSelection { workspace.showBatchTemplate(in: window) }
            }
        default:
            guard action == .toggleTag || action.rating != nil || action.color != nil,
                  markTargetReady, canSelect else { return .unavailable }
            return workspace.markCommand(action, targets: markingTargets, tab: tab, mode: mode)
        }
    }

    func perform(_ item: Item) {
        guard targetsAreCurrent else { return }
        item.command.perform()
    }

    private var targetsAreCurrent: Bool {
        guard !workspace.hasReviewModal, !workspace.isQuitting, workspace.activeTab === tab,
              tab.lease === frozen.lease, tab.canReviewPhotos, !captures.isEmpty else { return false }
        guard window != .preview || tab.previewMode == mode else { return false }
        let positions = mode == .survey ? tab.survey.position : tab.position
        let visibleTargets = captures.allSatisfy {
            tab.byID[$0.id] == $0 && (positions[$0.id] != nil || mode == .compare && tab.reference == $0.id)
        }
        guard visibleTargets else {
            workspace.notice = "The photos changed. Open their menu and try again."
            return false
        }
        return true
    }

    private func withEditorSelection(_ perform: @escaping @MainActor () -> Void) {
        let inSurvey = window == .preview && tab.mode == .survey
        guard (inSurvey ? tab.survey.position : tab.position)[capture.id] != nil else { return }
        if workspace.deferSelectionMetadataDeparture(in: tab.id, resume: { withEditorSelection(perform) }) { return }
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
