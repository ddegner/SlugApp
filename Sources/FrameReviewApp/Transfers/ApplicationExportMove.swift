import Foundation
import FrameReviewCore

extension Workspace {
    /// Keep the editor's input list in review order even if naming groups the
    /// captures by client. Move all companions of matching photos as one job.
    func moveForApplication(_ draft: ExportDraft, item: ExportDestination,
                            originals: [PhotoFile]) async throws -> ([URL], FolderLease) {
        guard let move = item.applicationMove, let folder = draft.destinationFolder,
              let root = draft.destinationSnapshot, root.url.path == move.folder?.path,
              draft.subfolderPattern == move.subfolderPattern else {
            throw HandoffAdmissionError(reason: "Choose the folder again in Edit Destination.")
        }
        guard let operations, let tab = activeTab, tab.lease === draft.source,
              tab.canWrite, tab.canReviewPhotos, !tab.isLoading, let identity = tab.scanRootIdentity else {
            throw HandoffAdmissionError(reason: "Move and Open needs a writable APFS source folder.")
        }
        let files = item.files ?? .primaryOriginal
        let selection = draft.captures
        guard selection.allSatisfy({ !files.files(for: $0).isEmpty }) else {
            throw HandoffAdmissionError(reason: "Every selected photo must match the destination.")
        }
        let matches = selection
        let naming = draft.exportNaming(for: item)
        func checkSelection() throws {
            try Task.checkCancellation()
            guard exports.draft === draft, draft.destinations.selected == item,
                  draft.destinationFolder === folder, draft.exportNaming() == naming,
                  tab === activeTab, tab.lease === draft.source, tab.scanRootIdentity == identity,
                  tab.canReviewPhotos, tab.canWrite, !tab.isLoading, draft.captures == selection,
                  selection.allSatisfy({ tab.byID[$0.id] == $0 }), canStartExport, exports.canPerformJobAction,
                  dropTransferTask == nil, reviewUndoTask == nil, handoffAdmissionCaptureIDs.isEmpty else {
                throw HandoffAdmissionError(reason: "The selection or folder changed. Reopen Export to move photos.")
            }
        }
        try checkSelection()
        let groups = try await naming.groups(matches)
        try checkSelection()
        let privateDirectory = URL(filePath: PhotoLibrary.canonicalPath(for: exports.store.jobsRoot.deletingLastPathComponent()),
                                   directoryHint: .isDirectory)
        var outputs: [IngestDirectorySnapshot] = []
        for group in groups {
            let output = try await ExportSubfolder.prepare(group.destination, in: root, excluding: privateDirectory)
            outputs.append(output)
        }
        let targets = zip(outputs, groups).map { (folder: $0.url, captures: $1.captures) }
        let plan = try await operations.previewPhotoMove(targets, under: draft.source.url, expectedRoot: identity)
        try checkSelection()
        if let reason = newTransferPlanBlock(for: plan.items.lazy.flatMap({ [$0.source, $0.destination] })) {
            throw HandoffAdmissionError(reason: reason)
        }
        let opening = try await Self.applicationPaths(for: originals, plan: plan, folder: folder, root: root, outputs: outputs)
        try checkSelection()
        _ = try item.applicationURL()
        try admitHandoff(matches)
        defer {
            releaseHandoffAdmission()
            exports.applicationMoveTask = nil
            dropJobStatus = nil
        }
        // Quit waits for the same task. Once copies start, closing the UI
        // cannot interrupt source retirement or launch an incomplete batch.
        let task = Task {
            try await performApplicationMove(plan, opening: Set(opening), operations: operations, source: draft.source, folder: folder)
            return opening
        }
        exports.applicationMoveTask = task
        return (try await task.value, folder)
    }

    @concurrent private static func applicationPaths(
        for originals: [PhotoFile], plan: FileJob, folder: FolderLease, root: IngestDirectorySnapshot,
        outputs: [IngestDirectorySnapshot]
    ) async throws -> [URL] {
        guard IngestDirectorySnapshot(folder.url) == root,
              outputs.allSatisfy({ IngestDirectorySnapshot($0.url) == $0 }) else {
            throw HandoffAdmissionError(reason: "The destination folder changed. Choose it again in Edit Destination.")
        }
        let paths = Dictionary(uniqueKeysWithValues: plan.items.map { ($0.source.path, $0.destination) })
        var parents: [URL: URL] = [:]
        return try originals.map { file in
            try Task.checkCancellation()
            let directory = file.url.deletingLastPathComponent()
            let parent = parents[directory] ?? directory.resolvingSymlinksInPath()
            parents[directory] = parent
            let source = parent.appendingPathComponent(file.url.lastPathComponent, isDirectory: false)
            guard let destination = paths[source.path] else { throw FileOperationError.changed(file.url) }
            return destination
        }
    }

