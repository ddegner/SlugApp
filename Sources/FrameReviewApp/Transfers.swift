import AppKit
import Darwin
import Foundation
import FrameReviewCore
import Observation
import os

enum TransferPurpose: String {
    case ingest = "Ingest"
    case rename = "Rename"
    case copyPhotos = "Copy Photos"

    var window: TransferWindow? {
        switch self {
        case .ingest: .ingest
        case .copyPhotos: .copyPhotos
        case .rename: nil
        }
    }
}

enum TransferWindow: String {
    case ingest
    case copyPhotos = "copy-photos"
}

struct TransferReservation: Sendable {
    var captureIDs: Set<String>
    let kind: FileJobKind
    let ingestReviewDirectories: Set<Substring>

    init?(job: FileJob, copyDestinations: CopyDestinations? = nil) {
        let ids = switch job.kind {
        case .copy: (copyDestinations ?? job.copyDestinations).waitingCaptureIDs
        case .rename: job.renameReservations
        }
        self.init(captureIDs: ids, kind: job.kind, holdsIngestReview: job.isIngest)
    }

    init?(captureIDs: Set<String>, kind: FileJobKind, holdsIngestReview: Bool = false) {
        guard !captureIDs.isEmpty else { return nil }
        self.captureIDs = captureIDs
        self.kind = kind
        ingestReviewDirectories = holdsIngestReview ? Set(captureIDs.compactMap { id in
            id.lastIndex(of: "/").map { id[...$0] }
        }) : []
    }

    var message: String {
        switch kind {
        case .copy: "Waiting for companion files to finish transferring."
        case .rename: "Finish renaming the companion files from the Log."
        }
    }
}

struct LiveTransferProgress: Sendable {
    let jobID: UUID
    let primary: TransferFileProgress
    let backup: TransferFileProgress
    let completedCount: Int
    let failedCount: Int
    let totalCount: Int

    init(_ update: TransferProgressUpdate) {
        jobID = update.jobID
        primary = update.primary
        backup = update.backup
        completedCount = update.completedCount
        failedCount = update.failedCount
        totalCount = update.totalCount
    }
}

final class TransferProgressMailbox: Sendable {
    struct Batch: Sendable {
        var progress: LiveTransferProgress?
        var initialWaitingCaptureIDs: Set<String>?
        var releasedCaptureIDs: Set<String> = []
        var itemsByID: [UUID: FileJobItem] = [:]
        var firstVerifiedPrimaryDirectory: URL?
    }

    private let pending = OSAllocatedUnfairLock(initialState: Batch())

    func append(_ update: TransferProgressUpdate) {
        pending.withLock { batch in
            batch.progress = LiveTransferProgress(update)
            if let initial = update.initialWaitingCaptureIDs { batch.initialWaitingCaptureIDs = initial }
            batch.releasedCaptureIDs.formUnion(update.releasedCaptureIDs)
            for item in update.updatedItems { batch.itemsByID[item.id] = item }
            if batch.firstVerifiedPrimaryDirectory == nil {
                batch.firstVerifiedPrimaryDirectory = update.verifiedPrimaryDirectory
            }
        }
    }

    func take() -> Batch {
        pending.withLock { batch in
            let result = batch
            batch = Batch()
            return result
        }
    }
}

struct RenameFilenameExample: Identifiable, Equatable {
    let source: URL
    let destination: String

    var id: URL { source }
}

@MainActor @Observable
final class TransferDraft: Identifiable {
    let id = UUID()
    let purpose: TransferPurpose
    var source: FolderLease?
    var primary: FolderLease?
    var backup: FolderLease?
    var groups: [[URL]] = []
    let renameCaptures: [PhotoCapture]
    var prefix: String
    var start = 1
    var padding = 4
    var plan: FileJob?
    fileprivate var reviewedRenameRecipe: RenameRecipe?
    var error: String?
    var copyOptions = CopyPhotoOptions()
    private(set) var copyCaptures: [PhotoCapture]
    private let copyCapturePositions: [String: Int]
    var copyPreview: PhotoCopyPreview?
    var reviewedCopyCaptures: [PhotoCapture]?
    var reviewedCopyWritePolicy: MetadataWritePolicy?
    var waitingForCopyMetadata = false
    @ObservationIgnored var copyMetadataWait: Task<Void, Never>?
    var previewCaptionTemplateName: String?
    var previewCaptionTemplateHasChanges = false
    var committing = false
    var ingestOptions = IngestOptions()
    var ingestSources: [IngestSourceEntry] = []
    var ingestFolderChoices: [FolderLease] = []
    var ingestMountedVolumes: [IngestMountedVolume] = []
    var ingestPreview: IngestPreview?
    @ObservationIgnored var ingestScans: [UUID: Task<Void, Never>] = [:]
    private var previewRequest: UUID?
    @ObservationIgnored private var previewTask: Task<Void, Never>?

