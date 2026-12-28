import Foundation
import FrameReviewCore
import Observation
import OSLog

private extension SavedReviewSession {
    var isServerSession: Bool { folderPath.hasPrefix("slug:") }
}

/// Recent folder sessions on disk are independent of the browser's live tab cache.
@MainActor
final class ReviewSessionStore {
    private static let limit = 48
    private static let saveFailure = "Couldn’t save folder review sessions."
    private let folderTabs: FolderTabsStore
    private let persistence: WorkspaceStore
    private weak var server: ServerReview?
    private var sessions: [SavedReviewSession]
    private var isDirty = false
    private var saveTimer: Task<Void, Never>?
    private var pendingWrite: Task<Void, Never>?
    private var writeRevision = 0
    private var saveError: String?

    init(restored: [SavedReviewSession], folderTabs: FolderTabsStore, persistence: WorkspaceStore) {
        sessions = Array(restored.filter { !$0.isServerSession }.prefix(Self.limit))
            + restored.filter { $0.isServerSession }.prefix(Self.limit)
        self.folderTabs = folderTabs
        self.persistence = persistence
    }

    var unsavedError: String? { isDirty ? saveError ?? Self.saveFailure : nil }

    func session(for lease: FolderLease) -> SavedReviewSession? {
        // Use the same standardized path captured by ReviewTab when saving.
        let path = lease.url.path
        return sessions.first { $0.folderPath == path }
    }

    func visit(forServerKey key: String) -> ServerFolderHistory.Visit? {
        sessions.first { $0.isServerSession && $0.folderPath == key }.map(ServerFolderHistory.Visit.restore)
    }

    func observeServer(_ review: ServerReview) {
        server = review
        observe(review.tab)
    }

    func observe(_ tab: ReviewTab) {
        // Register synchronously so navigation in the same turn as opening a tab is tracked.
        withObservationTracking {
            // Collect referenced image revisions only when saving, not on each keystroke.
            _ = tab.reviewSettings
            _ = tab.layoutGeneration
        } onChange: { [weak self, weak tab] in
            Task { @MainActor in
                guard let self, let tab,
                      self.server?.tab === tab || self.folderTabs.tabs.contains(where: { $0 === tab }) else { return }
                self.observe(tab)
                self.scheduleSave()
            }
        }
    }

    private func scheduleSave() {
        guard saveTimer == nil else { return }
        saveTimer = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(450)) }
            catch { return }
            self?.saveTimer = nil
            _ = self?.flush()
        }
    }

    func flush() -> Task<Void, Never>? {
        saveTimer?.cancel()
        saveTimer = nil
        for tab in folderTabs.tabs { remember(tab) }
        if let server { remember(server.tab) }
        return writeIfNeeded()
    }

    func saveBeforeClosing(_ tab: ReviewTab) {
        remember(tab)
        if server?.tab === tab { server = nil }
        _ = writeIfNeeded()
    }

    func relocate(move: FolderRelocation? = nil, verified: [String: PhotoCapture] = [:],
                  captureID: (String, String) -> String?) {
        let updated = sessions.map { session in
            guard !session.isServerSession else { return session }
            let path = move?.folderPath(session.folderPath) ?? session.folderPath
            return session.relocated(to: path, verified: verified, move: move) { captureID(path, $0) }
        }
        guard updated != sessions else { return }
        sessions = updated
        isDirty = true
        _ = writeIfNeeded()
    }

    private func remember(_ tab: ReviewTab) {
        guard !tab.isProvisionalIngestTab else { return }
        let snapshot: SavedReviewSession
        if tab.isRemote {
            guard let server, server.tab === tab, tab.completedOnce, let key = tab.serverFolderKey else { return }
            snapshot = tab.reviewSettings.relocated(to: key, move: nil) { server.rows[$0]?.id }
        } else {
            snapshot = tab.reviewSession
        }
        if let index = sessions.firstIndex(where: { $0.folderPath == snapshot.folderPath }) {
            guard sessions[index] != snapshot else { return }
            sessions.remove(at: index)
        }
        sessions.insert(snapshot, at: 0)
        // Opening a large shoot on a server cannot evict local folders.
        let sameSource = { (session: SavedReviewSession) in session.isServerSession == snapshot.isServerSession }
        if sessions.lazy.filter(sameSource).count > Self.limit, let oldest = sessions.lastIndex(where: sameSource) {
            sessions.remove(at: oldest)
        }
        isDirty = true
    }

    private func writeIfNeeded() -> Task<Void, Never>? {
        guard isDirty else { return pendingWrite }
        let snapshot = sessions
        let previous = pendingWrite
        isDirty = false
        writeRevision += 1
        let revision = writeRevision
        let writer = Task { [weak self, persistence] in
            await previous?.value
            let failure: String?
            do {
                try await persistence.saveReviewSessions(snapshot)
                failure = nil
            } catch {
                failure = "\(Self.saveFailure) \(error.localizedDescription)"
                Logger(subsystem: "com.degner.framereview", category: "Review")
                    .error("Could not save folder review sessions. \(error.localizedDescription)")
            }
            // A newer queued snapshot owns the final result and any retry.
            guard let self, self.writeRevision == revision else { return }
            self.pendingWrite = nil
            self.saveError = failure
            if failure != nil { self.isDirty = true }
        }
        pendingWrite = writer
        return writer
    }

    isolated deinit { saveTimer?.cancel() }
}
