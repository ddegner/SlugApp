import AppKit
import FrameReviewCore
import Observation
import SwiftUI

extension Workspace {
    var serverName: String { serverReview?.location?.name ?? serverFolders.items.first?.name ?? "Slug Server" }

    func presentAddServerFolder() {
        guard !reviewInteractionBlocked else { return }
        if deferSelectionMetadataDeparture(resume: { [weak self] in self?.presentAddServerFolder() }) { return }
        showGrid()
        addingServerFolder = true
    }

    func recoveryURL(for profileID: UUID?) -> URL {
        guard let profileID else { return pendingServerSave }
        return pendingServerSave.deletingLastPathComponent().appending(path: "PendingServerSave-\(profileID.uuidString).json")
    }

    func forgetServer(_ account: SlugProfile) async throws {
        func checkAccess() throws {
            guard !serverVisits.contains(where: { $0.location?.profileID == account.profileID }) else {
                throw RemoteError("Finish your work and disconnect this server before forgetting it.")
            }
            guard try PendingServerSave.read(at: recoveryURL(for: account.profileID)) == nil else {
                throw RemoteError("Reconnect to verify the pending job before forgetting this server.")
            }
        }
        try checkAccess()
        try await media.forgetServerCache(peer: account.namespace)
        try checkAccess()
        try serverFolders.removeShortcuts(for: account)
        try account.forgetCredentials()
    }

    func openSlugServer() {
        guard let folder = serverReview?.location ?? serverFolders.items.first else {
            presentAddServerFolder()
            return
        }
        openServerFolder(folder)
    }

    private func server(for profileID: UUID?) -> ServerReview? {
        if let serverReview, serverReview.location?.profileID == profileID { return serverReview }
        return idleServers[profileID]
    }

    func serverConnection(for folder: ServerFolder) -> ServerReview? {
        guard let review = server(for: folder.profileID), review.matches(folder) else { return nil }
        return review
    }

    func openServerFolder(_ folder: ServerFolder, path: [String]? = nil, from sidebarWindow: ReviewWindow? = .contactSheet) {
        guard !reviewInteractionBlocked, serverFolders.items.contains(folder) else { return }
        guard folder.parked == nil else {
            notice = "This folder was removed. Restore it in its parent folder before opening this shortcut."
            return
        }
        let destination = path ?? folder.path
        guard destination.starts(with: folder.path) else { return }
        if deferSelectionMetadataDeparture(resume: { [weak self] in
            self?.openServerFolder(folder, path: destination, from: sidebarWindow)
        }) { return }
        let existing = server(for: folder.profileID)
        if existing?.matches(folder) == false {
            notice = "This shortcut belongs to a different archive."
            return
        }
        let review: ServerReview
        if let active = serverReview, active === existing {
            review = active
        } else {
            guard leaveSlugServer(keepingConnection: true) else { return }
            review = idleServers.removeValue(forKey: folder.profileID) ?? ServerReview(workspace: self, location: folder)
            serverReview = review
            review.attach()
            if sidebarWindow == .contactSheet { showGrid() }
        }
        review.open(destination, from: folder, sidebarWindow: sidebarWindow)
    }

    func removeServerFolder(_ folder: ServerFolder) {
        if serverReview?.location?.id == folder.id {
            if deferSelectionMetadataDeparture(resume: { [weak self] in self?.removeServerFolder(folder) }) { return }
            guard leaveSlugServer() else { return }
        }
        do {
            try serverFolders.remove(folder)
            if let idle = idleServers[folder.profileID], idle.location?.id == folder.id {
                disconnectServer(idle)
            }
        }
        catch { notice = error.localizedDescription }
    }

    func disconnectServer(_ connection: ServerReview? = nil) {
        guard let review = connection ?? serverReview else { return }
        if review === serverReview {
            if deferSelectionMetadataDeparture(resume: { [weak self] in self?.disconnectServer(review) }) { return }
            // Apply can have just submitted a save. Leave the folder now, then
            // release this connection only if the photographer hasn't returned.
            guard let work = review.tail, review.connected else { leaveSlugServer(); return }
            guard leaveSlugServer(keepingConnection: true) else { return }
            let visit = review.generation
            Task { [weak self] in
                await work.value
                guard review.generation == visit, self?.serverReview !== review else { return }
                self?.disconnectServer(review)
            }
        } else if !review.busy, review.unfinishedEdits.isEmpty, idleServers[review.location?.profileID] === review {
            idleServers[review.location?.profileID] = nil
            review.stop()
        }
    }

    @discardableResult
    func leaveSlugServer(keepingConnection: Bool = false) -> Bool {
        guard let review = serverReview else { return true }
        guard review.canLeave, keepingConnection && review.connected || (!review.busy && review.unfinishedEdits.isEmpty) else { return false }
        if case .server = browser.request?.destination { browser.cancelRequest() }
        if keepingConnection, review.connected {
            review.suspend()
            idleServers[review.location?.profileID] = review
        } else {
            review.stop()
        }
        serverReview = nil
        loadFocusedMetadata()
        return true
    }
}

@MainActor @Observable
final class ServerReview {
    weak var workspace: Workspace?
    let client: any ServerSession
    private(set) var location: ServerFolder?
    var basePath: [String] { location?.path ?? [] }
    var currentRow: ServerFolderRow? { location.map { ServerFolderRow(folder: $0, path: path) } }
    private let previews: ServerPreviewQueue
    private let inspections: ServerPreviewQueue
    private let recoveryFile: URL
    private var recorded: PendingServerSave?
    private var peerID = ""
    private var draftRevisions = [String: String]()
    var draftBlocked = false
    private var rejected = Set<String>()
    // Only an unfinished decision owns the editor. A submitted single-photo
    // edit lives with its command and is independent of the displayed draft.
    var canSubmitTyping: Bool {
        !dirty || (draftTargets.count == 1 && !draft.isPaste && canApplyDraft)
    }

    private var mayDepart: Bool {
        guard !renderingPrint, historyStore.replaying == nil else { return false }
        if !connected, let pending { return recorded?.job == pending && !dirty }
        return !dirty
    }
    private(set) var tab: ReviewTab
    var path = [String]()
    private(set) var navigation = ServerFolderHistory()
    var folders = [[String]: [String]]()
    private(set) var folderProblems = [[String]: String]()
    @ObservationIgnored private var folderReads = [[String]: Task<Void, Never>]()
    var folderRevision = UUID()
    var canLeave: Bool {
        guard mayDepart else {
            message = "Finish or discard the pending work before changing folders."
            return false
        }
        return true
    }
    var rows = [String: RemotePhoto]()
    var fields = [String: RemoteFields]()
    @ObservationIgnored private var metadataReadJob = UUID()
    @ObservationIgnored private var reportedReads = [String: (revision: String, problem: String)]()
    private(set) var subfolderScan: JobStatus?
    @ObservationIgnored private var loadingTree: Task<RemoteFolder, Error>?
    var shareName: String { greeting?.name ?? "" }
    var templateRuns: [ServerTemplateJob] = []
    @ObservationIgnored var cameraReads = ServerCameraReads()
    var connected = false
    var writable = false
    var loading = false
    var commands = [ServerCommand]()
    var queued: Int { commands.count }
    var saveStatus: JobStatus? { commands.first(where: { $0.isMetadata })?.status }
    var copyStatus: JobStatus? { commands.first(where: { $0.files != nil })?.status }
    var transferring = false
    var downloads = [ServerDownload]()
    var choosingDownload: ServerImageRequest?
    var downloadStatus: JobStatus? { downloads.first?.status }
    private var trashSelections: [PhotoFileSelection] {
        commands.compactMap { $0.files == .trash && $0.action == .edit ? $0.request.inputs : nil }
    }
    @ObservationIgnored private var verifiedRenames: [String: RemotePhoto] = [:]
    var copyScope: String? { scopeKey(basePath) }
    var renderingPrint = false
    var previewHandoff: ServerPreviewHandoff?
    var finderHandoff: ServerFinderHandoff?
    var busy: Bool {
        tail != nil || queued > 0 || !reads.isEmpty || transferring || historyStore.replaying != nil ||
        (tab.arrangementLoading && tab.requestedArrangementGeneration == nil)
    }
    var message: String?
    var problem: String?
    var policyOverride: MetadataWritePolicy?
    var policy: MetadataWritePolicy {
        get { policyOverride ?? workspace?.preferences.metadataWriteMode ?? .default }
        set { policyOverride = newValue }
    }
    var includeCompanions = true
    var pending: UUID?
    let historyStore: ReviewUndoHistory
    var historyArchive: String? { scopeKey([]) }
    var historyOrigin: ServerHistoryOrigin? {
        historyArchive.map { ServerHistoryOrigin(archive: $0, path: path, base: basePath) }
    }
    var undo: [UUID] { historyStore.receiptIDs(.undo) }
    var redo: [UUID] { historyStore.receiptIDs(.redo) }
    private(set) var draft = EditorialMetadataDraft()
    private(set) var draftOrigin: ReviewMode = .grid
    struct SubmittedEdit: Identifiable {
        let id: UUID
        let keys: Set<String>
        let name: String
        let values: InspectorEdits
        let clipboard: EditorialClipboard?
        // View keys are temporary. Keep the worker's checked identities for
        // a failed edit so returning to this folder cannot adopt a replacement.
        var originals: [String: String] = [:]

        var text: String { ServerReview.text(for: values) }
        var pastedCreators: [String]? { clipboard?.snapshot.pasteCreators(for: values.patch) }

        /// Optimistic display and the verified receipt must preserve exactly
        /// the same list of creators when editing only the first name.
        func applying(to source: RemoteFields) -> RemoteFields {
            var updated = source
            updated.values = values.applying(to: source.values)
            if values[.metadata(.creator)] != nil {
                if let names = pastedCreators {
                    updated.creators = names
                } else if let prior = source.creators {
                    updated.creators = updated.values.creator.map { [$0] + prior.dropFirst() } ?? []
                }
            }
            return updated
        }
    }
    private var submittedEdits = [SubmittedEdit]()
    private(set) var unfinishedEdits = [SubmittedEdit]()
    private let autosave = MetadataAutosaveTimer()
    var dirty: Bool { draft.hasPendingChanges }

    func submitted(_ field: InspectorField, for key: String) -> Bool {
        submittedEdits.contains { $0.keys.contains(key) && $0.values[field] != nil }
    }

    var caption: String {
        if case .shared(.text(let text)) = value(for: .metadata(.caption), keys: dirty ? draftTargets : targets) { return text }
        return ""
    }
    var draftText: String {
        Self.text(for: draft.edits.merging(draft.checkedEdits) { _, checked in checked })
    }

    private nonisolated static func text(for edits: InspectorEdits) -> String {
        edits.keys.sorted { $0.title < $1.title }.map { field in
            let value: String
            switch edits[field] {
            case .set(.text(let text)): value = text
            case .set(.list(let items)): value = items.joined(separator: ", ")
            case .set(.records(let records)): value = String(describing: records)
            default: value = "Clear"
            }
            return "\(field.title) — \(value)"
        }.joined(separator: "\n")
    }
    var draftTargets = [String]()
    private(set) var generation = UUID()

    var isActive: Bool {
        workspace?.serverReview === self && connected && !loading && !stopped
    }

    /// Only the current, connected review may consume a read or report its
    /// failure. Saves use their job receipts even after the connection ends.
    func acceptsRead(_ token: UUID) -> Bool {
        !Task.isCancelled && generation == token && isActive
    }

    var targets: [String] { tab.editingTargets(in: workspace?.activeReviewMode ?? .grid).map(\.id) }
    private var canAcceptInput: Bool {
        isActive && (pending == nil || queued > 0) && workspace?.isQuitting != true
    }
    var canEdit: Bool { canAcceptInput && writable && unresolved == nil }
    var canNavigate: Bool {
        canAcceptInput && historyStore.replaying == nil && !renderingPrint &&
        canSubmitTyping && !draftBlocked
    }
    var canStartCommand: Bool { canNavigate && !draft.isPaste && unresolved == nil }

