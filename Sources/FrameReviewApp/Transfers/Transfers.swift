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
    // A write locks a stem. Review holds only the images still being published.
    var ingestImages: Set<String>
    let ingestReviewDirectories: Set<String>

    init?(job: FileJob) {
        switch job.kind {
        case .copy:
            let destinations = job.copyDestinations
            self.init(captureIDs: destinations.waitingCaptureIDs, kind: .copy,
                      ingestImages: job.isIngest ? destinations.waitingImages : [])
        case .rename:
            self.init(captureIDs: job.renameReservations, kind: .rename)
        }
    }

    init?(captureIDs: Set<String>, kind: FileJobKind, ingestImages: Set<URL> = []) {
        guard !captureIDs.isEmpty else { return nil }
        self.captureIDs = captureIDs
        self.kind = kind
        self.ingestImages = Set(ingestImages.map(\.path))
        ingestReviewDirectories = Set(ingestImages.map { $0.deletingLastPathComponent().path })
    }

    var message: String {
        switch kind {
        case .copy: "Waiting for companion files to finish transferring."
        case .rename: "Check the incomplete rename in the Log."
        }
    }
}

final class TransferProgressMailbox: Sendable {
    struct Batch: Sendable {
        var progress: TransferProgressUpdate?
        var releasedCaptureIDs: Set<String> = []
        var releasedImages: Set<URL> = []
        var itemsByID: [UUID: FileJobItem] = [:]
        var firstVerifiedPrimaryDirectory: URL?
        var newlyVerifiedPrimaryDirectories: [URL] = []
    }

    private let pending = OSAllocatedUnfairLock(initialState: Batch())