    var preparing: Bool { previewRequest != nil }
    var rename: Bool { purpose == .rename }
    var renameRecipe: RenameRecipe { RenameRecipe(prefix: prefix, start: start, padding: padding) }

    var renameExamples: [RenameFilenameExample] {
        let recipe = renameRecipe
        return renameCaptures.prefix(2).enumerated().flatMap { offset, capture in
            let primary = capture.primary
            var files = [primary]
            if primary.kind == .raw, let raster = capture.raster { files.append(raster) }
            return files.compactMap { file -> RenameFilenameExample? in
                guard let destination = try? recipe.filename(groupOffset: offset, extension: file.url.pathExtension) else {
                    return nil
                }
                return RenameFilenameExample(source: file.url, destination: destination)
            }
        }
    }

    fileprivate func matchesRenameRecipe(_ recipe: RenameRecipe) -> Bool {
        prefix == recipe.prefix && start == recipe.start && padding == recipe.padding
    }

    var copyDestinationRoot: FolderLease? {
        copyOptions.destination.usesFolderPicker ? primary : source
    }

    var copyNeedsDestinationReconnect: Bool {
        copyOptions.destination == .chosenFolder && copyOptions.chosenFolderPath != nil && primary == nil
    }

    var qualifies: Bool {
        guard !preparing, !committing else { return false }
        if rename { return !renameCaptures.isEmpty }
        if purpose == .copyPhotos {
            return !copyCaptures.isEmpty && copyDestinationRoot != nil
        }
        if purpose == .ingest, !ingestSources.isEmpty {
            return primary != nil
                && (ingestOptions.backupPath == nil || backup != nil)
                && (ingestOptions.metadata != .job || ingestOptions.jobTemplate.validationError == nil)
                && ingestSources.allSatisfy { !$0.scanning && $0.problem == nil }
                && ingestSources.contains { !$0.captures.isEmpty }
        }
        return !groups.isEmpty && primary != nil
    }

    init(purpose: TransferPurpose, prefix: String, renameCaptures: [PhotoCapture] = [],
         copyCaptures: [PhotoCapture] = []) {
        self.purpose = purpose
        self.prefix = prefix
        self.renameCaptures = renameCaptures
        self.copyCaptures = copyCaptures
        copyCapturePositions = Dictionary(copyCaptures.enumerated().map { ($0.element.id, $0.offset) },
                                          uniquingKeysWith: { first, _ in first })
    }

    func advanceCopyMetadataCapture(_ id: String, updating update: (PhotoCapture) -> PhotoCapture) {
        guard let index = copyCapturePositions[id] else { return }
        let capture = copyCaptures[index]
        let updated = update(capture)
        if updated != capture { copyCaptures[index] = updated }
    }

    func preparePreview(_ operation: @escaping @MainActor (UUID) async throws -> Void) -> Task<Void, Never> {
        invalidatePlan()
        let request = UUID()
        previewRequest = request
        let task = Task {
            defer {
                if previewRequest == request {
                    previewTask = nil
                    previewRequest = nil
                }
            }
            do {
                try Task.checkCancellation()
                try await operation(request)
            } catch {
                if isCurrentPreview(request) { self.error = error.localizedDescription }
            }
        }
        previewTask = task
        return task
    }

    func isCurrentPreview(_ request: UUID) -> Bool {
        previewRequest == request && !Task.isCancelled
    }

    func cancelPreview() {
        previewTask?.cancel()
        previewTask = nil
        previewRequest = nil
        if !committing { waitingForCopyMetadata = false }
    }

    func invalidatePlan() {
        cancelPreview()
        plan = nil
        reviewedRenameRecipe = nil
        copyPreview = nil
        reviewedCopyCaptures = nil
        reviewedCopyWritePolicy = nil
        ingestPreview = nil
        previewCaptionTemplateName = nil
        previewCaptionTemplateHasChanges = false
        error = nil
    }

    func cancelIngestScans() {
        for task in ingestScans.values { task.cancel() }
        ingestScans.removeAll()
    }
}

extension Workspace {
    func beginIngest() {
        guard !isQuitting, !transferReconnectIsKey else { return }
        if let draft = dialog, draft.purpose == .ingest {
            if let window = transferWindow(for: draft) { window.makeKeyAndOrderFront(nil) }
            else { presentTransferWindow?(.ingest) }
            return
        }
        guard dialog == nil, !runningTransfer, !hasReviewModal, !exports.isWorking, captureOneCatalogStatus == nil else { return }
        let draft = TransferDraft(purpose: .ingest, prefix: saved.renamePrefix)
        draft.ingestOptions = manualIngestDefaults
        restoreIngestDestinations(in: draft)
        dialog = draft
        refreshIngestMountedVolumes(draft)
    }

