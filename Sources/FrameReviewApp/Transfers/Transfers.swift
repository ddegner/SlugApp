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

struct RenameTemplate: Codable, Equatable {
    var prefix: String
    var number: String

    func recipe(on date: Date, in timeZone: TimeZone, slug: String) throws -> RenameRecipe {
        guard (1...12).contains(number.count), number.allSatisfy({ $0.isASCII && $0.isNumber }),
              let start = Int(number) else { throw CopyPhotoPatternError.invalidSequence }
        let expanded = try CopyPhotoOptions(slug: slug).expandedPrefix(prefix, on: date, in: timeZone)
        return RenameRecipe(prefix: expanded, start: start, padding: number.count)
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
    // An accepted Ingest retains its draft after the setup window closes.
    var windowPresentationID: UUID? = UUID()
    var isStartingIngest: Bool { purpose == .ingest && windowPresentationID == nil }
    var source: FolderLease?
    var primary: FolderLease?
    var backup: FolderLease?
    var groups: [[URL]] = []
    let renameCaptures: [PhotoCapture]
    var inlineRenameStem: String?
    var renameWindow = ReviewWindow.contactSheet
    var prefix: String
    // Resolve date tokens once so a draft checked after midnight matches its displayed example.
    let namingDate = Date()
    let namingTimeZone = TimeZone.current
    var renameNumber = "0001"
    var renameSlug = ""
    var optionsExpanded = false
    var plan: FileJob?
    fileprivate var reviewedRenameRecipe: RenameRecipe?
    var error: String?
    var copyOptions = CopyPhotoOptions()
    var enteredCopyPath: String?
    let canCopyToSource: Bool
    private(set) var copyCaptures: [PhotoCapture]
    private let copyCapturePositions: [String: Int]
    var copyPreview: PhotoCopyPreview?
    var reviewedCopyCaptures: [PhotoCapture]?
    var reviewedCopyWritePolicy: MetadataWritePolicy?
    var copyTemplateGPSFields: Set<IPTCField> = []
    var copyTemplateLocationWarning: String?
    var waitingForCopyMetadata = false
    @ObservationIgnored var copyMetadataWait: Task<Void, Never>?
    var previewCaptionTemplateName: String?
    var previewCaptionTemplateHasChanges = false
    var committing = false
    var ingestOptions = IngestOptions()
    var ingestSources: [IngestSourceEntry] = []
    var ingestFolderChoices: [FolderLease] = []
    var ingestMountedVolumes: [IngestMountedVolume] = []
    /// A listed card the app can't read yet. One grant of /Volumes covers every card.
    var ingestCardsNeedAccess = false
    var ingestPreview: IngestPreview?
    var ingestSample: IngestSample?
    var ingestPreparationProgress: JobStatus.Count?
    var ingestNotice: String?
    var ingestStartFeedback: IngestStartFeedback?
    var ingestDestinationWarning: IngestStartFeedback?
    @ObservationIgnored var ingestDestinationCheck: Task<Void, Never>?
    var ingestGPSOverride: Bool?
    var ingestLocationOverrides = IngestLocationOverrides()
    var ingestLocationExamples = IngestLocationExamples()
    /// The numbers the current plan hands out, kept so the next ingest can continue from them.
    var ingestSequenceNumbers: IngestSequenceNumbers?
    /// The card whose insertion opened Ingest.
    var ingestTriggerCard: URL?
    /// Changes when a template load or undo replaces the metadata fields, so they redraw.
    var ingestTemplateRevision = 0
    var reverseGeocodesGPS: Bool {
        get { ingestGPSOverride ?? (ingestGPSAvailability == .available || !ingestLocationOverrides.requestedGPS.isEmpty) }
        set { ingestGPSOverride = newValue }
    }
    var ingestGPSResult: IngestPlaceResults?
    var ingestLocationSummary = IngestLocationSummary()
    @ObservationIgnored var ingestGPSLookup: Task<Void, Never>?
    @ObservationIgnored var ingestScans: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var ingestHistoryWork: [UUID: (route: IngestHistoryRoute, task: Task<Void, Never>)] = [:]
    @ObservationIgnored var ingestSourceWork: [UUID: (reads: IngestSourceReads, candidates: Set<String>, task: Task<Void, Never>)] = [:]
    private var previewRequest: UUID?
    @ObservationIgnored private var previewTask: Task<Void, Never>?

    var preparing: Bool { previewRequest != nil }
    var rename: Bool { purpose == .rename }
    var renameTemplate: RenameTemplate {
        get { RenameTemplate(prefix: prefix, number: renameNumber) }
        set {
            prefix = newValue.prefix
            renameNumber = newValue.number
            invalidatePlan()
        }
    }

    func renameRecipe() throws -> RenameRecipe {
        if let inlineRenameStem { return RenameRecipe(prefix: "", exactStem: inlineRenameStem) }
        return try renameTemplate.recipe(on: namingDate, in: namingTimeZone, slug: renameSlug)
    }

    var renameIssue: String? {
        do {
            let recipe = try renameRecipe()
            if let first = renameCaptures.first {
                _ = try recipe.filename(groupOffset: 0, extension: first.primary.url.pathExtension)
            }
            return nil
        } catch { return error.localizedDescription }
    }

    var renameExamples: [RenameFilenameExample] {
        guard let recipe = try? renameRecipe() else { return [] }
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
        guard let current = try? renameRecipe() else { return false }
        return current.prefix == recipe.prefix && current.start == recipe.start && current.padding == recipe.padding
            && current.exactStem == recipe.exactStem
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
            return !copyCaptures.isEmpty && copyDestinationRoot != nil && enteredCopyPath == nil
        }
        if purpose == .ingest, !ingestSources.isEmpty {
            let needsNewMetadata = !ingestOptions.incremental || (!checkingIngestHistory
                && incomingIngestSources.contains { !$0.captures.isEmpty }
                && !ingestSources.contains { $0.history?.problem != nil })
            return primary != nil
                && (ingestOptions.backupPath == nil || backup != nil)
                && (!needsNewMetadata || ingestOptions.metadata.validationError == nil)
                && ingestSources.allSatisfy { !$0.scanning && $0.problem == nil }
                && ingestSources.contains { !$0.captures.isEmpty }
        }
        return !groups.isEmpty && primary != nil
    }

