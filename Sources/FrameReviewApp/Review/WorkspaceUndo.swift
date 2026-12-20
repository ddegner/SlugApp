import AppKit
import FrameReviewCore

struct MetadataEditorIdentity: Equatable {
    let window: ReviewWindow
    let captureID: String
    let field: ReviewFieldIdentity
    let responder: ObjectIdentifier
}

extension Workspace {
    private func metadataHistoryEditor(in window: NSWindow) -> (MetadataEditorIdentity, NSTextView)? {
        guard permitsReviewCommands(in: window), selectionMetadataScope == nil, let capture = focusedCapture,
              let role = windowRouter.role(of: window), let editor = window.firstResponder as? NSTextView,
              case .metadata(let field) = focusCoordinator(for: role).actualTarget(in: window) else { return nil }
        return (MetadataEditorIdentity(window: role, captureID: capture.id, field: field,
                                       responder: ObjectIdentifier(editor)), editor)
    }

    func checkpointInspectorUndo(captureID: String, value: XMPMetadata) {
        submittedInspectorMetadata[captureID] = value
        invalidateNativeMetadataRedo(for: [captureID])
        guard let window = NSApp?.keyWindow, let (identity, editor) = metadataHistoryEditor(in: window),
              identity.captureID == captureID else { return }
        editor.breakUndoCoalescing()
    }

    private func invalidateNativeMetadataRedo(for captureIDs: Set<String>) {
        nativeMetadataRedo = nativeMetadataRedo.filter { !captureIDs.contains($0.value.captureID) }
    }

    func usesWorkspaceHistory(_ direction: ReviewHistoryDirection, in window: NSWindow) -> Bool {
        guard permitsReviewCommands(in: window) else { return false }
        guard window.firstResponder is NSText else { return true }
        guard let (identity, editor) = metadataHistoryEditor(in: window), !editor.hasMarkedText() else { return false }
        let draft = draftStore.session(for: identity.captureID).draft
        if let draft, draft.isDirty,
           draft.value != submittedInspectorMetadata[identity.captureID] || draft.invalidKeywordInput != nil { return false }
        return direction != .redo || nativeMetadataRedo[identity.window] != identity || editor.undoManager?.canRedo != true
    }

    /// Unsubmitted text changes belong to AppKit. A published save uses its verified file receipt.
    func handleReviewHistoryShortcut(_ direction: ReviewHistoryDirection, in window: NSWindow) -> Bool {
        if usesWorkspaceHistory(direction, in: window) {
            runReviewHistory(direction)
            return true
        }
        guard let (identity, editor) = metadataHistoryEditor(in: window), !editor.hasMarkedText(),
              let native = editor.undoManager else { return false }
        if direction == .undo, native.canUndo {
            native.undo()
            nativeMetadataRedo[identity.window] = identity
        } else if direction == .redo, native.canRedo {
            native.redo()
            if !native.canRedo { nativeMetadataRedo[identity.window] = nil }
        } else { NSSound.beep() }
        return true
    }

    func reviewHistoryBlocksWrites(to id: String) -> Bool {
        guard let action = reviewUndoHistory.replaying, action.settled else { return false }
        if action.targets.contains(id) { return true }
        guard case .folders(let changes) = action.effect else { return false }
        return changes.flatMap(\.affectedFolders).contains { PhotoLibrary.captureID(id, isWithin: $0) }
    }

    func beginReviewAction(
        _ name: String, leases: [FolderLease], targets: Set<String>, recorder: MetadataChangeRecorder? = nil
    ) -> ReviewHistoryAction {
        let action = ReviewHistoryAction(name: name, leases: leases, targets: targets,
                                         recorder: recorder ?? MetadataChangeRecorder(budget: reviewUndoHistory.budget))
        reviewUndoHistory.begin(action)
        return action
    }