    func beginRename() {
        guard !hasReviewModal, canRename, let tab = activeTab else { return }
        let draft = TransferDraft(purpose: .rename, prefix: saved.renamePrefix, renameCaptures: currentSelection)
        draft.source = tab.lease
        dialog = draft
    }

    func chooseDestination(_ draft: TransferDraft, backup: Bool = false) {
        guard draft.purpose == .ingest, canEditTransferDraft(draft) else { return }
        let title = backup ? "Choose a destination on a second APFS volume" : "Choose an APFS destination folder"
        pickFolder(title, transferDraft: draft) { [weak self, weak draft] url in
            guard let self, let draft, canEditTransferDraft(draft) else { return }
            let lease = access.authorize(url)
            draft.invalidatePlan()
            if backup {
                draft.backup = lease
                draft.ingestOptions.backupPath = lease.url.path
            } else {
                draft.primary = lease
                draft.ingestOptions.primaryPath = lease.url.path
                refreshDefaultIngestDestination(from: lease)
            }
        }
    }

    @discardableResult
    func previewTransfer(_ draft: TransferDraft, copyCollisionOverride: CopyPhotoCollision? = nil) -> Task<Void, Never>? {
        guard !hasTransferPicker(for: draft) else { return nil }
        guard let operations else {
            draft.error = operationsError ?? "The transfer journal is unavailable."
            return nil
        }
        guard draft.qualifies else { return nil }
        if draft.purpose == .copyPhotos {
            return previewCopyPhotos(draft, operations: operations, collisionOverride: copyCollisionOverride)
        }
        if draft.purpose == .ingest, !draft.ingestSources.isEmpty {
            return previewIngest(draft, operations: operations)
        }
        if draft.rename { return previewRename(draft, operations: operations) }
        let groups = draft.groups
        let source = draft.source
        let primary = draft.primary
        let backup = draft.backup
        return draft.preparePreview { request in
            defer { withExtendedLifetime([source, primary, backup]) {} }
            guard let primary else { return }
            let result = try await operations.previewCopy(groups: groups, primary: primary.url, backup: backup?.url)
            guard draft.isCurrentPreview(request) else { return }
            draft.plan = result
        }
    }

    private func previewRename(_ draft: TransferDraft, operations: FileOperations) -> Task<Void, Never>? {
        guard dialog === draft, !isQuitting, let source = draft.source else { return nil }
        let recipe = draft.renameRecipe
        let captures = draft.renameCaptures
        return draft.preparePreview { request in
            defer { withExtendedLifetime(source) {} }
            let result = try await operations.previewRename(captures: captures, recipe: recipe)
            guard draft.isCurrentPreview(request), self.dialog === draft, draft.source === source,
                  draft.matchesRenameRecipe(recipe) else { return }
            draft.reviewedRenameRecipe = recipe
            draft.plan = result
        }
    }

    @discardableResult
    func commitTransfer(_ draft: TransferDraft) -> Task<Void, Never>? {
        guard let operations, !isQuitting, !runningTransfer, !exports.isWorking, !draft.committing, !hasTransferPicker(for: draft),
              transferCommitTask == nil, captureOneCatalogStatus == nil else { return nil }
        if draft.purpose == .copyPhotos { return commitCopyPhotos(draft, operations: operations) }
        guard metadataPending.isEmpty else {
            draft.error = "Wait for the current metadata saves to finish, then start the transfer."
            return nil
        }
        if draft.purpose == .ingest, draft.ingestPreview != nil { return commitIngest(draft, operations: operations) }
        if draft.rename { return commitRename(draft, operations: operations) }
        guard let job = draft.plan else { return nil }
        return startConfirmedTransfer(draft, job: job)
    }

    private func commitRename(_ draft: TransferDraft, operations: FileOperations) -> Task<Void, Never>? {
        guard dialog === draft, !draft.preparing, let recipe = draft.reviewedRenameRecipe,
              draft.matchesRenameRecipe(recipe), let job = draft.plan, let source = draft.source else { return nil }
        if let block = transferPlanBlock(for: job) {
            draft.error = block
            return nil
        }
        historyTask?.cancel()
        historyTask = nil
        let tab = tabs.first { $0.lease === source }
        if let tab { holdReviewForRename(tab) }
        draft.committing = true
        draft.error = nil
        let task = Task {
            var started = false
            defer {
                if !started {
                    if let tab {
                        tab.isRenaming = false
                        scan(tab)
                    }
                    refreshHistory()
                }
                draft.committing = false
                transferCommitTask = nil
                withExtendedLifetime(source) {}
            }
            do {
                try await operations.confirmRename(job)
                started = startConfirmedTransfer(draft, job: job, alreadyPersisted: true) != nil
            } catch {
                draft.invalidatePlan()
                draft.error = error.localizedDescription
            }
        }
        transferCommitTask = task
        return task
    }