    private func performApplicationMove(_ plan: FileJob, opening: Set<URL>, operations: FileOperations,
                                        source: FolderLease, folder: FolderLease) async throws {
        let id = plan.id
        let history = beginReviewAction("photo move", leases: [source, folder], targets: reviewFileTargets(plan.items))
        defer {
            reviewUndoHistory.finish(history, with: nil)
            let touched = Set(plan.items.flatMap { [$0.source.deletingLastPathComponent(), $0.destination.deletingLastPathComponent()] })
            refreshMovedPhotoFolders(touched)
        }
        dropJobStatus = JobStatus(id: id, workflow: .application, phase: .running,
                                  progress: .init(completed: 0, total: plan.items.count),
                                  destination: folder.url.path, titleOverride: "Moving Photos")
        try await operations.persist(plan)
        let copy: FileJob
        do {
            copy = try await runPhotoTransfer(plan, operations: operations, statusID: id, history: history,
                                              stageBeforePublishing: true)
            guard copy.isComplete else {
                throw HandoffAdmissionError(reason: copy.items.first { $0.status == .failed }?.error ?? "The copy could not be verified.")
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw HandoffAdmissionError(reason: "Originals stayed in place. Check the copies in \(folder.url.path). \(error.localizedDescription)")
        }
        try await finishPhotoMove(copy, operations: operations, history: history, statusID: id, opening: opening)
        recordJobLog(jobID: id, workflow: .application, step: "Move and Open",
                     message: "\(copy.completedCount) files moved and verified.", affectedPath: folder.url.path)
    }

    /// Drag, Duplicate and Move and Open share progress reporting and verified-only history.
    func runPhotoTransfer(_ plan: FileJob, operations: FileOperations, statusID: UUID, history: ReviewHistoryAction,
                          stageBeforePublishing: Bool = false) async throws -> FileJob {
        do {
            let copy = try await operations.runReportingProgress(jobID: plan.id, stageBeforePublishing: stageBeforePublishing) { [weak self] result in
                Task { @MainActor [weak self] in
                    guard self?.dropJobStatus?.id == statusID else { return }
                    self?.dropJobStatus?.progress = .init(completed: result.completedCount, total: result.totalCount)
                }
            }.job
            if !copy.isComplete { retainVerifiedCopies(copy, history: history) }
            return copy
        } catch {
            if let saved = try? await operations.job(id: plan.id) { retainVerifiedCopies(saved, history: history) }
            throw error
        }
    }

    func retainVerifiedCopies(_ job: FileJob, history: ReviewHistoryAction) {
        let reversible = job.items.filter(\.canUndoCopy)
        guard !reversible.isEmpty else { return }
        history.targets = Set(reversible.flatMap { item in
            ([item.destination] + (item.trashLocation == nil ? [] : [item.source])).map { CopyDestinations.captureID(for: $0) }
        })
        if !job.isComplete || reversible.contains(where: { $0.trashLocation != nil }) { history.name = "Verified Changes" }
        reviewUndoHistory.finish(history, with: .copies(job.id))
    }

    func finishPhotoMove(_ copy: FileJob, operations: FileOperations, history: ReviewHistoryAction,
                         statusID: UUID, groups: Set<Int>? = nil, opening: Set<URL> = []) async throws {
        do {
            let receipt = try await operations.fileHistoryReceipt(for: copy, groups: groups, opening: opening)
            let log = jobLog
            try await operations.trashVerifiedCopySources(copy, groups: groups) { member in
                log.record(.init(jobID: statusID, workflow: .application, severity: .info, step: "Verified move source retired",
                                 message: member.source.path, affectedPath: member.trashLocation?.path ?? member.source.path))
            }
            // Replaying a replacement uses the locations journal, so preserve
            // the changed local marks alongside the displaced file receipts.
            let replacing = copy.items.contains(where: \.restoredByLocation)
            let before = replacing ? history.targets.map { ($0, marksStore.entry(for: $0).localMark) } : []
            updateMarksAfterRename(copy, tabs: tabs, selectionTab: nil, movedGroups: receipt.relocatedCaptureGroups)
            for (id, old) in before {
                let new = marksStore.entry(for: id).localMark
                if old != new { history.locationMarks[id] = (old, new) }
            }
            reviewUndoHistory.finish(history, with: replacing ? .copies(copy.id) : .files(ReviewFileHistory(receipt)))
        } catch {
            if let saved = try? await operations.job(id: copy.id) { retainVerifiedCopies(saved, history: history) }
            throw error
        }
    }
}