    func finishMetadataReviewAction(_ action: ReviewHistoryAction, succeeded: Bool) {
        guard !action.settled else { return }
        if action.recorder.capacityExceeded && action.recorder.changes.isEmpty {
            reviewUndoHistory.finish(action, with: nil, historyBoundary: true)
            return
        }
        // Failed commands still own their verified publication receipts. Only an
        // explicit Undo may consume them. Unverified or later changes fail validation.
        let changes = action.recorder.takeChanges()
        let labels = action.previousLabels.compactMap { id, prior -> ReviewLocalLabelChange? in
            let current = marksStore.entry(for: id).localMark?.label ?? .none
            return prior == current ? nil : ReviewLocalLabelChange(id: id, before: prior, after: current)
        }
        if !succeeded {
            // An unreadable, untouched capture must not prevent undoing verified writes.
            let written = Set(changes.map(\.url))
            let changedLabels = Set(labels.map(\.id))
            action.metadataCaptures = action.metadataCaptures.filter { capture in
                written.contains(capture.sidecar) || changedLabels.contains(capture.id)
                    || capture.files.contains { written.contains($0.url) }
            }
            action.targets = Set(action.metadataCaptures.map(\.id)).union(changedLabels)
        }
        reviewUndoHistory.finish(action, with: !changes.isEmpty || (succeeded && !labels.isEmpty)
            ? .metadata(files: changes, labels: labels) : nil)
    }

    func beginMetadataReviewAction(_ name: String, captures: [PhotoCapture], lease: FolderLease) -> ReviewHistoryAction {
        let action = beginReviewAction(name, leases: [lease], targets: Set(captures.map(\.id)))
        prepareMetadataReviewAction(action, captures: captures)
        return action
    }

    func prepareMetadataReviewAction(_ action: ReviewHistoryAction, captures: [PhotoCapture]) {
        action.metadataCaptures = captures
        reviewUndoHistory.reserveMetadataScope(for: action)
        action.previousLabels = Dictionary(captures.map { ($0.id, marksStore.entry(for: $0.id).localMark?.label ?? .none) },
                                           uniquingKeysWith: { first, _ in first })
    }

    func reviewFileTargets(_ items: [FileJobItem]) -> Set<String> {
        var folders: [URL: Bool] = [:]
        return Set(items.flatMap { [$0.source, $0.destination] }.map { item in
            let folder = item.deletingLastPathComponent()
            let caseSensitive = folders[folder] ?? PhotoLibrary.caseSensitiveNames(at: folder)
            folders[folder] = caseSensitive
            return PhotoLibrary.captureID(for: item, caseSensitive: caseSensitive)
        })
    }

    func registerFileHistory(_ job: FileJob, action: ReviewHistoryAction, renameSources: [URL: PhotoFile]) async throws {
        guard let operations else { throw FileOperationError.invalidRecipe }
        let receipt = try await operations.fileHistoryReceipt(for: job, renameSources: renameSources)
        reviewUndoHistory.finish(action, with: receipt.members.isEmpty ? nil : .files(ReviewFileHistory(receipt)))
    }

    @discardableResult
    func postReviewStatus(_ message: String, duration: Duration? = nil) -> UUID {
        reviewStatusMessage.post(message, duration: duration)
    }

