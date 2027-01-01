import AppKit
import FrameReviewCore

/// A plain click browses just like an arrow. Only wait for a possible second
/// click when a decision about an edit would otherwise interrupt inspection.
@MainActor
final class ThumbnailClick {
    private var timeout: Task<Void, Never>?
    private var pendingBrowse: (() -> Void)?
    private weak var window: NSWindow?

    func begin(_ photo: PhotoCapture, in tab: ReviewTab, mode: ReviewMode, workspace: Workspace, window: NSWindow) {
        finish()
        guard workspace.activeTab === tab, workspace.permitsReviewInteraction(in: window),
              tab.usesThumbnailSelection(in: mode),
              tab.byID[photo.id] == photo, tab.positions(in: mode)[photo.id] != nil else { return }
        guard workspace.pendingMetadataEdit(.editor, in: tab.id) != nil,
              tab.browsingLeavesEdit(in: mode, movingTo: photo.id) else {
            workspace.browsePhoto(photo.id, in: tab, mode: mode)
            return
        }
        self.window = window
        let focus = tab.thumbnailFocus(in: mode), selection = tab.selection, lease = tab.lease
        pendingBrowse = { [weak workspace, weak tab, weak window] in
            guard let workspace, let tab, let window, workspace.activeTab === tab,
                  tab.lease === lease, tab.byID[photo.id] == photo,
                  tab.positions(in: mode)[photo.id] != nil,
                  tab.thumbnailFocus(in: mode) == focus, tab.selection == selection,
                  workspace.permitsReviewInteraction(in: window) else { return }
            workspace.browsePhoto(photo.id, in: tab, mode: mode)
        }
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval)) }
            catch { return }
            self?.finish()
        }
    }

    /// A double-click owns the continuation after Apply or Discard.
    func finish(before event: NSEvent? = nil) {
        guard let pendingBrowse else { return }
        timeout?.cancel()
        timeout = nil
        self.pendingBrowse = nil
        if let event, event.type == .leftMouseDown, event.clickCount == 2,
           event.windowNumber == window?.windowNumber { return }
        pendingBrowse()
    }
}