    init(purpose: TransferPurpose, prefix: String, renameCaptures: [PhotoCapture] = [],
         copyCaptures: [PhotoCapture] = [], canCopyToSource: Bool = false) {
        self.purpose = purpose
        self.prefix = prefix
        self.renameCaptures = renameCaptures
        self.copyCaptures = copyCaptures
        self.canCopyToSource = canCopyToSource
        copyCapturePositions = Dictionary(copyCaptures.enumerated().map { ($0.element.id, $0.offset) },
                                          uniquingKeysWith: { first, _ in first })
    }

    func advanceCopyMetadataCapture(_ id: String, updating update: (PhotoCapture) -> PhotoCapture) {
        guard let index = copyCapturePositions[id] else { return }
        let capture = copyCaptures[index]
        let updated = update(capture)
        if updated != capture { copyCaptures[index] = updated }
    }

    func preparePreview(
        onFinish: @escaping @MainActor () -> Void = {},
        _ operation: @escaping @MainActor (UUID) async throws -> Void
    ) -> Task<Void, Never> {
        invalidatePlan()
        let request = UUID()
        previewRequest = request
        let task = Task {
            defer {
                if previewRequest == request {
                    previewTask = nil
                    previewRequest = nil
                    ingestPreparationProgress = nil
                }
                onFinish()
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
        ingestPreparationProgress = nil
        if !committing { waitingForCopyMetadata = false }
    }

    func invalidatePlan() {
        cancelPreview()
        cancelIngestDestinationCheck()
        plan = nil
        reviewedRenameRecipe = nil
        copyPreview = nil
        reviewedCopyCaptures = nil
        reviewedCopyWritePolicy = nil
        copyTemplateGPSFields = []
        copyTemplateLocationWarning = nil
        ingestPreview = nil
        ingestSample = nil
        ingestNotice = nil
        ingestStartFeedback = nil
        ingestLocationSummary = IngestLocationSummary()
        ingestSequenceNumbers = nil
        previewCaptionTemplateName = nil
        previewCaptionTemplateHasChanges = false
        error = nil
    }

    func cancelIngestScans() {
        for task in ingestScans.values { task.cancel() }
        ingestScans.removeAll()
        for work in ingestHistoryWork.values { work.task.cancel() }
        ingestHistoryWork.removeAll()
        for work in ingestSourceWork.values { work.task.cancel() }
        ingestSourceWork.removeAll()
        cancelIngestDestinationCheck()
        cancelIngestGPSLookup()
    }

    func cancelIngestDestinationCheck() {
        ingestDestinationCheck?.cancel()
        ingestDestinationCheck = nil
        ingestDestinationWarning = nil
    }

    func cancelIngestSourceWork(_ id: UUID) {
        ingestScans.removeValue(forKey: id)?.cancel()
        ingestHistoryWork.removeValue(forKey: id)?.task.cancel()
        ingestSourceWork.removeValue(forKey: id)?.task.cancel()
    }

    func cancelIngestGPSLookup() {
        ingestGPSLookup?.cancel()
        ingestGPSLookup = nil
    }
}

extension Workspace {
    var canBeginIngest: Bool {
        !isQuitting && !transferReconnectIsKey && dialog?.isStartingIngest != true && (dialog?.purpose == .ingest
            || dialog == nil && !runningTransfer && !hasReviewModal && !exports.isWorking && captureOneCatalogStatus == nil)
    }

    func beginIngest(card: URL? = nil) {
        guard canBeginIngest else { return }
        if let draft = dialog, draft.purpose == .ingest {
            if let window = transferWindow(for: draft) { window.makeKeyAndOrderFront(nil) }
            else { presentTransferWindow?(.ingest) }
            return
        }
        guard dialog == nil, !runningTransfer, !hasReviewModal, !exports.isWorking, captureOneCatalogStatus == nil else { return }
        let draft = TransferDraft(purpose: .ingest, prefix: saved.renamePrefix)
        var options = manualIngestDefaults
        draft.ingestLocationOverrides = IngestLocationOverrides.extract(from: &options.metadata)
        draft.ingestOptions = options
        draft.ingestTriggerCard = card
        restoreIngestDestinations(in: draft)
        transferWorkflow.draft = draft
        checkIngestDestinations(draft)
        refreshIngestMountedVolumes(draft)
    }

    func beginRename(in window: ReviewWindow? = nil) {
        guard !hasReviewModal, canRename, let tab = activeTab else { return }
        let draft = TransferDraft(purpose: .rename, prefix: saved.renamePrefix, renameCaptures: currentSelection)
        draft.source = tab.lease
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
                let draft = TransferDraft(purpose: .rename, prefix: saved.renamePrefix, renameCaptures: [current])
                draft.inlineRenameStem = stem
                draft.source = tab.lease
                transferWorkflow.draft = draft
                await previewTransfer(draft)?.value
                if draft.error == nil { await commitTransfer(draft)?.value }
                if dialog === draft {
                    let reason = draft.error ?? "The filename changed while Frame Review was preparing the rename."
                    cancelTransferDraft(draft)
                    throw HandoffAdmissionError(reason: reason)
                }
            } catch {
                showJobOutcome(JobStatus(id: UUID(), workflow: .rename, phase: .failed,
                                         destination: capture.primary.url.path, message: error.localizedDescription))
            }
        }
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
            }
            prepareIngestSources(draft)
            refreshIngestGPSLocations(draft)
        }
    }

    @discardableResult
    func previewTransfer(
        _ draft: TransferDraft, copyCollisionOverride: CopyPhotoCollision? = nil, copyWhenReady: Bool = false
    ) -> Task<Void, Never>? {
        guard !hasTransferPicker(for: draft) else { return nil }
        guard let operations else {
            draft.error = operationsError ?? "The transfer journal is unavailable."
            return nil
        }
        guard draft.qualifies else { return nil }
        if draft.purpose == .copyPhotos {
            return previewCopyPhotos(draft, operations: operations, collisionOverride: copyCollisionOverride,
                                     copyWhenReady: copyWhenReady)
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
                  draft.matchesRenameRecipe(recipe) else { return }
            draft.reviewedRenameRecipe = recipe
            draft.plan = result
        }
    }

    @discardableResult
    func commitTransfer(_ draft: TransferDraft, activatingIngestIfUnchanged revision: UUID? = nil) -> Task<Void, Never>? {
        guard let operations, !isQuitting, !runningTransfer, !exports.isWorking, !draft.committing, !hasTransferPicker(for: draft),
              transferCommitTask == nil, captureOneCatalogStatus == nil else { return nil }
        if draft.purpose == .copyPhotos { return commitCopyPhotos(draft, operations: operations) }
        guard metadataPending.isEmpty else {
            draft.error = "Wait for the current metadata saves to finish, then start the transfer."
            return nil
        }
        if draft.purpose == .ingest, draft.ingestPreview != nil {
            return commitIngest(draft, operations: operations, activationRevision: revision ?? ingestTabActivationRevision)
        }
        if draft.rename { return commitRename(draft, operations: operations) }
        guard let job = draft.plan else { return nil }
        return startConfirmedTransfer(draft, job: job)
    }

    private func commitRename(_ draft: TransferDraft, operations: FileOperations) -> Task<Void, Never>? {
        guard dialog === draft, !draft.preparing, let recipe = draft.reviewedRenameRecipe,
              draft.matchesRenameRecipe(recipe), let job = draft.plan, let source = draft.source else { return nil }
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
        let leases = [draft.source, draft.primary, draft.backup].compactMap { $0 } + draft.ingestSources.map(\.lease)
        if draft.rename { jobLeases[job.id] = leases }
        if draft.rename, draft.inlineRenameStem == nil {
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
        for entries in groups {
            guard let item = entries.first, entries.allSatisfy({ $0.status == .complete }) else { continue }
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

    func refreshHistory() {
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
        guard !transferReservations.isEmpty else { return nil }
        for path in paths {
            if let message = transferBlock(for: path, in: transferReservations) {
                return "\(path.lastPathComponent). \(message)"
            }
        }
        return nil
    }

    func canWriteMetadata(for capture: PhotoCapture, in tab: ReviewTab, recoveringImageOnlyWrite: Bool = false) -> Bool {
        tab.canReviewPhotos && tab.canWrite && !capture.hasAmbiguousCompanions
            && !reviewHistoryBlocksWrites(to: capture.id)
            && !metadataRecoveryTabIDs.contains(tab.id)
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
        let history = job.kind == .rename && job.items.allSatisfy { $0.status == .pending }
            ? beginReviewAction(job.items.map(\.group).max() == 0 ? "rename" : "photo renames", leases: leases,
                                targets: reviewFileTargets(job.items))
            : nil
        let task = Task {
            var ingestSucceeded = false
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
                var reportedErrors: [UUID: String] = [:]
                for await _ in updates {
                    let batch = mailbox.take()
                    guard let progress = batch.progress else { continue }
                    if let initial = batch.initialWaitingCaptureIDs {
                        self.transferWorkflow.reservations?[job.id] = TransferReservation(
                            captureIDs: initial, kind: .copy, holdsIngestReview: isIngest
                        )
                    }
                    if !batch.releasedCaptureIDs.isEmpty {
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
                            guard let error = item.error, reportedErrors[item.id] != error else { continue }
                            reportedErrors[item.id] = error
                            self.recordJobLog(jobID: job.id, workflow: logWorkflow, severity: .error,
                                              step: "File verification", message: error, affectedPath: item.destination.path)
                        }
                    }
                    self.transferWorkflow.liveProgress = progress
                    if !deliveredFirstPrimary, let folder = batch.firstVerifiedPrimaryDirectory {
                        deliveredFirstPrimary = true
                        self.recordJobLog(jobID: job.id, workflow: logWorkflow, step: "First files verified",
                                          message: "Verified the first primary capture.", affectedPath: folder.path)
                        onFirstPrimary(folder)
                    }
                    if !batch.newlyVerifiedPrimaryDirectories.isEmpty {
                        onPrimaryDirectories(batch.newlyVerifiedPrimaryDirectories)
                    }
                }
            }
            do {
                if firstRun {
                    try await operations.persist(job)
                    transferWorkflow.currentJob = job
                }
                recordJobLog(jobID: job.id, workflow: logWorkflow, step: "Start",
                             message: "Working on \(jobSummary.totalCount) file actions.",
                             affectedPath: jobSummary.primaryDirectory?.path)
                var originalFiles: [URL: PhotoFile]?
                if history != nil {
                    do {
                        originalFiles = try await operations.fileHistorySources(for: job)
                    } catch {
                        recordJobLog(jobID: job.id, workflow: logWorkflow, severity: .warning,
                                     step: "Undo history unavailable", message: error.localizedDescription)
                    }
                }
                let (latest, destinations) = try await operations.runReportingProgress(jobID: job.id, stopOnCopyFailure: true) { update in
                    mailbox.append(update)
                    continuation.yield(())
                }
                continuation.finish()
                await listener.value
                transferWorkflow.currentJob = latest
                ingestSucceeded = isIngest && latest.isComplete
                reconcileTransferReservation(for: latest)
                if job.kind == .rename {
                    updateMarksAfterRename(latest, tabs: renameTabs, selectionTab: renameSelectionTab)
                    if let history, latest.isComplete {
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
                    item.error.map { "\(item.role.rawValue.capitalized) · \(item.destination.lastPathComponent). \($0)" }
                }
                let failure = [issue ?? "Some files could not be verified.", latest.resultCounts, latest.freshStartMessage]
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
                showJobOutcome(.transfer(currentJobSummary ?? latest.summary, progress: liveTransferProgress,
                                         phase: latest.isComplete ? .done : .failed,
                                         message: latest.isComplete ? embeddingSummary : failure))
            } catch {
                continuation.finish()
                await listener.value
                let latestJob = try? await operations.job(id: job.id)
                if let latest = latestJob {
                    transferWorkflow.currentJob = latest
                    if job.kind == .rename {
                        updateMarksAfterRename(latest, tabs: renameTabs, selectionTab: renameSelectionTab)
                    }
                }
                reconcileTransferReservation(for: latestJob ?? job,
                                              keepRenameReservation: latestJob != nil || !firstRun || currentJob?.id == job.id)
                let stopped = error is CancellationError
                let reason = stopped ? "Stopped. Verified files have been kept." : error.localizedDescription
                operationMessage = [reason, (latestJob ?? job).resultCounts, job.freshStartMessage].compactMap { $0 }.joined(separator: " ")
                let latest = currentJobSummary.flatMap { $0.id == job.id ? $0 : nil } ?? jobSummary
                showJobOutcome(.transfer(latest, progress: liveTransferProgress,
                                         phase: stopped ? .stopped : .failed,
                                         message: operationMessage))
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
        dialog?.copyMetadataWait?.cancel()
        guard let transferTask, !transferStopRequested else { return }
        transferWorkflow.stopRequested = true
        if let currentJobSummary {
            recordJobLog(jobID: currentJobSummary.id, workflow: JobLogWorkflow(currentJobSummary),
                         step: "Stop requested", message: "Verified files will stay at their destinations.")
        }
        transferTask.cancel()
    }
}