    func runReviewHistory(_ direction: ReviewHistoryDirection) {
        guard reviewUndoTask == nil, !isQuitting, !hasReviewModal else { NSSound.beep(); return }
        if direction == .undo {
            finishMetadataAutosavesLeavingFocus()
            if let id = focusedCapture?.id { finishMetadataAutosave(for: id) }
        }
        guard let action = reviewUndoHistory.next(direction) else {
            reviewStatusMessage.dismiss(reviewHistoryStatusID)
            NSSound.beep()
            return
        }
        if !action.targets.isDisjoint(with: trashingPhotoIDs.union(pendingTrashCaptureIDs)) {
            NSSound.beep()
            reviewHistoryStatusID = postReviewStatus("Wait for Move to Trash to finish.")
            return
        }
        let generation = reviewUndoHistory.generation
        reviewUndoHistory.replaying = action
        reviewUndoTask = Task { [weak self] in
            guard let self else { return }
            defer {
                reviewUndoHistory.replaying = nil
                reviewUndoTask = nil
                withExtendedLifetime(action.leases) {}
            }
            guard await action.result(), let effect = action.effect else {
                reviewStatusMessage.dismiss(reviewHistoryStatusID)
                NSSound.beep()
                return
            }
            if let problem = reviewHistoryAdmissionProblem(effect, direction: direction, targets: action.targets) {
                NSSound.beep()
                reviewHistoryStatusID = postReviewStatus(problem)
                return
            }
            let job = UUID()
            defer {
                reviewUndoProgress = nil
                stopMetadataJobProgress(job)
            }
            do {
                reviewUndoProgress = JobStatus(id: job, workflow: .application, phase: .running, titleOverride: direction.name)
                startMetadataJobProgress(job)
                recordJobLog(jobID: job, workflow: .application, step: direction.name, message: action.name)
                try await applyReviewHistory(effect, action: action, direction: direction, jobID: job)
                refreshReviewHistoryViews(action.targets)
                // A verified workspace replay replaces the baseline that the draft redo expected.
                invalidateNativeMetadataRedo(for: action.targets)
                reviewUndoHistory.complete(action, direction: direction, started: generation)
                let message = "\(direction.completed) \(action.name)"
                reviewHistoryStatusID = postReviewStatus(message)
                let result = reviewUndoProgress?.progress.map { "\(action.name) · \($0.completed) of \($0.total) file changes verified" }
                let event = recordJobLog(jobID: job, workflow: .application, step: direction.completed, message: result ?? action.name)
                if case .folders = effect, let operations { await finishFolderJob(event, using: operations) }
            } catch {
                let commandName = action.name
                let folderJob = (error as? FolderReplayFailure)?.job
                let metadata = error as? MetadataReplayFailure
                let files = error as? FileHistoryReplayFailure
                let locations = error as? LocationReplayFailure
                let stopped = error is CancellationError || folderJob?.stopped == true || metadata?.stopped == true
                    || files?.stopped == true || locations?.stopped == true
                let targets = action.targets
                let verified: ReviewHistoryEffect?
                if let metadata, !metadata.verified.isEmpty {
                    let paths = Set(metadata.verified.map(\.url))
                    action.metadataCaptures.removeAll { capture in
                        !paths.contains(capture.sidecar) && !capture.files.contains { paths.contains($0.url) }
                    }
                    action.targets = Set(action.metadataCaptures.map(\.id))
                    verified = .metadata(files: metadata.verified, labels: [])
                } else if let receipt = files?.verifiedRenames {
                    verified = .files(ReviewFileHistory(receipt))
                } else if let changes = locations?.verified ?? files?.verifiedLocations, !changes.isEmpty {
                    action.locationMarks.removeAll()
                    verified = .locations(changes)
                } else if let folderJob, !folderJob.receipts.isEmpty {
                    verified = .folders(folderJob.receipts)
                } else {
                    verified = nil
                }
                if let verified {
                    // The next command is the opposite of this replay, even when
                    // only part of an Undo reached disk. Preserve acceptance order.
                    action.name = "Verified Changes"
                    action.effect = verified
                    reviewUndoHistory.complete(action, direction: direction, started: generation)
                } else if !stopped || files?.files.contains(where: { $0.outcome != .unchanged }) == true
                            || folderJob?.items.contains(where: { $0.outcome == .uncertain }) == true {
                    reviewUndoHistory.discardFailedReplay(action)
                }
                invalidateNativeMetadataRedo(for: targets)
                reviewStatusMessage.dismiss(reviewHistoryStatusID)
                let message = folderJob?.failureSummary ?? (stopped ? "Stopped \(direction.rawValue). Check verified changes in Log."
                    : "Couldn’t \(direction.rawValue) \(commandName). \(error.localizedDescription)")
                let event = showJobOutcome(JobStatus(id: job, workflow: .application, phase: stopped ? .stopped : .failed,
                                         message: message, titleOverride: direction.name),
                               context: .init(action: direction.name), logStep: stopped ? "Stopped" : "\(direction.name) failed")
                if let folderJob, let operations { await finishFolderJob(event, using: operations, submitted: folderJob) }
                if case .metadata = effect { try? await reloadHistoryMetadata(targets) }
                refreshReviewHistoryViews(targets)
                await jobLog.flush()
            }
        }
    }