    var canApplyDraft: Bool {
        canEdit && !draftBlocked &&
        draft.canApply && !draftTargets.isEmpty && draftTargets.count <= SlugWire.maxEditCount &&
        (draftTargets.count == 1 && !draft.isPaste || workspace?.needsHiddenReview(draft) != true) &&
        (!draft.isPaste || matchesDraft(tab.editingTargets(in: draftOrigin).map(\.id))) && draftTargets.allSatisfy {
            guard let row = rows[$0] else { return false }
            return draftRevisions[$0] == row.revision
        }
    }
    var unresolved: String?
    private var greeting: RemoteHello?
    var hasSession: Bool { connected && greeting != nil }
    private var rootID: String? { greeting?.root }
    private var order: [String] { (workspace?.preferences.metadataReadOrder ?? .default).wire }
    @ObservationIgnored private var updates: Task<Void, Never>?
    var tail: Task<Void, Never>?
    var reads = [ServerRead]()
    @ObservationIgnored private var connectTask: Task<Void, Never>?
    @ObservationIgnored private var wantedFields = Set<String>()
    @ObservationIgnored private var viewportFields = [String]()
    @ObservationIgnored private var neighborKeys = Set<String>()
    @ObservationIgnored private var pendingNeighbors = Set<String>()
    @ObservationIgnored private(set) var preparedFields = [String: RemoteFields]()
    @ObservationIgnored private var readToken = UUID()
    @ObservationIgnored private var scanIndex = 0
    // A filter result can project marks, but cannot authorize editing a caption.
    private var marksOnly = Set<String>()
    var filterRemaining = 0
    @ObservationIgnored private var heartbeat: Task<Void, Never>?
    @ObservationIgnored private var observation: Task<Set<String>, Never>?
    @ObservationIgnored private var stopped = false
    enum History: String, Codable { case edit, undo, redo }

    init(workspace: Workspace, session: (any ServerSession)? = nil, location: ServerFolder? = nil) {
        self.workspace = workspace
        historyStore = workspace.reviewUndoHistory
        self.location = location
        let client = session ?? SlugClient(media: workspace.media, profileID: location?.profileID)
        self.client = client
        previews = ServerPreviewQueue(client: client)
        inspections = ServerPreviewQueue(client: client, inspectingWith: workspace.media)
        recoveryFile = workspace.recoveryURL(for: location?.profileID)
        tab = ReviewTab(lease: FolderLease(ServerFolder.displayRoot))
    }

    func attach() {
        tab.markDriveDisconnected()
        if tab.completedOnce { workspace?.reviewSessions.observeServer(self) }
        workspace?.media.setRemoteImageSource { [weak self] request, priority in
            guard let self else { throw RemoteError("Connection required.") }
            return try await self.rendition(request, priority: priority)
        }
    }

    private func rendition(_ request: ReviewImageRequest, priority: ReviewImagePriority) async throws -> ReviewImage {
        let key = request.url.deletingLastPathComponent().lastPathComponent
        guard isActive, let capture = tab.byID[key],
              request.matches(capture.imageIdentity)
        else { throw CancellationError() }
        if request.requestsRemoteOriginal {
            guard priority == .preview || priority == .visible, let row = rows[key],
                  request.url == capture.primary.url, request.revision == capture.primary.revision,
                  tab.position[key] != nil || tab.positions(in: .survey)[key] != nil else { throw CancellationError() }
            requestFields([key])
            if let cached = workspace?.media.peekCachedImage(for: request) { return cached }
            let token = generation
            let result = try? await inspections.image(row, size: request.maximumPixelSize, priority: priority)
            try Task.checkCancellation()
            guard acceptsRead(token), rows[key]?.hasSamePrimary(as: row) == true else { throw CancellationError() }
            if let result { return result }
            // Keep a failed or unsupported decode useful without calling the
            // camera preview native or caching it as a verified original.
        } else if let cached = workspace?.media.peekCachedImage(for: request) {
            if priority == .visible || priority == .preview { requestFields([key]) }
            return cached
        }
        let primary = request.url == capture.primary.url && capture.primary.kind == .raw && capture.raster != nil
        if priority == .tinyThumbnail {
            guard request.representation == .thumbnail, !request.isRAW, !capture.hasAmbiguousCompanions,
                  let tiny = await image(key, size: request.serverPreviewSize, priority: priority)
            else { throw ReviewMediaError.imageUnavailable }
            return tiny
        }
        if request.representation == .browsingFit, priority == .preview, let row = rows[key] {
            let token = generation
            let full = await previews.availableFullFit(row, preferPrimary: primary)
            try Task.checkCancellation()
            guard acceptsRead(token), rows[key] == row else { throw CancellationError() }
            if let full {
                requestFields([key])
                let fit = reviewRequest(capture, representation: .fit, pixels: ServerPreviewSize.largeFit.rawValue,
                                        pairedJPEG: !primary)
                workspace?.media.rememberServerImage(full, for: fit)
                return full
            }
        }
        guard let result = await image(key, size: request.serverPreviewSize, priority: priority, preferPrimary: primary)
        else { throw RemoteError("Preview unavailable.") }
        if !request.requestsRemoteOriginal { workspace?.media.rememberServerImage(result, for: request) }
        return result
    }

    func matches(_ folder: ServerFolder) -> Bool {
        guard folder.profileID == location?.profileID else { return false }
        guard let rootID else { return location?.peer == folder.peer }
        return folder.accepts(peer: peerID, root: rootID)
    }

    private func detach() {
        if workspace?.serverReview === self {
            workspace?.reviewSessions.saveBeforeClosing(tab)
            workspace?.media.setRemoteImageSource(nil)
            clearMarks()
        }
        autosave.stopTimer()
        connectTask?.cancel()
        cancelRequests()
        loading = false
    }

    func suspend() {
        detach()
        startHeartbeat()
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        connected = false
        previewHandoff?.stop()
        finderHandoff?.stop()
        for download in downloads { download.stop() }
        for command in commands { command.stop() }
        detach()
        Task { [client] in await client.disconnect() }
    }

    func readyToQuit() async -> Bool {
        await workspace?.reviewUndoTask?.value
        await tab.arrangementTask?.value
        while let work = tail { await work.value; if tail == work { tail = nil } }
        if !mayDepart || busy || !unfinishedEdits.isEmpty {
            message = "Finish or discard the pending work before quitting."
            workspace?.showGrid()
            return false
        }
        return true
    }

    private func cancelFieldReads() {
        updates?.cancel()
        updates = nil
        readToken = UUID()
        scanIndex = 0
    }

    private func cancelRequests() {
        generation = UUID()
        for read in folderReads.values { read.cancel() }
        folderReads.removeAll()
        heartbeat?.cancel()
        heartbeat = nil
        tab.cancelArrangementLoad()
        if commands.isEmpty && reads.isEmpty {
            observation?.cancel()
            observation = nil
        }
        cancelFieldReads()
        clearNeighbors()
        tab.dateTask?.cancel()
        tab.dateTask = nil
        cameraReads = ServerCameraReads()
        workspace?.cancelCustomSort(in: tab, clearResult: true)
        wantedFields.removeAll()
        viewportFields.removeAll()
        filterRemaining = 0
        previews.reset()
        inspections.reset()
        if workspace?.serverReview === self { workspace?.media.clearServerImageReferences() }
    }

    private func offline(_ error: Error) {
        autosave.stopTimer()
        connected = false
        loading = false
        writable = false
        cancelRequests()
        tab.markDriveDisconnected()
        if let workspace, workspace.serverReview === self {
            if case .server = workspace.browser.request?.destination { workspace.browser.cancelRequest() }
            workspace.loadFocusedMetadata()
        }
        problem = error.localizedDescription
        if let pending {
            workspace?.reportMetadataSaveIssue("Connection lost. Check the save on reconnect.", at: tab.lease.url, jobID: pending)
        }
    }

    func pin(_ path: [String]) {
        guard let workspace, let rootID, let location, path.starts(with: basePath),
              let account = SlugProfile.accounts().first(where: { $0.profileID == location.profileID && $0.namespace == peerID }) else { return }
        do { try workspace.serverFolders.add(ServerFolder(profile: account, root: rootID, path: path)) }
        catch { workspace.notice = error.localizedDescription }
    }

    /// Both windows and overlapping shortcuts share a single read of each disclosed folder.
    func loadChildren(of row: ServerFolderRow) {
        let target = row.path
        guard hasSession, !loading, !stopped, matches(row.folder),
              target.starts(with: row.folder.path), row.folder.parked == nil,
              folders[target] == nil, folderReads[target] == nil else { return }
        folderProblems[target] = nil
        folderReads[target] = Task { [weak self, client, generation, folderRevision] in
            defer { if self?.generation == generation { self?.folderReads[target] = nil } }
            do {
                let reply = try await client.command(.folderChildren(path: target))
                guard let self, self.generation == generation, self.folderRevision == folderRevision,
                      folders[target] == nil else { return }
                guard case .folderChildren(let path, let names) = reply, path == target,
                      names.allSatisfy(SlugWire.isLeaf), Set(names).count == names.count else {
                    throw SlugRefusal(reason: "Invalid server folder listing.")
                }
                folders[target] = names
            } catch is CancellationError { return }
            catch {
                guard let self, self.generation == generation, self.folderRevision == folderRevision else { return }
                if error is SlugRefusal { folderProblems[target] = error.localizedDescription }
                else { offline(error) }
            }
        }
    }

    func retryWriting() {
        guard canNavigate, !busy, !writable else { return }
        connected = false
        open(path)
    }

    func sharedPath(for component: URL) -> [String] {
        basePath + component.pathComponents.dropFirst(ServerFolder.displayRoot.pathComponents.count)
    }

    func folderAction(_ command: ShortcutCommand) -> ReviewCommandAction {
        let destination: [String]?
        let direction: FolderHistoryMove
        switch command {
        case .folderBack: destination = navigation.back.last; direction = .back
        case .folderForward: destination = navigation.forward.last; direction = .forward
        case .openParentFolder:
            destination = path.count > basePath.count ? Array(path.dropLast()) : nil
            direction = .visit
        default: return .unavailable
        }
        guard let destination, destination.starts(with: basePath) else { return .unavailable }
        return ReviewCommandAction(isEnabled: canNavigate) { [weak self, weak tab] in
            guard let self, self.tab === tab, self.workspace?.serverReview === self, self.canNavigate else { return }
            self.open(destination, history: direction)
        }
    }

    private func configure(_ hello: RemoteHello, peer: String) {
        greeting = hello
        peerID = peer
        folders.removeAll()
        folderProblems.removeAll()
        writable = hello.writable
    }

    private func listing(_ destination: [String], recursive: Bool, using client: any ServerSession,
                         canStop: Bool) async throws -> (RemoteFolder, String?) {
        let token = generation
        var fallback: String?
        let folder: RemoteFolder
        if recursive {
            do {
                folder = try await readTree(destination, canStop: canStop, using: client)
            } catch {
                guard canStop, !stopped, token == generation, !Task.isCancelled,
                      error is CancellationError || error is SlugRefusal else { throw error }
                // Discard the incomplete scan and reissue the top-level
                // photo IDs before allowing another command.
                folder = try await client.list(destination)
                fallback = error is CancellationError
                    ? "Stopped reading subfolders. Showing this folder only."
                    : "Showing this folder only. Couldn’t read all subfolders. " + error.localizedDescription
            }
        } else {
            folder = try await client.list(destination)
        }
        guard folder.path == destination, folder.includesSubfolders == (recursive && fallback == nil) else {
            throw RemoteError("The server returned a different folder.")
        }
        return (folder, fallback)
    }

    private struct FolderOpen {
        let path: [String]
        let bookmark: ServerFolder?
        var history: FolderHistoryMove = .visit
        var scope: Bool?
        let request: UUID?
    }

    /// Listing changes the worker's directory and issued photo IDs. Drain one
    /// reply at a time, skipping superseded visits before they reach history.
    private func latestListing(for open: inout FolderOpen, using session: any ServerSession,
                               canStop: Bool) async throws -> (RemoteFolder, String?) {
        let token = generation
        while true {
            let recursive = open.scope ?? includesSubfolders(at: open.path)
            let reply: Result<(RemoteFolder, String?), SlugRefusal>
            do {
                reply = .success(try await listing(open.path, recursive: recursive, using: session, canStop: canStop))
            } catch let error as SlugRefusal {
                reply = .failure(error)
            }
            guard let workspace else { throw CancellationError() }
            await workspace.browser.waitForLocalNavigation()
            guard workspace.serverReview === self, token == generation, !Task.isCancelled else { throw CancellationError() }
            if workspace.browser.isCurrentRequest(open.request) { return try reply.get() }
            let previous = open.path
            if let latest = workspace.browser.request, case .server(let row) = latest.destination {
                guard workspace.serverFolders.items.contains(row.folder), matches(row.folder) else {
                    workspace.browser.endRequest(latest.id)
                    throw SlugRefusal(reason: "This server folder is no longer available.")
                }
                open = FolderOpen(path: row.path, bookmark: row.folder, request: latest.id)
            } else {
                // Local access failed or was cancelled. Restore the worker's
                // photo IDs for the folder still visible on the Mac.
                open = FolderOpen(path: path, bookmark: location, scope: tab.includesSubfolders, request: nil)
            }
            if previous == open.path, recursive == (open.scope ?? includesSubfolders(at: open.path)) { return try reply.get() }
        }
    }