    private func holdReviewForRename(_ tab: ReviewTab) {
        // Keep the last complete snapshot until all companions have settled.
        tab.isRenaming = true
        tab.pendingFolderRefresh = nil
        tab.scanTask?.cancel()
        tab.debounce?.cancel()
        tab.debounce = nil
    }

    @discardableResult
    func startConfirmedTransfer(
        _ draft: TransferDraft, job: FileJob, copyDestination: FolderLease? = nil,
        alreadyPersisted: Bool = false, manualIngestFolder: URL? = nil
    ) -> Task<Void, Never>? {
        if let block = transferPlanBlock(for: job) {
            draft.error = block
            return nil
        }
        let sourceLeases = draft.ingestSources.map(\.lease)
        let roots = [draft.primary, draft.backup].compactMap { $0 }
        let leases = [draft.source].compactMap { $0 } + sourceLeases + roots
        jobLeases[job.id] = leases
        if draft.rename {
            saved.renamePrefix = draft.prefix
            saveWorkspace()
        }
        let purpose = draft.purpose
        let primary = draft.primary
        let configuredIngest = purpose == .ingest && alreadyPersisted
        let sourcesToEject: Set<IngestEjectVolume>
        if configuredIngest, draft.ingestOptions.ejectWhenComplete {
            let ids = roots.compactMap { try? $0.url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString }
            sourcesToEject = ids.count == roots.count
                ? Set(sourceLeases.compactMap { IngestEjectVolume.mounted(containing: $0.url) }.filter { !ids.contains($0.uuid) })
                : []
        } else {
            sourcesToEject = []
        }
        let legacyIngestPrimary = purpose == .ingest && !configuredIngest ? primary : nil
        let renameOrigin = draft.rename ? tabs.first { $0.lease === draft.source } : nil
        transferTask = start(job: job, leases: leases, firstRun: !alreadyPersisted && copyDestination == nil,
                             renameOrigin: renameOrigin) { [weak self] folder in
            guard let self, manualIngestFolder == nil else { return }
            if let legacyIngestPrimary, !tabs.contains(where: { $0.lease.url == legacyIngestPrimary.url }) {
                addTab(legacyIngestPrimary)
            }
            openVerifiedIngestFolder(job.ingestFinishAction, folder: folder, atCompletion: false, root: primary)
        } onCompletion: { [weak self] latest, destinations in
            guard let self else { return }
            if manualIngestFolder == nil, latest.isComplete, let folder = destinations.verifiedPrimaryDirectory {
                openVerifiedIngestFolder(latest.ingestFinishAction, folder: folder, atCompletion: true, root: primary)
            }
            if latest.isComplete, let copyDestination, let action = latest.copyFinishAction {
                finishCopyPhotos(at: copyDestination, action: action)
            }
            reportAutomaticIngestCompletion(latest)
            if latest.isComplete {
                jobLeases.removeValue(forKey: latest.id)
                ejectCompletedIngestVolumes(sourcesToEject)
            }
        }
        if transferTask != nil {
            finishTransferDraft(draft)
            if let manualIngestFolder { openIngestFolder(manualIngestFolder, inBackground: false, root: primary) }
        }
        return transferTask
    }

