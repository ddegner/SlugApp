import AppKit
import FrameReviewCore

/// A double-click arrives as two complete clicks. Move the corners immediately,
/// but don't replace the working set until the first click is known to stand alone.
@MainActor
final class ThumbnailClick {
    private var timeout: Task<Void, Never>?
    private var select: (() -> Void)?
    private weak var window: NSWindow?

    func begin(_ photo: PhotoCapture, in tab: ReviewTab, mode: ReviewMode, workspace: Workspace, window: NSWindow) {
        finish()
        guard workspace.activeTab === tab, workspace.permitsReviewInteraction(in: window),
              tab.byID[photo.id] == photo, tab.positions(in: mode)[photo.id] != nil else { return }
        // A pending edit needs the final action as its continuation, including inspection.
        if tab.thumbnailFocus(in: mode) != photo.id, workspace.pendingMetadataEdit(in: tab.id) == nil {
            workspace.browsePhoto(photo.id, in: tab, mode: mode)
        }
        self.window = window
        let focus = tab.thumbnailFocus(in: mode), selection = tab.selection, lease = tab.lease
        select = { [weak workspace, weak tab, weak window] in
            guard let workspace, let tab, let window, workspace.activeTab === tab,
                  tab.lease === lease, tab.byID[photo.id] == photo,
                  tab.thumbnailFocus(in: mode) == focus, tab.selection == selection,
                  workspace.permitsReviewInteraction(in: window) else { return }
            workspace.select(photo.id, surfaceMode: mode)
        }
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval)) }
            catch { return }
            self?.finish()
        }
    }

    /// Resolve a single click before the next command can act on the old selection.
    func finish(before event: NSEvent? = nil) {
        guard let select else { return }
        timeout?.cancel()
        timeout = nil
        self.select = nil
        if let event, event.type == .leftMouseDown, event.clickCount == 2,
           event.windowNumber == window?.windowNumber { return }
        select()
    }
}
