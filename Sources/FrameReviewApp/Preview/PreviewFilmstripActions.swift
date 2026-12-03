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
        guard !workspace.hasReviewModal, workspace.activeTab === tab else { return nil }
        guard let capture = target.captureIfVisible(in: tab) else {
            if let noticeOnMissing { workspace.notice = noticeOnMissing }
            return nil
        }
        return capture
    }

    func isStillFocused(_ capture: PhotoCapture) -> Bool {
        workspace.activeTab === tab && tab.lease === lease
            && tab.focused?.id == capture.id && tab.focused?.primary.url == capture.primary.url
    }
}

@MainActor
struct PreviewFilmstripActions {
    enum Action {
        case preview, systemPreview, share, duplicate, editor, compare, tag
        case rate(Int)
        case rename, reveal
    }
    let workspace: Workspace
    let tab: ReviewTab
    let capture: PhotoCapture
    private let frozen: FrozenMenuTarget

    init(workspace: Workspace, tab: ReviewTab, capture: PhotoCapture) {
        self.workspace = workspace
        self.tab = tab
        self.capture = capture
        frozen = FrozenMenuTarget(workspace: workspace, tab: tab, capture: capture)
    }

    func choose(opensReference: Bool = false, afterSelection: (@MainActor () -> Void)? = nil) {
        guard frozen.resolveVisible() != nil else { return }
        let opensPin = opensReference && tab.mode == .compare && tab.reference == capture.id
        workspace.select(capture.id, modifiers: [], surfaceMode: opensPin ? .preview : tab.mode) {
            guard frozen.isStillFocused(capture) else { return }
            if opensPin { workspace.setPreviewLayout(.single) }
            afterSelection?()
        }
    }

    func perform(_ action: Action) {
        choose(opensReference: true) {
            switch action {
            case .preview: workspace.openPreview()
            case .systemPreview: workspace.openPhotosInPreview(workspace.currentSelection, lease: frozen.lease)
            case .share: workspace.sharePhotos(workspace.currentSelection)
            case .duplicate: workspace.duplicateSelectedPhotos()
            case .editor: workspace.openInEditor()
            case .compare: workspace.compareFromCurrentFrame()
            case .tag: workspace.togglePick(surfaceMode: tab.mode)
            case .rate(let rating): workspace.rate(rating, surfaceMode: tab.mode)
            case .rename: workspace.beginRename()
            case .reveal: workspace.revealPhotos(workspace.currentSelection)
            }
        }
    }
}

struct PreviewFilmstripMenu: View {
    let actions: PreviewFilmstripActions
    var body: some View {
        Button("Open in Frame Review Preview") { actions.perform(.preview) }
        Button("Open in Preview") { actions.perform(.systemPreview) }
        Button("Share…") { actions.perform(.share) }
        if actions.tab.canWrite { Button("Duplicate Photo") { actions.perform(.duplicate) } }
        if actions.workspace.canOpenInEditor || actions.workspace.externalEditorTarget != .captureOne {
            Button("Open in Editor") { actions.perform(.editor) }
        }
        if actions.tab.visible.count > 1 { Button("Compare From Here") { actions.perform(.compare) } }
        Button(
            actions.workspace.marksStore.localSnapshot[actions.capture.id]?.picked == true
                ? "Untag Frame" : "Tag Frame"
        ) {
            actions.perform(.tag)
        }
        Menu("Rate Frame") {
            ForEach(0...5, id: \.self) { rating in
                Button(rating == 0 ? "Unrated" : "\(rating) Star\(rating == 1 ? "" : "s")") {
                    actions.perform(.rate(rating))
                }
            }
        }
        Divider()
        if actions.tab.canWrite { Button("Rename Photo…") { actions.perform(.rename) } }
        Button("Reveal in Finder") { actions.perform(.reveal) }
    }
}
