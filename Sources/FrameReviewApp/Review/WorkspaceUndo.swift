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
        guard permitsReviewCommands(in: window), let role = windowRouter.role(of: window),
              let capture = activeTab?.editingTarget(in: reviewMode(for: role)).photo, let editor = window.firstResponder as? NSTextView,
              case .metadata(let field) = focusCoordinator(for: role).actualTarget(in: window) else { return nil }
        return (MetadataEditorIdentity(window: role, captureID: capture.id, field: field,
                                       responder: ObjectIdentifier(editor)), editor)
    }

    func checkpointInspectorUndo(captureID: String) {
        invalidateNativeMetadataRedo(for: [captureID])
        guard let window = NSApp?.keyWindow, let (identity, editor) = metadataHistoryEditor(in: window),
              identity.captureID == captureID else { return }
        editor.breakUndoCoalescing()
    }

    private func invalidateNativeMetadataRedo(for captureIDs: Set<String>) {
        nativeMetadataRedo = nativeMetadataRedo.filter { !captureIDs.contains($0.value.captureID) }
    }

    func usesWorkspaceHistory(_ direction: ReviewHistoryDirection, in window: NSWindow) -> Bool {
        guard permitsReviewCommands(in: window), commandPalette == nil else { return false }
        guard window.firstResponder is NSText else { return true }
        if let serverReview { return !serverReview.dirty && metadataHistoryEditor(in: window) != nil }
        guard let (identity, editor) = metadataHistoryEditor(in: window), !editor.hasMarkedText() else { return false }
        if editorialPastes[identity.captureID] != nil { return false }
        let session = draftStore.session(for: identity.captureID)
        if !session.editsToSave.isEmpty || session.invalidKeywordInput != nil { return false }
        return direction != .redo || nativeMetadataRedo[identity.window] != identity || editor.undoManager?.canRedo != true
    }

    // Resolve the next step first. A closed tab or disconnected server cannot
    // expose an older Undo just because another folder is in front.
    private func historyServer(for step: ReviewHistoryAction) -> ServerReview? {
        guard let origin = step.serverOrigin else { return nil }
        if let serverReview, serverReview.historyArchive == origin.archive { return serverReview }
        return idleServers.values.first { $0.historyArchive == origin.archive }
    }

    private func historyProblem(_ step: ReviewHistoryAction) -> String? {
        if reviewUndoHistory.replaying != nil || serverVisits.contains(where: { $0.commands.contains { $0.action != .edit } }) {
            return "Wait for the current Undo or Redo to finish."
        }
        guard step.serverOrigin != nil else { return nil }
        guard let server = historyServer(for: step) else {
            return "Reconnect to the original server account and archive to continue."
        }
        return server.replayProblem(step)
    }

    /// A selected Undo result keeps the approved step across Command Bar dismissal.
    func workspaceHistoryAction(_ direction: ReviewHistoryDirection) -> ReviewCommandAction {
        let step = reviewUndoHistory.next(direction)
        let receipt = step?.effect?.serverReceipt
        let problem = step.flatMap(historyProblem)
        var action = ReviewCommandAction(isEnabled: step != nil && problem == nil && !reviewInteractionBlocked, reason: problem) {
            guard self.reviewUndoHistory.next(direction) === step, step?.effect?.serverReceipt == receipt else { return }
            self.runReviewHistory(direction)
        }
        action.title = step.map { "\(direction.name) \($0.name)" } ?? direction.name
        if let problem { action.onDisabledKey = { [weak self] in self?.postReviewStatus(problem) } }
        return action
    }

    /// Unsubmitted text changes belong to AppKit. A published save uses its verified file receipt.
    func handleReviewHistoryShortcut(_ direction: ReviewHistoryDirection, in window: NSWindow) -> Bool {
        if usesWorkspaceHistory(direction, in: window) {
            runReviewHistory(direction)
            return true
        }
        guard serverReview == nil, let (identity, editor) = metadataHistoryEditor(in: window), !editor.hasMarkedText(),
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
        _ name: String, leases: [FolderLease], targets: Set<String>, recorder: MetadataChangeRecorder? = nil, id: UUID = UUID()
    ) -> ReviewHistoryAction {
        reviewUndoHistory.begin(name, leases: leases, targets: targets, recorder: recorder, id: id)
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
        let written = !succeeded || !action.previousWriteIssues.isEmpty ? Set(changes.map(\.url)) : []
        if let retry = metadataSaves.pendingEmbeddings[action.id] { action.metadataRetries[action.id] = retry }
        recordMetadataIssueChanges(action, written: written)
        let labels = action.previousLabels.compactMap { id, prior -> ReviewLocalLabelChange? in
            let current = marksStore.entry(for: id).localMark?.label ?? .none
            return prior == current ? nil : ReviewLocalLabelChange(id: id, before: prior, after: current)
        }
        if !succeeded {
            // An unreadable, untouched capture must not prevent undoing verified writes.
            let changedLabels = Set(labels.map(\.id))
            action.metadataCaptures = action.metadataCaptures.filter { capture in
                capture.reviewSidecar.map(written.contains) == true || changedLabels.contains(capture.id)
                    || capture.files.contains { written.contains($0.url) }
            }
            action.targets = Set(action.metadataCaptures.map(\.id)).union(changedLabels)
        }
        reviewUndoHistory.finish(action, with: !changes.isEmpty || (succeeded && !labels.isEmpty)
            ? .metadata(files: changes, labels: labels) : nil)
    }

    func prepareMetadataReviewAction(_ action: ReviewHistoryAction, captures: [PhotoCapture]) {
        action.targets = Set(captures.map(\.id))
        action.metadataCaptures = captures
        reviewUndoHistory.reserveMetadataScope(for: action)
        action.previousLabels.reserveCapacity(captures.count)
        for capture in captures {
            let entry = marksStore.entry(for: capture.id)
            action.previousLabels[capture.id] = entry.localMark?.label ?? LocalLabel.none
            if !entry.failedWrites.isEmpty {
                action.previousWriteIssues[capture.id] = entry.failedWrites
                for issue in entry.failedWrites.values {
                    for job in issue.sidecarEdits.values {
                        action.metadataRetries[job] = metadataSaves.pendingEmbeddings[job]
                    }
                }
            }
        }
    }

    private func recordMetadataIssueChanges(_ action: ReviewHistoryAction, written: Set<URL>) {
        defer { action.previousWriteIssues.removeAll() }
        guard !written.isEmpty else { return }
        for capture in action.metadataCaptures {
            let previous = action.previousWriteIssues[capture.id] ?? [:]
            guard !previous.isEmpty || marksStore.hasFailedWrite(for: capture.id) else { continue }
            let current = marksStore.entry(for: capture.id).failedWrites
            for file in Set(previous.keys).union(current.keys) {
                let before = previous[file], after = current[file]
                guard before != after, before?.publicationUncertain != true, after?.publicationUncertain != true else { continue }
                let receipt = after?.sidecarEdits.values.contains(action.id) == true ? capture.sidecar : file
                guard written.contains(receipt) else { continue }
                action.issueChanges[receipt, default: []].append(.init(file: file, before: before, after: after))
            }
        }
    }

    func registerFileHistory(_ job: FileJob, action: ReviewHistoryAction, renameSources: [URL: PhotoFile]) async throws {
        guard let operations else { throw FileOperationError.invalidRecipe }
        let receipt = try await operations.fileHistoryReceipt(for: job, renameSources: renameSources)
        await followFileHistory(.transfer(receipt, .redo), action: action)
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
            if let id = editingPhoto?.id { finishMetadataAutosave(for: id) }
        }
        guard let action = reviewUndoHistory.next(direction) else {
            reviewStatusMessage.dismiss(reviewHistoryStatusID)
            NSSound.beep()
            return
        }
        if let problem = historyProblem(action) {
            reviewHistoryStatusID = postReviewStatus(problem)
            return
        }
        if let server = historyServer(for: action) {
            server.enqueue(.history(direction), keys: [])
            return
        }
        if !action.targets.isDisjoint(with: pendingTrashCaptureIDs) {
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
            if let files = action.unresolvedFiles {
                do { _ = try await action.resolveFileTargets(files) }
                catch {
                    reviewHistoryStatusID = postReviewStatus("Couldn’t identify the affected photos. \(error.localizedDescription)")
                    return
                }
            }
            if let problem = reviewHistoryAdmissionProblem(effect, targets: action.targets, direction: direction) {
                NSSound.beep()
                reviewHistoryStatusID = postReviewStatus(problem)
                return
            }
            let job = UUID()
            defer { reviewUndoProgress = nil }
            do {
                reviewUndoProgress = JobStatus(id: job, workflow: .application, phase: .running, titleOverride: direction.name)
                recordJobLog(jobID: job, workflow: .application, step: direction.name, message: action.name)
                try await applyReviewHistory(effect, action: action, direction: direction, jobID: job)
                refreshReviewHistoryViews(action.targets)
                // A verified workspace replay replaces the baseline that the draft redo expected.
                invalidateNativeMetadataRedo(for: action.targets)
                reviewUndoHistory.complete(action, direction: direction, started: generation)
                let message = "\(direction.completed) \(action.name)"
                reviewHistoryStatusID = postReviewStatus(message)
                let result = reviewUndoProgress?.progress.map { "\(action.name) · \($0.completed) of \($0.total) file changes completed" }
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
                        capture.reviewSidecar.map(paths.contains) != true && !capture.files.contains { paths.contains($0.url) }
                    }
                    action.targets = Set(action.metadataCaptures.map(\.id))
                    verified = .metadata(files: metadata.verified, labels: [])
                } else if let receipt = files?.verifiedRenames {
                    verified = .files(ReviewFileHistory(receipt))
                } else if let changes = locations?.verified ?? files?.verifiedLocations, !changes.isEmpty {
                    verified = .locations(changes)
                } else if let folderJob, !folderJob.receipts.isEmpty {
                    verified = .folders(folderJob.receipts)
                } else {
                    verified = nil
                }
                if let verified {
                    // The next command is the opposite of this replay, even when
                    // only part of an Undo reached disk. Preserve acceptance order.
                    action.name = "Completed Changes"
                    action.effect = verified
                    reviewUndoHistory.complete(action, direction: direction, started: generation)
                } else if !stopped || files?.files.contains(where: { $0.outcome != .unchanged }) == true
                            || folderJob?.items.contains(where: { $0.outcome == .uncertain }) == true {
                    reviewUndoHistory.discardFailedReplay(action)
                }
                invalidateNativeMetadataRedo(for: targets)
                reviewStatusMessage.dismiss(reviewHistoryStatusID)
                let message = folderJob?.failureSummary ?? (stopped ? "Stopped \(direction.rawValue). Check completed changes in Log."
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
        _ effect: ReviewHistoryEffect, targets: Set<String>, direction: ReviewHistoryDirection
    ) -> String? {
        if pendingMetadataEdit(matching: targets.contains) != nil ||
            targets.contains(where: { marksStore.isWriting($0) || draftStore.draft(for: $0)?.isDirty == true }) {
            return "A photo has a newer edit or an ongoing write."
        }
        if metadataSaves.fileCommands.values.contains(where: { targets.contains(where: $0.includes) }) {
            return "Wait for the earlier command on this photo to finish."
        }
        if !targets.isDisjoint(with: pendingTrashCaptureIDs) {
            return "Wait for Move to Trash to finish."
        }
        for capture in tabs.lazy.flatMap(\.captures) where targets.contains(capture.id) {
            if let reason = transferBlock(for: capture) { return reason }
        }
        switch effect {
        case .templateLoad(let change):
            return change.problem(in: batchEditor, direction: direction)
        case .files, .locations, .copies:
            return canAcceptFolderTransfer && !runningTransfer && dropTransferTask == nil && transferCommitTask == nil ? nil : "Wait for the current file operation to finish."
        case .folders(let changes):
            guard canAcceptFolderTransfer && !runningTransfer && dropTransferTask == nil && transferCommitTask == nil else {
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
        case .serverEdit:
            throw HandoffAdmissionError(reason: "Open the original server folder to undo this edit.")
        case let .metadata(files, labels):
            try validateHistoryLabels(labels, direction: direction)
            // Admission has already excluded other writers. Publish the same
            // reservation as a normal save, including during verification.
            let targets = action.targets
            marksStore.beginWrites(targets)
            defer { marksStore.endWrites(targets) }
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
        case .templateLoad(let change):
            change.apply(direction, to: batchEditor)
        case .templateDeletion(let change):
            try change.apply(direction, in: self)
        case .copies, .locations:
            guard let operations else { throw FileOperationError.invalidRecipe }
            reviewFileReplayID = jobID
            defer { reviewFileReplayID = nil }
            let locations: [FileLocationReceipt]
            if case .copies(let id) = effect { locations = try await operations.copyLocations(for: id) }
            else if case .locations(let current) = effect { locations = current }
            else { throw FileOperationError.invalidRecipe }
            let affected = holdReviewForChanges(at: locations.map(\.original))
            defer { resumeReview(affected) }
            let log = jobLog
            try await replayLocations(locations, using: operations, action: action, jobID: jobID) { receipt in
                log.record(.init(jobID: jobID, workflow: .application, step: direction.name,
                                 message: receipt.original.path, affectedPath: (receipt.trash ?? receipt.original).path))
            }
        case .files(let change):
            try await replayHistoryFiles(change, action: action, direction: direction, jobID: jobID)
            if direction == .undo {
                change.receipt.excludeRepairedGroups()
                if change.receipt.members.isEmpty { action.effect = nil }
            }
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

    /// Stop prevents another file move. It must still publish the marks and
    /// inverse receipts of every photo the worker already restored or removed.
    func replayLocations(_ locations: [FileLocationReceipt], using operations: FileOperations,
                         action: ReviewHistoryAction, jobID: UUID,
                         didMove: @Sendable (FileLocationReceipt) -> Void) async throws {
        for (id, expected) in action.expectedMarks {
            guard marksStore.entry(for: id).localMark == expected else { throw XMPStoreError.conflict }
        }
        var failure: LocationReplayFailure?
        let verified: [FileLocationReceipt]
        do {
            verified = try await operations.reverseLocations(locations, restored: action.restoredFiles, didMove: didMove)
        } catch let partial as LocationReplayFailure {
            verified = partial.verified
            failure = partial
        }
        try await publishReplayedLocations(verified, action: action, jobID: jobID, stopped: failure?.stopped == true,
                                           recordMarks: !action.expectedMarks.isEmpty || !action.archivedMarks.isEmpty)
        if let failure { throw failure }
    }

    private func publishReplayedLocations(_ verified: [FileLocationReceipt], action: ReviewHistoryAction,
                                          jobID: UUID, stopped: Bool, recordMarks: Bool,
                                          copies: [FileLocationReceipt.Restoration] = []) async throws {
        guard !verified.isEmpty else { return }
        action.effect = .locations(verified)
        action.restoredFiles.removeAll()
        for copy in copies { reviewUndoHistory.rebind(copy.before, to: copy.after) }
        for receipt in verified {
            for change in receipt.restorations {
                reviewUndoHistory.rebind(change.before, to: change.after)
            }
        }
        let updates = await followFileHistory(.locations(verified), action: action, recordMarks: recordMarks)
        if !updates.isEmpty {
            do { try await saveReversedMarks(updates, jobID: jobID) }
            catch {
                throw LocationReplayFailure(verified: verified, stopped: stopped || error is CancellationError,
                                            reason: error.localizedDescription)
            }
        }
    }

    private func replayMetadataHistory(_ original: [MetadataFileChange], action: ReviewHistoryAction,
                                       direction: ReviewHistoryDirection, jobID: UUID) async throws {
        let files: [MetadataFileChange]
        do {
            files = try await metadata.replayHistory(original, captures: action.metadataCaptures, direction: direction) {
                [self] event in await receiveHistoryEvent(event, total: original.count, action: action, direction: direction)
            }
        } catch let failure as MetadataReplayFailure {
            let step = failure.preflight ? "Metadata preflight stopped"
                : failure.stopped ? "Stopped metadata writes"
                : failure.uncertain ? "Metadata state could not be confirmed" : "Metadata was not written"
            recordJobLog(jobID: jobID, workflow: .application, severity: failure.stopped ? .info : .warning,
                         step: step, message: failure.reason, affectedPath: failure.affected?.path,
                         context: .init(failure: failure.stopped ? nil : .init(stage: .writeMetadata, error: failure.cause ?? failure),
                                        verifiedPaths: failure.verified.map(\.url.path)))
            try? await jobLog.recordReport(failure.unattempted.map {
                JobLogEvent(jobID: jobID, workflow: .application, step: "Unattempted",
                            message: direction.name, affectedPath: $0.path)
            })
            throw failure
        }
        do { try await reloadHistoryMetadata(action.targets) }
        catch {
            throw MetadataReplayFailure(verified: files, stopped: error is CancellationError, reason: error.localizedDescription)
        }
    }

    private func receiveHistoryEvent(_ event: XMPStore.ReplayEvent, total: Int, action: ReviewHistoryAction,
                                     direction: ReviewHistoryDirection) {
        switch event {
        case .exchanging(let exchange):
            metadataSaves.beginExchange(exchange)
        case let .finished(exchange, original, image):
            if let image, let original, let staged = exchange.staged,
               staged.representsExchange(from: original, to: image) {
                media.promoteCachedRenditions(from: staged, to: image)
            }
            finishMetadataExchange(exchange)
        case let .verified(url, source, restored, result, id, completed):
            for change in restored { reviewUndoHistory.rebind(change.before, to: change.after) }
            if let id {
                let entry = marksStore.entry(for: id)
                for change in action.issueChanges[url] ?? [] {
                    entry.failedWrites[change.file] = change.restoring(direction, over: entry.failedWrites[change.file])
                }
                metadataSaves.syncFailedWrites(entry.failedWrites, for: id)
                metadataSaves.reconcileRetries(action.metadataRetries, for: entry)
                publishUndoMetadata(result, replacing: source, at: url, id: id)
            }
            reviewUndoProgress?.progress = .init(completed: completed, total: total)
        }
    }

    func reloadHistoryMetadata(_ targets: Set<String>) async throws {
        for id in targets {
            guard let capture = tabs.lazy.compactMap({ $0.byID[id] }).first else { continue }
            let review = try await metadata.readReviewMetadata(for: capture, readOrder: preferences.metadataReadOrder)
            refreshMetadataAfterUndo(capture, review: review)
        }
    }

    private func publishUndoMetadata(_ updated: PhotoFile?, replacing original: PhotoFile?, at url: URL, id: String) {
        if let updated, let original, updated.kind.isImage {
            for tab in tabs {
                if let capture = tab.byID[id], capture.files.contains(original) {
                    retainArrangementAfterEmbedding(original: original, published: updated, capture: capture, in: tab, lease: tab.lease)
                }
            }
            publishMetadataImageRevision(updated, replacing: original, for: id)
        } else {
            for tab in tabs where tab.byID[id]?.reviewSidecar == url {
                tab.publishMetadataCapture(id) { $0.restoringMetadataFile(updated, replacing: original) }
            }
        }
    }

    private func refreshReviewHistoryViews(_ targets: Set<String>) {
        // Selection and scroll position belong to the current review, not the history action.
        for tab in tabs where targets.contains(where: { tab.byID[$0] != nil }) {
            updateVisible(in: tab)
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

    private func replayHistoryFiles(_ change: ReviewFileHistory, action: ReviewHistoryAction,
                                    direction: ReviewHistoryDirection, jobID: UUID) async throws {
        guard let operations else { throw FileOperationError.invalidRecipe }
        reviewFileReplayID = jobID
        defer { reviewFileReplayID = nil }
        let affected = holdReviewForChanges(at: change.receipt.members.flatMap { [$0.original.url, $0.moved.url] })
        defer { resumeReview(affected) }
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
            try? await jobLog.recordReport(details)
            guard let verified = failure.verifiedRenames else {
                // A stopped Move can leave both retired sources and copies
                // whose originals stayed in place. Publish only the receipts.
                try await publishReplayedLocations(failure.verifiedLocations, action: action, jobID: jobID,
                                                   stopped: failure.stopped, recordMarks: true, copies: failure.verifiedCopies)
                throw failure
            }
            receipt = verified
            partialFailure = failure
        }
        // The worker preserves order and returns only complete capture groups.
        let groups = Set(receipt.members.map(\.group))
        let prior = change.receipt.members.lazy.filter { groups.contains($0.group) }
        for (old, new) in zip(prior, receipt.members) {
            let expected = old.replayFiles(direction).destination
            let actual = new.replayFiles(direction).destination
            for revision in receipt.restorations(from: expected, to: actual) {
                reviewUndoHistory.rebind(revision.before, to: revision.after)
            }
        }
        await followFileHistory(.transfer(receipt, direction), action: action)
        if let partialFailure { throw partialFailure }
        change.receipt = receipt
    }
}

private struct FolderReplayFailure: LocalizedError {
    let job: FolderJob
    var errorDescription: String? { job.failureSummary }
}