    /// A visit with commands retains its own tab, receipts and source rows.
    /// Only the new visit can accept instructions. It inherits the last
    /// accepted task, so changing folders never creates a second writer.
    private func openWhileWorking(_ initial: FolderOpen) {
        guard let workspace, let greeting else { return }
        loading = true
        let token = generation
        connectTask = Task { [self] in
            var open = initial
            defer {
                if let request = open.request { workspace.browser.endRequest(request) }
                if generation == token { loading = false }
            }
            do {
                let session = try await client.anotherVisit()
                guard !Task.isCancelled, connected, workspace.serverReview === self else { return }
                // Keep the current tab and history if the new listing fails.
                var opened = false
                defer { if !opened { Task { await session.releaseVisit() } } }
                let (folder, fallback) = try await latestListing(for: &open, using: session, canStop: true)
                guard !Task.isCancelled, connected, workspace.serverReview === self else { return }
                if open.path == path, open.bookmark == location {
                    // The photographer returned to the visit that still owns the save.
                    loading = false
                    workspace.finishSidebarOpen(open.request)
                    requestTargetFields()
                    return
                }
                opened = true
                let next = ServerReview(workspace: workspace, session: session, location: open.bookmark ?? location)
                next.configure(greeting, peer: peerID)
                next.writable = writable
                next.connected = true
                next.policyOverride = policyOverride
                next.includeCompanions = includeCompanions
                next.folders = folders
                var returning: ServerFolderHistory.Visit?
                if open.bookmark == nil || open.bookmark == location {
                    next.navigation = navigation
                    returning = next.navigation.move(from: path, to: open.path, direction: open.history,
                                                      tab: tab, rows: rows, retiring: true)
                }
                detach()
                workspace.finishingServers.append(self)
                workspace.serverReview = next
                next.attach()
                next.display(folder, returning: returning, request: open.request)
                if open.scope != nil || fallback != nil { next.rememberSubfolders(folder.includesSubfolders, at: open.path) }
                next.message = fallback
                next.startHeartbeat()
                // The handoff itself is the predecessor. A lost reply must
                // stop the next folder before it can replace the recovery file.
                next.tail = Task { [self, tail] in
                    await tail?.value
                    clearMarks()
                    next.unfinishedEdits += unfinishedEdits
                    unfinishedEdits.removeAll()
                    if !connected {
                        next.offline(RemoteError(problem ?? "Reconnect to check the previous save."))
                    } else if let unresolved {
                        next.unresolved = unresolved
                        next.recorded = recorded
                    }
                    workspace.finishingServers.removeAll { $0 === self }
                    if next.commands.isEmpty && next.reads.isEmpty { next.tail = nil }
                    await client.releaseVisit()
                }
            } catch is CancellationError { return }
            catch let error as SlugRefusal {
                loading = false
                message = error.localizedDescription
                requestTargetFields()
            } catch { if !Task.isCancelled && !stopped { offline(error) } }
        }
    }

    private func selectShortcut(_ bookmark: ServerFolder?) {
        guard let bookmark, bookmark != location else { return }
        workspace?.reviewSessions.saveBeforeClosing(tab)
        clearMarks()
        rows.removeAll()
        navigation = ServerFolderHistory()
        location = bookmark
        path = bookmark.path
        tab = ReviewTab(lease: FolderLease(ServerFolder.displayRoot))
    }

    func open(_ requested: [String], from bookmark: ServerFolder? = nil, history: FolderHistoryMove = .visit,
              includingSubfolders requestedScope: Bool? = nil, sidebarWindow: ReviewWindow? = nil) {
        guard let workspace, workspace.serverReview === self, !stopped, !renderingPrint, !loading || bookmark != nil,
              requested.starts(with: bookmark?.path ?? basePath) else { return }
        if history == .back && requested != navigation.back.last { return }
        if history == .forward && requested != navigation.forward.last { return }
        if connected, workspace.deferSelectionMetadataDeparture(in: tab.id, resume: { [weak self] in
            self?.open(requested, from: bookmark, history: history, includingSubfolders: requestedScope,
                       sidebarWindow: sidebarWindow)
        }) == true { return }
        guard (!connected && requested == path) || canLeave else { return }
        if let bookmark, bookmark != location {
            guard bookmark.parked == nil, bookmark.profileID == location?.profileID, connected || pending == nil else { return }
            if let rootID, !bookmark.accepts(peer: peerID, root: rootID) {
                workspace.notice = "This shortcut belongs to a different archive."
                return
            }
        }
        let working = connected && (!commands.isEmpty || !reads.isEmpty)
        // A visit that only inherited unfinished work has no issued
        // targets of its own to retain. Reuse it for further browsing.
        guard loading || working || !busy || connected && tail != nil else { return }
        let request = bookmark.map {
            workspace.beginFolderNavigation(.server(ServerFolderRow(folder: $0, path: requested)), from: sidebarWindow)
        }
        // The in-flight listing consumes the browser's most recent request.
        guard !loading else { return }
        let initial = FolderOpen(path: requested, bookmark: bookmark, history: history,
                                 scope: requestedScope, request: request)
        if working {
            // A refresh would replace IDs still in use. A different folder
            // can issue its own IDs on the same SSH connection immediately.
            guard requested != path || (bookmark != nil && bookmark != location) else {
                if let request {
                    workspace.finishSidebarOpen(request)
                    workspace.browser.endRequest(request)
                }
                return
            }
            openWhileWorking(initial)
            return
        }
        cancelRequests()
        if !connected { selectShortcut(bookmark) }
        if !connected && path.isEmpty && !basePath.isEmpty { path = basePath }
        loading = true
        tab.markDriveDisconnected()
        let token = generation
        connectTask = Task { [weak self, weak workspace] in
            guard let self, let workspace else { return }
            var open = initial
            defer { if let request = open.request { workspace.browser.endRequest(request) } }
            do {
                var destination = requested
                var recovery: (save: PendingServerSave, receipt: Result<RemoteResult, SlugRefusal>)?
                if !connected {
                    let hello = try await client.connect()
                    let peer = await client.peerID
                    guard token == generation, !stopped else { return }
                    guard location?.accepts(peer: peer, root: hello.root) != false,
                          rootID == nil || (rootID == hello.root && peerID == peer) else {
                        throw RemoteError("The configured archive changed.")
                    }
                    configure(hello, peer: peer)
                    let jobs = historyArchive.flatMap { historyStore.restorationJobs[$0] } ?? []
                    for jobs in SlugWire.batches(jobs, size: SlugWire.historyBatch) {
                        guard case .ok = try await client.command(.resumeHistory(jobs: Array(jobs))) else {
                            throw RemoteError("Could not verify the server’s Undo history.")
                        }
                    }
                    if let saved = try PendingServerSave.read(at: recoveryFile) {
                        guard saved.root == hello.root, saved.peer == peer else {
                            throw RemoteError("Reconnect to the original server to check the pending save.")
                        }
                        // A save may have lost its reply after we opened a new
                        // folder. Its receipt belongs to the original command,
                        // while the current view and draft belong to this visit.
                        let keepView = saved.folderJob != true && tab.completedOnce && path == requested &&
                            path != saved.path && historyStore.serverSteps[saved.job] != nil
                        if !keepView, !saved.path.starts(with: basePath) {
                            guard let anchor = workspace.serverFolders.items.first(where: {
                                $0.profileID == location?.profileID && $0.accepts(peer: peer, root: hello.root)
                                    && saved.path.starts(with: $0.path)
                            }) else { throw RemoteError("Add the original server folder again to check the pending save.") }
                            navigation = ServerFolderHistory()
                            location = anchor
                        }
                        destination = keepView ? requested : saved.path
                        // A moved folder may no longer exist at the old path.
                        // Use this same receipt to restore the review and Undo.
                        let receipt = try await readReceipt(saved.job)
                        guard token == generation, !stopped else { return }
                        if saved.folderJob == true, case .success(let result) = receipt,
                           let change = try result.confirmedFolder(under: basePath) {
                            destination = change.opened
                        }
                        recovery = (saved, receipt)
                    }
                }
                let (folder, fallback): (RemoteFolder, String?)
                if let recovery {
                    let original = recovery.save.path == destination || recovery.save.folderJob == true
                    let recursive = original ? recovery.save.includesSubfolders ?? includesSubfolders(at: destination)
                        : requestedScope ?? tab.includesSubfolders
                    (folder, fallback) = try await listing(destination, recursive: recursive, using: client, canStop: false)
                } else {
                    (folder, fallback) = try await latestListing(for: &open, using: client, canStop: !dirty)
                }
                guard token == generation, !stopped else { return }
                if let (saved, receipt) = recovery {
                    let resumed = pending == saved.job && tab.completedOnce && path == saved.path
                    recorded = saved
                    pending = saved.job
                    try await applyReceipt(receipt, job: saved.job) { outcome in
                        guard token == generation, !stopped else { throw CancellationError() }
                        if let effect = try outcome?.confirmedFolder(under: basePath) {
                            try followFolderChange(effect, job: saved.job, listing: folder)
                            display(folder, recovering: outcome)
                            navigation.follow(effect)
                            loading = true
                        } else if !resumed { restorePendingReview(saved, folder: folder, outcome: outcome) }
                    }
                    guard token == generation, !stopped else { return }
                } else {
                    selectShortcut(open.bookmark)
                }
                display(folder, history: open.history, request: folder.path == open.path ? open.request : nil)
                if open.scope != nil || recovery?.save.includesSubfolders != nil || fallback != nil {
                    rememberSubfolders(folder.includesSubfolders, at: folder.path)
                }
                if let fallback { message = fallback }
                startHeartbeat()
                if recovery != nil, let latest = workspace.browser.request, latest.id != open.request,
                   case .server(let row) = latest.destination {
                    workspace.browser.endRequest(latest.id)
                    workspace.openServerFolder(row.folder, path: row.path, from: latest.window)
                }
            } catch is CancellationError { return }
            catch { if token == generation && !stopped && !Task.isCancelled { offline(error) } }
        }
    }

    private func clearMarks() {
        guard let workspace else { return }
        for id in rows.keys { _ = workspace.marksStore.removePortableMarks(for: id) }
    }

    private func restorePendingReview(_ saved: PendingServerSave, folder: RemoteFolder, outcome: RemoteResult?) {
        // Resolve the saved position before filtering out an old primary ID.
        // An unconfirmed draft still requires the exact original revisions.
        if folder.path == saved.path {
            display(folder, recovering: outcome)
            loading = true
        }
        let previous = saved.caption.map { [InspectorField.metadata(.caption): SelectionMetadataFieldEdit.set(.text($0))] }
        guard let values = saved.changes ?? previous,
              outcome?.complete != true || outcome?.failures.isEmpty == false || outcome?.stopped == true else { return }
        let remaining = saved.targets.filter { outcome?.targets?[$0.id]?.state.verified != true }
        guard !remaining.isEmpty else { return }
        let keys = remaining.compactMap { target in
            rows.first { $0.value.id == target.id && $0.value.revision == target.revision }?.key
        }
        if dirty || folder.path != saved.path {
            unfinishedEdits.append(SubmittedEdit(id: saved.job, keys: Set(keys),
                name: remaining.map(\.name).joined(separator: ", "), values: values, clipboard: nil,
                originals: Dictionary(remaining.map { ($0.id, $0.revision) }, uniquingKeysWith: { first, _ in first })))
        } else {
            bindDraft(keys, mode: .grid)
            draft.restoreSubmittedValues(values)
            draftBlocked = true
        }
    }

