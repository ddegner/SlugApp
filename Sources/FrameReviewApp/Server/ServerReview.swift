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

    func openServerFolder(_ folder: ServerFolder, path: [String]? = nil) {
        guard !reviewInteractionBlocked, serverFolders.items.contains(folder) else { return }
        guard folder.parked == nil else {
            notice = "This folder was removed. Restore it in its parent folder before opening this shortcut."
            return
        }
        let destination = path ?? folder.path
        guard destination.starts(with: folder.path) else { return }
        if deferSelectionMetadataDeparture(resume: { [weak self] in self?.openServerFolder(folder, path: destination) }) { return }
        let existing = server(for: folder.profileID)
        if existing?.matches(folder) == false {
            notice = "This shortcut belongs to a different archive."
            return
        }
        if let active = serverReview, active === existing {
            cancelSidebarFolderOpen()
            active.open(destination, from: folder)
            return
        }
        guard leaveSlugServer(keepingConnection: true) else { return }
        cancelSidebarFolderOpen()
        let review = idleServers.removeValue(forKey: folder.profileID) ?? ServerReview(workspace: self, location: folder)
        serverReview = review
        review.attach()
        showGrid()
        review.open(destination, from: folder)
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
            leaveSlugServer()
        } else if let location = review.location, idleServers[location.profileID] === review {
            idleServers[location.profileID] = nil
            review.stop()
        }
    }

    @discardableResult
    func leaveSlugServer(keepingConnection: Bool = false) -> Bool {
        guard let review = serverReview else { return true }
        guard review.canLeave else { return false }
        if keepingConnection, review.connected, let location = review.location {
            review.suspend()
            idleServers[location.profileID] = review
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
    private var mayDepart: Bool {
        guard !busy, previewHandoff == nil, finderHandoff == nil, exportRead == nil, unfinishedEdits.isEmpty else { return false }
        if let pending {
            return !connected && recorded?.job == pending && !hasNewTyping
        }
        return !dirty
    }
    private(set) var tab: ReviewTab
    var path = [String]()
    private(set) var navigation = ServerFolderHistory()
    var folders = [[String]: [String]]()
    private(set) var supportsFolderChildren = false
    private(set) var folderProblems = [[String]: String]()
    @ObservationIgnored private var folderReads = [[String]: Task<Void, Never>]()
    var folderRevision = UUID()
    var canLeave: Bool {
        guard mayDepart, !renderingPrint else {
            message = "Finish or discard the pending work before changing folders."
            return false
        }
        return true
    }
    var rows = [String: RemotePhoto]()
    var fields = [String: RemoteFields]()
    @ObservationIgnored private var metadataReadJob = UUID()
    @ObservationIgnored private var reportedReads = [String: (revision: String, problem: String)]()
    private(set) var supportsCameraInfo = false
    private(set) var supportsSavedMetadata = false
    private(set) var supportsBatchTemplates = false
    private(set) var supportsExport = false
    private(set) var supportsFolderInfo = false
    private(set) var supportsSubfolders = false
    private(set) var subfolderScan: JobStatus?
    @ObservationIgnored private var loadingTree: Task<RemoteFolder, Error>?
    private(set) var shareName = ""
    var exportRead: ServerImageRequest?
    var templateRuns: [ServerTemplateJob] = []
    private var savedMetadataJob: UUID?
    private(set) var supportsCropInfo = false
    @ObservationIgnored var cameraReads = ServerCameraReads()
    var connected = false
    var writable = false
    var loading = false
    var queued = 0
    var transferring = false
    var downloadStatus: JobStatus?
    var saveStatus: JobStatus?
    var copyStatus: JobStatus?
    private(set) var supportsCopyPhotos = false
    private(set) var supportsDuplicatePhotos = false
    private(set) var supportsRenamePhotos = false
    private(set) var supportsTrashPhotos = false
    private(set) var supportsFolderJobs = false
    private(set) var supportsUploadFiles = false
    var waitingTrash: [JobStatus] = []
    private var trashSelections: [UUID: PhotoFileSelection] = [:]
    var canQueueTrash: Bool {
        !trashSelections.isEmpty && queued == trashSelections.count && connected && writable &&
        !stopped && !loading && !dirty && unresolved == nil && unfinishedEdits.isEmpty && workspace?.isQuitting != true
    }
    @ObservationIgnored private var verifiedRenames: [String: RemotePhoto] = [:]
    var copyScope: String? { scopeKey(basePath) }
    @ObservationIgnored var downloadTask: Task<Void, Never>?
    var renderingPrint = false
    var previewHandoff: ServerPreviewHandoff?
    var finderHandoff: ServerFinderHandoff?
    private var clearingTags: (mode: ReviewMode, photos: [PhotoCapture])?
    var busy: Bool {
        queued > 0 || transferring || clearingTags != nil || historyStore.replaying != nil ||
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
    var historyStore = ReviewUndoHistory() {
        didSet { restorationJobs.removeAll() }
    }
    // The worker verifies these receipt IDs. They live only as long as this sheet.
    @ObservationIgnored var restorationJobs: [UUID] = []
    @ObservationIgnored var submittedSteps = [UUID: SubmittedStep]()
    @ObservationIgnored var layoutReplay: Task<Void, Never>?
    var undo: [UUID] { historyStore.receiptIDs(.undo) }
    var redo: [UUID] { historyStore.receiptIDs(.redo) }
    private(set) var draft = EditorialMetadataDraft()
    private(set) var draftOrigin: ReviewMode = .grid
    private var draftJob: UUID?
    struct AdvancedEdit: Identifiable {
        let id: UUID
        let key: String
        let name: String
        let values: InspectorEdits

        var text: String { ServerReview.text(for: values) }
    }
    private var advancing = [AdvancedEdit]()
    private(set) var unfinishedEdits = [AdvancedEdit]()
    private let autosave = MetadataAutosaveTimer()
    var dirty: Bool { draft.hasPendingChanges || draftSent != nil }
    private var hasNewTyping: Bool {
        guard let draftSent else { return draft.hasPendingChanges }
        return draft.hasInvalidKeywords || draft.checkedEdits.contains { draftSent[$0.key] != $0.value }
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

    private var isActive: Bool {
        workspace?.serverReview === self && connected && !loading && !stopped
    }

    /// Only the current, connected review may consume a read or report its
    /// failure. Saves use their job receipts even after the connection ends.
    func acceptsRead(_ token: UUID) -> Bool {
        !Task.isCancelled && generation == token && isActive
    }

    var targets: [String] { tab.editingTargets(in: workspace?.activeReviewMode ?? .grid).map(\.id) }
    var canEdit: Bool {
        isActive && copyStatus == nil && savedMetadataJob == nil && writable && !transferring && !renderingPrint &&
        clearingTags == nil && unresolved == nil && (pending == nil || queued > 0) && workspace?.isQuitting != true
    }
    var canNavigate: Bool {
        isActive && !busy && previewHandoff == nil && finderHandoff == nil && exportRead == nil &&
        !renderingPrint && !dirty && pending == nil && unfinishedEdits.isEmpty && workspace?.isQuitting != true
    }
    var canApplyDraft: Bool {
        canEdit && (!busy || draft.isPaste && queued > 0) && draftSent == nil && !draftBlocked &&
        draft.canApply && !draftTargets.isEmpty && draftTargets.count <= 2_000 &&
        (draftTargets.count == 1 && !draft.isPaste || workspace?.needsHiddenReview(draft) != true) &&
        (!draft.isPaste || matchesDraft(tab.editingTargets(in: draftOrigin).map(\.id))) && draftTargets.allSatisfy {
            guard let row = rows[$0] else { return false }
            return draftRevisions[$0] == row.revision
        }
    }
    var unresolved: String?
    private var rootID: String?
    private var order: [String] { (workspace?.preferences.metadataReadOrder ?? .default).wire }
    @ObservationIgnored private var updates: Task<Void, Never>?
    @ObservationIgnored private var tail: Task<Void, Never>?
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
    private var supportsBulkMarks = false
    var filterRemaining = 0
    @ObservationIgnored private var heartbeat: Task<Void, Never>?
    @ObservationIgnored private var watchesFolder = false
    @ObservationIgnored private var observation: Task<Set<String>, Never>?
    @ObservationIgnored private var stopped = false
    @ObservationIgnored private var awaitingAction: History = .edit
    private(set) var draftSent: InspectorEdits?
    @ObservationIgnored private var saveAfterMarks = false
    enum History: String, Codable { case edit, undo, redo }

    init(workspace: Workspace, session: (any ServerSession)? = nil, location: ServerFolder? = nil) {
        self.workspace = workspace
        self.location = location
        let client = session ?? SlugClient(media: workspace.media, profileID: location?.profileID)
        self.client = client
        previews = ServerPreviewQueue(client: client)
        inspections = ServerPreviewQueue(client: client, inspectingWith: workspace.media)
        if let id = location?.profileID {
            recoveryFile = workspace.pendingServerSave.deletingLastPathComponent().appending(path: "PendingServerSave-\(id.uuidString).json")
        } else { recoveryFile = workspace.pendingServerSave }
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
              capture.files.contains(where: { $0.url == request.url && $0.revision == request.revision })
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
        historyStore = ReviewUndoHistory()
        submittedSteps.removeAll()
        startHeartbeat()
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        connected = false
        previewHandoff?.stop()
        finderHandoff?.stop()
        stopDownload()
        stopCopy()
        for status in waitingTrash { stopCopy(status.id) }
        detach()
        Task { [client] in await client.disconnect() }
    }

    func readyToQuit() async -> Bool {
        await layoutReplay?.value
        await tab.arrangementTask?.value
        while queued > 0, let work = tail { await work.value }
        if !mayDepart {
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
        observation?.cancel()
        observation = nil
        clearingTags = nil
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
        if workspace?.serverReview === self { workspace?.loadFocusedMetadata() }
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
        guard connected, supportsFolderChildren, !loading, !stopped, matches(row.folder),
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
        guard canNavigate, !writable else { return }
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

    func open(_ requested: [String], from bookmark: ServerFolder? = nil, history: FolderHistoryMove = .visit,
              includingSubfolders requestedScope: Bool? = nil) {
        guard workspace?.serverReview === self, !stopped, !loading, !renderingPrint, previewHandoff == nil,
              finderHandoff == nil, requested.starts(with: bookmark?.path ?? basePath) else { return }
        if history == .back && requested != navigation.back.last { return }
        if history == .forward && requested != navigation.forward.last { return }
        if connected, workspace?.deferSelectionMetadataDeparture(in: tab.id, resume: { [weak self] in
            self?.open(requested, from: bookmark, history: history, includingSubfolders: requestedScope)
        }) == true { return }
        guard !busy, !connected || canLeave else { return }
        guard connected || requested == path || canLeave else { return }
        if let bookmark, bookmark != location {
            guard bookmark.parked == nil, bookmark.profileID == location?.profileID, pending == nil else { return }
            if let rootID, !bookmark.accepts(peer: peerID, root: rootID) {
                workspace?.notice = "This shortcut belongs to a different archive."
                return
            }
        }
        cancelRequests()
        if let bookmark, bookmark != location {
            workspace?.reviewSessions.saveBeforeClosing(tab)
            clearMarks()
            rows.removeAll()
            historyStore = ReviewUndoHistory()
            submittedSteps.removeAll()
            navigation = ServerFolderHistory()
            location = bookmark
            path = bookmark.path
            tab = ReviewTab(lease: FolderLease(ServerFolder.displayRoot))
        }
        if !connected && path.isEmpty && !basePath.isEmpty { path = basePath }
        loading = true
        tab.markDriveDisconnected()
        let token = generation
        connectTask = Task { [weak self] in
            guard let self else { return }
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
                    rootID = hello.root
                    peerID = peer
                    folders.removeAll()
                    folderProblems.removeAll()
                    supportsFolderChildren = hello.folderChildren == true
                    writable = hello.writable
                    supportsCameraInfo = hello.cameraInfo == true
                    supportsSavedMetadata = hello.savedMetadata == true
                    supportsBatchTemplates = hello.batchTemplates == true
                    supportsExport = hello.exportSources == true
                    supportsFolderInfo = hello.folderInfo == true
                    supportsSubfolders = hello.subfolders == true
                    supportsCopyPhotos = hello.copyPhotos == true
                    supportsDuplicatePhotos = hello.duplicatePhotos == true
                    supportsRenamePhotos = hello.renamePhotos == true
                    supportsTrashPhotos = hello.trashPhotos == true
                    supportsFolderJobs = hello.folderJobs == true
                    supportsUploadFiles = hello.uploadFiles == true
                    shareName = hello.name
                    supportsCropInfo = hello.cropInfo == true
                    supportsBulkMarks = hello.bulkMarks == true
                    watchesFolder = hello.folderChanges == true
                    for start in stride(from: 0, to: restorationJobs.count, by: 256) {
                        let jobs = Array(restorationJobs.dropFirst(start).prefix(256))
                        guard case .ok = try await client.command(.resumeHistory(jobs: jobs)) else {
                            throw RemoteError("Could not verify the server’s Undo history.")
                        }
                    }
                    if let saved = try PendingServerSave.read(at: recoveryFile) {
                        guard saved.root == hello.root, saved.peer == peer else {
                            throw RemoteError("Reconnect to the original server to check the pending save.")
                        }
                        if !saved.path.starts(with: basePath) {
                            guard let anchor = workspace?.serverFolders.items.first(where: {
                                $0.profileID == location?.profileID && $0.accepts(peer: peer, root: hello.root)
                                    && saved.path.starts(with: $0.path)
                            }) else { throw RemoteError("Add the original server folder again to check the pending save.") }
                            navigation = ServerFolderHistory()
                            location = anchor
                        }
                        destination = saved.path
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
                let recursive = recovery?.save.includesSubfolders ?? requestedScope ?? includesSubfolders(at: destination)
                guard !recursive || supportsSubfolders else {
                    throw RemoteError("Update Slug Server to review photos from subfolders.")
                }
                var fallback: String?
                let folder: RemoteFolder
                if recursive {
                    do {
                        folder = try await readTree(destination, canStop: recovery == nil && !dirty)
                    } catch {
                        guard recovery == nil, !dirty, !stopped, token == generation, !Task.isCancelled,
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
                guard token == generation, !stopped else { return }
                if let (saved, receipt) = recovery {
                    let resumed = pending == saved.job && tab.completedOnce && path == saved.path
                    recorded = saved
                    pending = saved.job
                    awaitingAction = saved.action
                    try await applyReceipt(receipt, job: saved.job) { outcome in
                        guard token == generation, !stopped else { throw CancellationError() }
                        if let effect = try outcome?.confirmedFolder(under: basePath) {
                            try followFolderChange(effect, job: saved.job)
                            display(folder, recovering: outcome, keepingHistory: resumed)
                            navigation.follow(effect)
                            loading = true
                        } else if !resumed { restorePendingReview(saved, folder: folder, outcome: outcome) }
                    }
                    guard token == generation, !stopped else { return }
                }
                display(folder, history: history)
                if requestedScope != nil || recovery?.save.includesSubfolders != nil || fallback != nil {
                    rememberSubfolders(folder.includesSubfolders, at: destination)
                }
                if let fallback { message = fallback }
                startHeartbeat()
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
        display(folder, recovering: outcome)
        loading = true
        let previous = saved.caption.map { [InspectorField.metadata(.caption): SelectionMetadataFieldEdit.set(.text($0))] }
        guard let values = saved.changes ?? previous else { return }
        let keys = saved.targets.compactMap { target in
            rows.first { $0.value.id == target.id && $0.value.revision == target.revision }?.key
        }
        bindDraft(keys, mode: .grid)
        draft.restoreSubmittedValues(values)
        draftJob = saved.job
        draftSent = values
        draftBlocked = keys.count != saved.targets.count || keys.isEmpty
    }

    func display(_ folder: RemoteFolder, history: FolderHistoryMove = .visit, recovering outcome: RemoteResult? = nil,
                 keepingHistory: Bool = false) {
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
            let visit = navigation.move(from: path, to: folder.path, direction: history, tab: tab, rows: rows)
                ?? key.flatMap { workspace.reviewSessions.visit(forServerKey: $0) }
            old = visit?.keysFollowingVerifiedEdits(outcome) ?? [:]
            if path != folder.path || visit != nil {
                let location = folder.path.dropFirst(basePath.count).reduce(ServerFolder.displayRoot) {
                    $0.appendingPathComponent($1, isDirectory: true)
                }
                tab = ReviewTab(lease: FolderLease(location), session: visit?.settings)
            }
            if !keepingHistory {
                historyStore = ReviewUndoHistory()
                submittedSteps.removeAll()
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
        if entering, let currentRow { workspace.serverFolders.reveal(currentRow) }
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
        workspace.updateVisible(in: tab, focusFirstVisibleIfNeeded: true)
        problem = nil
        if !needsAllFields || rows.isEmpty { _ = workspace.resolveReviewPosition(in: tab) }
        workspace.loadFocusedMetadata()
        requestFields(Array(tab.visible.prefix(12).map(\.id)))
        if entering && key != nil { workspace.reviewSessions.observeServer(self) }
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
        clearingTags != nil || projectsMarks || tab.customSortRequest?.needsRemoteFields == true
    }

    private var filteringByMarks: Bool {
        supportsBulkMarks && projectsMarks && clearingTags == nil && tab.customSortRequest?.needsRemoteFields != true
    }

    var hasReadAllMarks: Bool {
        fields.count + marksOnly.count == rows.count && reportedReads.isEmpty
    }

    private var unreadCount: Int {
        max(0, rows.count - fields.count - (filteringByMarks ? marksOnly.count : 0))
    }

    func untagFolder(in mode: ReviewMode) {
        guard let workspace, workspace.activeTab === tab, !busy, canEdit, !tab.captures.isEmpty else { return }
        if workspace.deferSelectionMetadataDeparture(in: tab.id, resume: { [weak self, weak tab] in
            guard let self, self.tab === tab else { return }
            self.untagFolder(in: mode)
        }) { return }
        clearingTags = (mode, tab.captures)
        requestFields()
    }

    /// An unread tag must never be treated as false. Check the entire
    /// listing first, then issue one reversible edit for tagged photos only.
    private func finishUntagFolderIfReady() {
        guard let (mode, photos) = clearingTags, fields.count == rows.count else { return }
        clearingTags = nil
        guard let workspace, workspace.activeTab === tab, canEdit else { return }
        if let unread = photos.first(where: { tab.byID[$0.id] != $0 || fields[$0.id] == nil || fields[$0.id]?.problem != nil }) {
            message = "Couldn’t check the tag on \(unread.filename). No tags were changed."
            return
        }
        let tagged = photos.filter { fields[$0.id]?.tagged == true }
        guard !tagged.isEmpty else { return }
        guard tagged.count <= 2_000 else {
            message = "More than 2,000 photos are tagged. Untag smaller selections. No tags were changed."
            return
        }
        if let problem = tagged.lazy.compactMap({ self.markProblem(for: $0, in: self.tab) }).first {
            message = problem
            return
        }
        workspace.setPicked(false, for: tagged, in: tab, surfaceMode: mode, clearingFolder: true)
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
        finishUntagFolderIfReady()
        // A long save yields the channel between photos. Only read unrelated
        // visible rows until the receipt supplies the edited rows' revisions.
        let saving = saveStatus.flatMap { submittedSteps[$0.id]?.action.targets }
        guard updates == nil, (queued == 0 && pending == nil) || (queued == 1 && saving != nil),
              !wantedFields.isEmpty || filterRemaining > 0 || !pendingNeighbors.isEmpty else { return }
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
                    if let focus = tab.focused?.id, fields[focus] == nil, saving?.contains(focus) != true { batch.append(focus) }
                    for key in viewportFields where wantedFields.contains(key) && !batch.contains(key) && saving?.contains(key) != true {
                        batch.append(key)
                        if batch.count == 12 { break }
                    }
                    if saving != nil && batch.isEmpty { return }
                    // A viewport, selection or edit always needs complete fields.
                    // Only a background filter scan can omit the editorial text.
                    let compact = filteringByMarks && batch.isEmpty && wantedFields.isEmpty && unreadCount > 32
                    let limit = saving != nil ? batch.count : (compact ? SlugWire.markBatch : (batch.isEmpty ? 32 : 12))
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
                    finishUntagFolderIfReady()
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
        guard supportsCameraInfo, acceptsRead(token) else { throw CancellationError() }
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
            let focused = priority == .visible && tab.focused?.id == key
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
              let row = rows[key], let source = fields[key], source.problem == nil, let creators = source.creators,
              !advancing.contains(where: { $0.key == key }), !unfinishedEdits.contains(where: { $0.key == key }) else { return nil }
        var values = source.values
        var byline = creators
        if draftTargets.contains(key) {
            guard !draft.isPaste, !draftBlocked, !draft.hasInvalidKeywords, draftRevisions[key] == row.revision,
                  draftTargets.count == 1 || workspace?.needsHiddenReview(draft) != true else { return nil }
            let edits = draft.checkedEdits
            values = edits.applying(to: values)
            if edits[.metadata(.creator)] != nil {
                guard values.creator != nil || creators.count <= 1 else { return nil }
                byline = values.creator.map { [$0] + creators.dropFirst() } ?? []
            }
        }
        return EditorialMetadataSnapshot(values: values, creators: byline)
    }

    func pasteProblem(for photos: [PhotoCapture]) -> String? {
        guard !dirty, !draft.isPaste else { return "Finish the current metadata edit first." }
        guard canEdit else { return "Connect with write access to paste metadata." }
        guard photos.count <= 2_000 else { return "Select up to 2,000 photos for a server edit." }
        for photo in photos {
            guard tab.byID[photo.id] == photo else { return XMPStoreError.sourceChanged.localizedDescription }
            if let reason = markProblem(for: photo, in: tab) { return reason }
            guard let item = fields[photo.id], canAdvance(to: photo.id) else { return "Wait for the photo’s metadata to load." }
            guard item.creators != nil else { return "The server could not supply a complete byline. Check the file and worker version." }
        }
        return nil
    }

    func stagePaste(_ clipboard: EditorialClipboard, photos: [PhotoCapture], in mode: ReviewMode) -> EditorialMetadataDraft? {
        guard let workspace, workspace.activeTab === tab, !photos.isEmpty, photos == tab.editingTargets(in: mode),
              pasteProblem(for: photos) == nil else { return nil }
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
            !advancing.contains(where: { $0.key == key }) && !unfinishedEdits.contains(where: { $0.key == key })
    }

    func readyForEditing(_ keys: [String]) -> Bool {
        canEdit && !keys.isEmpty && !draftBlocked && (draftSent == nil || keys.count == 1 && !draft.isPaste) &&
            !hasOtherDraft(than: keys) &&
            keys.allSatisfy { fields[$0] != nil && canAdvance(to: $0) }
    }

    private func original(_ field: InspectorField, keys: [String]) -> SelectionMetadataFieldState {
        guard let first = keys.first else { return .empty }
        guard let initial = fields[first] else { return .loading }
        // A keystroke while a reply is in flight is relative to what was
        // submitted, including a deliberate return to the previous value.
        if keys.count == 1, keys == draftTargets, let sent = draftSent?[field] {
            if case .set(let value) = sent { return .shared(value) }
            return .empty
        }
        var state = field.selectionState(in: initial.values)
        for key in keys.dropFirst() {
            guard let item = fields[key] else { return .loading }
            state = field.selectionState(in: item.values, previous: state)
            if state == .mixed { break }
        }
        return state
    }

    /// Expanded fields and pins follow the same photo through typing and a save in flight.
    func photoInfoMetadata(for key: String) -> XMPMetadata? {
        guard var values = fields[key]?.values else { return nil }
        if draftTargets == [key], !draft.isPaste {
            if let draftSent { values = draftSent.applying(to: values) }
            values = draft.checkedEdits.applying(to: values)
        }
        for edit in advancing where edit.key == key {
            values = edit.values.applying(to: values)
        }
        return values
    }

    func value(for field: InspectorField, keys: [String]) -> SelectionMetadataFieldState {
        if keys.count == 1, let edit = advancing.last(where: { $0.key == keys[0] && $0.values[field] != nil })?.values[field] {
            if case .set(let value) = edit { return .shared(value) }
            return .empty
        }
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
        if hasNewTyping && draft.canApply {
            autosave.schedule(on: workspace.draftStore.clock) { [weak self] in self?.endMetadataEditing() }
        }
    }

    func edit(_ field: InspectorField, value: IPTCValue?, keys: [String], mode: ReviewMode) {
        guard draftSent == nil || keys.count == 1 && !draft.isPaste,
              !hasOtherDraft(than: keys) else { return }
        saveAfterMarks = false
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
        draftSent = nil
        draftJob = nil
        saveAfterMarks = false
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
        guard connected, hasNewTyping, draftTargets.count == 1, !draftBlocked, !draft.isPaste else { return }
        if queued > 0 { saveAfterMarks = true }
        else { applyMetadata() }
    }

    var applyAction: ReviewCommandAction {
        let reason = draftTargets.count > 2_000 ? "Select up to 2,000 photos for a server edit." :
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
        draftJob = job
        draftSent = draft.checkedEdits
        var patch = draft.patch
        let byline = draft.clipboard?.snapshot.pasteCreators(for: patch)
        if byline != nil { patch.creator = .unchanged }
        enqueue(.edit, patch: patch, keys: draftTargets, job: job, pasteCreators: byline)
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
        if dirty {
            if let draftJob, let draftSent {
                advancing.append(AdvancedEdit(id: draftJob, key: key, name: capture.filename, values: draftSent))
            }
            let edits = draft.checkedEdits.filter { draftSent?[$0.key] != $0.value }
            if !edits.isEmpty {
                let job = UUID()
                advancing.append(AdvancedEdit(id: job, key: key, name: capture.filename, values: edits))
                enqueue(.edit, patch: edits.patch, keys: [key], job: job)
            }
            clearDraft()
        }
        requestFields([next])
        workspace.loadFocusedMetadata(advancing: true)
        onAdvance?(next)
    }

    private func takeAdvance(_ job: UUID) -> AdvancedEdit? {
        guard let index = advancing.firstIndex(where: { $0.id == job }) else { return nil }
        return advancing.remove(at: index)
    }

    private func retainFailedAdvance(_ job: UUID) {
        if let edit = takeAdvance(job) { unfinishedEdits.append(edit) }
    }

    func discardUnfinishedEdit(_ id: UUID) {
        unfinishedEdits.removeAll { $0.id == id }
    }

    var departureSave: Task<Void, Never>? {
        guard draftSent != nil || saveAfterMarks else { return nil }
        return Task { [weak self] in
            while let self, self.queued > 0, let task = self.tail { await task.value }
        }
    }

    private func resolveToggle(_ photos: [RemotePhoto], order: [String]) async throws -> ReviewMarkValue {
        var tags = [Bool]()
        for start in stride(from: 0, to: photos.count, by: 32) {
            let batch = Array(photos[start..<min(start + 32, photos.count)])
            let values = try await read(batch, order: order)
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
    /// The active tab and its keys cannot change while the queue is draining.
    @discardableResult
    func enqueue(_ action: History, patch: XMPPatch, keys: [String], job: UUID = UUID(),
                 toggle: Bool = false, optimistic: ReviewMarkValue? = nil,
                 pasteCreators: [String]? = nil, operation: RemoteMetadataOperation? = nil,
                 template: ServerTemplateJob? = nil, files: ServerFileRequest? = nil,
                 openCopies: Bool = false) -> Task<Void, Never>? {
        let trash = files?.kind == .trash
        guard canEdit || (trash && canQueueTrash) else { return nil }
        // Earlier moves can refresh the listing while this one waits. Bind
        // the request to the exact capture and companions accepted now.
        let originals = trash ? keys.compactMap { rows[$0] } : []
        let captures = trash ? keys.compactMap { tab.byID[$0] } : []
        if trash && (originals.count != keys.count || captures.count != keys.count) { return nil }
        let name = files?.kind.title ??
            (template != nil ? "Apply Caption Template" : operation?.historyName ?? "metadata edit")
        let previous = beginHistoryStep(action, job: job, keys: keys, name: name)
        guard action == .edit || previous != nil else { return nil }
        let fileKind: RemoteFileJobKind?
        if case .serverEdit(_, _, let kind) = submittedSteps[job]?.action.effect { fileKind = kind }
        else { fileKind = files?.kind }
        if let fileKind {
            let status = JobStatus(id: job, workflow: .application, phase: .checking,
                                   canStop: action == .edit, isQueued: copyStatus != nil,
                                   titleOverride: fileKind.title(for: action))
            if status.isQueued { waitingTrash.append(status) }
            else { copyStatus = status }
        }
        if operation != nil { savedMetadataJob = job }
        let progress = operation.flatMap { workspace?.postReviewStatus($0.status(count: keys.count)) }
        let predecessor = tail, destination = policy, readOrder = order
        let checking = observation
        let submitted = advancing.last(where: { $0.id == job })?.values ?? (draftJob == job ? draftSent : nil)
        queued += 1
        if trash {
            let selection = PhotoFileSelection(captures, lease: tab.lease)
            trashSelections[job] = selection
            if tab.projectTrash(selection) {
                workspace?.updateVisible(in: tab, afterMark: .removedSelection)
                workspace?.loadFocusedMetadata()
            }
        }
        tab.dateTask?.cancel()
        tab.dateTask = nil
        if fileKind == nil {
            if action == .edit {
                for key in keys { preparedFields[key] = nil; pendingNeighbors.remove(key) }
                pendingNeighbors.formUnion(neighborKeys.subtracting(keys).filter { fields[$0] == nil && preparedFields[$0] == nil })
            } else { clearNeighbors() }
            if updates != nil { cancelFieldReads() }
        }
        tail = Task { [weak self] in
            await predecessor?.value
            let changed = await checking?.value ?? []
            guard let self else { return }
            defer {
                if saveStatus?.id == job {
                    saveStatus = nil
                    cancelFieldReads()
                }
                if copyStatus?.id == job {
                    copyStatus = waitingTrash.isEmpty ? nil : waitingTrash.removeFirst()
                    copyStatus?.isQueued = false
                }
                if let selection = trashSelections.removeValue(forKey: job), tab.projectTrash(selection, restoring: true) {
                    workspace?.updateVisible(in: tab)
                    workspace?.loadFocusedMetadata()
                }
                if savedMetadataJob == job { savedMetadataJob = nil }
                if let progress { workspace?.reviewStatusMessage.dismiss(progress) }
                if pending != job {
                    abandonHistoryStep(job)
                    retainFailedAdvance(job)
                    // A rejected predecessor may have stopped a queued paste before submission.
                    if draftJob == job { draftJob = nil; draftSent = nil; draftBlocked = true }
                }
                for key in keys { _ = workspace?.marksStore.finishQueuedMark(job, for: key) }
                queued -= 1
                if queued == 0 {
                    let shouldSave = saveAfterMarks && rejected.isDisjoint(with: draftTargets)
                    saveAfterMarks = false
                    if !rejected.isEmpty {
                        for request in imageRequests where !rejected.isDisjoint(with: request.inputs.captureIDs) {
                            request.failedSave = true
                        }
                    }
                    rejected.removeAll()
                    if connected {
                        if tab.sort == .custom {
                            workspace?.synchronizeCustomSort(in: tab, forceRefresh: true, updatesVisible: false)
                        }
                        requestFields(keys)
                        workspace?.updateVisible(in: tab)
                        requestTargetFields()
                        if shouldSave { applyMetadata() }
                    }
                }
            }
            if trash && copyStatus?.phase == .stopping { return }
            // The worker may have observed a new companion while this command
            // waited. Never resolve the accepted keys against a replacement.
            guard changed.isDisjoint(with: keys) else {
                rejected.formUnion(keys)
                let reason = "The photo changed. Check the latest files before saving."
                message = reason
                workspace?.reportMetadataSaveIssue(reason, at: tab.lease.url, jobID: job)
                return
            }
            guard connected, pending == nil, unresolved == nil, rejected.isDisjoint(with: keys) else {
                let reason = "Edit was not sent. Check the previous save before editing again."
                workspace?.reportMetadataSaveIssue(reason, at: tab.lease.url, jobID: job)
                return
            }
            let photos = keys.compactMap { rows[$0] }
            guard photos.count == keys.count, !trash || photos == originals, let rootID else {
                message = "The photo changed. Review it before saving."
                return
            }
            var mark = optimistic
            let command: RemoteCommand
            do {
                if let files {
                    command = try await files.command(job: job, photos: photos, client: client)
                } else if let template {
                    guard let workspace else { return }
                    command = try await template.prepare(photos, workspace: workspace, client: client)
                } else if let operation {
                    command = .writeMetadata(job: job, targets: photos.map(RemotePhotoVersion.init), operation: operation)
                } else if action == .edit {
                    if toggle { mark = try await resolveToggle(photos, order: readOrder) }
                    command = .save(job: job, ids: photos.map(\.id), policy: destination,
                                    patch: mark?.patch ?? patch, order: readOrder, pasteCreators: pasteCreators,
                                    reportProgress: photos.count > 1)
                } else if let previous {
                    command = .undo(job: job, previous: previous)
                } else { return }
                guard connected else { throw RemoteError("Connection lost before saving.") }
                let record = PendingServerSave(peer: peerID, root: rootID, path: path, job: job, action: action,
                    targets: photos.map(PendingServerSave.Target.init), caption: nil, previous: previous, changes: submitted,
                    includesSubfolders: tab.includesSubfolders, folderJob: fileKind?.isFolder == true ? true : nil)
                do { try record.store(at: recoveryFile) }
                catch {
                    throw SlugRefusal(reason: "The edit was not sent. Slug could not record the pending save. \(error.localizedDescription)")
                }
                recorded = record
                pending = job
                awaitingAction = action
                do {
                    if case .save = command, photos.count > 1 {
                        saveStatus = JobStatus(id: job, workflow: .batchMetadata, phase: .running,
                            progress: .init(completed: 0, total: photos.count), canStop: true,
                            titleOverride: "Saving metadata")
                    }
                    var reply = try await client.command(command)
                    while case .templateProgress(let cursor) = reply {
                        if let template {
                            reply = try await client.command(template.next(cursor))
                            continue
                        }
                        guard saveStatus?.id == job, cursor.job == job,
                              cursor.verified > (saveStatus?.progress?.completed ?? 0), cursor.verified < photos.count else {
                            throw SlugRefusal(reason: "Check the last metadata save before continuing.")
                        }
                        saveStatus?.progress = .init(completed: cursor.verified, total: photos.count)
                        let stop = saveStatus?.phase == .stopping
                        if !stop { requestFields() }
                        reply = try await client.command(.continueTemplate(progress: cursor, stop: stop))
                    }
                    while case .copyProgress(let cursor) = reply, cursor.job == job {
                        let stop = copyStatus?.phase == .stopping
                        copyStatus?.progress = .init(completed: cursor.completed, total: cursor.total)
                        if !stop { copyStatus?.phase = .running }
                        if case .upload(_, let source) = files {
                            reply = try await sendUpload(source, progress: cursor)
                        } else {
                            reply = try await client.command(.continueCopy(progress: cursor, stop: stop))
                        }
                    }
                    guard case .result(let result) = reply, result.job == job else {
                        throw RemoteError("Save status unknown.")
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
                    if let outcome = result.copy, !result.saved.isEmpty, openCopies, result.complete,
                       result.stopped != true, result.failures.isEmpty {
                        Task { [weak self, tab] in
                            guard let self, self.tab === tab, canNavigate else { return }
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
            } catch is CancellationError where template?.execution.stopRequested == true && pending != job {
                return
            } catch let error as SlugRefusal {
                rejected.formUnion(keys)
                if draftJob == job { draftSent = nil; draftJob = nil }
                message = error.localizedDescription
                workspace?.reportMetadataSaveIssue(error.localizedDescription, at: tab.lease.url, jobID: job)
            } catch { offline(error) }
        }
        return tail
    }

    private func commitMark(_ mark: ReviewMarkValue, keys: [String], photos: [RemotePhoto], result: RemoteResult) {
        guard let store = workspace?.marksStore else { return }
        for (key, photo) in zip(keys, photos) {
            guard let saved = result.photos[photo.id], result.targets?[photo.id]?.state == .saved ||
                    result.targets?[photo.id]?.state == .unchanged || (result.targets == nil && result.failures.isEmpty) else { continue }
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
            guard case .result(let outcome) = try await client.command(.outcome(job: job)), outcome.job == job else {
                throw RemoteError("Save status unknown.")
            }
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
            await accept(outcome, action: awaitingAction)
        case .failure(let error):
            try prepare(nil)
            pending = nil
            abandonHistoryStep(job)
            retainFailedAdvance(job)
            if draftJob == job {
                draftSent = nil
                draftJob = nil
                draftBlocked = dirty
            }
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
    private func followFolderChange(_ effect: RemoteFolderEffect, job: UUID) throws {
        guard let rootID, let workspace else { throw RemoteError("Reopen this server folder.") }
        try workspace.serverFolders.follow(effect, job: job, peer: peerID, root: rootID)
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
            path = effect.opened
            tab.relocateLease(FolderLease(next))
            tab.serverFolderKey = scopeKey(path)
            rememberSubfolders(tab.includesSubfolders, at: path)
            workspace.reviewSessions.observeServer(self)
            // Relative paths stay the same while the tab’s URL changes.
            // The next display rebuilds captures with their new parent URL.
        }
    }

    private func accept(_ result: RemoteResult, action: History) async {
        guard pending == result.job else { return }
        var replacements = [String: String]()
        for (id, updated) in result.photos {
            if let verified = result.targets?[id]?.replacedImages {
                let images = Set(updated.files.filter(\.kind.isImage).map(\.revision))
                for (old, new) in verified where images.contains(new) { replacements[old] = new }
            }
        }
        // A live connection to an older worker still has the original rows.
        if replacements.isEmpty, !result.saved.isEmpty {
            for prior in rows.values {
                guard let updated = result.photos[prior.id] else { continue }
                for file in prior.files where file.kind.isImage {
                    if let next = updated.files.first(where: { $0.name == file.name && $0.kind == file.kind }),
                       next.revision != file.revision { replacements[file.revision] = next.revision }
                }
            }
        }
        if !replacements.isEmpty { await workspace?.retainServerArrangement(replacements, in: tab) }
        if !loading, result.copy?.kind.isFolder == true {
            do {
                if let effect = try result.confirmedFolder(under: basePath) {
                    let sameView = path == effect.opened
                    let listing: RemoteFolder
                    if tab.includesSubfolders { listing = try await readTree(effect.opened, canStop: false) }
                    else { listing = try await client.list(effect.opened) }
                    guard listing.path == effect.opened, listing.includesSubfolders == tab.includesSubfolders,
                          !stopped, pending == result.job else { throw RemoteError("Reopen the server folder.") }
                    try followFolderChange(effect, job: result.job)
                    if sameView {
                        let prior = Dictionary(uniqueKeysWithValues: rows.values.map { ($0.id, $0) })
                        if let change = RemoteFolderChanges(from: prior, children: folders[path] ?? [], to: listing) {
                            _ = applyObservedFolder(listing, change: change)
                        }
                        folders[path] = listing.children
                    } else {
                        display(listing, keepingHistory: true)
                    }
                    navigation.follow(effect)
                }
            } catch {
                offline(error)
                return
            }
        }
        finish(result, action: action)
        if result.copy?.kind.isFolder == false, copyStatus?.id == result.job, !result.saved.isEmpty, !loading {
            // Publish before accepting another file command. Watch still has
            // the previous issued IDs, including the pre-rename sources.
            await observeFolder(finishing: result.job)
        }
    }

    func finish(_ result: RemoteResult, action: History) {
        guard pending == result.job else { return }
        pending = nil
        if result.copy != nil {
            if result.copy?.kind == .rename {
                verifiedRenames = result.photos.filter { result.targets?[$0.key]?.state == .saved }
            }
            finishHistoryStep(result, command: action)
            finishCopy(result, action: action)
            if result.complete { removeRecord() }
            return
        }
        let template = templateRuns.first { $0.execution.jobID == result.job }
        template?.receive(result)
        let advanced = takeAdvance(result.job)
        let current = draftJob == result.job
        let submitted = advanced?.values ?? (current ? draftSent : nil)
        for (key, value) in rows {
            let state = result.targets?[value.id]?.state
            if state == .failed || state == .partial || state == .uncertain || state == .unattempted ||
                (result.targets == nil && !result.failures.isEmpty) {
                rejected.insert(key)
                if draftRevisions[key] != nil { draftBlocked = true }
            }
            if let row = result.photos[value.id], state != .failed, state != .unattempted, state != .uncertain,
               result.targets != nil || result.failures.isEmpty {
                if draftRevisions[key] == value.revision && (state == .saved || state == .unchanged) {
                    draftRevisions[key] = row.revision
                }
                rows[key] = row
                let update: (PhotoCapture) -> PhotoCapture = { photo in
                    PhotoCapture.remote(row, id: key, directory: photo.directory)
                }
                if let prior = tab.byID[key],
                   state == .saved || state == .unchanged || (result.targets == nil && result.failures.isEmpty) {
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
                if let sent = submitted, result.complete, result.failures.isEmpty, let previous = fields[key] {
                    var verified = previous
                    verified.values = sent.applying(to: previous.values)
                    if sent[.metadata(.creator)] != nil {
                        if let byline = draft.clipboard?.snapshot.pasteCreators(for: sent.patch), current {
                            verified.creators = byline
                        } else if let names = previous.creators {
                            verified.creators = verified.values.creator.map { [$0] + names.dropFirst() } ?? []
                        }
                    }
                    publish(verified, for: key)
                } else if template != nil || savedMetadataJob == result.job || action != .edit || !result.failures.isEmpty || submitted != nil {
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
            if let advanced { unfinishedEdits.append(advanced) }
            else if current { draftBlocked = true }
            if !result.complete && result.uncertain == nil { details.append("The worker stopped before finishing.") }
            if count > 0 && !result.hasUndoTargets {
                details.append("Undo is unavailable for this edit. Check the saved files before editing again.")
            }
            if !result.complete { unresolved = "Check the files affected by this incomplete save." }
            message = details.joined(separator: "\n")
            workspace?.reportMetadataSaveIssue(message ?? "Check the save.", at: tab.lease.url, jobID: result.job)
        } else if result.stopped == true && template == nil {
            if let advanced { unfinishedEdits.append(advanced) }
            if current { draftBlocked = true }
            let verified = result.targets?.values.count { $0.state == .saved || $0.state == .unchanged } ?? 0
            let total = result.targets?.count ?? verified
            message = "Metadata save stopped after \(verified) of \(total) photos. Check the remaining selection before applying again."
        } else if savedMetadataJob == result.job {
            let count = result.saved.count
            workspace?.postReviewStatus(count == 0 ? "Metadata already up to date." :
                (count == 1 ? "Saved metadata in 1 file." : "Saved metadata in \(count) files."))
        } else if current, let sent = draftSent {
            if let clipboard = draft.clipboard { workspace?.rememberMetadataPaste(clipboard, edits: sent) }
            if hasNewTyping {
                for (field, edit) in sent where draft.edits[field] == edit {
                    if field != .metadata(.keywords) || !draft.hasInvalidKeywords { draft.reset(field) }
                }
            } else { clearDraft() }
        }
        if current {
            draftSent = nil
            draftJob = nil
        }
        if result.complete { removeRecord() }
    }

    func waitForImageSources(_ request: ServerImageRequest) async throws {
        guard request.inputs.lease === tab.lease, connected, !loading, !stopped else {
            throw RemoteError("Try again from the connected server folder.")
        }
        let keys = Set(request.inputs.captureIDs)
        if !keys.isDisjoint(with: draftTargets) { endMetadataEditing() }
        while queued > 0, let work = tail {
            try Task.checkCancellation()
            await work.value
        }
        _ = await observation?.value
        try Task.checkCancellation()
        guard isActive, request.inputs.lease === tab.lease else {
            throw RemoteError("Try again from the connected server folder.")
        }
        guard !transferring, !renderingPrint, queued == 0, pending == nil, unresolved == nil,
              !request.failedSave,
              !unfinishedEdits.contains(where: { keys.contains($0.key) }),
              !dirty || keys.isDisjoint(with: draftTargets) else {
            throw RemoteError("Finish the pending server operation or resolve the edit first.")
        }
    }

    var downloadAction: ReviewCommandAction {
        downloadAction { $0.chooseFolder() }
    }

    func downloadAction(chooseFolder: @escaping (ServerDownloadPicker) -> URL?) -> ReviewCommandAction {
        let photos = canNavigate ? tab.selectedCaptures(in: .grid) : []
        let reason: String
        if loading || busy { reason = "Wait for the current server operation to finish." }
        else if !connected { reason = "Reconnect to the server to download photos." }
        else if dirty || pending != nil || !unfinishedEdits.isEmpty { reason = "Finish the pending edit before downloading." }
        else { reason = "Select photos on the Contact Sheet." }
        var action = ReviewCommandAction(isEnabled: !photos.isEmpty, reason: reason) {
            [weak self, generation, includeCompanions] in
            guard let self, canNavigate, !stopped, self.generation == generation else { return }
            let selected = photos.compactMap { tab.byID[$0.id] == $0 ? rows[$0.id] : nil }
            guard selected.count == photos.count else {
                message = "The selected photos changed. Check the selection and try again."
                return
            }
            let nested = selected.contains { !$0.relativeFolder.isEmpty }
            let picker = ServerDownloadPicker(photos: photos, includeCompanions: includeCompanions, hasSubfolders: nested,
                                              workspace: workspace, sourceName: path.last ?? shareName)
            guard let folder = chooseFolder(picker), canNavigate, !stopped, self.generation == generation else { return }
            guard zip(photos, selected).allSatisfy({ rows[$0.0.id] == $0.1 }) else {
                message = "The selected photos changed. Check the selection and try again."
                return
            }
            acceptDownload(selected, picker: picker, parent: folder)
        }
        action.title = ShortcutCommand.downloadTitle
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
            }
        }
    }

    /// One ordered check doubles as the session heartbeat. Old workers and
    /// sessions settling a write or transfer still get the original ping.
    func checkFolder() async {
        await observeFolder(finishing: nil)
    }

    private func observeFolder(finishing job: UUID?) async {
        guard !stopped, connected, !loading, workspace?.isQuitting != true else { return }
        if let observation { _ = await observation.value; return }
        let token = generation
        let completingFiles = job != nil && copyStatus?.id == job && (queued == 1 || queued == trashSelections.count)
        guard workspace?.serverReview === self, watchesFolder, !busy || completingFiles, !renderingPrint, pending == nil, unresolved == nil else {
            do { _ = try await client.command(.ping) }
            catch is CancellationError { return }
            catch { if !Task.isCancelled, token == generation, connected { offline(error) } }
            return
        }
        var priority = [String]()
        for key in [tab.previewFocus, tab.focus, tab.reference].compactMap({ $0 }) + draftTargets.prefix(12) {
            if let id = rows[key]?.id, !priority.contains(id) { priority.append(id) }
        }
        // Older workers ignore the optional field. A parked review only pings.
        let requestingAccess = !writable
        let request = RemoteCommand.watch(path: path, priority: priority, requestWriteAccess: requestingAccess ? true : nil)
        let work = Task(priority: .utility) { [weak self, client] () -> Set<String> in
            do {
                try Task.checkCancellation()
                let result = try await client.command(request)
                guard let self, acceptsRead(token) else { return [] }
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
                if let self, acceptsRead(token) { offline(error) }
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
        guard let workspace, workspace.serverReview === self else { return [] }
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
        rows = next
        for key in renamed {
            if let value = fields[key] { publish(value, for: key) }
        }
        tab.replaceCaptures(captures, complete: true, marks: workspace.marksStore.displaySnapshot,
                            ratings: workspace.ratings, labels: workspace.reviewLabels,
                            pendingTrash: Array(trashSelections.values))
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
    private func readTree(_ target: [String], canStop: Bool) async throws -> RemoteFolder {
        subfolderScan = JobStatus(id: UUID(), workflow: .application, phase: .running,
                                  canStop: canStop, titleOverride: "Reading subfolders")
        let work = Task { [client] in try await client.listTree(target) }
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
        guard supportsSubfolders, let key = scopeKey(target) else { return false }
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
        let reason = supportsSubfolders ? "Finish the current work before changing folders." : "Update Slug Server to include subfolders."
        let enabled = supportsSubfolders && canNavigate && target.starts(with: basePath)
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