    func append(_ update: TransferProgressUpdate) {
        pending.withLock { batch in
            batch.progress = update
            batch.releasedCaptureIDs.formUnion(update.releasedCaptureIDs)
            batch.releasedImages.formUnion(update.releasedImages)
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
            || dialog == nil && canUseFileWorker && !hasReviewModal && captureOneCatalogStatus == nil)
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

    private func rememberRenameSettings(_ draft: RenameDraft) {
        saved.renamePattern = draft.renamePattern
        saved.renameNumber = draft.renameNumber
        saved.renamePrefix = draft.prefix
        saveWorkspace()
    }

    func beginRename(in window: ReviewWindow? = nil, targets: [PhotoCapture]? = nil) {
        guard !hasReviewModal, let tab = activeTab else { return }
        let mode = window.map(reviewMode(for:)) ?? activeReviewMode
        let selection = targets ?? fileTargets(in: mode)
        guard renameProblem(for: selection, in: tab) == nil else { return }
        let draft = RenameDraft(prefix: saved.renamePrefix, selection: PhotoFileSelection(selection, lease: tab.lease))
        if let pattern = saved.renamePattern { draft.renamePattern = pattern }
        draft.renameNumber = saved.renameNumber ?? "0001"
        draft.renameSlug = draft.folderSlug
        if tab.isRemote, let server = serverReview {
            draft.serverGeneration = server.generation
            draft.renameSlug = CopyPhotoOptions.folderSlug(server.path.last ?? server.shareName)
        }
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
        guard clean != displayFilename(for: capture) else { return nil }
        return renamePhotoInline(capture, stem: stem, in: tab)
    }

    @discardableResult
    func renamePhotoInline(_ capture: PhotoCapture, stem: String, in tab: ReviewTab) -> Task<Void, Never>? {
        let stem = stem.trimmingCharacters(in: .whitespacesAndNewlines)
        guard stem != displayStem(for: capture) else { return nil }
        if let block = renameProblem(for: [capture], in: tab) {
            showJobOutcome(JobStatus(id: UUID(), workflow: .rename, phase: .failed,
                                     destination: capture.primary.url.path, message: block))
            return nil
        }
        let recipe = RenameRecipe(prefix: "", exactStem: stem)
        if tab.isRemote {
            guard let server = serverReview, server.tab === tab else { return nil }
            do { return try server.rename([capture], recipe: recipe) }
            catch { server.message = error.localizedDescription; return nil }
        }
        guard let operations else { return nil }
        let lease = tab.lease
        let selection = PhotoFileSelection([capture], lease: lease)
        let history = beginReviewAction("rename", leases: [lease], targets: [capture.id])
        let id = history.id
        acceptFileCommand(selection, transferID: id, access: .journal)
        transferWorkflow.presentRename(selection, recipe: recipe)
        let status = JobStatus(id: id, workflow: .rename, phase: .preparing,
                                                          destination: capture.primary.url.path, canStop: true)
        let task = Task {
            var started = false
            defer {
                if !started { finishTransferInputs(selection) }
                transferWorkflow.inlinePreparations.removeAll { $0.status.id == id }
                if !started { reviewUndoHistory.finish(history, with: nil) }
            }
            do {
                try await awaitEarlierMetadata(for: selection)
                let photos = selection.captures
                if let block = tagSaveIssue ?? executionHandoffBlock(for: photos[0]) { throw HandoffAdmissionError(reason: block) }
                // An inline name is already approved. Resolve the companions once
                // and send the plan to the same file worker as a reviewed rename.
                let plan = try await operations.previewRename(captures: photos, recipe: recipe, jobID: id)
                try Task.checkCancellation()
                if let block = transferPlanBlock(for: plan) {
                    throw HandoffAdmissionError(reason: block)
                }
                guard let worker = start(job: plan, leases: [lease], firstRun: true, renameOrigin: tab,
                                         acceptedAction: history, inputs: selection) else { throw CancellationError() }
                jobLeases[id] = [lease]
                transferWorkflow.task = worker
                started = true
            } catch {
                let stopped = error is CancellationError
                showJobOutcome(JobStatus(id: id, workflow: .rename, phase: stopped ? .stopped : .failed,
                                         destination: capture.primary.url.path,
                                         message: stopped ? "Stopped before renaming." : error.localizedDescription))
            }
        }
        transferWorkflow.inlinePreparations.append(.init(trash: nil, status: status, task: task))
        return task
    }

    func acceptTransferInputs(_ draft: TransferDraft, captures: [PhotoCapture], jobID: UUID) -> PhotoFileSelection? {
        if let inputs = draft.acceptedInputs { return inputs }
        guard let source = draft.source else { return nil }
        let inputs = (draft as? RenameDraft)?.selection ?? PhotoFileSelection(captures, lease: source)
        acceptFileCommand(inputs, transferID: jobID, access: .journal)
        draft.acceptedInputs = inputs
        if let rename = draft as? RenameDraft, let recipe = try? rename.renameRecipe() {
            transferWorkflow.presentRename(inputs, recipe: recipe)
        }
        return inputs
    }

    func finishTransferInputs(_ inputs: PhotoFileSelection, refreshing affected: [ReviewTab] = []) {
        defer { finishFileCommand(inputs) }
        guard let index = transferWorkflow.renames.firstIndex(where: { $0.selection === inputs }),
              let command = metadataSaves.fileCommands[ObjectIdentifier(inputs)] else { return }
        let rename = transferWorkflow.renames[index]
        let completed = currentJob.flatMap { $0.id == command.transferID ? $0 : nil }
        if let completed {
            for item in completed.items where item.outcome != .verified && inputs.captures.indices.contains(item.group) {
                command.failedRenames.insert(inputs.captures[item.group].id)
            }
        } else { command.failedRenames = command.ids }
        let scans = affected.compactMap(\.scanTask)
        guard !scans.isEmpty, let job = completed, let confirmed = rename.confirmed(by: job) else {
            transferWorkflow.renames.remove(at: index)
            return
        }
        transferWorkflow.renames[index] = confirmed
        // The worker has finished. Keep the confirmed names on the old tiles
        // until the replacement listing arrives, without delaying later commands.
        Task { [weak transferWorkflow] in
            for scan in scans { await scan.value }
            transferWorkflow?.renames.removeAll { $0 === confirmed }
        }
    }

    func releaseUnstartedInputs(_ draft: TransferDraft) {
        guard let inputs = draft.acceptedInputs else { return }
        draft.acceptedInputs = nil
        finishTransferInputs(inputs)
    }

    /// Reserve Undo before waiting for earlier saves or computing any output paths.
    @discardableResult
    func submitPhotoTransfer(_ draft: TransferDraft) -> Task<Void, Never>? {
        guard canEditTransferDraft(draft), draft.qualifies, draft.setupIssue == nil,
              draft is CopyDraft || draft is RenameDraft else { return nil }
        if let rename = draft as? RenameDraft, let generation = rename.serverGeneration {
            guard let server = serverReview, server.generation == generation, server.tab.lease === rename.source else {
                rename.error = "Reopen Rename from the original server folder."
                return nil
            }
            do {
                let task = try server.rename(rename.renameCaptures, recipe: rename.renameRecipe())
                rememberRenameSettings(rename)
                finishTransferDraft(rename)
                return task
            } catch {
                rename.error = error.localizedDescription
                return nil
            }
        }
        let copy = draft as? CopyDraft
        let captures = copy?.matchingCopyCaptures ?? (draft as? RenameDraft)?.renameCaptures ?? []
        let name = copy == nil ? (captures.count == 1 ? "rename" : "photo renames") : "Copy Photos"
        let leases = [draft.source, copy?.copyDestinationRoot].compactMap { $0 }
        let action = beginReviewAction(name, leases: leases, targets: Set(captures.map(\.id)), id: draft.id)
        draft.acceptedAction = action
        _ = acceptTransferInputs(draft, captures: captures, jobID: action.id)
        let check = previewTransfer(draft)
        return Task {
            defer {
                if draft.acceptedAction === action {
                    releaseUnstartedInputs(draft)
                    draft.acceptedAction = nil
                    reviewUndoHistory.finish(action, with: nil)
                }
            }
            await check?.value
            guard dialog === draft, !isQuitting, !draft.preparing else {
                showJobOutcome(JobStatus(id: action.id, workflow: draft.rename ? .rename : .copyPhotos,
                                         phase: .stopped, destination: draft.source?.url.path,
                                         message: "Stopped before changing files."))
                return
            }
            let block = copy?.review?.blockingIssue
            var issue = block?.message ?? draft.error
            let destination = block?.destination ?? (copy?.copyDestinationRoot ?? draft.source)?.url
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

    /// A separately requested preview owns its read until planning ends.
    /// Submit has already registered the same read through publication.
    func preparePhotoPreview(
        _ draft: TransferDraft, captures: [PhotoCapture], source: FolderLease,
        plan: @escaping @MainActor (UUID, [PhotoCapture]) async throws -> Void
    ) -> Task<Void, Never> {
        let previewOnly = draft.acceptedInputs == nil
        let inputs = draft.acceptedInputs ?? PhotoFileSelection(captures, lease: source)
        if previewOnly { acceptFileCommand(inputs) }
        return draft.preparePreview(onFinish: { if previewOnly { self.finishFileCommand(inputs) } }) { request in
            let copy = draft as? CopyDraft
            copy?.waitingForCopyMetadata = self.needsDeliveryMetadataWait(for: captures)
            defer { if draft.isCurrentPreview(request) { copy?.waitingForCopyMetadata = false } }
            try await self.awaitEarlierMetadata(for: inputs)
            guard draft.isCurrentPreview(request) else { throw CancellationError() }
            copy?.waitingForCopyMetadata = false
            try await plan(request, inputs.captures)
        }
    }

    private func previewRename(_ draft: RenameDraft, operations: FileOperations) -> Task<Void, Never>? {
        guard dialog === draft, !isQuitting, let source = draft.source else { return nil }
        let recipe: RenameRecipe
        do { recipe = try draft.renameRecipe() }
        catch {
            draft.error = error.localizedDescription
            return nil
        }
        return preparePhotoPreview(draft, captures: draft.renameCaptures, source: source) { request, captures in
            if let block = captures.lazy.compactMap({ self.renameDraftBlock(for: $0, accepted: true) }).first {
                throw HandoffAdmissionError(reason: block)
            }
            let result = try await operations.previewRename(captures: captures, recipe: recipe, jobID: draft.acceptedAction?.id ?? request)
            guard draft.isCurrentPreview(request), self.dialog === draft, draft.source === source,
                  (try? draft.renameRecipe()) == recipe else { return }
            draft.review = ReviewedRename(job: result, recipe: recipe)
        }
    }

    @discardableResult
    func commitTransfer(_ draft: TransferDraft, activatingIngestIfUnchanged revision: UUID? = nil) -> Task<Void, Never>? {
        guard dialog === draft, let operations, !isQuitting, canUseFileWorker,
              !draft.committing, !hasTransferPicker(for: draft),
              transferWorkflow.commitTask == nil, captureOneCatalogStatus == nil else { return nil }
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
        if draft.acceptedAction != nil {
            // This plan was just made for Submit. Only a separately reviewed
            // preview needs to refresh companions before it is committed.
            return startConfirmedTransfer(draft, job: job)
        }
        guard let inputs = acceptTransferInputs(draft, captures: draft.renameCaptures, jobID: job.id) else { return nil }
        if let block = metadataSaves.fileCommands[ObjectIdentifier(inputs)]?.problem ?? transferPlanBlock(for: job) {
            releaseUnstartedInputs(draft)
            draft.error = block
            return nil
        }
        historyTask?.cancel()
        historyTask = nil
        let tab = tabs.first { $0.lease === source }
        if let tab { holdReviewForChanges(in: tab) }
        draft.committing = true
        draft.error = nil
        let task = Task {
            var started = false
            defer {
                if let tab { resumeReview([tab]) }
                if !started {
                    releaseUnstartedInputs(draft)
                    refreshHistory()
                }
                draft.committing = false
                transferWorkflow.commitTask = nil
                withExtendedLifetime(source) {}
            }
            do {
                try await awaitEarlierMetadata(for: inputs)
                if let block = inputs.captures.lazy.compactMap({ self.renameDraftBlock(for: $0, accepted: true) }).first
                    ?? transferPlanBlock(for: job) {
                    throw HandoffAdmissionError(reason: block)
                }
                let confirmed = try await operations.confirmRename(job, captures: inputs.captures)
                started = startConfirmedTransfer(draft, job: confirmed, alreadyPersisted: true) != nil
            } catch {
                draft.invalidatePlan()
                draft.error = error.localizedDescription
            }
        }
        transferWorkflow.commitTask = task
        return task
    }

    func holdReviewForChanges(to items: [FileJobItem], origin: ReviewTab? = nil) -> [ReviewTab] {
        holdReviewForChanges(at: items.flatMap { [$0.source, $0.destination] }, origin: origin)
    }

    func holdReviewForChanges(at paths: [URL], origin: ReviewTab? = nil) -> [ReviewTab] {
        let parents = Set(paths.map { $0.deletingLastPathComponent() })
        let directories = Set(parents.map { reviewDirectory(for: $0).pathComponents })
        let affected = tabs.filter { tab in
            if tab === origin { return true }
            let root = reviewDirectory(for: tab.lease.url).pathComponents
            return directories.contains { Self.includesDirectory($0, under: root, includingSubfolders: tab.includesSubfolders) }
        }
        for tab in affected { holdReviewForChanges(in: tab) }
        return affected
    }

    func resumeReview(_ affected: [ReviewTab]) {
        for tab in affected {
            tab.fileChangeHolds -= 1
            scan(tab)
        }
    }

    func holdReviewForChanges(in tab: ReviewTab) {
        // Keep the last complete snapshot until all companions have settled.
        tab.fileChangeHolds += 1
        tab.clearPendingFolderRefresh()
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
        let leases = [draft.source, draft.primary, copyDestination].compactMap { $0 }
        if draft.rename { jobLeases[job.id] = leases }
        if let draft = draft as? RenameDraft { rememberRenameSettings(draft) }
        let renameOrigin = draft.rename ? tabs.first { $0.lease === draft.source } : nil
        transferWorkflow.task = start(job: job, leases: leases, firstRun: !alreadyPersisted && copyDestination == nil,
                             renameOrigin: renameOrigin, acceptedAction: draft.acceptedAction, inputs: draft.acceptedInputs, onCompletion: { [weak self] latest in
            guard let self else { return }
            if latest.isComplete, let copyDestination, let action = latest.copyFinishAction {
                finishCopyPhotos(at: copyDestination, action: action)
            }
        })
        if transferTask != nil {
            draft.acceptedInputs = nil
            draft.acceptedAction = nil
            finishTransferDraft(draft)
        }
        return transferTask
    }

    var canContinueIngest: Bool {
        canReconnectTransferFolders && !hasReviewModal && reviewFileReplayID == nil
            && transferReservations != nil && transferWorkflow.stoppedIngest != nil
    }

    @discardableResult
    func continueIngest(_ id: UUID) -> Task<Void, Never>? {
        guard canContinueIngest, transferWorkflow.stoppedIngest?.id == id, let operations else { return nil }
        let revision = ingestTabActivationRevision
        transferWorkflow.stoppedIngest?.message = "Checking the original files and folders…"
        let task = Task {
            defer { transferWorkflow.commitTask = nil }
            do {
                guard let original = try await operations.historyReader.job(id: id) else {
                    throw FileOperationError.unknownJob(id)
                }
                let folders = Set(original.items.flatMap {
                    [$0.source.deletingLastPathComponent(), $0.destination.deletingLastPathComponent()]
                })
                let grants = access.authorizations(for: folders, retaining: jobLeases[id] ?? [])
                let preview = try await operations.prepareIngestContinuation(original)
                try Task.checkCancellation()
                let primary = FolderLease(preview.primary)
                let photos = await reviewedSourcesOffMain(for: preview.items.map(\.source))
                let inputs = PhotoFileSelection(photos, lease: grants.first ?? primary)
                acceptFileCommand(inputs, transferID: preview.jobID, access: .journal, explicitFiles: true)
                var started = false
                defer { if !started { finishFileCommand(inputs) } }
                try await awaitEarlierMetadata(for: inputs)
                if let block = newTransferPlanBlock(for: preview.items.lazy.flatMap({ [$0.source, $0.destination] }), excluding: preview.jobID) {
                    throw HandoffAdmissionError(reason: block)
                }
                let job = try await operations.confirmIngest(preview)
                try launchConfirmedIngest(job, sources: grants, primary: primary,
                                          backup: preview.backup.map { FolderLease($0) }, activationRevision: revision, inputs: inputs)
                started = true
            } catch {
                guard transferWorkflow.stoppedIngest?.id == id else { return }
                transferWorkflow.stoppedIngest?.message = error.localizedDescription
            }
        }
        transferWorkflow.commitTask = task
        return task
    }

    func launchConfirmedIngest(
        _ job: FileJob, sources: [FolderLease], primary: FolderLease, backup: FolderLease?,
        activationRevision: UUID, inputs: PhotoFileSelection? = nil
    ) throws {
        if let block = transferPlanBlock(for: job) { throw HandoffAdmissionError(reason: block) }
        let roots = [primary, backup].compactMap { $0 }
        transferWorkflow.task = start(job: job, leases: sources + roots, firstRun: false, inputs: inputs,
                                      onPrimaryDirectories: { [weak self] folders in
            self?.openVerifiedIngestGridDirectories(folders, jobID: job.id)
        })
        guard transferTask != nil else { throw FileOperationError.noFiles }
        beginIngestGrid(for: job, primary: primary, activationRevision: activationRevision)
    }

    /// Ingest, Copy Photos and drops all undo the outputs that were actually
    /// published. The reservation's folded stem can cover several photos.
    func verifiedCopyHistory(_ job: FileJob, for action: ReviewHistoryAction) async -> ReviewHistoryEffect? {
        let reversible = job.items.filter(\.canUndoCopy)
        guard !reversible.isEmpty else { return nil }
        await followFileHistory(.copies(reversible), action: action,
                                recordMarks: reversible.contains(where: \.restoredByLocation))
        if !job.isComplete || reversible.contains(where: { $0.trashLocation != nil }) { action.name = "Completed Changes" }
        return .copies(job.id)
    }

    /// The file worker has already finished. Even a cancelled command must
    /// publish its verified groups before the next scan or a final save.
    @discardableResult
    func followFileHistory(_ files: PhotoLibrary.FileChanges, action: ReviewHistoryAction,
                           recordMarks: Bool = false) async -> [String: LocalMark?] {
        do {
            let resolved = try await action.resolveFileTargets(files)
            let changes = resolved.moves
            let destinations = Set(changes.values.map(\.id))
            let removed = resolved.disappeared.keys.filter { changes[$0] == nil && !destinations.contains($0) }
            // Cached file values belong to the departed image even when this
            // direction of replay has no local marks to archive.
            for id in removed { takePortableMarks(for: id) }
            guard !changes.isEmpty || recordMarks else { return [:] }
            var archived: [URL: (id: String, mark: LocalMark)] = [:]
            if recordMarks {
                for (id, images) in resolved.disappeared {
                    guard let mark = marksStore.entry(for: id).localMark else { continue }
                    for image in images { archived[image] = (id, mark) }
                }
            }

            let source = transferWorkflow.renames.first {
                metadataSaves.fileCommands[ObjectIdentifier($0.selection)]?.transferID == action.id
            }?.selection
            let movedMarks = try followRegroupedPhotos(changes, rename: source)
            action.publishedIDs.removeAll(keepingCapacity: true)
            for photo in changes.values where marksStore.entry(for: photo.id).localMark != nil {
                action.publishedIDs[photo.primary] = photo.id
            }
            // An inverse command consumes only its verified receipts. A sidecar
            // alone never clears the mark of an image that stayed behind.
            if recordMarks {
                var updates: [String: LocalMark?] = [:]
                for id in removed where marksStore.entry(for: id).localMark != nil {
                    updates.updateValue(nil, forKey: id)
                }
                for (id, photo) in resolved.appeared {
                    guard let saved = photo.files.lazy.compactMap({ action.archivedMarks[$0.url] }).first else { continue }
                    updates[id] = saved.id == id ? saved.mark : saved.mark.followingGrouping(of: photo)
                    // Restoration has no surviving source in moves. Remember its
                    // revision before a later sibling can take the restored ID.
                    action.publishedIDs[photo.primary] = id
                }
                action.archivedMarks = archived
                action.expectedMarks = updates
                for id in destinations.union(changes.keys) where updates[id] == nil {
                    action.expectedMarks.updateValue(marksStore.entry(for: id).localMark, forKey: id)
                }
                if action.settled { return action.expectedMarks }
                for (id, mark) in updates { marksStore.setLocalMark(mark, for: id) }
                if !updates.isEmpty { saveTagChanges(); return [:] }
            }
            if movedMarks { saveTagChanges() } else if !changes.isEmpty { saveWorkspace() }
        } catch {
            recordJobLog(jobID: action.id, workflow: .application, severity: .warning,
                         step: "Review marks could not follow the files", message: error.localizedDescription,
                         attention: .untilAcknowledged)
        }
        return [:]
    }

    /// A reused key cannot carry a sibling's last read or its read error.
    /// Unresolved writes follow their own receipts in followRegroupedPhotos.
    private func invalidateReviewRead(for id: String) {
        ratingVersions[id] = nil
        if !marksStore.hasFailedWrite(for: id) { marksStore.removeError(for: id) }
    }

    @discardableResult
    private func takePortableMarks(for id: String) -> (rating: Int?, label: KnownLabel?, tag: Bool?) {
        invalidateReviewRead(for: id)
        return marksStore.removePortableMarks(for: id)
    }

    func moveReviewValues(_ ids: some Sequence<String>, scanned: [String: PhotoCapture],
                          using destination: (String) -> String?) -> Bool {
        // Detach every source before filling any destination. Undoing a rename
        // can give one photo the ID another has just relinquished.
        var changed = false
        let values = ids.compactMap { source -> (String, LocalMark?, Int?, KnownLabel?, Bool?)? in
            let id = destination(source)
            guard id != source else { return nil }
            var mark = marksStore.removeLocalMark(for: source)
            if mark != nil { changed = true }
            if let photo = scanned[source] { mark = mark?.followingGrouping(of: photo) }
            let (rating, label, tag) = takePortableMarks(for: source)
            guard let id else { return nil }
            return (id, mark, rating, label, tag)
        }
        for (id, mark, rating, label, tag) in values {
            invalidateReviewRead(for: id)
            if marksStore.entry(for: id).localMark != nil { changed = true }
            marksStore.setLocalMark(mark, for: id)
            marksStore.setRating(rating, for: id)
            marksStore.setLabel(label, for: id)
            marksStore.setPortableTag(tag, for: id)
        }
        return changed
    }

    static func includesDirectory(_ directory: [String], under root: [String], includingSubfolders: Bool) -> Bool {
        root == directory || (includingSubfolders && directory.starts(with: root))
    }

    func reviewDirectory(for directory: URL) -> URL { PhotoLibrary.reviewDirectory(for: directory) }

    private func finishIngestReport(_ event: JobLogEvent, using operations: FileOperations) async {
        guard let id = event.jobID, await jobLog.recorded(event) else { return }
        do { try await operations.finishIngestReport(id) }
        catch { operationMessage = error.localizedDescription }
    }

    private func reportRecoveredIngest(_ job: FileJob, using operations: FileOperations, ending: IngestEnding) async {
        // The Log and transfer journal are separate stores. A crash between their
        // writes must not create another occurrence or undo an acknowledgment.
        let events = await jobLog.snapshot(matching: .init(jobID: job.id)).entries
        let step = ending.rawValue.capitalized
        if let prior = events.last(where: { $0.step == step }) {
            await finishIngestReport(prior, using: operations)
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
                                   logStep: step)
        await finishIngestReport(event, using: operations)
    }

    func refreshHistory(recoveringBatches: Bool = false) {
        if recoveringBatches { needsBatchRecovery = true }
        // Keep the checked reservations in place while an accepted plan is being written.
        guard !runningTransfer,
              copyDraft?.committing != true else { return }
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
                            showJobOutcome(JobStatus(id: job.id, workflow: job.summary.workflow, phase: .failed,
                                                     destination: job.items.first?.destination.path, message: reason))
                        }
                    }
                    if !Task.isCancelled { needsBatchRecovery = false }
                }
                let stopped = try await operations.stoppedIngest()
                let jobs = try await operations.unfinishedJobs()
                let (history, unresolved) = await Task.detached(priority: .utility) {
                    var reservations: [UUID: TransferReservation] = [:]
                    var unresolved = Set<String>()
                    for job in jobs {
                        if job.kind == .rename { reservations[job.id] = TransferReservation(job: job) }
                        for output in job.unresolvedIngestDestinations {
                            unresolved.insert(CopyDestinations.captureID(for: PhotoLibrary.resolvedMemberURL(output)))
                        }
                    }
                    return (reservations, unresolved)
                }.value
                guard !Task.isCancelled else { return }
                var reservations = history
                if let id = dropJobStatus?.id, let drop = transferWorkflow.reservations?[id] {
                    reservations[id] = drop
                }
                if stopped?.id != transferWorkflow.stoppedIngest?.id {
                    transferWorkflow.stoppedIngest = stopped.map { .transfer($0, progress: nil, phase: .stopped) }
                }
                transferWorkflow.unresolvedIngestOutputs = unresolved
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

    func transferBlock(for capture: PhotoCapture, afterAcceptedCommands: Bool = false, loadingHistory: Bool = false) -> String? {
        if trashingPhotoIDs.contains(capture.id) { return "Wait for Move to Trash to finish." }
        let ordered = afterAcceptedCommands ? orderedTransferIDs(for: capture) : []
        if handoffAdmissionCaptureIDs.contains(capture.id) {
            return captureOneCatalogStatus == nil ? "Wait for Export to finish preparing this photo."
                : "Wait for the Capture One catalog handoff to finish."
        }
        guard let transferReservations else { return loadingHistory && operationsError == nil ? nil : transferHistoryBlock }
        // Inspection restricts use of the split output as a photo, without
        // claiming its source or preventing a fresh, verified transfer plan.
        let unresolved = transferWorkflow.unresolvedIngestOutputs
        guard !transferReservations.isEmpty || !unresolved.isEmpty else { return nil }
        let file = PhotoLibrary.resolvedMemberURL(capture.primary.url)
        if unresolved.contains(CopyDestinations.captureID(for: file)) {
            return "Check the incomplete Ingest for \(capture.filename) before using this photo."
        }
        var reservations = transferReservations
        for id in ordered { reservations[id] = nil }
        return transferBlock(for: file, in: reservations)
    }

    private func transferBlock(for file: URL, in reservations: [UUID: TransferReservation]) -> String? {
        let id = CopyDestinations.captureID(for: file)
        return reservations.values.first { $0.captureIDs.contains(id) }?.message
    }

    private func transferPlanBlock(for job: FileJob) -> String? {
        let items = job.kind == .rename ? job.unfinishedRenameItems : job.items
        return newTransferPlanBlock(for: items.lazy.flatMap { [$0.source, $0.destination] }, excluding: job.id)
    }

    func copyPlanBlock(for preview: PhotoCopyPreview) -> String? {
        newTransferPlanBlock(for: preview.items.lazy.flatMap { [$0.source, $0.destination] }, excluding: preview.jobID)
    }

    func newTransferPlanBlock(for paths: some Sequence<URL>, excluding jobID: UUID? = nil, forAcceptedExport: Bool = false) -> String? {
        if reviewFileReplayID != nil { return "Wait for Undo or Redo to finish." }
        guard let transferReservations else {
            if historyTask == nil { refreshHistory() }
            return transferHistoryBlock
        }
        var reservations = transferReservations
        if let jobID { reservations[jobID] = nil }
        var pending = reservedMetadataPhotoIDs
        if let jobID, let inputs = metadataSaves.fileCommands.values.first(where: { $0.transferID == jobID }) {
            pending.subtract(inputs.selection.captureIDs)
        }
        let export = forAcceptedExport ? nil : exports.reservation
        // An Export registered behind this command cannot claim its source first.
        // Its destination stays exclusive even when both commands share inputs.
        let subsequent = export.flatMap { metadataSaves.fileCommands[ObjectIdentifier($0.selection)] }
        let orderedRead = jobID != nil && subsequent?.earlierTransferIDs.contains(jobID!) == true
        guard !reservations.isEmpty || !pending.isEmpty || export != nil else { return nil }
        let occupied = metadataTransferReservations(pending)
        for path in paths {
            if export?.conflicts(with: path, released: orderedRead) == true {
                return "Wait for Export to finish using \(path.lastPathComponent)."
            }
            if occupied.contains(CopyDestinations.captureID(for: path)) {
                return "Wait for the metadata save on \(path.lastPathComponent)."
            }
            if let message = transferBlock(for: path, in: reservations) {
                return "\(path.lastPathComponent). \(message)"
            }
        }
        return nil
    }

    /// The queue retains the original files even after a tab closes. A display ID
    /// can change when a sibling arrives, so reserve the same paths as the file worker.
    private func metadataTransferReservations(_ pending: Set<String>) -> Set<String> {
        guard !pending.isEmpty else { return [] }
        var parents: [URL: URL] = [:]
        var occupied = Set<String>()
        func reserve(_ image: PhotoFile) {
            let directory = image.url.deletingLastPathComponent()
            let resolved = parents[directory] ?? directory.resolvingSymlinksInPath()
            parents[directory] = resolved
            occupied.insert(CopyDestinations.captureID(for: image.url))
            occupied.insert(CopyDestinations.captureID(for: resolved.appending(path: image.url.lastPathComponent)))
        }
        var remaining = pending
        for edit in metadataSaves.acceptedEdits {
            for photo in edit.captures where remaining.remove(photo.id) != nil { reserve(photo.primary) }
        }
        for id in remaining {
            if let image = draftStore.autosaves[id]?.capture.primary ?? draftStore.draft(for: id)?.source { reserve(image) }
            else if let path = PhotoCapture.filenamePath(for: id) {
                occupied.insert(CopyDestinations.captureID(for: PhotoLibrary.resolvedMemberURL(URL(filePath: path))))
            } else {
                occupied.insert(PhotoLibrary.identifierComponent(id, caseSensitive: false))
            }
        }
        return occupied
    }

    private func start(
        job: FileJob, leases: [FolderLease], firstRun: Bool, renameOrigin: ReviewTab? = nil,
        acceptedAction: ReviewHistoryAction? = nil, inputs: PhotoFileSelection? = nil,
        onPrimaryDirectories: @escaping @MainActor ([URL]) -> Void = { _ in },
        onCompletion: @escaping @MainActor (FileJob) -> Void = { _ in }
    ) -> Task<Void, Never>? {
        guard let operations, transferTask == nil, reviewFileReplayID == nil else { return nil }
        // Ingest publishes its reviewable groups incrementally.
        let affected: [ReviewTab]
        if job.kind == .rename { affected = holdReviewForChanges(to: job.items, origin: renameOrigin) }
        else if job.isPhotoCopy { affected = holdReviewForChanges(at: job.items.map(\.destination)) }
        else { affected = [] }
        historyTask?.cancel()
        historyTask = nil
        transferWorkflow.reservations?[job.id] = TransferReservation(job: job)
        // An already-open Log should only discover this job after the journal accepts it.
        transferWorkflow.currentJob = firstRun ? nil : job
        let jobSummary = currentJobSummary ?? job.summary
        let logWorkflow = jobSummary.workflow
        transferWorkflow.stopRequested = false
        transferWorkflow.liveProgress = nil
        transferWorkflow.runningItems.removeAll()
        operationMessage = nil
        let isIngest = job.isIngest
        if isIngest, let previous = transferWorkflow.stoppedIngest {
            jobLeases.removeValue(forKey: previous.id)
            transferWorkflow.stoppedIngest = nil
        }
        // Only new jobs enter this worker. A reversal has its own journaled plan.
        let rename = job.kind == .rename
        let name = rename ? (job.items.map(\.group).max() == 0 ? "rename" : "photo renames")
            : (isIngest ? "Ingest" : "Copy Photos")
        let action = acceptedAction ?? beginReviewAction(name, leases: leases, targets: [], id: job.id)
        action.name = name
        let task = Task {
            var ingestSucceeded = false
            var copyHistory: ReviewHistoryEffect?
            defer {
                if !action.settled { reviewUndoHistory.finish(action, with: copyHistory) }
                withExtendedLifetime(leases) {}
            }
            defer {
                if isIngest { finishIngestGrid(jobID: job.id, succeeded: ingestSucceeded) }
                transferWorkflow.liveProgress = nil
                transferWorkflow.stopRequested = false
                transferWorkflow.runningItems.removeAll()
                resumeReview(affected)
                if let inputs { finishTransferInputs(inputs, refreshing: affected) }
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
                    if isIngest, !batch.releasedCaptureIDs.isEmpty || !batch.releasedImages.isEmpty {
                        self.transferWorkflow.reservations?[job.id]?.captureIDs.subtract(batch.releasedCaptureIDs)
                        let paths = Set(batch.releasedImages.map(\.path))
                        self.transferWorkflow.reservations?[job.id]?.ingestImages.subtract(paths)
                        if self.transferWorkflow.reservations?[job.id]?.captureIDs.isEmpty == true {
                            self.transferWorkflow.reservations?[job.id] = nil
                        }
                        let refreshedTabs = refreshReleasedIngestGridSlots(batch.releasedImages, jobID: job.id)
                        refreshReleasedIngestCaptures(paths, excluding: refreshedTabs)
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
                        self.recordJobLog(jobID: job.id, workflow: logWorkflow, step: "First files ready",
                                          message: "The first photo is ready to review.", affectedPath: folder.path)
                    }
                    if !batch.newlyVerifiedPrimaryDirectories.isEmpty {
                        onPrimaryDirectories(batch.newlyVerifiedPrimaryDirectories)
                    }
                }
            }
            var originalFiles: [URL: PhotoFile]?
            @MainActor func settleFileChanges(_ latest: FileJob) async {
                if latest.kind == .copy {
                    copyHistory = await verifiedCopyHistory(latest, for: action)
                    return
                }
                guard latest.items.contains(where: { $0.outcome == .verified }) else { return }
                if let originalFiles {
                    do {
                        try await registerFileHistory(latest, action: action, renameSources: originalFiles)
                    } catch {
                        recordJobLog(jobID: job.id, workflow: logWorkflow, severity: .warning,
                                     step: "Undo history unavailable", message: error.localizedDescription)
                    }
                }
                if !action.settled { reviewUndoHistory.finish(action, with: nil, historyBoundary: true) }
            }
            do {
                if firstRun {
                    try await operations.persist(job)
                    transferWorkflow.currentJob = job
                }
                recordJobLog(jobID: job.id, workflow: logWorkflow, step: "Start",
                             message: "Working on \(jobSummary.totalCount) file actions.",
                             affectedPath: jobSummary.primaryDirectory?.path)
                if rename {
                    do {
                        originalFiles = try await operations.fileHistorySources(for: job)
                    } catch {
                        recordJobLog(jobID: job.id, workflow: logWorkflow, severity: .warning,
                                     step: "Undo history unavailable", message: error.localizedDescription)
                    }
                }
                let (latest, destinations) = try await operations.runReportingProgress(jobID: job.id, stageBeforePublishing: job.isPhotoCopy || rename) { update in
                    mailbox.append(update)
                    continuation.yield(())
                }
                continuation.finish()
                await listener.value
                transferWorkflow.currentJob = latest
                ingestSucceeded = isIngest && latest.isComplete
                reconcileTransferReservation(for: latest)
                await settleFileChanges(latest)
                onCompletion(latest)
                let issue = latest.items.first { $0.error != nil }.flatMap { item in
                    let path = (item.destination.path as NSString).abbreviatingWithTildeInPath
                    return item.error.map { "\(path) · \($0)" }
                }
                let failure = [issue ?? "The operation failed.", latest.items.compactMap(\.stageCleanupIssue).first,
                               latest.resultCounts, latest.freshStartMessage]
                    .compactMap { $0 }.joined(separator: " ")
                operationMessage = latest.isComplete ? "Done." : failure
                let skippedEmbeddings = latest.items.filter { $0.status == .complete && $0.metadataIssue?.isSkipped == true }
                var embeddingSummary: String?
                if let first = skippedEmbeddings.first, let reason = first.metadataIssue?.reason {
                    let count = skippedEmbeddings.count
                    let summary = count == 1 ? "1 copy kept its original embedded metadata."
                        : "\(count) copies kept their original embedded metadata."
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
                if latest.ingestEnding != nil { await finishIngestReport(event, using: operations) }
            } catch {
                continuation.finish()
                await listener.value
                let latestJob = try? await operations.job(id: job.id)
                if let latest = latestJob {
                    transferWorkflow.currentJob = latest
                    await settleFileChanges(latest)
                }
                reconcileTransferReservation(for: latestJob ?? job,
                                              keepRenameReservation: latestJob != nil || !firstRun || currentJob?.id == job.id)
                let stopped = latestJob?.ingestEnding.map { $0 == .stopped } ?? (error is CancellationError)
                let reason = stopped ? "Stopped. Published files have been kept." : error.localizedDescription
                let restart = stopped && isIngest ? nil : job.freshStartMessage
                operationMessage = [reason, (latestJob ?? job).resultCounts, restart].compactMap { $0 }.joined(separator: " ")
                let latest = currentJobSummary.flatMap { $0.id == job.id ? $0 : nil } ?? jobSummary
                if latest.canContinueIngest(ending: latestJob?.ingestEnding) {
                    jobLeases[job.id] = leases
                    transferWorkflow.stoppedIngest = .transfer(latest, progress: liveTransferProgress, phase: .stopped)
                }
                let failure: FileOperationFailure?
                if case .journal = error as? FileOperationError { failure = .init(stage: .journal, error: error) }
                else { failure = nil }
                let event = showJobOutcome(.transfer(latest, progress: liveTransferProgress,
                                         phase: stopped ? .stopped : .failed, message: operationMessage),
                               context: .init(failure: failure))
                if latestJob?.ingestEnding != nil { await finishIngestReport(event, using: operations) }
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
            refreshReleasedIngestCaptures(previous.ingestImages)
        }
    }

    func reviewableIngestCaptures(_ captures: [PhotoCapture], in tab: ReviewTab) -> [PhotoCapture]? {
        guard let first = captures.first,
              let waiting = transferReservations?.values.filter({ !$0.ingestReviewDirectories.isEmpty }),
              !waiting.isEmpty else { return nil }

        // Resolve each listed parent once. Folder scans and confirmed destinations can spell
        // the same path differently, such as /private/tmp and /tmp.
        var resolvedDirectories: [URL: URL] = [:]
        func canonical(_ directory: URL) -> URL {
            if let known = resolvedDirectories[directory] { return known }
            let resolved = directory.resolvingSymlinksInPath()
            resolvedDirectories[directory] = resolved
            return resolved
        }
        if !tab.includesSubfolders {
            let directory = canonical(first.directory).path
            guard waiting.contains(where: { $0.ingestReviewDirectories.contains(directory) }) else { return nil }
        }
        var withheld: Set<String> = []
        let reviewable = captures.filter { capture in
            let directory = canonical(capture.directory)
            for file in capture.files where file.kind.isImage {
                let image = directory == capture.directory ? file.url : directory.appendingPathComponent(file.url.lastPathComponent)
                if waiting.contains(where: { $0.ingestImages.contains(image.path) }) {
                    withheld.insert(image.path)
                    return false
                }
            }
            return true
        }
        guard !withheld.isEmpty else { return nil }
        tab.withheldIngestImages.formUnion(withheld)
        return reviewable
    }

    private func refreshReleasedIngestCaptures(_ released: Set<String>, excluding refreshedTabs: Set<UUID> = []) {
        guard !released.isEmpty else { return }
        for tab in tabs where !tab.withheldIngestImages.isDisjoint(with: released) {
            tab.withheldIngestImages.subtract(released)
            // A scan may already have seen the file's final name before the whole group verified.
            if !refreshedTabs.contains(tab.id) { scan(tab) }
        }
    }

    func stopTransfer(id: UUID? = nil) {
        if let index = transferWorkflow.inlinePreparations.firstIndex(where: {
            id == $0.status.id || (id == nil && transferTask == nil)
        }) {
            transferWorkflow.inlinePreparations[index].status.phase = .stopping
            transferWorkflow.inlinePreparations[index].status.canStop = false
            transferWorkflow.inlinePreparations[index].task.cancel()
            return
        }
        if let id, id != currentJobSummary?.id { return }
        if copyDraft?.waitingForCopyMetadata == true { transferCommitTask?.cancel() }
        guard let transferTask, !transferStopRequested else { return }
        transferWorkflow.stopRequested = true
        if let currentJobSummary {
            recordJobLog(jobID: currentJobSummary.id, workflow: currentJobSummary.workflow,
                         step: "Stop requested", message: "Finished files will stay at their destinations.")
        }
        transferTask.cancel()
    }
}