    func display(_ folder: RemoteFolder, history: FolderHistoryMove = .visit, recovering outcome: RemoteResult? = nil,
                 returning: ServerFolderHistory.Visit? = nil,
                 request: UUID? = nil) {
        guard let workspace else { return }
        cancelFieldReads()
        clearNeighbors()
        clearMarks()
        let key = rootID.map { ServerFolderHistory.key(peer: peerID, root: $0, path: folder.path) }
        let entering = path != folder.path || !tab.completedOnce
        let old: [String: String]
        if entering {
            metadataReadJob = UUID()
            reportedReads.removeAll()
            if tab.completedOnce { workspace.reviewSessions.saveBeforeClosing(tab) }
            let visit = returning ?? navigation.move(from: path, to: folder.path, direction: history, tab: tab, rows: rows)
                ?? key.flatMap { workspace.reviewSessions.visit(forServerKey: $0) }
            old = visit?.keysFollowingVerifiedEdits(outcome) ?? [:]
            if path != folder.path || visit != nil {
                let location = folder.path.dropFirst(basePath.count).reduce(ServerFolder.displayRoot) {
                    $0.appendingPathComponent($1, isDirectory: true)
                }
                tab = ReviewTab(lease: FolderLease(location), session: visit?.settings)
            }
        } else {
            old = keysAfterRenames(in: folder)
        }
        verifiedRenames.removeAll()
        path = folder.path
        let changingScope = tab.includesSubfolders != folder.includesSubfolders
        if changingScope { tab.prepareSubfolderScan(including: folder.includesSubfolders) }
        tab.serverFolderKey = key
        folders[path] = folder.children
        folderProblems[path] = nil
        if entering, workspace.serverReview === self, let currentRow { workspace.serverFolders.reveal(currentRow) }
        rows.removeAll(keepingCapacity: true)
        let photos = folder.photos.map { row in
            let key = old[row.id] ?? UUID().uuidString
            rows[key] = row
            return capture(row, key: key)
        }
        reportedReads = reportedReads.filter { rows[$0.key] != nil }
        fields = [:]
        marksOnly.removeAll()
        wantedFields.removeAll()
        viewportFields.removeAll()
        rejected.removeAll()
        scanIndex = 0
        if draft.isPaste && !dirty { clearDraft() }
        if dirty && draftTargets.contains(where: { rows[$0]?.revision != draftRevisions[$0] }) { draftBlocked = true }
        tab.markDriveConnected()
        tab.isLoading = false
        tab.metadataLoading = false
        tab.previewTargetChanged = { [weak workspace, weak tab] in
            guard let workspace, let tab, workspace.activeTab === tab else { return }
            workspace.publishPreviewTargets()
        }
        tab.replaceCaptures(photos, complete: true, marks: [:], ratings: [:], changingScope: changingScope)
        connected = true
        loading = false
        guard workspace.serverReview === self else { return }
        workspace.updateVisible(in: tab, focusFirstVisibleIfNeeded: true)
        problem = nil
        if !needsAllFields || rows.isEmpty { _ = workspace.resolveReviewPosition(in: tab) }
        workspace.finishSidebarOpen(request)
        workspace.loadFocusedMetadata()
        requestFields(Array(tab.visible.prefix(12).map(\.id)))
        if entering && key != nil { workspace.reviewSessions.observeServer(self) }
        previews.offerReader(for: folder, primaryWritable: writable)
    }

    private func publish(_ value: RemoteFields, for key: String, onlyMarks: Bool = false) {
        if onlyMarks {
            marksOnly.insert(key)
        } else {
            marksOnly.remove(key)
            fields[key] = value
        }
        // Group the folder's reads in Issues, retaining one Log entry per failed
        // photo. A refresh of the same failure must not undo an acknowledgment.
        if let problem = value.problem, let row = rows[key] {
            let previous = reportedReads[key]
            if previous?.revision != row.revision || previous?.problem != problem {
                reportedReads[key] = (row.revision, problem)
                workspace?.recordJobLog(jobID: metadataReadJob, workflow: .application, severity: .error,
                                        step: "Read Metadata", message: problem,
                                        affectedPath: ServerFolder.pathText(path + row.relativeFolder + [row.name]),
                                        attention: .untilAcknowledged)
            }
        } else {
            reportedReads[key] = nil
        }
        guard let store = workspace?.marksStore else { return }
        guard value.problem == nil || value.unreadable != nil else { return }
        if value.unreadable?.contains(.rating) != true { store.setRating(value.values.rating ?? 0, for: key) }
        if value.unreadable?.contains(.label) != true { store.setLabel(KnownLabel(portable: value.portableLabel), for: key) }
        if value.unreadable?.contains(.tag) != true {
            _ = store.setPortableTag(value.tagged, for: key, version: rows[key]?.revision ?? "")
        }
    }

    private var projectsMarks: Bool {
        tab.scope.filtersByTag || tab.usesRatings || tab.usesColors || tab.mode == .survey
    }

    private var needsAllFields: Bool {
        projectsMarks || tab.customSortRequest?.needsRemoteFields == true
    }

    private var filteringByMarks: Bool {
        hasSession && projectsMarks && tab.customSortRequest?.needsRemoteFields != true
    }

    var hasReadAllMarks: Bool {
        fields.count + marksOnly.count == rows.count && reportedReads.isEmpty
    }

    private var unreadCount: Int {
        max(0, rows.count - fields.count - (filteringByMarks ? marksOnly.count : 0))
    }

    func untagFolder(in mode: ReviewMode) {
        guard let workspace, workspace.activeTab === tab, canEdit, !draftBlocked, !tab.captures.isEmpty else { return }
        if workspace.deferSelectionMetadataDeparture(in: tab.id, resume: { [weak self, weak tab] in
            guard let self, self.tab === tab else { return }
            self.untagFolder(in: mode)
        }) { return }
        let photos = tab.captures
        if let unread = photos.first(where: { fields[$0.id]?.problem != nil }) {
            message = "Couldn’t check the tag on \(unread.filename). No tags were changed."
            return
        }
        let known = photos.filter { workspace.marksStore.entry(for: $0.id).displayedTag }
        guard !known.isEmpty || busy || fields.count != rows.count else { return }
        let job = UUID()
        if enqueue(.clearTags, keys: photos.map(\.id), job: job) != nil {
            workspace.presentMark(.tag(false), command: job, targets: known, tab: tab, mode: mode,
                                  clearingFolder: true, inspecting: false, holdFrame: false)
        }
    }

    /// Freeze membership at acceptance. Resolve the tags after earlier
    /// commands, including hidden rows, without treating unread as false.
    private func taggedKeys(_ keys: [String], order readOrder: [String], entry: ServerCommand) async throws -> [String] {
        var tagged = [String]()
        for batch in SlugWire.batches(keys, size: SlugWire.fieldBatch) {
            guard !entry.stopping else { throw CancellationError() }
            var values = [String: RemoteFields]()
            if order == readOrder {
                for key in batch { values[key] = fields[key] }
            }
            let missing = batch.filter { values[$0] == nil }
            if !missing.isEmpty {
                let result = try await read(missing.compactMap { rows[$0] }, order: readOrder)
                for key in missing {
                    guard let row = rows[key], let value = result[row.id] else { continue }
                    values[key] = value
                    if readOrder == order { publish(value, for: key) }
                }
            }
            for key in batch {
                guard let info = values[key], info.problem == nil, info.unreadable?.contains(.tag) != true,
                      let row = rows[key] else {
                    throw SlugRefusal(reason: "Couldn’t check every tag. No tags were changed.")
                }
                if info.tagged == true {
                    guard !row.ambiguous else { throw SlugRefusal(reason: "Check the companions for \(row.name).") }
                    tagged.append(key)
                }
            }
            entry.status.progress = .init(completed: batch.endIndex, total: keys.count)
        }
        guard tagged.count <= SlugWire.maxEditCount else {
            throw SlugRefusal(reason: "More than 2,000 photos are tagged. Untag smaller selections. No tags were changed.")
        }
        entry.status.progress = .init(completed: 0, total: tagged.count)
        return tagged
    }

    func metadataReadOrderChanged() {
        guard isActive else { return }
        cancelFieldReads()
        clearNeighbors()
        // Revisit only requested photos. Keep the current projection and any
        // draft while the worker resolves each photo with the new priority.
        wantedFields.formUnion(fields.keys)
        fields.removeAll(keepingCapacity: true)
        marksOnly.removeAll()
        if tab.sort == .custom {
            workspace?.synchronizeCustomSort(in: tab, forceRefresh: true, updatesVisible: false)
        }
        requestFields(targets)
    }

    /// Neighbors use the existing field reader after all visible work. Only
    /// an actual request can publish marks or make the photo editable.
    func prepareNeighbors(_ keys: [String]) {
        guard isActive else { return }
        neighborKeys = Set(keys.prefix(2))
        preparedFields = preparedFields.filter { neighborKeys.contains($0.key) }
        pendingNeighbors = neighborKeys.filter { fields[$0] == nil && preparedFields[$0] == nil && rows[$0] != nil }
        requestFields()
    }

    func clearNeighbors() {
        neighborKeys.removeAll()
        pendingNeighbors.removeAll()
        preparedFields.removeAll()
    }

    func requestViewportFields(_ keys: [String]) {
        viewportFields = keys
        requestFields(keys)
    }

    /// Only filters, sorts and the Light Table can require fields beyond the
    /// rows nominated by the inspector and visible tiles.
    func requestFields(_ keys: [String] = []) {
        guard isActive else { return }
        let previousCount = fields.count
        for key in keys where fields[key] == nil && rows[key] != nil {
            if let prepared = preparedFields.removeValue(forKey: key) {
                publish(prepared, for: key)
            } else {
                wantedFields.insert(key)
            }
        }
        if needsAllFields {
            for (key, value) in preparedFields where fields[key] == nil { publish(value, for: key) }
            clearNeighbors()
            if fields.count != previousCount {
                workspace?.updateVisible(in: tab)
                return
            }
        }
        if needsAllFields && !filteringByMarks && !marksOnly.isEmpty {
            marksOnly.removeAll()
            scanIndex = 0
        }
        if !needsAllFields { filterRemaining = 0; scanIndex = 0 }
        else { filterRemaining = unreadCount }
        guard updates == nil, !wantedFields.isEmpty || filterRemaining > 0 || !pendingNeighbors.isEmpty else { return }
        let token = readToken
        updates = Task { [weak self] in
            guard let self else { return }
            defer { if readToken == token { updates = nil } }
            do {
                // Coalesce this turn's tiles once. Each subsequent reply is
                // already a suspension point for new focus and save requests.
                await Task.yield()
                while !Task.isCancelled && token == readToken {
                    var batch = [String]()
                    if let focus = tab.focused?.id, fields[focus] == nil { batch.append(focus) }
                    for key in viewportFields where wantedFields.contains(key) && !batch.contains(key) {
                        batch.append(key)
                        if batch.count == 12 { break }
                    }
                    // A viewport, selection or edit always needs complete fields.
                    // Only a background filter scan can omit the editorial text.
                    let compact = filteringByMarks && batch.isEmpty && wantedFields.isEmpty && unreadCount > 32
                    let limit = compact ? SlugWire.markBatch : (batch.isEmpty ? SlugWire.fieldBatch : 12)
                    // A mark can preempt this read. Keep every visible row pending
                    // until its reply arrives, even if the filter scan restarts.
                    for key in wantedFields.prefix(limit) where batch.count < limit && !batch.contains(key) {
                        batch.append(key)
                    }
                    while needsAllFields && scanIndex < tab.scannedCaptures.count && batch.count < limit {
                        let key = tab.scannedCaptures[scanIndex].id
                        scanIndex += 1
                        if fields[key] == nil && !marksOnly.contains(key) && !batch.contains(key) { batch.append(key) }
                    }
                    let predicting = batch.isEmpty
                    if predicting {
                        guard pending == nil else { return }
                        batch = pendingNeighbors.compactMap { fields[$0] == nil ? $0 : nil }
                        pendingNeighbors.removeAll()
                    }
                    let requested = batch.compactMap { key in rows[key].map { (key, $0) } }
                    guard !requested.isEmpty else { return }
                    let values: [String: RemoteFields]
                    do {
                        values = try await read(requested.map(\.1), order: order, onlyMarks: compact)
                    } catch let error as SlugRefusal {
                        guard token == readToken, !Task.isCancelled else { return }
                        if predicting { continue }
                        // Finish the scan even if this batch has no usable fields.
                        values = Dictionary(uniqueKeysWithValues: requested.map {
                            ($0.1.id, RemoteFields(problem: error.localizedDescription))
                        })
                    }
                    guard token == readToken, !Task.isCancelled else { return }
                    if compact && !filteringByMarks {
                        scanIndex = 0
                        continue
                    }
                    for (key, row) in requested where rows[key] == row {
                        if compact {
                            if fields[key] == nil {
                                publish(values[row.id] ?? RemoteFields(problem: "Refresh the changed photograph."), for: key, onlyMarks: true)
                            }
                            continue
                        }
                        pendingNeighbors.remove(key)
                        if predicting, !needsAllFields, !wantedFields.contains(key) {
                            if neighborKeys.contains(key), let value = values[row.id], value.problem == nil {
                                preparedFields[key] = value
                            }
                            continue
                        }
                        if predicting, values[row.id]?.problem != nil || values[row.id] == nil { continue }
                        wantedFields.remove(key)
                        publish(values[row.id] ?? RemoteFields(problem: "Refresh the changed photograph."), for: key)
                    }
                    if projectsMarks || (needsAllFields && fields.count == rows.count) {
                        workspace?.updateVisible(in: tab)
                    } else if needsAllFields {
                        filterRemaining = unreadCount
                    }
                    if tab.isRestoringReviewPosition && (!needsAllFields || unreadCount == 0),
                       let workspace, workspace.resolveReviewPosition(in: tab) {
                        workspace.loadFocusedMetadata()
                    }
                    if wantedFields.isEmpty && pendingNeighbors.isEmpty &&
                        (!needsAllFields || scanIndex >= tab.scannedCaptures.count) { return }
                }
            } catch is CancellationError { return }
            catch { if !Task.isCancelled && token == readToken { offline(error) } }
        }
    }

