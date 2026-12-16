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
        workspace.select(capture.id, modifiers: modifiers, surfaceMode: opensPin ? .preview : tab.mode) {
            if opensPin, isStillFocused(capture) { workspace.setPreviewLayout(.single) }
        }
    }
}

@MainActor
struct PhotoContextActions {
    enum Action {
        case preview, survey, tag, rate(Int), color(LocalLabel), resetSurveyRows
        case copyMetadata, pasteMetadata, batchTemplate
        case editor, systemPreview, rename, reveal, trash
    }

    struct Item {
        let title: String
        let action: Action
        var enabled = true
        var checked: Bool?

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
    private let frozen: FrozenMenuTarget
    private let tagPhotos: Bool
    private let mode: ReviewMode

    init(workspace: Workspace, tab: ReviewTab, capture: PhotoCapture, window: ReviewWindow = .preview) {
        self.workspace = workspace
        self.tab = tab
        self.capture = capture
        self.window = window
        frozen = FrozenMenuTarget(workspace: workspace, tab: tab, capture: capture)
        mode = window == .preview ? tab.previewMode : .grid
        let positions = window == .preview ? tab.previewPosition : tab.position
        captures = positions[capture.id] == nil ? [capture] : workspace.capturesForDragging(capture, in: mode)
        tagPhotos = captures.contains { workspace.marksStore.entry(for: $0.id).localMark?.picked != true }
    }

    var entries: [Entry] {
        let count = captures.count
        let subject = count == 1 ? "Photo" : "\(count) Photos"
        let canSelect = (window == .preview ? tab.previewPosition : tab.position)[capture.id] != nil
        let canWriteMarks = canSelect && captures.allSatisfy { workspace.canWriteMetadata(for: $0, in: tab) }
        let canRename = canSelect && workspace.renameProblem(for: captures, in: tab) == nil
        let editor = workspace.externalEditorTarget
        let editorName = workspace.externalEditor?.displayName ?? (editor == .other ? "Choose Editor…" : editor.title)
        let canUseEditor = canSelect && (editor == .captureOne
            ? tab.canWrite && captures.allSatisfy { workspace.deliveryHandoffBlock(for: $0) == nil }
            : workspace.captureOneCatalogStatus == nil)
        var layout: [Entry] = [.item(Item(title: "Preview", action: .preview, enabled: canSelect))]
        if window == .contactSheet || tab.mode != .survey {
            layout.append(.item(Item(title: ShortcutCommand.survey.title, action: .survey, enabled: surveyAction.isEnabled)))
        } else if tab.survey.grouping.rows != nil {
            layout.append(.item(Item(title: workspace.resetLightTableGroupsTitle,
                                     action: .resetSurveyRows, enabled: !tab.arrangementLoading)))
        }
        return layout + [
            .submenu("Open With", [
                Item(title: editorName, action: .editor, enabled: canUseEditor),
                Item(title: "macOS Preview", action: .systemPreview),
            ]),
            .item(Item(title: "Reveal in Finder", action: .reveal)),
            .separator,
            .item(Item(title: count == 1 ? "Move to Trash" : "Move \(subject) to Trash", action: .trash,
                       enabled: workspace.canMovePhotosToTrash(captures, in: tab))),
            .separator,
            .item(Item(title: "Rename \(subject)…", action: .rename, enabled: canRename)),
            .item(Item(title: count == 1 ? "Copy Metadata" : "Copy Metadata from This Photo", action: .copyMetadata,
                       enabled: workspace.canCopyEditorialMetadata(from: capture))),
            .item(Item(title: count == 1 ? "Paste Metadata" : "Paste Metadata to \(subject)", action: .pasteMetadata,
                       enabled: canWriteMarks && workspace.editorialClipboard != nil)),
            .item(Item(title: "Batch Template…", action: .batchTemplate, enabled: canSelect && tab.canWrite)),
            .separator,
            .item(Item(title: "\(tagPhotos ? "Tag" : "Untag") \(count == 1 ? "Frame" : subject)", action: .tag,
                       enabled: canSelect && workspace.tagSaveIssue == nil)),
            .submenu("Set Rating", ShortcutCommand.ratingCommands.compactMap { command in
                guard let rating = command.rating else { return nil }
                return Item(title: command.title, action: .rate(rating), enabled: canWriteMarks,
                            checked: captures.allSatisfy {
                                (workspace.requestedRating(for: $0.id) ?? workspace.marksStore.entry(for: $0.id).rating) == rating
                            })
            }),
            .submenu("Set Color Label", ShortcutCommand.colorCommands.compactMap { command in
                guard let color = command.color else { return nil }
                return Item(title: command.title, action: .color(color), enabled: canWriteMarks,
                            checked: captures.allSatisfy {
                                let entry = workspace.marksStore.entry(for: $0.id)
                                return LocalLabel.effectiveClass(portable: entry.portableLabel,
                                                                 local: entry.localMark?.label ?? .none) == color
                            })
            }),
        ]
    }

    func perform(_ action: Action) {
        guard targetsAreCurrent else { return }
        switch action {
        case .survey:
            let command = surveyAction
            if command.isEnabled { command.perform() }
        case .resetSurveyRows: workspace.resetSurveyRows()
        case .copyMetadata: workspace.copyEditorialMetadata(from: capture)
        case .reveal: workspace.revealPhotos(captures)
        case .systemPreview: workspace.openPhotosInPreview(captures, lease: frozen.lease)
        case .trash: workspace.requestPhotoTrash(captures, in: tab, window: window)
        default:
            withSelection {
                switch action {
                case .preview:
                    if mode == .survey { workspace.inspectSurvey() } else { workspace.openPreview() }
                case .tag:
                    if captures.count == 1 { workspace.setReviewTag(tagPhotos, surfaceMode: mode) }
                    else { workspace.setPickedForSelection(tagPhotos, surfaceMode: mode) }
                case .rate(let rating): workspace.rate(rating, surfaceMode: mode)
                case .color(let label): workspace.setLabel(label, surfaceMode: mode)
                case .pasteMetadata: pasteMetadata()
                case .batchTemplate:
                    if tab.canWrite { workspace.presentBatchTemplateWindow?() }
                case .editor: workspace.openInEditor(in: mode)
                case .rename: workspace.beginRename(in: window)
                case .survey, .copyMetadata, .reveal, .systemPreview, .trash, .resetSurveyRows: break
                }
            }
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

    private func withSelection(_ perform: @escaping @MainActor () -> Void) {
        let inSurvey = window == .preview && tab.mode == .survey
        guard (inSurvey ? tab.survey.position : tab.position)[capture.id] != nil else { return }
        let opensPin = window == .preview && tab.mode == .compare && tab.reference == capture.id
        let complete: @MainActor () -> Void = {
            guard self.targetsAreCurrent, self.frozen.isStillFocused(self.capture, in: self.window),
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
            if workspace.canPasteEditorialMetadata {
                workspace.pasteEditorialMetadata()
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
        .disabled(!item.enabled)
    }
}
