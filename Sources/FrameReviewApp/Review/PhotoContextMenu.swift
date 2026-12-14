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

    init(workspace: Workspace, tab: ReviewTab, capture: PhotoCapture, window: ReviewWindow = .preview) {
        self.workspace = workspace
        self.tab = tab
        self.capture = capture
        self.window = window
        frozen = FrozenMenuTarget(workspace: workspace, tab: tab, capture: capture)
        let positions = window == .preview ? tab.previewPosition : tab.position
        captures = positions[capture.id] == nil ? [capture] : workspace.capturesForDragging(capture)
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
            layout.append(.item(Item(title: "Reset \(ShortcutCommand.survey.title) Rows",
                                     action: .resetSurveyRows, enabled: !tab.arrangementLoading)))
        }
        return layout + [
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
            .separator,
            .item(Item(title: count == 1 ? "Copy Metadata" : "Copy Metadata from This Photo", action: .copyMetadata,
                       enabled: workspace.canCopyEditorialMetadata(from: capture))),
            .item(Item(title: count == 1 ? "Paste Metadata" : "Paste Metadata to \(subject)", action: .pasteMetadata,
                       enabled: canWriteMarks && workspace.editorialClipboard != nil)),
            .item(Item(title: "Batch Template…", action: .batchTemplate, enabled: canSelect && tab.canWrite)),
            .separator,
            .submenu("Open With", [
                Item(title: editorName, action: .editor, enabled: canUseEditor),
                Item(title: "macOS Preview", action: .systemPreview),
            ]),
            .item(Item(title: "Rename \(subject)…", action: .rename, enabled: canRename)),
            .item(Item(title: "Reveal in Finder", action: .reveal)),
            .separator,
            .item(Item(title: count == 1 ? "Move to Trash…" : "Move \(subject) to Trash…", action: .trash,
                       enabled: workspace.canMovePhotosToTrash(captures, in: tab))),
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
                let mode: ReviewMode = window == .contactSheet ? .grid : tab.mode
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
                case .editor: workspace.openInEditor()
                case .rename: workspace.beginRename(in: window)
                case .survey, .copyMetadata, .reveal, .systemPreview, .trash, .resetSurveyRows: break
                }
            }
        }
    }

    private var surveyAction: ReviewCommandAction {
        workspace.reviewCommandAction(.survey, surfaceMode: window == .contactSheet ? .grid : tab.previewMode)
    }

    private var targetsAreCurrent: Bool {
        guard !workspace.hasReviewModal, !workspace.isQuitting, workspace.activeTab === tab,
              tab.lease === frozen.lease, tab.canReviewPhotos, !captures.isEmpty else { return false }
        let visibleTargets = captures.allSatisfy {
            tab.byID[$0.id] == $0 && (tab.position[$0.id] != nil
                || tab.mode == .survey && (tab.survey.position[$0.id] != nil || tab.selection.contains($0.id))
                || window == .preview && tab.mode == .compare && tab.reference == $0.id)
        }
        let ids = Set(captures.map(\.id))
        guard visibleTargets, captures.count == 1 || tab.reviewSelectionIDs == ids else {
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
                  self.tab.reviewSelectionIDs == Set(self.captures.map(\.id)) else { return }
            if opensPin { self.workspace.setPreviewLayout(.single) }
            perform()
        }
        if tab.reviewSelectionIDs == Set(captures.map(\.id)) {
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
                  tab.reviewSelectionIDs == Set(captures.map(\.id)) else { return }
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
            }
        }
    }

    @ViewBuilder private func button(_ item: PhotoContextActions.Item) -> some View {
        if let checked = item.checked {
            Toggle(item.title, isOn: Binding(get: { checked }, set: { _ in actions.perform(item.action) }))
                .disabled(!item.enabled)
        } else {
            Button(item.title, role: isTrash(item) ? .destructive : nil) { actions.perform(item.action) }
                .disabled(!item.enabled)
        }
    }

    private func isTrash(_ item: PhotoContextActions.Item) -> Bool {
        if case .trash = item.action { return true }
        return false
    }
}

@MainActor
final class ReviewPhotoMenu: NSMenu {
    static func make(for actions: PhotoContextActions) -> NSMenu {
        let menu = ReviewPhotoMenu()
        menu.autoenablesItems = false
        func menuItem(_ command: PhotoContextActions.Item) -> NSMenuItem {
            let item = NSMenuItem(title: command.title, action: #selector(performPhotoMenuAction(_:)), keyEquivalent: "")
            item.representedObject = (actions, command.action)
            item.target = menu
            item.isEnabled = command.enabled
            item.state = command.checked == true ? .on : .off
            return item
        }
        for entry in actions.entries {
            switch entry {
            case .item(let command): menu.addItem(menuItem(command))
            case .separator: menu.addItem(.separator())
            case .submenu(let title, let commands):
                let submenu = NSMenu(title: title)
                submenu.autoenablesItems = false
                commands.forEach { submenu.addItem(menuItem($0)) }
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                item.submenu = submenu
                item.isEnabled = commands.contains(where: \.enabled)
                menu.addItem(item)
            }
        }
        return menu
    }

    @objc private func performPhotoMenuAction(_ sender: NSMenuItem) {
        guard sender.isEnabled,
              let (actions, action) = sender.representedObject as? (PhotoContextActions, PhotoContextActions.Action)
        else { return }
        actions.perform(action)
    }
}