    private func read(_ photos: [RemotePhoto], order: [String], onlyMarks: Bool = false) async throws -> [String: RemoteFields] {
        _ = await observation?.value
        try Task.checkCancellation()
        let ids = photos.map(\.id)
        let command: RemoteCommand = onlyMarks ? .marks(ids: ids, order: order) : .fields(ids: ids, order: order)
        guard case .fields(let values) = try await client.command(command)
        else { throw SlugRefusal(reason: "The server did not return metadata.") }
        return values
    }

    func cameraBatch(_ ids: [String], preferJPEG: Bool) async throws -> [String: RemoteCameraFacts] {
        let token = generation
        _ = await observation?.value
        guard hasSession, acceptsRead(token) else { throw CancellationError() }
        do {
            let reply = try await client.command(.camera(ids: ids, preferJPEG: preferJPEG))
            guard acceptsRead(token) else { throw CancellationError() }
            guard case .camera(let values) = reply else { return [:] }
            return values
        } catch is SlugRefusal { return [:] }
        catch is CancellationError { throw CancellationError() }
        catch {
            if acceptsRead(token) { offline(error) }
            throw CancellationError()
        }
    }

    func image(_ key: String, size: Int, priority: ReviewImagePriority = .visible, preferPrimary: Bool = false) async -> ReviewImage? {
        guard isActive, let row = rows[key],
              tab.position[key] != nil || tab.positions(in: .survey)[key] != nil ||
              workspace?.printLayout.selection?.contains(key, in: tab) == true else { return nil }
        if priority == .visible || priority == .preview { requestFields([key]) }
        let token = generation
        do {
            let focused = (priority == .visible || priority == .tinyThumbnail) && workspace?.focusedCapture?.id == key
            let image = try await previews.image(row, size: size, priority: priority,
                                                 preferPrimary: preferPrimary, focused: focused)
            guard acceptsRead(token), rows[key] == row else { return nil }
            return image
        } catch is CancellationError { return nil }
        catch is SlugRefusal { return nil }
        catch { if acceptsRead(token) { offline(error) }; return nil }
    }

    func requestTargetFields() {
        requestFields(targets)
    }

    func hasOtherDraft(than keys: [String]) -> Bool {
        (dirty || draft.isPaste) && !matchesDraft(keys)
    }

    func matchesDraft(_ keys: [String]) -> Bool {
        draftTargets == keys || (keys.count > 1 && draftTargets.count == keys.count && Set(draftTargets) == Set(keys))
    }

    func editorialSnapshot(for photo: PhotoCapture) -> EditorialMetadataSnapshot? {
        let key = photo.id
        guard isActive, !photo.hasAmbiguousCompanions, tab.byID[key] == photo,
              let row = rows[key], let source = fields[key], source.problem == nil, source.creators != nil,
              !hasUnfinishedEdit(for: key) else { return nil }
        let submitted = submittedEdits.reduce(source) { current, edit in
            edit.keys.contains(key) ? edit.applying(to: current) : current
        }
        var values = submitted.values
        guard var byline = submitted.creators else { return nil }
        if draftTargets.contains(key) {
            guard !draft.isPaste, !draftBlocked, !draft.hasInvalidKeywords, draftRevisions[key] == row.revision,
                  draftTargets.count == 1 || workspace?.needsHiddenReview(draft) != true else { return nil }
            let edits = draft.checkedEdits
            values = edits.applying(to: values)
            if edits[.metadata(.creator)] != nil {
                guard values.creator != nil || byline.count <= 1 else { return nil }
                byline = values.creator.map { [$0] + byline.dropFirst() } ?? []
            }
        }
        return EditorialMetadataSnapshot(values: values, creators: byline)
    }

    func pasteProblem(for photos: [PhotoCapture]) -> String? {
        guard canSubmitTyping, !draft.isPaste else { return "Finish the current metadata edit first." }
        guard canEdit else { return "Connect with write access to paste metadata." }
        return metadataProblem(photos) { photo in
            guard let item = fields[photo.id], canAdvance(to: photo.id) else { return "Wait for the photo’s metadata to load." }
            guard item.creators != nil else { return "The server could not supply a complete byline. Check the file and worker version." }
            return nil
        }
    }

    func metadataProblem(_ photos: [PhotoCapture], check: (PhotoCapture) -> String? = { _ in nil }) -> String? {
        guard photos.count <= SlugWire.maxEditCount else { return "Select up to 2,000 photos for a server edit." }
        for photo in photos {
            guard tab.byID[photo.id] == photo else { return XMPStoreError.sourceChanged.localizedDescription }
            if let reason = markProblem(for: photo, in: tab) ?? check(photo) { return reason }
        }
        return nil
    }

    func stagePaste(_ clipboard: EditorialClipboard, photos: [PhotoCapture], in mode: ReviewMode) -> EditorialMetadataDraft? {
        guard let workspace, workspace.activeTab === tab, !photos.isEmpty, photos == tab.editingTargets(in: mode),
              pasteProblem(for: photos) == nil else { return nil }
        endMetadataEditing()
        guard !dirty else { return nil }
        clearDraft()
        bindDraft(photos.map(\.id), mode: mode)
        draft = EditorialMetadataDraft(clipboard: clipboard, fields: clipboard.initialChecks(workspace.preferences.metadataPasteFields))
        return draft
    }

    func dismissEmptyPasteLeavingFocus() {
        if draft.isPaste && !dirty && !matchesDraft(tab.editingTargets(in: draftOrigin).map(\.id)) { clearDraft() }
    }

    func canAdvance(to key: String) -> Bool {
        canEdit && rows[key]?.ambiguous == false && fields[key]?.problem == nil &&
            !tab.pendingTrashIDs.contains(key) && !hasUnfinishedEdit(for: key)
    }

    func readyForEditing(_ keys: [String]) -> Bool {
        canEdit && !keys.isEmpty && !draftBlocked &&
            !hasOtherDraft(than: keys) &&
            keys.allSatisfy { fields[$0] != nil && canAdvance(to: $0) }
    }

    private func original(_ field: InspectorField, keys: [String]) -> SelectionMetadataFieldState {
        guard let first = keys.first else { return .empty }
        guard let initial = fields[first] else { return .loading }
        var state = field.selectionState(in: submittedValues(for: first, over: initial.values))
        for key in keys.dropFirst() {
            guard let item = fields[key] else { return .loading }
            state = field.selectionState(in: submittedValues(for: key, over: item.values), previous: state)
            if state == .mixed { break }
        }
        return state
    }

    private func submittedValues(for key: String, over original: XMPMetadata) -> XMPMetadata {
        submittedEdits.reduce(original) { values, edit in
            edit.keys.contains(key) ? edit.values.applying(to: values) : values
        }
    }

    /// Always layer newer typing above submitted values, including a return
    /// to the pre-save value while the first reply is still in flight.
    func photoInfoMetadata(for key: String) -> XMPMetadata? {
        guard let original = fields[key]?.values else { return nil }
        let values = submittedValues(for: key, over: original)
        return draftTargets == [key] && !draft.isPaste ? draft.checkedEdits.applying(to: values) : values
    }

    func value(for field: InspectorField, keys: [String]) -> SelectionMetadataFieldState {
        let initial = original(field, keys: keys)
        return matchesDraft(keys) ? draft.value(for: field, original: initial) : initial
    }

    private func bindDraft(_ keys: [String], mode: ReviewMode) {
        draftOrigin = mode
        draftTargets = keys
        draftRevisions = Dictionary(uniqueKeysWithValues: keys.compactMap { id in
            rows[id].map { (id, $0.revision) }
        })
        draftBlocked = keys.isEmpty || draftRevisions.count != keys.count
    }

    func editFromDetails(_ field: InspectorField, value: IPTCValue?, keys: [String], mode: ReviewMode) {
        guard workspace?.activeTab === tab, readyForEditing(keys),
              keys == tab.editingTargets(in: mode).map(\.id) else { return }
        edit(field, value: value, keys: keys, mode: mode)
        guard keys.count == 1, !draft.isPaste, let workspace else { return }
        autosave.stopTimer()
        if dirty && draft.canApply {
            autosave.schedule(on: workspace.draftStore.clock) { [weak self] in self?.endMetadataEditing() }
        }
    }

    func edit(_ field: InspectorField, value: IPTCValue?, keys: [String], mode: ReviewMode) {
        guard !hasOtherDraft(than: keys) else { return }
        if !dirty && !draft.isPaste { bindDraft(keys, mode: mode) }
        let initial = original(field, keys: keys)
        if field == .metadata(.keywords), case .text(let text) = value {
            draft.editKeywords(text, original: initial)
        } else { draft.edit(field, value: value, original: initial, singlePhoto: keys.count == 1) }
    }

    func changeCaption(_ text: String, keys: [String]? = nil) {
        edit(.metadata(.caption), value: .text(text), keys: keys ?? targets, mode: workspace?.activeReviewMode ?? .grid)
    }

    private func clearDraft() {
        autosave.stopTimer()
        draft = EditorialMetadataDraft()
        draftTargets = []
        draftBlocked = false
        draftRevisions.removeAll()
    }

    func discardDraft(refresh: Bool = true) {
        let refreshTarget = refresh && draftBlocked && connected && !busy && unresolved == nil
        clearDraft()
        if refreshTarget { open(path) } else { requestTargetFields() }
    }

    func endMetadataEditing() {
        guard connected, dirty, draftTargets.count == 1, !draftBlocked, !draft.isPaste else { return }
        applyMetadata()
    }

    var applyAction: ReviewCommandAction {
        let reason = draftTargets.count > SlugWire.maxEditCount ? "Select up to 2,000 photos for a server edit." :
            draft.hasInvalidKeywords ? "Check keyword quotes." :
            (draftBlocked ? "These photos changed. Copy your edits before discarding the draft." :
                "Check the selected fields and the connection.")
        let enabled = canApplyDraft
        return ReviewCommandAction(isEnabled: enabled, reason: enabled ? nil : reason) { [weak self, weak draft] in
            guard let self, self.draft === draft else { return }
            self.applyMetadata()
        }
    }

    func applyMetadata() {
        guard dirty, canApplyDraft else { return }
        autosave.stopTimer()
        let job = UUID()
        let keys = draftTargets
        let edits = SubmittedEdit(id: job, keys: Set(keys),
            name: keys.compactMap { rows[$0]?.relativeName }.joined(separator: ", "),
            values: draft.checkedEdits, clipboard: draft.clipboard)
        // Apply fixes the checked fields now. Only a refusal to accept the
        // instruction leaves this editor bound to the original selection.
        guard enqueue(.fields(edits), keys: keys, job: job) != nil else { return }
        submittedEdits.append(edits)
        clearDraft()
    }

    /// Save & Next releases the editor immediately. Replies still belong to
    /// the original photo, even if the photographer has started another edit.
    func canSaveAndAdvance(_ capture: PhotoCapture, in mode: ReviewMode) -> Bool {
        workspace?.activeTab === tab && tab.editingTarget(in: mode).photo == capture &&
            readyForEditing([capture.id]) && !draft.isPaste && !draft.hasInvalidKeywords &&
            (!dirty || draftRevisions[capture.id] == rows[capture.id]?.revision)
    }

    func saveAndAdvance(_ capture: PhotoCapture, in mode: ReviewMode, direction: Int,
                        onAdvance: (@MainActor (String) -> Void)?) {
        guard let workspace, canSaveAndAdvance(capture, in: mode) else { return }
        let key = capture.id
        guard let next = tab.advanceAfterCaption(from: key, surfaceMode: mode, direction: direction, canEdit: {
            workspace.canAdvanceMetadata(to: $0, in: tab)
        }) else {
            endMetadataEditing()
            return
        }
        endMetadataEditing()
        requestFields([next])
        workspace.loadFocusedMetadata(advancing: true)
        onAdvance?(next)
    }

    private func takeEdit(_ job: UUID) -> SubmittedEdit? {
        guard let index = submittedEdits.firstIndex(where: { $0.id == job }) else { return nil }
        return submittedEdits.remove(at: index)
    }

    private func retainFailedEdit(_ job: UUID) {
        if let edit = takeEdit(job) { keepUnfinished(edit) }
    }