    private func reviewHistoryAdmissionProblem(
        _ effect: ReviewHistoryEffect, direction: ReviewHistoryDirection, targets: Set<String>
    ) -> String? {
        for id in targets where metadataSaves.hasAdmission(for: id) || marksStore.entry(for: id).isPending
            || draftStore.session(for: id).draft?.isDirty == true || editorialPastes[id] != nil {
            return "A photo has a newer edit or an ongoing write."
        }
        let reservedTrash = trashingPhotoIDs.union(pendingTrashCaptureIDs)
        if !targets.isDisjoint(with: reservedTrash) {
            return "Wait for Move to Trash to finish."
        }
        for capture in tabs.lazy.flatMap(\.captures) where targets.contains(capture.id) {
            if let reason = transferBlock(for: capture) { return reason }
        }
        switch effect {
        case .files, .locations, .copies:
            return canAcceptFolderTransfer && transferCommitTask == nil ? nil : "Wait for the current file operation to finish."
        case .folders(let changes):
            guard canAcceptFolderTransfer && transferCommitTask == nil else {
                return "Wait for the current file operation to finish."
            }
            return folderMutationBlock(for: changes.compactMap { receipt in
                switch receipt {
                case .location(let location): location.trash == nil ? location.original : nil
                case .relocation(let plan): plan.destination
                }
            })
        default:
            return nil
        }
    }

    private func applyReviewHistory(_ effect: ReviewHistoryEffect, action: ReviewHistoryAction,
                                    direction: ReviewHistoryDirection, jobID: UUID) async throws {
        switch effect {
        case let .metadata(files, labels):
            try validateHistoryLabels(labels, direction: direction)
            try await replayMetadataHistory(files, action: action, direction: direction, jobID: jobID)
            do {
                if !labels.isEmpty {
                    try Task.checkCancellation()
                    try await replayHistoryLabels(labels, direction: direction, jobID: jobID)
                }
            } catch {
                guard case .metadata(let verified, _) = action.effect else { throw error }
                throw MetadataReplayFailure(verified: verified, stopped: error is CancellationError, reason: error.localizedDescription)
            }
        case .arrangement(let change):
            try await replayHistoryArrangement(change, direction: direction)
            change.surveyRows?.apply(direction)
        case .surveyRows(let change):
            change.apply(direction)
        case .copies, .locations:
            guard let operations else { throw FileOperationError.invalidRecipe }
            reviewFileReplayID = jobID
            defer {
                reviewFileReplayID = nil
                for tab in tabs where action.leases.contains(where: { $0.url == tab.lease.url }) { scan(tab) }
            }
            let locations: [FileLocationReceipt]
            if case .copies(let id) = effect { locations = try await operations.copyLocations(for: id) }
            else if case .locations(let current) = effect { locations = current }
            else { throw FileOperationError.invalidRecipe }
            var marks: [String: LocalMark?] = [:]
            for (id, change) in action.locationMarks {
                let expected = direction == .undo ? change.after : change.before
                guard marksStore.entry(for: id).localMark == expected else { throw XMPStoreError.conflict }
                marks.updateValue(direction == .undo ? change.before : change.after, forKey: id)
            }
            let log = jobLog
            let result = try await operations.reverseLocations(locations) { receipt in
                log.record(.init(jobID: jobID, workflow: .application, step: direction.name,
                                 message: receipt.original.path, affectedPath: (receipt.trash ?? receipt.original).path))
            }
            action.effect = .locations(result)
            if !marks.isEmpty {
                do {
                    try Task.checkCancellation()
                    try await saveReversedMarks(marks, jobID: jobID)
                } catch {
                    throw LocationReplayFailure(verified: result, stopped: error is CancellationError, reason: error.localizedDescription)
                }
            }
        case .files(let change):
            try await replayHistoryFiles(change, direction: direction, jobID: jobID)
        case .folders(let receipts):
            guard let operations else { throw FileOperationError.invalidRecipe }
            reviewFileReplayID = jobID
            defer { reviewFileReplayID = nil }
            let requests = receipts.reversed().map(FolderRequest.reverse)
            let job = try await runFolderWorker(jobID, requests: requests, using: operations)
            reviewUndoProgress?.progress = .init(completed: job.verified.count, total: requests.count)
            guard job.complete else { throw FolderReplayFailure(job: job) }
            action.effect = .folders(job.receipts)
        }
    }