    private func updateMarksAfterRename(_ job: FileJob, tabs: [ReviewTab], selectionTab: ReviewTab?) {
        let groups = Dictionary(grouping: job.items, by: \.group).values
        let selectionRoot = selectionTab.flatMap { tab in
            tab.selection.isEmpty ? reviewDirectory(for: tab.lease.url).pathComponents : nil
        }
        var directories: [URL: (url: URL, caseSensitive: Bool)] = [:]
        for entries in groups {
            guard let item = entries.first, entries.allSatisfy({ $0.status == .complete }) else { continue }
            let parent = item.source.deletingLastPathComponent()
            let directory: (url: URL, caseSensitive: Bool)
            if let known = directories[parent] {
                directory = known
            } else {
                let url = reviewDirectory(for: parent)
                directory = (url, PhotoLibrary.caseSensitiveNames(at: url))
                directories[parent] = directory
            }
            let source = PhotoLibrary.captureID(
                for: directory.url.appendingPathComponent(item.source.lastPathComponent),
                caseSensitive: directory.caseSensitive
            )
            let id = PhotoLibrary.captureID(
                for: directory.url.appendingPathComponent(item.destination.lastPathComponent),
                caseSensitive: directory.caseSensitive
            )
            guard id != source else { continue }
            if var mark = saved.marks.removeValue(forKey: source) {
                mark.usesStemID = true
                saved.marks[id] = mark
            }
            let directoryPath = directory.url.pathComponents
            for tab in tabs {
                let selected = tab.selection.remove(source) != nil
                let restoreHere = tab === selectionTab && selectionRoot.map {
                    Self.includesDirectory(directoryPath, under: $0, includingSubfolders: tab.includesSubfolders)
                } == true
                if selected || restoreHere { tab.selection.insert(id) }
                tab.remapPendingReviewPosition(from: source, to: id)
                if tab.focus == source { tab.focus = id }
                if tab.anchor == source { tab.anchor = id }
                if tab.reference == source { tab.reference = id }
            }
            setMetadataDraft(nil, for: source)
            if let rating = ratings.removeValue(forKey: source) { ratings[id] = rating }
            if let label = portableLabels.removeValue(forKey: source) { portableLabels[id] = label }
            if knownLabelIDs.remove(source) != nil { knownLabelIDs.insert(id) }
        }
        saveWorkspace()
    }

    private static func includesDirectory(_ directory: [String], under root: [String], includingSubfolders: Bool) -> Bool {
        root == directory || (includingSubfolders && directory.starts(with: root))
    }