    private func keepUnfinished(_ submitted: SubmittedEdit, excluding verified: Set<String> = []) {
        let keys = submitted.keys.subtracting(verified)
        guard !keys.isEmpty else { return }
        let photos = keys.compactMap { rows[$0] }
        let edit = SubmittedEdit(id: submitted.id, keys: keys,
            name: photos.count == keys.count ? photos.map(\.relativeName).sorted().joined(separator: ", ") : submitted.name,
            values: submitted.values, clipboard: submitted.clipboard,
            originals: photos.count == keys.count ? Dictionary(uniqueKeysWithValues: photos.map { ($0.id, $0.revision) }) : [:])
        if isActive, !dirty, !draft.isPaste, edit.keys.count == 1, Set(targets) == edit.keys,
           !submittedEdits.contains(where: { !edit.keys.isDisjoint(with: $0.keys) }) {
            bindDraft(targets, mode: workspace?.activeReviewMode ?? .grid)
            draft = EditorialMetadataDraft(clipboard: edit.clipboard)
            draft.restoreSubmittedValues(edit.values)
            draftBlocked = true
        } else {
            unfinishedEdits.append(edit)
        }
    }

    func hasUnfinishedEdit(for key: String) -> Bool {
        guard let row = rows[key] else { return false }
        return unfinishedEdits.contains { $0.keys.contains(key) || $0.originals[row.id] != nil }
    }

    func canReview(_ edit: SubmittedEdit) -> Bool {
        guard canEdit, !dirty, !draft.isPaste, !edit.originals.isEmpty,
              targets.count == edit.originals.count else { return false }
        return targets.allSatisfy { key in
            guard let row = rows[key], edit.originals[row.id] == row.revision else { return false }
            return fields[key] != nil && fields[key]?.problem == nil
        }
    }

    func reviewUnfinishedEdit(_ edit: SubmittedEdit) {
        guard unfinishedEdits.contains(where: { $0.id == edit.id }), canReview(edit) else { return }
        bindDraft(targets, mode: workspace?.activeReviewMode ?? .grid)
        draft = EditorialMetadataDraft(clipboard: edit.clipboard)
        draft.restoreSubmittedValues(edit.values)
        discardUnfinishedEdit(edit.id)
    }

    func discardUnfinishedEdit(_ id: UUID) {
        unfinishedEdits.removeAll { $0.id == id }
    }

    private func resolveToggle(_ photos: [RemotePhoto], order: [String]) async throws -> ReviewMarkValue {
        var tags = [Bool]()
        for batch in SlugWire.batches(photos, size: SlugWire.fieldBatch) {
            let values = try await read(Array(batch), order: order)
            for row in batch {
                guard let field = values[row.id], field.problem == nil else {
                    throw SlugRefusal(reason: "Refresh \(row.name) before changing its tag.")
                }
                tags.append(field.tagged ?? false)
            }
        }
        return .tag(MetadataMarkValue.toggledTag(tags))
    }

    /// Only a receipt for a verified write may advance a queued target's revision.
    /// A command keeps its originating review even if another folder opens.
    @discardableResult
    func enqueue(_ instruction: ServerInstruction, keys: [String], job: UUID = UUID()) -> Task<Void, Never>? {
        if case .history(let direction) = instruction {
            guard let step = historyStore.next(direction), replayProblem(step) == nil else { return nil }
        } else if !canEdit { return nil }
        let submitted = instruction.submitted
        if submitted == nil && draftTargets.count == 1 && !draft.isPaste && dirty {
            endMetadataEditing()
            guard !dirty else { return nil }
        }
        let action = instruction.action
        let files = instruction.fileRequest
        let captures = keys.compactMap { tab.byID[$0] }
        guard captures.count == keys.count, keys.allSatisfy({ rows[$0] != nil && !tab.pendingTrashIDs.contains($0) }) else { return nil }
        let trash = files?.kind == .trash
        let previous = beginHistoryStep(action, job: job, keys: keys, name: instruction.historyName)
        guard action == .edit || previous != nil else { return nil }
        let fileKind: RemoteFileJobKind?
        if case .serverEdit(_, _, let kind) = historyStore.serverSteps[job]?.action.effect { fileKind = kind }
        else if let previous { fileKind = commands.first(where: { $0.status.id == previous })?.files }
        else { fileKind = files?.kind }
        let predecessor = tail, destination = policy, readOrder = order
        let checking = observation
        let selection = PhotoFileSelection(captures, lease: tab.lease)
        let entry = ServerCommand(job: job, instruction: instruction, selection: selection, files: fileKind,
                                  policy: destination, count: historyStore.serverSteps[job]?.action.targets.count ?? keys.count,
                                  queued: predecessor != nil)
        let originalFocus = tab.focus
        let originalSelection = tab.selection
        commands.append(entry)
        if trash {
            if tab.projectTrash(selection) {
                workspace?.updateVisible(in: tab, afterMark: .removedSelection)
                workspace?.loadFocusedMetadata()
            }
        }
        if action == .edit {
            for key in keys { preparedFields[key] = nil; pendingNeighbors.remove(key) }
        } else { clearNeighbors() }
        tail = Task { [self] in
            await predecessor?.value
            let changed = await checking?.value ?? []
            entry.status.isQueued = false
            defer {
                commands.removeAll { $0 === entry }
                if trash, tab.projectTrash(selection, restoring: true), isActive {
                    workspace?.updateVisible(in: tab)
                    workspace?.loadFocusedMetadata()
                }
                if pending != job {
                    abandonHistoryStep(job)
                    retainFailedEdit(job)
                }
                for key in keys { _ = workspace?.marksStore.finishQueuedMark(job, for: key) }
                if !rejected.isEmpty {
                    // Delivery cannot use a failed prerequisite. A later
                    // explicit correction still checks its own exact files.
                    for request in imageRequests where !rejected.isDisjoint(with: request.inputs.captureIDs) {
                        if commands.contains(where: {
                            $0.request === request && $0.isMetadata && $0.operation == nil && $0.action == .edit
                        }) { continue }
                        request.failedSave = true
                    }
                    rejected.removeAll()
                }
                if commands.isEmpty && reads.isEmpty { tail = nil }
                if isActive {
                    if tab.sort == .custom {
                        workspace?.synchronizeCustomSort(in: tab, forceRefresh: true, updatesVisible: false)
                    }
                    requestFields()
                    workspace?.updateVisible(in: tab)
                    requestTargetFields()
                }
            }
            if entry.stopping {
                if files?.kind == .rename || submitted != nil { rejected.formUnion(keys) }
                var status = entry.status
                status.phase = .stopped
                status.message = "Stopped before starting."
                workspace?.showJobOutcome(status)
                return
            }
            if let previous, historyStore.serverSteps[job]?.action.effect?.serverReceipt != previous {
                // A stopped or refused command has no reversible receipt.
                return
            }
            // The worker may have observed a new companion while this command
            // waited. Never resolve the accepted keys against a replacement.
            guard changed.isDisjoint(with: keys) else {
                rejected.formUnion(keys)
                let reason = "The photo changed. Check the latest files before saving."
                message = reason
                workspace?.reportMetadataSaveIssue(reason, at: tab.lease.url, jobID: job)
                return
            }
            guard connected, pending == nil, unresolved == nil, !entry.request.failedSave else {
                let reason = "Edit was not sent. Check the previous save before editing again."
                workspace?.reportMetadataSaveIssue(reason, at: tab.lease.url, jobID: job)
                return
            }
            var photos = keys.compactMap { rows[$0] }
            // A reviewed JPEG comparison must match the revisions shown at Apply.
            if case .importJPEG = entry.operation, captures != selection.captures {
                let reason = "The photos changed. Review the import again."
                message = reason
                workspace?.reportMetadataSaveIssue(reason, at: selection.lease.url, jobID: job)
                return
            }
            guard photos.count == keys.count, selection.lease === tab.lease,
                  selection.captures.allSatisfy({ tab.byID[$0.id] == $0 }), let rootID else {
                rejected.formUnion(keys)
                let reason = "The photo changed. Review it before saving."
                message = reason
                workspace?.reportMetadataSaveIssue(reason, at: selection.lease.url, jobID: job)
                return
            }
            var mark: ReviewMarkValue?
            var upload: RemoteUpload?
            let command: RemoteCommand
            var visit: (any ServerSession)?
            defer { if let visit { Task { await visit.releaseVisit() } } }
            do {
                var keys = keys
                func save(_ patch: XMPPatch, creators: [String]? = nil) -> RemoteCommand {
                    .save(job: job, ids: photos.map(\.id), policy: destination, patch: patch, order: readOrder,
                          pasteCreators: creators, reportProgress: photos.count > 1)
                }
                func saveMark(_ value: ReviewMarkValue) -> RemoteCommand {
                    mark = value
                    return save(value.patch)
                }
                switch instruction {
                case .clearTags:
                    keys = try await taggedKeys(keys, order: readOrder, entry: entry)
                    guard !keys.isEmpty else { return }
                    photos = keys.compactMap { rows[$0] }
                    command = saveMark(.tag(false))
                case .mark(let value):
                    command = saveMark(value)
                case .toggleTag:
                    command = saveMark(try await resolveToggle(photos, order: readOrder))
                case .fields(let edit):
                    var patch = edit.values.patch
                    let creators = edit.pastedCreators
                    if creators != nil { patch.creator = .unchanged }
                    command = save(patch, creators: creators)
                case .files(let request, _):
                    command = try await request.command(job: job, photos: photos, server: self, upload: &upload)
                    entry.stopReceiving = nil
                case .template(let template):
                    guard let workspace else { return }
                    command = try await template.prepare(photos, workspace: workspace, client: client)
                case .write(let operation):
                    command = .writeMetadata(job: job, targets: photos.map(RemotePhotoVersion.init),
                                             operation: operation, reportProgress: true)
                case .history:
                    guard let previous, let step = historyStore.serverSteps[job]?.action,
                          let origin = step.serverOrigin, origin.archive == historyArchive, writable else { return }
                    // The worker verifies the receipt against the issuing directory
                    // and its current photos. Leave the visible visit's IDs intact.
                    if origin.path != path {
                        let session = try await client.anotherVisit()
                        visit = session
                        let nested = includesSubfolders(at: origin.path)
                        _ = try await listing(origin.path, recursive: nested, using: session, canStop: false)
                    }
                    command = .undo(job: job, previous: previous, reportProgress: true)
                }
                guard !entry.stopping else { return }
                guard connected else { throw RemoteError("Connection lost before saving.") }
                // A queued edit may have followed an earlier verified folder move.
                if action == .edit { historyStore.serverSteps[job]?.action.serverOrigin = historyOrigin }
                let source = historyStore.serverSteps[job]?.action.serverOrigin?.path ?? path
                let record = PendingServerSave(peer: peerID, root: rootID, path: source, job: job, action: action,
                    targets: photos.map(PendingServerSave.Target.init), caption: nil, previous: previous, changes: submitted,
                    includesSubfolders: source == path ? tab.includesSubfolders : includesSubfolders(at: source), folderJob: fileKind?.isFolder == true ? true : nil)
                do { try record.store(at: recoveryFile) }
                catch {
                    throw SlugRefusal(reason: "The edit was not sent. Slug could not record the pending save. \(error.localizedDescription)")
                }
                recorded = record
                pending = job
                do {
                    let result = try await entry.run(command, on: self, using: visit ?? client, upload: upload)
                    if fileKind == .rename, !result.failures.isEmpty || result.stopped == true {
                        for (key, row) in zip(keys, photos) where result.targets?[row.id]?.state != .saved {
                            rejected.insert(key)
                        }
                    }
                    if let previous = files?.restoredBatch, result.complete, !result.saved.isEmpty {
                        historyStore.discardServerReceipt(previous)
                    }
                    // A receipt verifies the chosen files. When a different file
                    // wins read priority, let the normal field queue resolve the
                    // displayed values after pending edits have settled.
                    let priority = workspace?.preferences.metadataReadOrder ?? .default
                    if let mark { commitMark(mark, keys: keys, photos: photos, result: result) }
                    await accept(result, action: action)
                    if case .save = command, priority.possibleConflict(savingTo: destination) != nil {
                        for key in keys {
                            guard let row = rows[key], let first = priority.sources.first(where: { source in
                                row.files.contains { file in
                                    switch source {
                                    case .sidecar: file.kind == .xmp
                                    case .raw: file.kind == .raw
                                    case .developedImage: file.kind == .raster
                                    }
                                }
                            }), !destination.includes(first) else { continue }
                            fields[key] = nil
                            wantedFields.insert(key)
                        }
                    }
                    if case .files(_, openCopies: true) = instruction, let outcome = result.copy,
                       !result.saved.isEmpty, result.complete,
                       commands.last === entry, tab.focus == originalFocus, tab.selection == originalSelection,
                       result.stopped != true, result.failures.isEmpty {
                        Task { [weak self, tab] in
                            guard let self, self.tab === tab, canNavigate, !dirty,
                                  tab.focus == originalFocus, tab.selection == originalSelection else { return }
                            let nested = files?.keepSubfolders == true && photos.contains { !$0.relativeFolder.isEmpty }
                            self.open(outcome.destination, includingSubfolders: nested ? true : nil)
                        }
                    }
                } catch is SlugRefusal {
                    // The worker can refuse a command after publication. Keep the
                    // live transport and ask the journal before deciding the outcome.
                    let receipt = try await readReceipt(job)
                    try await applyReceipt(receipt, job: job)
                }
            } catch is CancellationError where pending != job {
                return
            } catch let error as SlugRefusal {
                rejected.formUnion(keys)
                message = error.localizedDescription
                workspace?.reportMetadataSaveIssue(error.localizedDescription, at: tab.lease.url, jobID: job)
            } catch { offline(error) }
        }
        return tail
    }