    private func replayMetadataHistory(_ original: [MetadataFileChange], action: ReviewHistoryAction,
                                       direction: ReviewHistoryDirection, jobID: UUID) async throws {
        let sequence = direction == .undo ? Array(original.indices.reversed()) : Array(original.indices)
        var files = original
        // Check the visible version of every member before writing. For a file written twice
        // by one action, the intervening versions are checked in execution order.
        var expectedFiles: [URL: MetadataFileChange.State] = [:]
        for index in sequence where expectedFiles[files[index].url] == nil {
            let change = files[index]
            do {
                try Task.checkCancellation()
                try await metadata.validateHistoryChange(change, direction: direction)
            } catch {
                recordJobLog(jobID: jobID, workflow: .application, severity: .warning,
                             step: "Metadata preflight stopped", message: "0 metadata writes. \(error.localizedDescription)",
                             affectedPath: change.url.path)
                throw error
            }
            expectedFiles[change.url] = change.source(for: direction)
        }
        var captures = action.metadataCaptures
        var captureByFile: [URL: Int] = [:]
        for (index, capture) in captures.enumerated() {
            for url in Set(capture.files.map(\.url) + [capture.sidecar]) {
                captureByFile[url] = index
                if let expected = expectedFiles[url] {
                    captures[index] = captures[index].restoringMetadataFile(
                        expected.file, replacing: capture.files.first { $0.url == url }
                    )
                }
            }
        }
        let verifiedCaptures = captures
        try await Task.detached(priority: .userInitiated) {
            if try PhotoLibrary.firstChangedReviewedCapture(verifiedCaptures) != nil { throw XMPStoreError.sourceChanged }
        }.value
        for (completed, index) in sequence.enumerated() {
            let change = files[index]
            let source = change.source(for: direction)
            let desired = change.destination(for: direction)
            let captureIndex = captureByFile[change.url]
            let result: MetadataFileChange.State
            let exchange = source.file?.kind.isImage == true ? metadataSaves.beginExchange() : nil
            defer { if let exchange { finishMetadataExchange(exchange) } }
            do {
                try Task.checkCancellation()
                result = try await metadata.restoreHistoryChange(change, direction: direction,
                                                                 matching: captureIndex.map { captures[$0] },
                                                                 willExchange: exchange?.record)
                if let image = result.file, let original = source.file, let staged = exchange?.staged,
                   staged.representsExchange(from: original, to: image) {
                    media.promoteCachedRenditions(from: staged, to: image)
                }
            } catch {
                let failure = error as? XMPSidecarWriteFailure
                let uncertain = failure?.publication == .uncertain
                let stopped = !uncertain && (failure?.underlyingError ?? error) is CancellationError
                let verified = sequence.prefix(completed).sorted().map { files[$0] }
                let step = stopped ? "Stopped before metadata write"
                    : (uncertain ? "Metadata state could not be verified" : "Metadata was not written")
                let detail = stopped ? "Stopped." : error.localizedDescription
                let reason = "\(completed) of \(sequence.count) metadata writes verified. \(detail)"
                recordJobLog(jobID: jobID, workflow: .application, severity: stopped ? .info : .warning,
                             step: step, message: reason, affectedPath: change.url.path,
                             context: .init(failure: stopped ? nil : .init(stage: .writeMetadata, error: error),
                                            verifiedPaths: verified.map(\.url.path)))
                let unattempted = sequence.dropFirst(completed + (stopped ? 0 : 1)).map { remaining in
                    JobLogEvent(jobID: jobID, workflow: .application, step: "Unattempted",
                                message: direction.name, affectedPath: files[remaining].url.path)
                }
                try? await jobLog.recordRecovery(unattempted)
                throw MetadataReplayFailure(verified: verified, stopped: stopped, reason: reason)
            }
            if let captureIndex {
                captures[captureIndex] = captures[captureIndex].restoringMetadataFile(result.file, replacing: source.file)
            }
            for other in files.indices where files[other].url == change.url {
                files[other].rebind(desired, to: result)
            }
            reviewUndoHistory.rebind(desired, to: result, at: change.url)
            publishUndoMetadata(result.file, replacing: source.file, at: change.url, targets: action.targets)
            reviewUndoProgress?.progress = .init(completed: completed + 1, total: sequence.count)
        }
        do { try await reloadHistoryMetadata(action.targets) }
        catch {
            throw MetadataReplayFailure(verified: files, stopped: error is CancellationError, reason: error.localizedDescription)
        }
    }