    private func reviewDirectory(for directory: URL) -> URL {
        // Folder enumeration uses the on-disk path, including aliases such as /private/tmp.
        let fd = directory.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC) } ?? -1
        }
        guard fd >= 0 else { return directory }
        defer { Darwin.close(fd) }
        var path = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard fcntl(fd, F_GETPATH, &path) == 0 else { return directory }
        return path.withUnsafeBufferPointer { buffer in
            buffer.baseAddress.map {
                URL(fileURLWithFileSystemRepresentation: $0, isDirectory: true, relativeTo: nil)
            } ?? directory
        }
    }

    func refreshHistory() {
        // Keep the checked reservations in place while an accepted plan is being written.
        guard !runningTransfer, !isConfirmingAutoIngest,
              dialog?.purpose != .copyPhotos || handoffAdmissionCaptureIDs.isEmpty else { return }
        guard let operations else {
            operationMessage = operationsError
            return
        }
        historyTask?.cancel()
        historyTask = Task {
            defer {
                if !Task.isCancelled {
                    historyTask = nil
                    startQueuedAutoIngest()
                }
            }
            do {
                let jobs = try await operations.unfinishedJobs()
                let reservations = await Task.detached(priority: .utility) {
                    var reservations: [UUID: TransferReservation] = [:]
                    for job in jobs where !job.isPhotoCopy {
                        reservations[job.id] = TransferReservation(job: job)
                    }
                    return reservations
                }.value
                guard !Task.isCancelled else { return }
                unfinishedTransferJobs = jobs
                transferReservations = reservations
            }
            catch {
                guard !Task.isCancelled else { return }
                transferReservations = nil
                operationMessage = error.localizedDescription
            }
        }
    }

    private var transferHistoryBlock: String {
        operationsError == nil ? "Checking transfer history." : "The transfer journal is unavailable."
    }

    func transferBlock(for capture: PhotoCapture) -> String? {
        if handoffAdmissionCaptureIDs.contains(capture.id) {
            return captureOneCatalogStatus == nil ? "Wait for Copy or Export to finish preparing this photo."
                : "Wait for the Capture One catalog handoff to finish."
        }
        guard let transferReservations else { return transferHistoryBlock }
        guard !transferReservations.isEmpty else { return nil }
        let file = capture.directory.resolvingSymlinksInPath().appendingPathComponent(capture.filename)
        return transferBlock(for: file, in: transferReservations)
    }

    private func transferBlock(for file: URL, in reservations: [UUID: TransferReservation]) -> String? {
        let id = CopyDestinations.captureID(for: file)
        return reservations.values.first { $0.captureIDs.contains(id) }?.message
    }

    private func transferPlanBlock(for job: FileJob) -> String? {
        guard let transferReservations else {
            if historyTask == nil { refreshHistory() }
            return transferHistoryBlock
        }
        let otherReservations = transferReservations.filter { $0.key != job.id }
        guard !otherReservations.isEmpty else { return nil }
        // An unfinished copy can read a verified sibling's destination when its source changes.
        let incompleteGroups = Set(job.items.lazy.filter { $0.status != .complete }.map(\.group))
        for item in job.items where incompleteGroups.contains(item.group) {
            for path in [item.source, item.destination] {
                if let message = transferBlock(for: path, in: otherReservations) {
                    return "\(path.lastPathComponent): \(message)"
                }
            }
        }
        return nil
    }

    func copyPlanBlock(for preview: PhotoCopyPreview) -> String? {
        newTransferPlanBlock(for: preview.items.lazy.flatMap { [$0.source, $0.destination] })
    }

    func newTransferPlanBlock(for paths: some Sequence<URL>) -> String? {
        guard let transferReservations else {
            if historyTask == nil { refreshHistory() }
            return transferHistoryBlock
        }
        guard !transferReservations.isEmpty else { return nil }
        for path in paths {
            if let message = transferBlock(for: path, in: transferReservations) {
                return "\(path.lastPathComponent). \(message)"
            }
        }
        return nil
    }

    func canWriteMetadata(for capture: PhotoCapture, in tab: ReviewTab) -> Bool {
        tab.canReviewPhotos && tab.canWrite && !capture.hasAmbiguousCompanions
            && transferBlock(for: capture) == nil && sidecarWriteProblem(for: capture) == nil
    }

    func retry(_ job: FileJob, report: (String?) -> Void = { _ in }) {
        guard canResumeTransfers, !job.isComplete,
              currentJob?.id != job.id || currentJob?.isComplete == false else { return }
        guard metadataPending.isEmpty else {
            let message = "Wait for the current metadata saves to finish, then resume the transfer."
            operationMessage = message
            report(message)
            return
        }
        if let block = transferPlanBlock(for: job) {
            operationMessage = block
            report(block)
            return
        }
        let incompleteGroups = Set(job.items.lazy.filter { $0.status != .complete }.map(\.group))
        let folders = Set(job.items.lazy.filter { incompleteGroups.contains($0.group) }.flatMap {
            [$0.source.deletingLastPathComponent(), $0.destination.deletingLastPathComponent()]
        })
        let leases = access.authorizations(for: folders, retaining: jobLeases[job.id] ?? [])
        report(nil)
        transferTask = start(job: job, leases: leases, firstRun: false) { [weak self] folder in
            self?.openVerifiedIngestFolder(job.ingestFinishAction, folder: folder, atCompletion: false, root: nil)
        } onCompletion: { [weak self] latest, destinations in
            guard let self else { return }
            reportAutomaticIngestCompletion(latest)
            if latest.isComplete {
                if let folder = destinations.verifiedPrimaryDirectory {
                    openVerifiedIngestFolder(latest.ingestFinishAction, folder: folder, atCompletion: true, root: nil)
                }
                if let action = latest.copyFinishAction, let folder = latest.items.first?.destination.deletingLastPathComponent() {
                    let path = folder.resolvingSymlinksInPath().path
                    let exact = leases.first { $0.url.resolvingSymlinksInPath().path == path }
                    let authorized = exact ?? (try? access.authorization(for: folder))
                    finishCopyPhotos(at: FolderLease.reusing(authorized, for: folder), action: action)
                }
                jobLeases.removeValue(forKey: latest.id)
            }
            recheckAfterActivation()
        }
    }

    private func start(
        job: FileJob, leases: [FolderLease], firstRun: Bool, renameOrigin: ReviewTab? = nil,
        onFirstPrimary: @escaping @MainActor (URL) -> Void,
        onCompletion: @escaping @MainActor (FileJob, CopyDestinations) -> Void
    ) -> Task<Void, Never>? {
        guard let operations else { return nil }
        let renameTabs: [ReviewTab]
        if job.kind == .rename {
            let parents = Set(job.items.lazy.map { $0.source.deletingLastPathComponent() })
            let directories = Set(parents.map { reviewDirectory(for: $0).pathComponents })
            renameTabs = tabs.filter { tab in
                if tab === renameOrigin { return true }
                let path = reviewDirectory(for: tab.lease.url).pathComponents
                return directories.contains { Self.includesDirectory($0, under: path, includingSubfolders: tab.includesSubfolders) }
            }
        } else {
            renameTabs = []
        }
        let renameSelectionTab = renameOrigin ?? renameTabs.first { $0.id == activeID } ?? renameTabs.first
        for tab in renameTabs { holdReviewForRename(tab) }
        historyTask?.cancel()
        historyTask = nil
        transferReservations?[job.id] = TransferReservation(job: job)
        // An already-open Log should only discover this job after the journal accepts it.
        currentJob = firstRun ? nil : job
        let jobSummary = currentJobSummary ?? job.summary
        let logWorkflow = JobLogWorkflow(jobSummary)
        transferStopRequested = false
        liveTransferProgress = nil
        runningTransferItems.removeAll()
        operationMessage = nil
        runningTransfer = true
        let isIngest = job.isIngest
        let task = Task {
            defer { withExtendedLifetime(leases) {} }
            defer {
                liveTransferProgress = nil
                transferStopRequested = false
                runningTransferItems.removeAll()
                runningTransfer = false
                for tab in renameTabs {
                    tab.isRenaming = false
                    scan(tab)
                }
                transferTask = nil
                refreshHistory()
            }
            let mailbox = TransferProgressMailbox()
            // The stream coalesces wakeups. The mailbox retains every release and latest durable item status.
            let (updates, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
            let listener = Task {
                var deliveredFirstPrimary = false
                var reportedErrors: [UUID: String] = [:]
                for await _ in updates {
                    let batch = mailbox.take()
                    guard let progress = batch.progress else { continue }
                    if let initial = batch.initialWaitingCaptureIDs {
                        self.transferReservations?[job.id] = TransferReservation(
                            captureIDs: initial, kind: .copy, holdsIngestReview: isIngest
                        )
                    }
                    if !batch.releasedCaptureIDs.isEmpty {
                        self.transferReservations?[job.id]?.captureIDs.subtract(batch.releasedCaptureIDs)
                        if self.transferReservations?[job.id]?.captureIDs.isEmpty == true {
                            self.transferReservations?[job.id] = nil
                        }
                        if isIngest { refreshReleasedIngestCaptures(batch.releasedCaptureIDs) }
                    }
                    if !batch.itemsByID.isEmpty {
                        self.runningTransferItems.merge(batch.itemsByID) { _, latest in latest }
                        for item in batch.itemsByID.values {
                            guard let error = item.error, reportedErrors[item.id] != error else { continue }
                            reportedErrors[item.id] = error
                            self.recordJobLog(jobID: job.id, workflow: logWorkflow, severity: .error,
                                              step: "File verification", message: error, affectedPath: item.destination.path)
                        }
                    }
                    self.liveTransferProgress = progress
                    if !deliveredFirstPrimary, let folder = batch.firstVerifiedPrimaryDirectory {
                        deliveredFirstPrimary = true
                        self.recordJobLog(jobID: job.id, workflow: logWorkflow, step: "First files verified",
                                          message: "Verified the first primary capture.", affectedPath: folder.path)
                        onFirstPrimary(folder)
                    }
                }
            }
            do {
                if firstRun {
                    try await operations.persist(job)
                    currentJob = job
                }
                recordJobLog(jobID: job.id, workflow: logWorkflow, step: "Start",
                             message: "Working on \(jobSummary.totalCount) file actions.",
                             affectedPath: jobSummary.primaryDirectory?.path)
                let (latest, destinations) = try await operations.runReportingProgress(jobID: job.id) { update in
                    mailbox.append(update)
                    continuation.yield(())
                }
                continuation.finish()
                await listener.value
                currentJob = latest
                reconcileTransferReservation(for: latest, copyDestinations: destinations)
                if job.kind == .rename {
                    updateMarksAfterRename(latest, tabs: renameTabs, selectionTab: renameSelectionTab)
                }
                onCompletion(latest, destinations)
                if latest.isComplete {
                    operationMessage = "Operation verified."
                } else if latest.isPhotoCopy {
                    let failed = latest.items.first { $0.error != nil }
                    let reason = failed.flatMap { item in item.error.map { "\(item.destination.lastPathComponent). \($0)" } }
                    operationMessage = [reason, "Repeat Copy Photos to finish."].compactMap { $0 }.joined(separator: " ")
                } else {
                    operationMessage = "Some files need attention. Review the results in the Log."
                }
                let issue = latest.items.first { $0.error != nil }.flatMap { item in
                    item.error.map { "\(item.destination.lastPathComponent). \($0)" }
                }
                let skippedEmbeddings = latest.items.filter { $0.status == .complete && $0.metadataIssue?.isSkipped == true }
                var embeddingSummary: String?
                if let first = skippedEmbeddings.first, let reason = first.metadataIssue?.reason {
                    let count = skippedEmbeddings.count
                    let summary = count == 1 ? "1 verified copy kept its original embedded metadata."
                        : "\(count) verified copies kept their original embedded metadata."
                    embeddingSummary = summary
                    recordJobLog(jobID: job.id, workflow: logWorkflow, severity: .warning,
                                 step: "Embedded metadata skipped", message: "\(summary) \(reason)",
                                 affectedPath: first.destination.path)
                }
                showJobOutcome(.transfer(currentJobSummary ?? latest.summary, progress: liveTransferProgress,
                                         phase: latest.isComplete ? .done : .needsAttention,
                                         message: issue ?? (latest.isComplete ? embeddingSummary : operationMessage)))
            } catch {
                continuation.finish()
                await listener.value
                if job.isPhotoCopy { transferReservations?[job.id] = nil }
                if let latest = try? await operations.job(id: job.id) {
                    currentJob = latest
                    reconcileTransferReservation(for: latest)
                    if job.kind == .rename {
                        updateMarksAfterRename(latest, tabs: renameTabs, selectionTab: renameSelectionTab)
                    }
                } else if firstRun, currentJob == nil {
                    let reservation = transferReservations?.removeValue(forKey: job.id)
                    jobLeases.removeValue(forKey: job.id)
                    if isIngest, let reservation { refreshReleasedIngestCaptures(reservation.captureIDs) }
                }
                if job.isPhotoCopy {
                    let reason = error is CancellationError ? "Copy stopped." : error.localizedDescription
                    operationMessage = "\(reason) Repeat Copy Photos to finish."
                } else {
                    operationMessage = error is CancellationError
                        ? "Stopped. Verified files have been kept. Continue from the Log."
                        : error.localizedDescription
                }
                let latest = currentJobSummary.flatMap { $0.id == job.id ? $0 : nil } ?? jobSummary
                showJobOutcome(.transfer(latest, progress: liveTransferProgress,
                                         phase: error is CancellationError ? .stopped : .needsAttention,
                                         message: operationMessage))
                if job.autoIngestRuleID != nil { autoIngestStatus = operationMessage }
            }
        }
        if isStoppingTransferForQuit { task.cancel() }
        return task
    }

    private func reconcileTransferReservation(for job: FileJob, copyDestinations: CopyDestinations? = nil) {
        let previous = transferReservations?[job.id]
        let remaining = job.isPhotoCopy ? nil : TransferReservation(job: job, copyDestinations: copyDestinations)
        transferReservations?[job.id] = remaining
        if job.isIngest, let previous {
            refreshReleasedIngestCaptures(previous.captureIDs.subtracting(remaining?.captureIDs ?? []))
        }
    }

    func reviewableIngestCaptures(_ captures: [PhotoCapture], in tab: ReviewTab) -> [PhotoCapture]? {
        guard let first = captures.first,
              let waiting = transferReservations?.values.filter({ !$0.ingestReviewDirectories.isEmpty }),
              !waiting.isEmpty else { return nil }

        // Resolve each listed parent once. Folder scans and confirmed destinations can spell
        // the same path differently, such as /private/tmp and /tmp.
        var resolvedDirectories: [URL: URL] = [:]
        func reservationID(for capture: PhotoCapture) -> String {
            let directory = capture.directory
            if resolvedDirectories[directory] == nil {
                resolvedDirectories[directory] = directory.resolvingSymlinksInPath()
            }
            let resolved = resolvedDirectories[directory] ?? directory
            let file = resolved == directory ? capture.primary.url : resolved.appending(path: capture.filename)
            return CopyDestinations.captureID(for: file)
        }

        let reservations: [TransferReservation]
        let firstID = reservationID(for: first)
        if !tab.includesSubfolders, let slash = firstID.lastIndex(of: "/") {
            let directory = firstID[...slash]
            reservations = waiting.filter { $0.ingestReviewDirectories.contains(directory) }
        } else {
            reservations = waiting
        }
        guard !reservations.isEmpty else { return nil }

        var withheld: Set<String> = []
        let reviewable = captures.filter { capture in
            let id = reservationID(for: capture)
            guard reservations.contains(where: { $0.captureIDs.contains(id) }) else { return true }
            withheld.insert(id)
            return false
        }
        guard !withheld.isEmpty else { return nil }
        tab.withheldIngestCaptureIDs.formUnion(withheld)
        return reviewable
    }

    private func refreshReleasedIngestCaptures(_ released: Set<String>) {
        guard !released.isEmpty else { return }
        for tab in tabs where !tab.withheldIngestCaptureIDs.isDisjoint(with: released) {
            tab.withheldIngestCaptureIDs.subtract(released)
            // A scan may already have seen the file's final name before the whole group verified.
            scan(tab)
        }
    }

    func stopTransfer() {
        dialog?.copyMetadataWait?.cancel()
        guard let transferTask, !transferStopRequested else { return }
        transferStopRequested = true
        if let currentJobSummary {
            recordJobLog(jobID: currentJobSummary.id, workflow: JobLogWorkflow(currentJobSummary),
                         step: "Stop requested", message: "Verified files will stay at their destinations.")
        }
        transferTask.cancel()
    }
}
