import AppKit
import Combine
import FrameReviewCore

/// One notification stream preserves the order of fast eject and remount events.
/// Only poll the visible review windows while the application is active.
@MainActor
final class ReviewFolderMonitor {
    private var events: AnyCancellable?
    private var polling: Task<Void, Never>?
    private var checking = false
    private var nextViewportCheck = 0

    var isMonitoring: Bool { events != nil }

    func start(for workspace: Workspace) {
        guard !isMonitoring else { return }
        let center = NSWorkspace.shared.notificationCenter
        events = Publishers.Merge5(
            NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification),
            NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification),
            center.publisher(for: NSWorkspace.didMountNotification),
            center.publisher(for: NSWorkspace.didUnmountNotification),
            center.publisher(for: NSWorkspace.DidRenameVolumeMessage.name)
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self, weak workspace] event in
            guard let self, let workspace else { return }
            if event.name == NSApplication.didResignActiveNotification {
                polling?.cancel()
                polling = nil
                return
            }
            if event.name == NSWorkspace.DidRenameVolumeMessage.name,
               let rename = NSWorkspace.DidRenameVolumeMessage.makeMessage(event) {
                workspace.transferWorkflow.ingestVolumes.renamed(rename, in: workspace)
            }
            let volume = event.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL
            if event.name == NSWorkspace.didUnmountNotification, let volume {
                workspace.reviewVolumeDidUnmount(at: volume)
            }
            if event.name == NSWorkspace.didMountNotification, let volume {
                workspace.reviewVolumeDidMount(at: volume)
            }
            if event.name == NSApplication.didBecomeActiveNotification {
                workspace.recheckAfterActivation()
                startPolling(workspace)
            }
        }
        if NSApp?.isActive == true { startPolling(workspace) }
    }

    isolated deinit { polling?.cancel() }

    private func startPolling(_ workspace: Workspace) {
        guard polling == nil else { return }
        polling = Task(priority: .utility) { [weak self, weak workspace] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2), tolerance: .milliseconds(250)) }
                catch { return }
                guard let self, let workspace else { return }
                await checkVisibleFolder(in: workspace)
            }
        }
    }

    private func checkVisibleFolder(in workspace: Workspace) async {
        guard NSApp?.isActive == true, let tab = workspace.activeTab, canCheck(tab, in: workspace) else { return }
        let windows = [(workspace.contactSheetWindow, false), (workspace.previewWindow, true)].filter { window, _ in
            window?.isVisible == true && window?.isMiniaturized == false && window?.occlusionState.contains(.visible) == true
        }
        guard !windows.isEmpty else { return }
        let captures = windows.flatMap { window, isPreview -> [PhotoCapture] in
            if isPreview {
                return visiblePreviewCaptures(in: tab, session: workspace.previewSession)
            }
            return GridSurface.find(in: window?.contentView, for: tab)?.owner?.capturesInViewport() ?? []
        }
        await check(tab, in: workspace, visible: captures)
    }

    func visiblePreviewCaptures(in tab: ReviewTab, session: PreviewSession?) -> [PhotoCapture] {
        let survey = tab.mode == .survey ? tab.survey.frames : []
        let filmstrip = (session?.filmstripVisibleIDs ?? []).compactMap { tab.byID[$0] }
        return [tab.previewFocused, tab.focused, tab.pinned].compactMap { $0 } + survey + filmstrip
    }

    private func canCheck(_ tab: ReviewTab, in workspace: Workspace) -> Bool {
        workspace.activeID == tab.id && !workspace.isQuitting && !tab.includesSubfolders && tab.canReviewPhotos && tab.scanDirectoryRevision != nil
            && !tab.isRenaming && !tab.isLoading && tab.scanTask == nil && tab.pendingFolderRefresh == nil
    }

    func check(_ tab: ReviewTab, in workspace: Workspace, visible: [PhotoCapture]) async {
        guard !checking, canCheck(tab, in: workspace), let revision = tab.scanDirectoryRevision else { return }
        checking = true
        defer { checking = false }
        let lease = tab.lease
        var seen: Set<String> = []
        let priority = [tab.previewFocused, tab.focused, tab.pinned].compactMap { $0 }.filter { seen.insert($0.id).inserted }
        let viewport = visible.filter { seen.insert($0.id).inserted }
        // A large display may expose more tiles. Rotate through them over successive checks.
        let count = min(viewport.count, 64 - priority.count)
        let start = nextViewportCheck
        let captures = priority + (0..<count).map { viewport[(start + $0) % viewport.count] }
        nextViewportCheck = viewport.isEmpty ? 0 : (start + count) % viewport.count
        let change = await Self.folderChanges(lease, since: revision, checking: captures)
        guard !Task.isCancelled, let change, canCheck(tab, in: workspace),
              tab.lease === lease, tab.scanDirectoryRevision == revision else { return }
        workspace.scheduleRefresh(tab, change: change)
    }

    @concurrent nonisolated private static func folderChanges(
        _ lease: FolderLease, since revision: FolderDirectoryRevision, checking captures: [PhotoCapture]
    ) async -> FolderEvents.Change? {
        defer { withExtendedLifetime(lease) {} }
        return try? PhotoLibrary.reviewChanges(in: lease.url, since: revision, checking: captures)
    }
}
