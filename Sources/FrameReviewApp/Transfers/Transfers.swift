import Darwin
import Foundation
import FrameReviewCore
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

    init?(job: FileJob) {
        let ids = switch job.kind {
        case .copy: job.copyDestinations.waitingCaptureIDs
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
        case .rename: "Check the incomplete rename in the Log."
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
        var newlyVerifiedPrimaryDirectories: [URL] = []
    }

    private let pending = OSAllocatedUnfairLock(initialState: Batch())

    func append(_ update: TransferProgressUpdate) {
        pending.withLock { batch in
            batch.progress = LiveTransferProgress(update)
            if let initial = update.initialWaitingCaptureIDs { batch.initialWaitingCaptureIDs = initial }
            batch.releasedCaptureIDs.formUnion(update.releasedCaptureIDs)
            batch.newlyVerifiedPrimaryDirectories.append(contentsOf: update.newlyVerifiedPrimaryDirectories)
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

extension Workspace {
    var canBeginIngest: Bool {
        !isQuitting && !transferReconnectIsKey && dialog?.isStartingIngest != true && (dialog?.purpose == .ingest
            || dialog == nil && !runningTransfer && !hasReviewModal && captureOneCatalogStatus == nil)
    }

    func beginIngest(card: URL? = nil) {
        guard canBeginIngest else { return }
        if let draft = ingestDraft {
            if let window = transferWindow(for: draft) { window.makeKeyAndOrderFront(nil) }
            else { presentTransferWindow?(.ingest) }
            return
        }
        let draft = IngestDraft()
        var options = manualIngestDefaults
        draft.ingestLocationOverrides = TemplateLocations.extract(from: &options.metadata)
        draft.ingestOptions = options
        if let card { draft.cardSelection = .trigger(card) }
        restoreIngestDestinations(in: draft)
        transferWorkflow.draft = draft
        checkIngestDestinations(draft)
        transferWorkflow.ingestVolumes.loadInitialList(in: self)
    }

    func beginRename(in window: ReviewWindow? = nil, targets: [PhotoCapture]? = nil) {
        guard !hasReviewModal, let tab = activeTab else { return }
        let mode = window.map(reviewMode(for:)) ?? activeReviewMode
        let selection = targets ?? tab.selectedCaptures(in: mode)
        guard renameProblem(for: selection, in: tab) == nil else { return }
        let draft = RenameDraft(prefix: saved.renamePrefix, renameCaptures: selection)
        draft.source = tab.lease
        if let pattern = saved.renamePattern { draft.renamePattern = pattern }
        draft.renameNumber = saved.renameNumber ?? "0001"
        draft.renameSlug = draft.folderSlug
        draft.renameWindow = window ?? keyReviewWindow
        transferWorkflow.draft = draft
    }

    @discardableResult
    func renamePhotoInline(_ capture: PhotoCapture, name: String, in tab: ReviewTab) -> Task<Void, Never>? {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let originalExtension = capture.primary.url.pathExtension
        let suppliedExtension = (clean as NSString).pathExtension
        let stem = !originalExtension.isEmpty && suppliedExtension.caseInsensitiveCompare(originalExtension) == .orderedSame
            ? (clean as NSString).deletingPathExtension : clean
        guard clean != capture.filename else { return nil }
        return renamePhotoInline(capture, stem: stem, in: tab)
    }

    var canStartInlinePhotoRename: Bool {
        !hasReviewModal && !isQuitting && !runningTransfer && !exports.isWorking && dialog == nil
            && transferWorkflow.pendingInlineRename == nil
    }

    private func inlinePhotoRenameDraftBlock() -> String? {
        if let draft = dialog {
            return "Finish or close \(draft.purpose.rawValue) before renaming a photo."
        }
        if runningTransfer || exports.isWorking {
            return "Wait for the current transfer or export to finish before renaming a photo."
        }
        return nil
    }

    @discardableResult
    func renamePhotoInline(_ capture: PhotoCapture, stem: String, in tab: ReviewTab) -> Task<Void, Never>? {
        guard !hasReviewModal, transferWorkflow.pendingInlineRename == nil, activeTab === tab, tab.byID[capture.id] == capture,
              tab.canWrite else { return nil }
        let stem = stem.trimmingCharacters(in: .whitespacesAndNewlines)
        guard stem != capture.storageStem else { return nil }
        if let block = inlinePhotoRenameDraftBlock() {
            showJobOutcome(JobStatus(id: UUID(), workflow: .rename, phase: .failed,
                                     destination: capture.primary.url.path, message: block))
            return nil
        }
        let lease = tab.lease
        transferWorkflow.pendingInlineRename = capture
        return Task {
            defer { transferWorkflow.pendingInlineRename = nil }
            do {
                try await awaitMetadataForDelivery([capture])
                guard !hasReviewModal, !isQuitting, activeTab === tab, tab.lease === lease else { return }
                if let block = inlinePhotoRenameDraftBlock() { throw HandoffAdmissionError(reason: block) }
                guard let current = transferWorkflow.pendingInlineRename, tab.byID[capture.id] == current else {
                    throw FileOperationError.changedRenameSelection(capture.primary.url)
                }
                if let block = renameDraftBlock(for: current) { throw HandoffAdmissionError(reason: block) }
                let draft = RenameDraft(prefix: saved.renamePrefix, renameCaptures: [current])
                draft.inlineRenameStem = stem
                draft.source = tab.lease
                transferWorkflow.draft = draft
                await previewTransfer(draft)?.value
                if draft.error == nil { await commitTransfer(draft)?.value }
                if dialog === draft {
                    let reason = draft.error ?? "The filename changed while the rename was being prepared."
                    cancelTransferDraft(draft)
                    throw HandoffAdmissionError(reason: reason)
                }
            } catch {
                showJobOutcome(JobStatus(id: UUID(), workflow: .rename, phase: .failed,
                                         destination: capture.primary.url.path, message: error.localizedDescription))
            }
        }
    }

    /// One user action. Keep the verified plan private and recheck it before writing.
    @discardableResult
    func submitPhotoTransfer(_ draft: TransferDraft) -> Task<Void, Never>? {
        guard canEditTransferDraft(draft), draft.qualifies, draft.setupIssue == nil,
              draft is CopyDraft || draft is RenameDraft else { return nil }
        let check = previewTransfer(draft)
        return Task {
            await check?.value
            guard dialog === draft, !isQuitting, !draft.preparing else { return }
            var issue = draft.error
            var destination = ((draft as? CopyDraft)?.copyDestinationRoot ?? draft.source)?.url
            if let preview = (draft as? CopyDraft)?.copyPreview {
                if let conflict = preview.nameConflicts.first {
                    issue = conflict.reason.localizedDescription
                    destination = conflict.proposedDestinations.first ?? preview.destination
                } else if !preview.skippedGroups.isEmpty { issue = "A filename conflicts with an existing file." }
                else if let item = preview.items.first(where: { $0.metadataIssue != nil }), let failure = item.metadataIssue {
                    issue = "\(item.source.lastPathComponent) · \(failure.reason)"
                } else if preview.items.isEmpty { issue = "No files to copy." }
            }
            if issue == nil {
                guard draft.hasReview else { return } // Editing or cancellation invalidated the check.
                await commitTransfer(draft)?.value
                guard dialog === draft, !isQuitting else { return }
                issue = draft.error ?? "The files changed before the operation could start."
            }
            cancelTransferDraft(draft)
            showJobOutcome(JobStatus(id: draft.id, workflow: draft.rename ? .rename : .copyPhotos,
                                     phase: .failed, destination: destination?.path, message: issue))
        }
    }

    @discardableResult
    func previewTransfer(_ draft: TransferDraft) -> Task<Void, Never>? {
        guard !hasTransferPicker(for: draft) else { return nil }
        guard let operations else {
            draft.error = operationsError ?? "The transfer journal is unavailable."
            return nil
        }
        guard draft.qualifies else { return nil }
        switch draft {
        case let draft as CopyDraft:
            return previewCopyPhotos(draft, operations: operations)
        case let draft as IngestDraft: return previewIngest(draft, operations: operations)
        case let draft as RenameDraft: return previewRename(draft, operations: operations)
        default: return nil
        }
    }

    private func previewRename(_ draft: RenameDraft, operations: FileOperations) -> Task<Void, Never>? {
        guard dialog === draft, !isQuitting, let source = draft.source else { return nil }
        if let block = draft.renameCaptures.lazy.compactMap({ self.renameDraftBlock(for: $0) }).first {
            draft.error = block
            return nil
        }
        let recipe: RenameRecipe
        do { recipe = try draft.renameRecipe() }
        catch {
            draft.error = error.localizedDescription
            return nil
        }
        let captures = draft.renameCaptures
        return draft.preparePreview { request in
            defer { withExtendedLifetime(source) {} }
            let result = try await operations.previewRename(captures: captures, recipe: recipe)
            guard draft.isCurrentPreview(request), self.dialog === draft, draft.source === source,
                  (try? draft.renameRecipe()) == recipe else { return }
            draft.review = ReviewedRename(job: result, recipe: recipe)
        }
    }

    @discardableResult
    func commitTransfer(_ draft: TransferDraft, activatingIngestIfUnchanged revision: UUID? = nil) -> Task<Void, Never>? {
        guard dialog === draft, let operations, !isQuitting, !runningTransfer, draft.purpose == .ingest || !exports.isWorking,
              !draft.committing, !hasTransferPicker(for: draft),
              transferCommitTask == nil, captureOneCatalogStatus == nil else { return nil }
        guard draft.hasReview else { return nil }
        if let copy = draft as? CopyDraft { return commitCopyPhotos(copy, operations: operations) }
        if let rename = draft as? RenameDraft { return commitRename(rename, operations: operations) }
        guard let ingest = draft as? IngestDraft else { return nil }
        return commitIngest(ingest, operations: operations, activationRevision: revision ?? ingestTabActivationRevision)
    }

    private func commitRename(_ draft: RenameDraft, operations: FileOperations) -> Task<Void, Never>? {
        guard dialog === draft, !draft.preparing, let review = draft.review,
              (try? draft.renameRecipe()) == review.recipe, let source = draft.source else { return nil }
        let job = review.job
        if let block = draft.renameCaptures.lazy.compactMap({ self.renameDraftBlock(for: $0) }).first {
            draft.error = block
            return nil
        }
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
                transferWorkflow.commitTask = nil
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
        transferWorkflow.commitTask = task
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
        alreadyPersisted: Bool = false
    ) -> Task<Void, Never>? {
        if let block = transferPlanBlock(for: job) {
            draft.error = block
            return nil
        }
        let leases = [draft.source, draft.primary, draft.backup, copyDestination].compactMap { $0 } + ((draft as? IngestDraft)?.ingestSources.map(\.lease) ?? [])
        if draft.rename { jobLeases[job.id] = leases }
        if let draft = draft as? RenameDraft, draft.inlineRenameStem == nil {
            saved.renamePattern = draft.renamePattern
            saved.renameNumber = draft.renameNumber
            saved.renamePrefix = draft.prefix
            saveWorkspace()
        }
        let primary = draft.primary
        let renameOrigin = draft.rename ? tabs.first { $0.lease === draft.source } : nil
        transferWorkflow.task = start(job: job, leases: leases, firstRun: !alreadyPersisted && copyDestination == nil,
                             renameOrigin: renameOrigin) { [weak self] folder in
            guard let self else { return }
            if draft.purpose == .ingest, let primary, !tabs.contains(where: { $0.lease.url == primary.url }) {
                addTab(primary)
            }
            openVerifiedIngestFolder(job.ingestFinishAction, folder: folder, atCompletion: false, root: primary)
        } onCompletion: { [weak self] latest, destinations in
            guard let self else { return }
            if latest.isComplete, let folder = destinations.verifiedPrimaryDirectory {
                openVerifiedIngestFolder(latest.ingestFinishAction, folder: folder, atCompletion: true, root: primary)
            }
            if latest.isComplete, let copyDestination, let action = latest.copyFinishAction {
                finishCopyPhotos(at: copyDestination, action: action)
            }
        }
        if transferTask != nil { finishTransferDraft(draft) }
        return transferTask
    }

    func launchConfirmedIngest(
        _ job: FileJob, sources: [FolderLease], primary: FolderLease, backup: FolderLease?,
        ejectWhenComplete: Bool, activationRevision: UUID
    ) throws {
        if let block = transferPlanBlock(for: job) { throw HandoffAdmissionError(reason: block) }
        let roots = [primary, backup].compactMap { $0 }
        let destinationIDs = ejectWhenComplete ? roots.compactMap(\.currentVolumeUUID) : []
        let ejectVolumes = if ejectWhenComplete, destinationIDs.count == roots.count {
            Set(sources.compactMap { IngestEjectVolume.mounted(containing: $0.url) }.filter { !destinationIDs.contains($0.uuid) })
        } else {
            Set<IngestEjectVolume>()
        }
        transferWorkflow.task = start(job: job, leases: sources + roots, firstRun: false, onFirstPrimary: { _ in },
                             onPrimaryDirectories: { [weak self] folders in
            self?.openVerifiedIngestGridDirectories(folders, jobID: job.id)
        }) { [weak self] latest, _ in
            guard let self, latest.isComplete else { return }
            ejectCompletedIngestVolumes(ejectVolumes)
        }
        guard transferTask != nil else { throw FileOperationError.noFiles }
        beginIngestGrid(for: job, primary: primary, activationRevision: activationRevision)
    }

    func updateMarksAfterRename(_ job: FileJob, tabs: [ReviewTab], selectionTab: ReviewTab?, movedGroups: Set<Int>? = nil) {
        let groups = Dictionary(grouping: job.items.filter { movedGroups?.contains($0.group) ?? true }, by: \.group).values
        let moves: [(URL, URL)] = groups.compactMap { entries in
            guard let item = entries.first, entries.allSatisfy({ $0.status == .complete }) else { return nil }
            return (item.source, item.destination)
        }
        remapMovedCaptures(moves, tabs: tabs, selectionTab: selectionTab)
    }

    func remapMovedCaptures(_ moves: [(source: URL, destination: URL)], tabs: [ReviewTab], selectionTab: ReviewTab?) {
        let selectionRoot = selectionTab.flatMap { tab in
            tab.selection.isEmpty ? reviewDirectory(for: tab.lease.url).pathComponents : nil
        }
        var directories: [URL: (url: URL, caseSensitive: Bool)] = [:]
        func directory(for parent: URL) -> (url: URL, caseSensitive: Bool) {
            if let known = directories[parent] { return known }
            let url = reviewDirectory(for: parent)
            let entry = (url, PhotoLibrary.caseSensitiveNames(at: url))
            directories[parent] = entry
            return entry
        }
        var remappedMarks = false
        for item in moves {
            let input = directory(for: item.source.deletingLastPathComponent())
            let output = directory(for: item.destination.deletingLastPathComponent())
            let source = PhotoLibrary.captureID(
                for: input.url.appendingPathComponent(item.source.lastPathComponent), caseSensitive: input.caseSensitive
            )
            let id = PhotoLibrary.captureID(
                for: output.url.appendingPathComponent(item.destination.lastPathComponent), caseSensitive: output.caseSensitive
            )
            guard id != source else { continue }
            if var mark = marksStore.removeLocalMark(for: source) {
                mark.usesStemID = true
                marksStore.setLocalMark(mark, for: id)
                remappedMarks = true
            }
            let directoryPath = output.url.pathComponents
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
            if let rating = marksStore.removeRating(for: source) { marksStore.setRating(rating, for: id) }
            if let label = marksStore.removeLabel(for: source) { marksStore.setPortableLabel(label, for: id) }
            if let tag = marksStore.removePortableTag(for: source) { marksStore.setPortableTag(tag, for: id) }
            if knownLabelIDs.remove(source) != nil { knownLabelIDs.insert(id) }
        }
        if remappedMarks { saveTagChanges() } else { saveWorkspace() }
    }

    static func includesDirectory(_ directory: [String], under root: [String], includingSubfolders: Bool) -> Bool {
        root == directory || (includingSubfolders && directory.starts(with: root))
    }

    func reviewDirectory(for directory: URL) -> URL {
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

    private func finishIngestReport(_ event: JobLogEvent, using operations: FileOperations, ending: IngestEnding?) async {
        guard let ending, let id = event.jobID, await jobLog.recorded(event) else { return }
        do { try await operations.finishIngestReport(id, ending: ending) }
        catch { operationMessage = error.localizedDescription }
    }

    private func reportRecoveredIngest(_ job: FileJob, using operations: FileOperations, ending: IngestEnding) async {
        // The Log and transfer journal are separate stores. A crash between their
        // writes must not create another occurrence or undo an acknowledgment.
        let events = await jobLog.snapshot(matching: .init(jobID: job.id)).entries
        if let prior = events.last(where: { ["Stopped", "Failed", "Interrupted"].contains($0.step) }) {
            let recorded: IngestEnding = prior.step == "Stopped" ? .stopped : (prior.step == "Failed" ? .failed : .interrupted)
            await finishIngestReport(prior, using: operations, ending: recorded)
            return
        }
        guard !Task.isCancelled, !jobOutcomes.contains(where: { $0.id == job.id }) else { return }
        let reason = switch ending {
        case .stopped: "Stopped. Published files have been kept."
        case .failed: job.items.compactMap(\.error).first ?? "Ingest failed."
        case .interrupted: "Ingest was interrupted."
        }
        let message = [reason, job.resultCounts, job.items.compactMap(\.stageCleanupIssue).first]
            .compactMap { $0 }.joined(separator: " ")
        let event = showJobOutcome(.transfer(job.summary, progress: nil,
                                             phase: ending == .stopped ? .stopped : .failed,
                                             message: message, destinations: job.copyDestinations),
                                   logStep: ending == .interrupted ? "Interrupted" : nil)
        await finishIngestReport(event, using: operations, ending: ending)
    }

    func refreshHistory(recoveringBatches: Bool = false) {
        if recoveringBatches { needsBatchRecovery = true }
        // Keep the checked reservations in place while an accepted plan is being written.
        guard !runningTransfer,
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
                }
            }
            do {
                if needsBatchRecovery {
                    try await recoverFolderJobs(using: operations)
                    for job in try await operations.recoverPhotoBatches() {
                        if let ending = job.ingestEnding {
                            await reportRecoveredIngest(job, using: operations, ending: ending)
                            continue
                        }
                        let reason = job.items.compactMap(\.stageCleanupIssue).first
                            ?? job.items.compactMap(\.error).first ?? "The operation was interrupted."
                        if !jobOutcomes.contains(where: { $0.id == job.id }) {
                            showJobOutcome(JobStatus(id: job.id, workflow: JobLogWorkflow(job.summary), phase: .failed,
                                                     destination: job.items.first?.destination.path, message: reason))
                        }
                    }
                    if !Task.isCancelled { needsBatchRecovery = false }
                }
                let jobs = try await operations.unfinishedJobs(kind: .rename)
                let reservations = await Task.detached(priority: .utility) {
                    var reservations: [UUID: TransferReservation] = [:]
                    for job in jobs {
                        reservations[job.id] = TransferReservation(job: job)
                    }
                    return reservations
                }.value
                guard !Task.isCancelled else { return }
                transferWorkflow.reservations = reservations
            }
            catch {
                guard !Task.isCancelled else { return }
                transferWorkflow.reservations = nil
                operationMessage = error.localizedDescription
            }
        }
    }

    private var transferHistoryBlock: String {
        operationsError == nil ? "Checking transfer history." : "The transfer journal is unavailable."
    }

    func transferBlock(for capture: PhotoCapture) -> String? {
        if transferWorkflow.snapshotRoots.contains(where: { PhotoLibrary.captureID(capture.id, isWithin: $0) }) {
            return "Wait for this folder copy to finish."
        }
        if trashingPhotoIDs.contains(capture.id) { return "Wait for Move to Trash to finish." }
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
        if reviewFileReplayID != nil { return "Wait for Undo or Redo to finish." }
        guard let transferReservations else {
            if historyTask == nil { refreshHistory() }
            return transferHistoryBlock
        }
        let otherReservations = transferReservations.filter { $0.key != job.id }
        guard !otherReservations.isEmpty else { return nil }
        let items = job.kind == .rename ? job.unfinishedRenameItems : job.items
        for item in items {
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
        if reviewFileReplayID != nil { return "Wait for Undo or Redo to finish." }
        guard let transferReservations else {
            if historyTask == nil { refreshHistory() }
            return transferHistoryBlock
        }
        let pending = metadataPending.union(metadataSaves.pendingReviewPhotoIDs(marks: marksStore, drafts: draftStore))
        let export = exports.reservation
        guard !transferReservations.isEmpty || !pending.isEmpty || export != nil else { return nil }
        let occupied = Set(tabs.flatMap { tab in pending.compactMap { tab.byID[$0] } }
            .flatMap { $0.files.map { CopyDestinations.captureID(for: $0.url) } })
        for path in paths {
            if export?.conflicts(with: path) == true {
                return "Wait for Export to finish using \(path.lastPathComponent)."
            }
            if occupied.contains(CopyDestinations.captureID(for: path)) {
                return "Wait for the metadata save on \(path.lastPathComponent)."
            }
            if let message = transferBlock(for: path, in: transferReservations) {
                return "\(path.lastPathComponent). \(message)"
            }
        }
        return nil
    }

    func canWriteMetadata(for capture: PhotoCapture, in tab: ReviewTab, recoveringImageOnlyWrite: Bool = false) -> Bool {
        tab.canReviewPhotos && tab.canWrite && !capture.hasAmbiguousCompanions
            && !reviewHistoryBlocksWrites(to: capture.id)
            && !metadataSaves.recovering.contains(tab.id)
            && transferBlock(for: capture) == nil
            && sidecarWriteProblem(for: capture, recoveringImageOnlyWrite: recoveringImageOnlyWrite) == nil
    }

    func retry(_ job: FileJob, report: (String?) -> Void = { _ in }) {
        guard canResumeTransfers, job.canResumeTransfer,
              currentJob?.id != job.id || currentJob?.isComplete == false else { return }
        if let tagSaveIssue {
            operationMessage = tagSaveIssue
            report(tagSaveIssue)
            return
        }
        guard metadataPending.isEmpty else {
            let message = "Wait for the current metadata saves to finish, then finish the rename."
            operationMessage = message
            report(message)
            return
        }
        if let block = transferPlanBlock(for: job) {
            operationMessage = block
            report(block)
            return
        }
        let folders = Set(job.unfinishedRenameItems.flatMap {
            [$0.source.deletingLastPathComponent(), $0.destination.deletingLastPathComponent()]
        })
        let leases = access.authorizations(for: folders, retaining: jobLeases[job.id] ?? [])
        report(nil)
        transferWorkflow.task = start(job: job, leases: leases, firstRun: false) { _ in
        } onCompletion: { [weak self] _, _ in
            self?.recheckAfterActivation()
        }
    }

    private func start(
        job: FileJob, leases: [FolderLease], firstRun: Bool, renameOrigin: ReviewTab? = nil,
        onFirstPrimary: @escaping @MainActor (URL) -> Void,
        onPrimaryDirectories: @escaping @MainActor ([URL]) -> Void = { _ in },
        onCompletion: @escaping @MainActor (FileJob, CopyDestinations) -> Void
    ) -> Task<Void, Never>? {
        guard let operations, reviewFileReplayID == nil else { return nil }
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
        transferWorkflow.reservations?[job.id] = TransferReservation(job: job)
        // An already-open Log should only discover this job after the journal accepts it.
        transferWorkflow.currentJob = firstRun ? nil : job
        let jobSummary = currentJobSummary ?? job.summary
        let logWorkflow = JobLogWorkflow(jobSummary)
        transferWorkflow.stopRequested = false
        transferWorkflow.liveProgress = nil
        transferWorkflow.runningItems.removeAll()
        operationMessage = nil
        transferWorkflow.isRunning = true
        let isIngest = job.isIngest
        let batch = (job.isPhotoCopy || job.kind == .rename) && job.items.allSatisfy { $0.status == .pending }
        let history = job.kind == .rename && job.items.allSatisfy { $0.status == .pending }
            ? beginReviewAction(job.items.map(\.group).max() == 0 ? "rename" : "photo renames", leases: leases,
                                targets: reviewFileTargets(job.items))
            : nil
        let copies = job.kind == .copy && job.items.allSatisfy { $0.status == .pending }
            ? beginReviewAction(isIngest ? "Ingest" : "Copy Photos", leases: leases,
                                targets: Set(job.items.map { CopyDestinations.captureID(for: $0.destination) }))
            : nil
        let task = Task {
            var ingestSucceeded = false
            defer {
                if let copies {
                    let kept = currentJob.flatMap { $0.id == job.id ? $0 : nil }?.items.contains(where: \.canUndoCopy) == true
                    reviewUndoHistory.finish(copies, with: kept ? .copies(job.id) : nil)
                }
            }
            defer { withExtendedLifetime(leases) {} }
            defer { if let history { reviewUndoHistory.finish(history, with: nil) } }
            defer {
                if isIngest { finishIngestGrid(jobID: job.id, succeeded: ingestSucceeded) }
                transferWorkflow.liveProgress = nil
                transferWorkflow.stopRequested = false
                transferWorkflow.runningItems.removeAll()
                transferWorkflow.isRunning = false
                for tab in renameTabs {
                    tab.isRenaming = false
                    scan(tab)
                }
                transferWorkflow.task = nil
                refreshHistory()
            }
            let mailbox = TransferProgressMailbox()
            // The stream coalesces wakeups. The mailbox retains every release and latest durable item status.
            let (updates, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
            let listener = Task {
                var deliveredFirstPrimary = false
                struct Issue: Hashable {
                    let role: FileJobRole
                    let failure: FileOperationFailure?
                    let reason: String?
                }
                var reportedErrors = Set<Issue>()
                for await _ in updates {
                    let batch = mailbox.take()
                    guard let progress = batch.progress else { continue }
                    if let initial = batch.initialWaitingCaptureIDs {
                        self.transferWorkflow.reservations?[job.id] = TransferReservation(
                            captureIDs: initial, kind: .copy, holdsIngestReview: isIngest
                        )
                    }
                    if isIngest, !batch.releasedCaptureIDs.isEmpty {
                        self.transferWorkflow.reservations?[job.id]?.captureIDs.subtract(batch.releasedCaptureIDs)
                        if self.transferWorkflow.reservations?[job.id]?.captureIDs.isEmpty == true {
                            self.transferWorkflow.reservations?[job.id] = nil
                        }
                        if isIngest {
                            let refreshedTabs = refreshReleasedIngestGridSlots(batch.releasedCaptureIDs, jobID: job.id)
                            refreshReleasedIngestCaptures(batch.releasedCaptureIDs, excluding: refreshedTabs)
                        }
                    }
                    if !batch.itemsByID.isEmpty {
                        self.transferWorkflow.runningItems.merge(batch.itemsByID) { _, latest in latest }
                        for item in batch.itemsByID.values {
                            if let issue = item.stageCleanupIssue {
                                self.recordJobLog(jobID: job.id, workflow: logWorkflow, severity: .warning,
                                                  step: "Temporary copy cleanup", message: issue,
                                                  affectedPath: (item.residualStage ?? item.destination).path,
                                                  attention: .untilAcknowledged)
                            }
                            guard isIngest, let error = item.error else { continue }
                            let reason = item.failure == nil || item.failure?.code == "unavailable" ? error : nil
                            guard reportedErrors.insert(Issue(role: item.role, failure: item.failure, reason: reason)).inserted else {
                                continue
                            }
                            self.recordJobLog(jobID: job.id, workflow: logWorkflow, severity: .error,
                                              step: item.failure?.stage.logTitle ?? "Transfer file", message: error,
                                              affectedPath: item.destination.path,
                                              context: .init(failure: item.failure, role: item.role, sourcePath: item.source.path))
                        }
                    }
                    self.transferWorkflow.liveProgress = progress
                    if !deliveredFirstPrimary, let folder = batch.firstVerifiedPrimaryDirectory {
                        deliveredFirstPrimary = true
                        self.recordJobLog(jobID: job.id, workflow: logWorkflow, step: "First files verified",
                                          message: "Verified the first capture.", affectedPath: folder.path)
                        onFirstPrimary(folder)
                    }
                    if !batch.newlyVerifiedPrimaryDirectories.isEmpty {
                        onPrimaryDirectories(batch.newlyVerifiedPrimaryDirectories)
                    }
                }
            }
            var originalFiles: [URL: PhotoFile]?
            do {
                if firstRun {
                    try await operations.persist(job)
                    transferWorkflow.currentJob = job
                }
                recordJobLog(jobID: job.id, workflow: logWorkflow, step: "Start",
                             message: "Working on \(jobSummary.totalCount) file actions.",
                             affectedPath: jobSummary.primaryDirectory?.path)
                if history != nil {
                    do {
                        originalFiles = try await operations.fileHistorySources(for: job)
                    } catch {
                        recordJobLog(jobID: job.id, workflow: logWorkflow, severity: .warning,
                                     step: "Undo history unavailable", message: error.localizedDescription)
                    }
                }
                let (latest, destinations) = try await operations.runReportingProgress(jobID: job.id, stageBeforePublishing: batch) { update in
                    mailbox.append(update)
                    continuation.yield(())
                }
                continuation.finish()
                await listener.value
                transferWorkflow.currentJob = latest
                ingestSucceeded = isIngest && latest.isComplete
                reconcileTransferReservation(for: latest)
                if job.kind == .rename {
                    if latest.completedCount > 0 {
                        updateMarksAfterRename(latest, tabs: renameTabs, selectionTab: renameSelectionTab)
                    }
                    if let history, latest.completedCount > 0 {
                        if let originalFiles {
                            do {
                                try await registerFileHistory(latest, action: history, renameSources: originalFiles)
                            } catch {
                                recordJobLog(jobID: job.id, workflow: logWorkflow, severity: .warning,
                                             step: "Undo history unavailable", message: error.localizedDescription)
                            }
                        }
                        if !history.settled { reviewUndoHistory.finish(history, with: nil, historyBoundary: true) }
                    }
                }
                onCompletion(latest, destinations)
                let issue = latest.items.first { $0.error != nil }.flatMap { item in
                    let path = (item.destination.path as NSString).abbreviatingWithTildeInPath
                    return item.error.map { "\(path) · \($0)" }
                }
                let failure = [issue ?? "The operation failed.", latest.items.compactMap(\.stageCleanupIssue).first,
                               latest.resultCounts, latest.freshStartMessage]
                    .compactMap { $0 }.joined(separator: " ")
                operationMessage = latest.isComplete ? "Operation verified." : failure
                let skippedEmbeddings = latest.items.filter { $0.status == .complete && $0.metadataIssue?.isSkipped == true }
                var embeddingSummary: String?
                if let first = skippedEmbeddings.first, let reason = first.metadataIssue?.reason {
                    let count = skippedEmbeddings.count
                    let summary = count == 1 ? "1 verified copy kept its original embedded metadata."
                        : "\(count) verified copies kept their original embedded metadata."
                    embeddingSummary = summary
                    recordJobLog(jobID: job.id, workflow: logWorkflow, severity: .warning,
                                 step: "Embedded metadata skipped", message: "\(summary) \(reason)",
                                 affectedPath: first.destination.path, attention: .untilAcknowledged)
                }
                let failed = latest.items.first { $0.status == .failed }
                let event = showJobOutcome(.transfer(currentJobSummary ?? latest.summary, progress: liveTransferProgress,
                                         phase: latest.isComplete ? .done : .failed,
                                         message: latest.isComplete ? embeddingSummary : failure, destinations: destinations),
                               context: .init(failure: failed?.failure, role: failed?.role, sourcePath: failed?.source.path))
                await finishIngestReport(event, using: operations, ending: latest.ingestEnding)
            } catch {
                continuation.finish()
                await listener.value
                let latestJob = try? await operations.job(id: job.id)
                if let latest = latestJob {
                    transferWorkflow.currentJob = latest
                    if job.kind == .rename, latest.completedCount > 0 {
                        updateMarksAfterRename(latest, tabs: renameTabs, selectionTab: renameSelectionTab)
                        if let history, let originalFiles {
                            do {
                                try await registerFileHistory(latest, action: history, renameSources: originalFiles)
                            } catch {
                                recordJobLog(jobID: job.id, workflow: logWorkflow, severity: .warning,
                                             step: "Undo history unavailable", message: error.localizedDescription)
                            }
                        }
                    }
                }
                reconcileTransferReservation(for: latestJob ?? job,
                                              keepRenameReservation: latestJob != nil || !firstRun || currentJob?.id == job.id)
                let stopped = latestJob?.ingestEnding.map { $0 == .stopped } ?? (error is CancellationError)
                let reason = stopped ? "Stopped. Published files have been kept." : error.localizedDescription
                operationMessage = [reason, (latestJob ?? job).resultCounts, job.freshStartMessage].compactMap { $0 }.joined(separator: " ")
                let latest = currentJobSummary.flatMap { $0.id == job.id ? $0 : nil } ?? jobSummary
                let failure: FileOperationFailure?
                if case .journal = error as? FileOperationError { failure = .init(stage: .journal, error: error) }
                else { failure = nil }
                let event = showJobOutcome(.transfer(latest, progress: liveTransferProgress,
                                         phase: stopped ? .stopped : .failed, message: operationMessage),
                               context: .init(failure: failure))
                await finishIngestReport(event, using: operations, ending: latestJob?.ingestEnding)
            }
        }
        if isStoppingTransferForQuit { task.cancel() }
        return task
    }

    private func reconcileTransferReservation(for job: FileJob, keepRenameReservation: Bool = true) {
        let previous = transferWorkflow.reservations?[job.id]
        let remaining = job.kind == .rename && keepRenameReservation ? TransferReservation(job: job) : nil
        transferWorkflow.reservations?[job.id] = remaining
        if remaining == nil { jobLeases.removeValue(forKey: job.id) }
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

    private func refreshReleasedIngestCaptures(_ released: Set<String>, excluding refreshedTabs: Set<UUID> = []) {
        guard !released.isEmpty else { return }
        for tab in tabs where !tab.withheldIngestCaptureIDs.isDisjoint(with: released) {
            tab.withheldIngestCaptureIDs.subtract(released)
            // A scan may already have seen the file's final name before the whole group verified.
            if !refreshedTabs.contains(tab.id) { scan(tab) }
        }
    }

    func stopTransfer() {
        copyDraft?.copyMetadataWait?.cancel()
        guard let transferTask, !transferStopRequested else { return }
        transferWorkflow.stopRequested = true
        if let currentJobSummary {
            recordJobLog(jobID: currentJobSummary.id, workflow: JobLogWorkflow(currentJobSummary),
                         step: "Stop requested", message: "Verified files will stay at their destinations.")
        }
        transferTask.cancel()
    }
}