    func reloadHistoryMetadata(_ targets: Set<String>) async throws {
        for id in targets {
            guard let capture = tabs.lazy.compactMap({ $0.byID[id] }).first else { continue }
            let review = try await metadata.readReviewMetadata(for: capture, readOrder: preferences.metadataReadOrder)
            refreshMetadataAfterImageOnlyRecovery(capture, review: review)
        }
    }

    func publishUndoMetadata(_ updated: PhotoFile?, replacing original: PhotoFile?, at url: URL, targets: Set<String>) {
        for id in targets {
            if let updated, let original, updated.kind.isImage {
                for tab in tabs where tab.byID[id]?.files.contains(original) == true {
                    if let capture = tab.byID[id] {
                        retainArrangementAfterEmbedding(original: original, published: updated, capture: capture, in: tab, lease: tab.lease)
                    }
                }
                publishMetadataImageRevision(updated, replacing: original, for: id)
            } else {
                for tab in tabs where tab.byID[id]?.sidecar == url {
                    tab.publishMetadataCapture(id) { $0.restoringMetadataFile(updated, replacing: original) }
                }
            }
        }
    }

    private func refreshReviewHistoryViews(_ targets: Set<String>) {
        // Selection and scroll position belong to the current review, not the history action.
        for tab in tabs where targets.contains(where: { tab.byID[$0] != nil }) {
            tab.updateVisible(marks: marksStore.displaySnapshot, ratings: ratings, labels: portableLabels, knownLabelIDs: knownLabelIDs)
            if tab.sort == .custom { synchronizeCustomSort(in: tab, forceRefresh: true) }
        }
        loadFocusedMetadata()
    }

    private func validateHistoryLabels(_ labels: [ReviewLocalLabelChange], direction: ReviewHistoryDirection) throws {
        for item in labels {
            let expected = direction == .undo ? item.after : item.before
            guard (marksStore.entry(for: item.id).localMark?.label ?? .none) == expected else { throw XMPStoreError.conflict }
        }
    }

    private func replayHistoryLabels(_ labels: [ReviewLocalLabelChange], direction: ReviewHistoryDirection,
                                     jobID: UUID) async throws {
        var updates: [String: LocalMark?] = [:]
        for item in labels {
            var mark = marksStore.entry(for: item.id).localMark ?? LocalMark()
            mark.label = direction == .undo ? item.before : item.after
            updates[item.id] = mark
        }
        try await saveReversedMarks(updates, jobID: jobID)
    }