    private func commitMark(_ mark: ReviewMarkValue, keys: [String], photos: [RemotePhoto], result: RemoteResult) {
        guard let store = workspace?.marksStore else { return }
        for (key, photo) in zip(keys, photos) {
            guard let saved = result.photos[photo.id], result.acceptsMetadata(for: photo.id) else { continue }
            // A mark is not evidence of a loaded caption. Never manufacture empty fields.
            switch mark {
            case .rating(let rating):
                store.setRating(rating, for: key)
                fields[key]?.values.rating = rating
            case .label(let color):
                _ = store.setLabel(color.reviewLabel, for: key)
                fields[key]?.values.label = color.portableValue
                fields[key]?.fallbackLabel = nil
            case .tag(let tagged):
                _ = store.setPortableTag(tagged, for: key, version: saved.revision)
                fields[key]?.tagged = tagged
            }
        }
    }

    private func readReceipt(_ job: UUID) async throws -> Result<RemoteResult, SlugRefusal> {
        do {
            let outcome = try await client.command(.outcome(job: job)).result(for: job)
            guard outcome.complete || writable else {
                throw RemoteError("The previous writer may still be saving. Reconnect to check its receipt.")
            }
            return .success(outcome)
        } catch let error as SlugRefusal {
            guard writable else { throw RemoteError("Reconnect when the previous writer has finished.") }
            return .failure(error)
        }
    }

    private func applyReceipt(_ receipt: Result<RemoteResult, SlugRefusal>, job: UUID,
                              prepare: (RemoteResult?) throws -> Void = { _ in }) async throws {
        switch receipt {
        case .success(let outcome):
            try prepare(outcome)
            guard let recorded, recorded.job == job else { throw RemoteError("Save status unknown.") }
            await accept(outcome, action: recorded.action)
        case .failure(let error):
            try prepare(nil)
            pending = nil
            abandonHistoryStep(job)
            retainFailedEdit(job)
            unresolved = error.localizedDescription
            message = error.localizedDescription
            workspace?.reportMetadataSaveIssue(error.localizedDescription, at: tab.lease.url, jobID: job)
        }
    }

    private func removeRecord() {
        guard let recorded else { return }
        do {
            try recorded.clear(at: recoveryFile)
            self.recorded = nil
        } catch {
            unresolved = "Could not clear the save record. \(error.localizedDescription)"
            message = unresolved
        }
    }

    func acknowledge() {
        message = nil
        unresolved = nil
        if pending == nil { removeRecord() }
    }

    /// Only a complete worker receipt can move a view, a navigation entry
    /// or another saved shortcut. An unrelated new folder can reuse a name.
    private func followFolderChange(_ effect: RemoteFolderEffect, job: UUID, listing: RemoteFolder) throws {
        guard let rootID, let workspace else { throw RemoteError("Reopen this server folder.") }
        try workspace.serverFolders.follow(effect, job: job, peer: peerID, root: rootID)
        if effect.opened != path { previews.reset() }
        if let source = effect.source {
            for (old, names) in folders.filter({ $0.key.starts(with: source) }) {
                folders[old] = nil
                if let next = effect.following(old) { folders[next] = names }
            }
            let parent = Array(source.dropLast())
            folders[parent]?.removeAll { $0 == source.last }
        }
        if let next = effect.destination, let name = next.last {
            let parent = Array(next.dropLast())
            if var names = folders[parent], !names.contains(name) {
                names.append(name)
                folders[parent] = names.sorted()
            }
        }
        folderRevision = UUID()
        if effect.source != nil, effect.destination != nil, effect.opened != path,
           effect.following(path) == effect.opened, tab.completedOnce {
            let next = effect.opened.dropFirst(basePath.count).reduce(ServerFolder.displayRoot) {
                $0.appendingPathComponent($1, isDirectory: true)
            }
            let requests = imageRequests
            let previous = tab.lease
            path = effect.opened
            tab.relocateLease(FolderLease(next))
            if !requests.isEmpty {
                let listed = Dictionary(uniqueKeysWithValues: listing.photos.map { ($0.id, $0) })
                for request in requests where request.inputs.lease === previous {
                    request.inputs.followServerFolder(to: tab.lease) { photo in
                        guard tab.byID[photo.id] == photo, let row = rows[photo.id], listed[row.id] == row else { return nil }
                        return capture(row, key: photo.id)
                    }
                }
            }
            tab.serverFolderKey = scopeKey(path)
            rememberSubfolders(tab.includesSubfolders, at: path)
            if workspace.serverReview === self { workspace.reviewSessions.observeServer(self) }
            // Relative paths stay the same while the tab’s URL changes.
            // The next display rebuilds captures with their new parent URL.
        }
    }

    private func accept(_ result: RemoteResult, action: History) async {
        guard pending == result.job else { return }
        let origin = historyStore.serverSteps[result.job]?.action.serverOrigin
        let otherFolder = origin.map { $0.path != path } ?? false
        var replacements = [String: String]()
        for (id, updated) in result.photos {
            if let verified = result.targets?[id]?.replacedImages {
                let images = Set(updated.files.filter(\.kind.isImage).map(\.revision))
                for (old, new) in verified where images.contains(new) { replacements[old] = new }
            }
        }
        // A live review can also match the original rows when a receipt lacks revisions.
        if replacements.isEmpty, !result.saved.isEmpty {
            for prior in rows.values {
                guard let updated = result.photos[prior.id] else { continue }
                for file in prior.files where file.kind.isImage {
                    if let next = updated.files.first(where: { $0.name == file.name && $0.kind == file.kind }),
                       next.revision != file.revision { replacements[file.revision] = next.revision }
                }
            }
        }
        if !replacements.isEmpty, let folder = scopeKey(origin?.path ?? path) {
            await workspace?.retainServerArrangement(replacements, for: folder)
        }
        if result.copy?.kind.isFolder == true && (!loading || connected) {
            do {
                if let effect = try result.confirmedFolder(under: origin?.base ?? basePath) {
                    let destination = otherFolder ? effect.following(path) ?? effect.opened : effect.opened
                    let sameView = path == destination
                    let (listing, _) = try await listing(destination, recursive: tab.includesSubfolders, using: client, canStop: false)
                    guard !stopped, pending == result.job else { throw RemoteError("Reopen the server folder.") }
                    try followFolderChange(effect, job: result.job, listing: listing)
                    if sameView {
                        let prior = Dictionary(uniqueKeysWithValues: rows.values.map { ($0.id, $0) })
                        if let change = RemoteFolderChanges(from: prior, children: folders[path] ?? [], to: listing) {
                            _ = applyObservedFolder(listing, change: change)
                        }
                        folders[path] = listing.children
                    } else {
                        display(listing)
                    }
                    navigation.follow(effect)
                }
            } catch {
                offline(error)
                return
            }
        }
        finish(result, action: action)
        if (result.copy?.kind.isFolder == false || otherFolder && result.copy == nil),
           !result.saved.isEmpty, connected, commands.contains(where: { $0.status.id == result.job }) {
            // Publish before accepting another file command. Watch still has
            // the previous issued IDs, including the pre-rename sources.
            if tab.includesSubfolders {
                // One watch reply covers only one changed branch. A single
                // command can affect several branches in the open tree.
                do {
                    let (current, _) = try await listing(path, recursive: true, using: client, canStop: false)
                    let prior = Dictionary(uniqueKeysWithValues: rows.values.map { ($0.id, $0) })
                    if let change = RemoteFolderChanges(from: prior, children: folders[path] ?? [], to: current) {
                        _ = applyObservedFolder(current, change: change)
                    }
                } catch { offline(error) }
            } else { await observeFolder(finishing: result.job) }
        }
    }

    func finish(_ result: RemoteResult, action: History) {
        guard pending == result.job else { return }
        pending = nil
        defer { if result.complete { removeRecord() } }
        if result.copy != nil {
            if result.copy?.kind == .rename {
                verifiedRenames = result.photos.filter { result.targets?[$0.key]?.state == .saved }
            }
            finishHistoryStep(result, command: action)
            finishCopy(result, action: action)
            return
        }
        let submittedCommand = commands.first { $0.status.id == result.job }
        let template = submittedCommand?.template
        template?.receive(result)
        let edit = takeEdit(result.job)
        let step = historyStore.serverSteps[result.job]?.action
        let issuingPath = step?.serverOrigin?.path ?? path
        // Receipt IDs belong to the photos before the write. Resolve them once
        // before publishing the new revisions to the editor and Undo.
        var verifiedKeys: Set<String> = []
        if let targets = result.targets, action == .edit {
            verifiedKeys = Set(rows.compactMap { key, row in targets[row.id]?.state.verified == true ? key : nil })
            step?.targets = verifiedKeys
        }
        for (key, value) in rows where issuingPath == path {
            let state = result.targets?[value.id]?.state
            if state == .failed || state == .partial || state == .uncertain || state == .unattempted ||
                (result.targets == nil && !result.failures.isEmpty) {
                rejected.insert(key)
                if draftRevisions[key] != nil { draftBlocked = true }
            }
            if let row = result.photos[value.id], state != .failed, state != .unattempted, state != .uncertain,
               result.targets != nil || result.failures.isEmpty {
                let accepted = result.acceptsMetadata(for: value.id)
                if draftRevisions[key] == value.revision && state?.verified == true {
                    draftRevisions[key] = row.revision
                }
                rows[key] = row
                let update: (PhotoCapture) -> PhotoCapture = { photo in
                    PhotoCapture.remote(row, id: key, directory: photo.directory)
                }
                if accepted, let prior = tab.byID[key] {
                    for request in imageRequests {
                        if let updated = request.advance(prior, updating: update),
                           let draft = workspace?.exports.draft, draft.remote?.request === request {
                            draft.refreshEligibility(key, updated)
                        }
                    }
                }
                tab.publishMetadataCapture(key, updating: update)
                if let selection = workspace?.selectionMetadataState.departure?.targets, selection.lease === tab.lease {
                    _ = selection.advance(key, updating: update)
                }
                if let edit, accepted, let previous = fields[key] {
                    publish(edit.applying(to: previous), for: key)
                } else if template != nil || submittedCommand?.operation != nil || action != .edit || !result.failures.isEmpty || edit != nil {
                    fields[key] = nil
                    wantedFields.insert(key)
                }
            }
        }
        // A worker stopped during publication can have a durable list of files
        // before it has identified the resulting captures for Undo.
        finishHistoryStep(result, command: action)
        if !result.complete || !result.failures.isEmpty {
            let count = result.saved.count
            var details = [count == 1 ? "1 file saved." : "\(count) files saved."]
            if let file = result.uncertain { details.append("1 unconfirmed save to \(file).") }
            details += result.failures
            if let targets = result.targets {
                let groups = Dictionary(grouping: targets.values, by: \.state)
                let labels: [(RemoteTarget.State, String)] = [
                    (.saved, "saved"), (.unchanged, "unchanged"), (.partial, "partially saved"),
                    (.failed, "failed"), (.uncertain, "unconfirmed"), (.unattempted, "not attempted"),
                ]
                for (state, label) in labels {
                    guard let group = groups[state] else { continue }
                    let names = group.map(\.name).sorted().prefix(3).joined(separator: ", ") + (group.count > 3 ? "…" : "")
                    details.append("\(group.count) \(label) (\(names)).")
                }
            }
            if let edit { keepUnfinished(edit, excluding: verifiedKeys) }
            if !result.complete && result.uncertain == nil { details.append("The worker stopped before finishing.") }
            if count > 0 && !result.hasUndoTargets {
                details.append("Undo is unavailable for this edit. Check the saved files before editing again.")
            }
            if !result.complete { unresolved = "Check the files affected by this incomplete save." }
            message = details.joined(separator: "\n")
            workspace?.reportMetadataSaveIssue(message ?? "Check the save.", at: tab.lease.url, jobID: result.job)
        } else if result.stopped == true && template == nil {
            if let edit { keepUnfinished(edit, excluding: verifiedKeys) }
            let verified = result.targets?.values.count { $0.state.verified } ?? 0
            let total = result.targets?.count ?? verified
            message = "Metadata save stopped after \(verified) of \(total) photos. Check the remaining selection before applying again."
        } else if submittedCommand?.operation != nil {
            let count = result.saved.count
            workspace?.postReviewStatus(count == 0 ? "Metadata already up to date." :
                (count == 1 ? "Saved metadata in 1 file." : "Saved metadata in \(count) files."))
        } else if let edit, let clipboard = edit.clipboard {
            workspace?.rememberMetadataPaste(clipboard, edits: edit.values)
        }
    }