    private func saveReversedMarks(_ updates: [String: LocalMark?], jobID: UUID) async throws {
        do {
            try await saveHistoryMarks(updates)
        } catch {
            recordJobLog(jobID: jobID, workflow: .application, severity: .warning, step: "Local marks were not saved",
                         message: error.localizedDescription)
            throw error
        }
    }

    private func replayHistoryFiles(_ change: ReviewFileHistory, direction: ReviewHistoryDirection, jobID: UUID) async throws {
        guard let operations else { throw FileOperationError.invalidRecipe }
        reviewFileReplayID = jobID
        defer { reviewFileReplayID = nil }
        // Compare the same on-disk spelling for both sides, including /var and /private/var.
        let parents = Set(change.receipt.members.flatMap {
            [$0.original.url.deletingLastPathComponent(), $0.moved.url.deletingLastPathComponent()]
        })
        let folders = parents.map { reviewDirectory(for: $0).pathComponents }
        defer {
            for tab in tabs {
                let root = reviewDirectory(for: tab.lease.url).pathComponents
                if folders.contains(where: {
                    Self.includesDirectory($0, under: root, includingSubfolders: tab.includesSubfolders)
                }) { scan(tab) }
            }
        }
        reviewUndoProgress?.progress = .init(completed: 0, total: change.receipt.members.count)
        var partialFailure: FileHistoryReplayFailure?
        let receipt: ReviewFileHistoryReceipt
        do {
            receipt = try await operations.replayFileHistory(
                change.receipt, direction: direction, jobID: jobID, progress: { [weak self] update in
                    Task { @MainActor in
                        guard self?.reviewUndoProgress?.id == jobID else { return }
                        self?.reviewUndoProgress?.progress = .init(completed: update.completedCount, total: update.totalCount)
                    }
                }).receipt
        } catch let failure as FileHistoryReplayFailure {
            let details = failure.files.map { file in
                let path = file.outcome == .unchanged ? file.source : file.destination
                return JobLogEvent(jobID: jobID, workflow: .application, severity: file.outcome == .unchanged ? .info : .warning,
                                   step: file.outcome.rawValue,
                                   message: "Source: \(file.source.path)\nDestination: \(file.destination.path)",
                                   affectedPath: path.path)
            }
            try? await jobLog.recordRecovery(details)
            guard let verified = failure.verifiedRenames else { throw failure }
            receipt = verified
            partialFailure = failure
        }
        // The worker preserves order and returns only complete capture groups.
        let groups = Set(receipt.members.map(\.group))
        let prior = change.receipt.members.lazy.filter { groups.contains($0.group) }
        var remapping = receipt.relocatedCaptureGroups
        var moves: [(URL, URL)] = []
        for (old, new) in zip(prior, receipt.members) {
            let expected = direction == .undo ? old.original : old.moved
            let actual = direction == .undo ? new.original : new.moved
            let state = reviewUndoHistory.hasMetadataReceipt(for: expected)
                ? try? await metadata.historyState(at: actual.url, matching: actual) : nil
            reviewUndoHistory.rebindMovedFile(expected, to: actual, state: state)
            if remapping.remove(new.group) != nil {
                let source = direction == .undo ? old.moved : old.original
                moves.append((source.url, actual.url))
            }
        }
        remapMovedCaptures(moves, tabs: tabs, selectionTab: nil)
        if let partialFailure { throw partialFailure }
        change.receipt = receipt
    }
}

private struct MetadataReplayFailure: LocalizedError {
    let verified: [MetadataFileChange]
    let stopped: Bool
    let reason: String
    var errorDescription: String? { reason }
}

private struct FolderReplayFailure: LocalizedError {
    let job: FolderJob
    var errorDescription: String? { job.failureSummary }
}