    /// Join the same chain as edits before the caller can suspend. Later
    /// commands wait only until the reader has its own verified inputs.
    func reserveRead(_ request: ServerImageRequest) -> ServerRead {
        endMetadataEditing()
        let read = ServerRead(request, after: tail)
        reads.append(read)
        tail = read.finished
        return read
    }

    func finishRead(_ read: ServerRead) {
        reads.removeAll { $0 === read }
        read.release()
        if tail == read.finished { tail = read.predecessor }
        if reads.isEmpty && commands.isEmpty && workspace?.finishingServers.isEmpty != false { tail = nil }
    }

    func waitForImageSources(_ read: ServerRead) async throws {
        let request = read.request
        await read.predecessor?.value
        _ = await observation?.value
        try Task.checkCancellation()
        let keys = Set(request.inputs.captureIDs)
        guard connected, !stopped, request.inputs.lease === tab.lease,
              pending == nil, unresolved == nil, !request.failedSave,
              !keys.contains(where: { hasUnfinishedEdit(for: $0) }) else {
            throw RemoteError("Check the earlier server edits before using these photos.")
        }
    }

    func downloadAction(in mode: ReviewMode = .grid,
                        chooseFolder: @escaping (ServerDownloadPicker) -> URL? = { $0.chooseFolder() }) -> ReviewCommandAction {
        let photos = canStartCommand ? workspace?.fileTargets(in: mode) ?? [] : []
        let inspecting = !tab.usesThumbnailSelection(in: mode)
        let reason: String
        if loading { reason = "Wait for this folder to open." }
        else if !connected { reason = "Reconnect to the server to download photos." }
        else if !canStartCommand { reason = "Finish the pending edit before downloading." }
        else { reason = inspecting ? "Display a photo to download." : "Select photos in this view." }
        var action = ReviewCommandAction(isEnabled: !photos.isEmpty, reason: reason) {
            [weak self, generation, includeCompanions] in
            guard let self, canStartCommand, !stopped, self.generation == generation else { return }
            let selected = photos.compactMap { tab.byID[$0.id] == $0 ? rows[$0.id] : nil }
            guard selected.count == photos.count else {
                message = "The selected photos changed. Check the selection and try again."
                return
            }
            let nested = selected.contains { !$0.relativeFolder.isEmpty }
            let picker = ServerDownloadPicker(photos: photos, includeCompanions: includeCompanions, hasSubfolders: nested,
                                              workspace: workspace, sourceName: path.last ?? shareName)
            let request = ServerImageRequest(PhotoFileSelection(photos, lease: tab.lease), prefersPairedJPEG: false, wholeCapture: true)
            choosingDownload = request
            defer { choosingDownload = nil }
            guard let folder = chooseFolder(picker), canStartCommand, !stopped, self.generation == generation else { return }
            guard !request.failedSave, request.inputs.captures.allSatisfy({ tab.byID[$0.id] == $0 }) else {
                message = "The selected photos changed. Check the selection and try again."
                return
            }
            acceptDownload(request.inputs.captures, picker: picker, parent: folder)
        }
        action.title = ShortcutCommand.downloadTitle(inspecting: inspecting)
        return action
    }
}

extension ServerReview {
    private func startHeartbeat() {
        heartbeat = Task { [weak self, generation] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                guard let self, self.generation == generation, connected, workspace != nil else { return }
                await checkFolder()
                previews.keepReaderAlive()
            }
        }
    }

    /// One ordered check doubles as the session heartbeat. Old workers and
    /// sessions settling a write or transfer still get the original ping.
    func checkFolder() async {
        await observeFolder(finishing: nil)
    }

    private func observeFolder(finishing job: UUID?) async {
        guard !stopped, connected, job != nil || (!loading && workspace?.isQuitting != true) else { return }
        if let observation { _ = await observation.value; if job == nil { return } }
        let token = generation
        let completingFiles = job != nil && commands.contains { $0.status.id == job }
        guard completingFiles || (isActive && !busy && !renderingPrint), pending == nil, unresolved == nil else {
            do { _ = try await client.command(.ping) }
            catch is CancellationError { return }
            catch { if !Task.isCancelled, token == generation, connected { offline(error) } }
            return
        }
        var priority = [String]()
        for key in [tab.previewFocus, tab.focus, tab.reference].compactMap({ $0 }) + draftTargets.prefix(12) {
            if let id = rows[key]?.id, !priority.contains(id) { priority.append(id) }
        }
        // A parked review only pings.
        let requestingAccess = !writable
        let request = RemoteCommand.watch(path: path, priority: priority, requestWriteAccess: requestingAccess ? true : nil)
        let work = Task(priority: .utility) { [weak self, client] () -> Set<String> in
            do {
                try Task.checkCancellation()
                let result = try await client.command(request)
                guard let self, acceptsRead(token) || ((completingFiles || busy) && connected && !stopped) else { return [] }
                let change: RemoteFolderChanges
                switch result {
                case .unchanged: return []
                case .changes(let delta): change = delta
                case .writeAccess(let delta) where requestingAccess:
                    writable = true
                    guard let delta else { return [] }
                    change = delta
                default: throw RemoteError("Invalid server folder response.")
                }
                let current = tab.scannedCaptures.compactMap { rows[$0.id] }
                let folder = try change.applying(to: current, children: folders[path] ?? [], at: path,
                                                 includesSubfolders: tab.includesSubfolders)
                observation = nil
                let affected = applyObservedFolder(folder, change: change)
                await client.rememberListing(folder)
                return affected
            } catch is CancellationError { return [] }
            catch {
                if let self, acceptsRead(token) || completingFiles || busy { offline(error) }
                return []
            }
        }
        observation = work
        _ = await work.value
        if observation == work { observation = nil }
    }

    /// A renamed row may retain its review key only when the receipt and
    /// the fresh listing agree on the complete group. A filename never suffices.
    private func keysAfterRenames(in folder: RemoteFolder) -> [String: String] {
        var keys = Dictionary(uniqueKeysWithValues: rows.map { ($0.value.id, $0.key) })
        guard !verifiedRenames.isEmpty else { return keys }
        let actual = Dictionary(uniqueKeysWithValues: folder.photos.map { ($0.id, $0) })
        for (old, moved) in verifiedRenames where actual[old] == nil && actual[moved.id] == moved {
            if keys[moved.id] == nil, let key = keys.removeValue(forKey: old) { keys[moved.id] = key }
        }
        return keys
    }

    /// Keep the live tab, editor, focus and prepared work for surviving photos.
    /// Return any superseded keys to commands accepted during the round trip.
    private func applyObservedFolder(_ folder: RemoteFolder, change: RemoteFolderChanges) -> Set<String> {
        guard let workspace else { return [] }
        if change.children != nil { folders[path] = folder.children }
        guard !change.updates.isEmpty || !change.removed.isEmpty else { return [] }

        let previous = keysAfterRenames(in: folder)
        let renamed = Set(verifiedRenames.values.compactMap { previous[$0.id] })
        verifiedRenames.removeAll()
        let removed = Set(change.removed.compactMap { previous[$0] })
        let revised = Set(change.updates.compactMap { previous[$0.photo.id] }).subtracting(renamed)
        let affected = removed.union(revised)
        let loaded = revised.filter { fields[$0] != nil }
        let priorFocus = tab.previewFocus
        var next = [String: RemotePhoto](minimumCapacity: folder.photos.count)
        let captures = folder.photos.map { row -> PhotoCapture in
            let key = previous[row.id] ?? UUID().uuidString
            next[key] = row
            if let capture = tab.byID[key], rows[key] == row { return capture }
            return capture(row, key: key)
        }

        // A pending batch publishes only rows that still match. Let it
        // finish so arrivals cannot interrupt visible and neighboring reads.
        // The next filter batch must scan the new ordering from the start.
        scanIndex = 0
        tab.dateTask?.cancel()
        tab.dateTask = nil
        if !affected.isDisjoint(with: draftTargets), dirty || draft.isPaste {
            autosave.stopTimer()
            draftBlocked = true
        }
        for key in removed {
            reportedReads[key] = nil
            _ = workspace.marksStore.removePortableMarks(for: key)
            tab.dates[key] = nil
            tab.datedRevisions[key] = nil
        }
        marksOnly.subtract(affected)
        for key in affected {
            fields[key] = nil
            preparedFields[key] = nil
            cameraReads.sorted[key] = nil
        }
        wantedFields.subtract(removed)
        wantedFields.formUnion(loaded)
        neighborKeys.subtract(removed)
        pendingNeighbors.subtract(removed)
        pendingNeighbors.formUnion(revised.intersection(neighborKeys))
        for key in renamed {
            guard let prior = tab.byID[key], let row = next[key] else { continue }
            if draftRevisions[key] == rows[key]?.revision { draftRevisions[key] = row.revision }
            for request in imageRequests {
                request.advance(prior) { _ in self.capture(row, key: key) }
            }
        }
        rows = next
        for key in renamed {
            if let value = fields[key] { publish(value, for: key) }
        }
        tab.replaceCaptures(captures, complete: true, marks: workspace.marksStore.displaySnapshot,
                            ratings: workspace.ratings, labels: workspace.reviewLabels,
                            pendingTrash: trashSelections)
        guard isActive else { return affected }
        workspace.updateVisible(in: tab)
        if priorFocus != tab.previewFocus, !dirty && !draft.isPaste {
            workspace.loadFocusedMetadata()
        } else {
            workspace.publishPreviewTargets()
            requestTargetFields()
        }
        return affected
    }
}

extension ServerReview {
    private func readTree(_ target: [String], canStop: Bool, using session: (any ServerSession)? = nil) async throws -> RemoteFolder {
        subfolderScan = JobStatus(id: UUID(), workflow: .application, phase: .running,
                                  canStop: canStop, titleOverride: "Reading subfolders")
        let work = Task { [client = session ?? client] in try await client.listTree(target) }
        loadingTree = work
        defer {
            subfolderScan = nil
            loadingTree = nil
        }
        let folder = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
        guard !work.isCancelled else { throw CancellationError() }
        return folder
    }

    func stopReadingSubfolders() {
        guard subfolderScan?.canStop == true else { return }
        subfolderScan?.phase = .stopping
        subfolderScan?.canStop = false
        loadingTree?.cancel()
    }

    private func capture(_ row: RemotePhoto, key: String) -> PhotoCapture {
        let directory = row.relativeFolder.reduce(tab.lease.url) { $0.appendingPathComponent($1, isDirectory: true) }
        return PhotoCapture.remote(row, id: key, directory: directory)
    }

    private func scopeKey(_ path: [String]) -> String? {
        rootID.map { ServerFolderHistory.key(peer: peerID, root: $0, path: path) }
    }

    func includesSubfolders(at target: [String]) -> Bool {
        guard let key = scopeKey(target) else { return false }
        return workspace?.saved.serverFoldersIncludingSubfolders?.contains(key) == true
    }

    private func rememberSubfolders(_ enabled: Bool, at target: [String]) {
        guard let workspace, let key = scopeKey(target) else { return }
        var keys = workspace.saved.serverFoldersIncludingSubfolders ?? []
        guard keys.contains(key) != enabled else { return }
        if enabled { keys.insert(key) } else { keys.remove(key) }
        workspace.saved.serverFoldersIncludingSubfolders = keys.isEmpty ? nil : keys
        workspace.saveWorkspace()
    }

    func subfolderAction(for target: [String]) -> ReviewCommandAction {
        let checked = target == path ? tab.includesSubfolders : includesSubfolders(at: target)
        let token = generation
        let reason = hasSession ? "Finish the current work before changing folders." : "Connect to Slug Server to include subfolders."
        let enabled = hasSession && canNavigate && target.starts(with: basePath)
        return .init(isEnabled: enabled, isChecked: checked, reason: reason) { [weak self] in
            guard let self, enabled, generation == token, workspace?.serverReview === self,
                  canNavigate, !stopped, workspace?.hasReviewModal == false else { return }
            if target == path {
                open(target, includingSubfolders: !checked)
            } else {
                rememberSubfolders(!checked, at: target)
            }
        }
    }
}
