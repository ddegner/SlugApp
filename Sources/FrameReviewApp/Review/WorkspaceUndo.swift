import AppKit
import FrameReviewCore

private struct ReviewUndoView {
    let tabID: UUID?
    let window: ReviewWindow?
    let focus: String?
    let navigation: UInt64?
}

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
        return changes.contains { id.hasPrefix($0.original.path + "/") || id.hasPrefix($0.moved.path + "/") }
    }

    func beginReviewAction(
        _ name: String, leases: [FolderLease], targets: Set<String>, recorder: MetadataChangeRecorder = .init()
    ) -> ReviewHistoryAction {
        let action = ReviewHistoryAction(name: name, leases: leases, targets: targets, recorder: recorder)
        reviewUndoHistory.begin(action)
        return action
    }

    func finishMetadataReviewAction(_ action: ReviewHistoryAction, succeeded: Bool) {
        let changes = action.recorder.changes
        let labels = action.previousLabels.compactMap { id, prior -> ReviewLocalLabelChange? in
            let current = marksStore.entry(for: id).localMark?.label ?? .none
            return prior == current ? nil : ReviewLocalLabelChange(id: id, before: prior, after: current)
        }
        reviewUndoHistory.finish(action, with: succeeded && (!changes.isEmpty || !labels.isEmpty)
            ? .metadata(files: changes, labels: labels) : nil)
    }

    func beginMetadataReviewAction(_ name: String, captures: [PhotoCapture], lease: FolderLease) -> ReviewHistoryAction {
        let action = beginReviewAction(name, leases: [lease], targets: Set(captures.map(\.id)))
        prepareMetadataReviewAction(action, captures: captures)
        return action
    }

    func prepareMetadataReviewAction(_ action: ReviewHistoryAction, captures: [PhotoCapture]) {
        action.metadataCaptures = captures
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

    func folderHistory(from source: URL, to destination: URL, originalLease: FolderLease,
                       movedLease: FolderLease) throws -> ReviewFolderHistory {
        guard let identity = FolderScanRootIdentity.identity(at: source),
              let originalParent = FolderScanRootIdentity.identity(at: source.deletingLastPathComponent()),
              let movedParent = FolderScanRootIdentity.identity(at: destination.deletingLastPathComponent()) else {
            throw FileOperationError.changed(source)
        }
        return ReviewFolderHistory(original: source, moved: destination, identity: identity,
                                   originalParent: originalParent, movedParent: movedParent,
                                   originalLease: originalLease, movedLease: movedLease)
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
        let view = ReviewUndoView(tabID: activeID, window: keyReviewWindow, focus: activeTab?.focus,
                                  navigation: activeTab?.navigationGeneration)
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
            let job = UUID()
            defer {
                reviewUndoProgress = nil
                stopMetadataJobProgress(job)
            }
            do {
                guard !action.targets.contains(where: { id in
                    marksStore.entry(for: id).isPending || draftStore.session(for: id).draft?.isDirty == true
                        || editorialPastes[id] != nil
                }) else { throw HandoffAdmissionError(reason: "A photo has a newer edit or an ongoing write.") }
                if let capture = tabs.lazy.flatMap(\.captures).first(where: { action.targets.contains($0.id) && transferBlock(for: $0) != nil }),
                   let reason = transferBlock(for: capture) {
                    throw HandoffAdmissionError(reason: reason)
                }
                reviewUndoProgress = JobStatus(id: job, workflow: .application, phase: .running, titleOverride: direction.name)
                startMetadataJobProgress(job)
                recordJobLog(jobID: job, workflow: .application, step: direction.name, message: action.name)
                try await applyReviewHistory(effect, action: action, direction: direction, jobID: job)
                let reveal = await historyRevealTarget(effect, action: action, direction: direction, view: view)
                refreshReviewHistoryViews(action.targets, revealing: reveal)
                // A verified workspace replay replaces the baseline that the draft redo expected.
                invalidateNativeMetadataRedo(for: action.targets)
                reviewUndoHistory.complete(action, direction: direction, started: generation)
                let message = "\(direction.completed) \(action.name)"
                reviewHistoryStatusID = postReviewStatus(message)
                recordJobLog(jobID: job, workflow: .application, step: direction.completed, message: action.name)
            } catch {
                reviewStatusMessage.dismiss(reviewHistoryStatusID)
                NSSound.beep()
                let message = "Couldn’t \(direction.rawValue) \(action.name). \(error.localizedDescription)"
                recordJobLog(jobID: job, workflow: .application, severity: .error, step: "\(direction.name) failed", message: message)
                showJobOutcome(JobStatus(id: job, workflow: .application, phase: .failed,
                                         message: message, titleOverride: "\(direction.name) Failed"))
                if case .metadata = effect { try? await reloadHistoryMetadata(action.targets) }
                refreshReviewHistoryViews(action.targets)
            }
        }
    }

    private func applyReviewHistory(_ effect: ReviewHistoryEffect, action: ReviewHistoryAction,
                                    direction: ReviewHistoryDirection, jobID: UUID) async throws {
        switch effect {
        case let .metadata(files, labels):
            try await replayMetadataHistory(files, action: action, direction: direction, jobID: jobID)
            if !labels.isEmpty { try await replayHistoryLabels(labels, action: action, direction: direction) }
        case .tags(let changes):
            try await replayHistoryTags(changes, action: action, direction: direction)
        case .arrangement(let change):
            try await replayHistoryArrangement(change, direction: direction)
        case .files(let change):
            try await replayHistoryFiles(change, action: action, direction: direction, jobID: jobID)
        case .folders(let changes):
            try await replayHistoryFolders(changes, action: action, direction: direction, jobID: jobID)
        }
    }

    private func replayMetadataHistory(_ original: [MetadataFileChange], action: ReviewHistoryAction,
                                       direction: ReviewHistoryDirection, jobID: UUID) async throws {
        if case .metadata(_, let labels) = action.effect {
            try validateHistoryLabels(labels, direction: direction)
        }
        let sequence = direction == .undo ? Array(original.indices.reversed()) : Array(original.indices)
        let completed = action.completedReplay.count
        var files = original
        var latest: [URL: MetadataFileChange.State] = [:]
        for index in sequence.prefix(completed) {
            latest[files[index].url] = files[index].destination(for: direction)
        }
        var expectedFiles = latest
        // Check every currently exposed member before publishing any more changes. For a file
        // written twice by one action, later physical versions are checked in execution order.
        var checked = Set<URL>()
        for index in sequence.dropFirst(completed) where checked.insert(files[index].url).inserted {
            let change = files[index]
            try await metadata.validateHistoryChange(change, direction: direction)
            expectedFiles[change.url] = change.source(for: direction)
        }
        for (url, expected) in latest where !checked.contains(url) {
            if let file = expected.file {
                guard try await metadata.historyState(at: url, matching: file) == expected else { throw XMPStoreError.conflict }
            } else {
                guard try await metadata.read(url).version == expected.version else { throw XMPStoreError.conflict }
            }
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
        for index in sequence.dropFirst(completed) {
            try Task.checkCancellation()
            let change = files[index]
            let source = change.source(for: direction)
            let desired = change.destination(for: direction)
            let path = change.url.path
            let log = jobLog
            let captureIndex = captureByFile[change.url]
            let result = try await metadata.restoreHistoryChange(
                change, direction: direction, matching: captureIndex.map { captures[$0] }, beforeExchange: { _ in
                log.record(.init(jobID: jobID, workflow: .application, severity: .info,
                                 step: "Publishing \(direction.rawValue)", message: "Restoring verified metadata bytes.", affectedPath: path))
            })
            action.completedReplay.append(result)
            if let captureIndex {
                captures[captureIndex] = captures[captureIndex].restoringMetadataFile(result.file, replacing: source.file)
            }
            for other in files.indices where files[other].url == change.url {
                files[other].rebind(desired, to: result)
            }
            reviewUndoHistory.rebind(desired, to: result, at: change.url)
            publishUndoMetadata(result.file, replacing: source.file, at: change.url, targets: action.targets)
            recordJobLog(jobID: jobID, workflow: .application, step: "Verified metadata", message: direction.name, affectedPath: path)
            reviewUndoProgress?.progress = .init(completed: action.completedReplay.count, total: sequence.count)
        }
        try await reloadHistoryMetadata(action.targets)
    }

    private func reloadHistoryMetadata(_ targets: Set<String>) async throws {
        for id in targets {
            guard let capture = tabs.lazy.compactMap({ $0.byID[id] }).first else { continue }
            let review = try await metadata.readReviewMetadata(for: capture)
            refreshMetadataAfterImageOnlyRecovery(capture, review: review)
        }
    }

    private func publishUndoMetadata(_ updated: PhotoFile?, replacing original: PhotoFile?, at url: URL, targets: Set<String>) {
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

    private func historyRevealTarget(_ effect: ReviewHistoryEffect, action: ReviewHistoryAction,
                                     direction: ReviewHistoryDirection, view: ReviewUndoView) async -> String? {
        guard let tab = activeTab, view.tabID == tab.id, view.window == keyReviewWindow else { return nil }
        if case .files(let change) = effect {
            let members = change.receipt.members
            guard let member = members.first(where: { $0.original.kind.isImage }),
                  members.allSatisfy({ $0.group == member.group }) else { return nil }
            let photo = direction == .undo ? member.original : member.moved
            let folder = photo.url.deletingLastPathComponent()
            let id = PhotoLibrary.captureID(for: photo.url, caseSensitive: PhotoLibrary.caseSensitiveNames(at: folder))
            let remappedFocus = tab.focus == id && view.focus.map(action.targets.contains) == true
            guard view.navigation == tab.navigationGeneration || remappedFocus,
                  Self.includesDirectory(folder.pathComponents, under: tab.resolvedFolderPath,
                                         includingSubfolders: tab.includesSubfolders) else { return nil }
            let navigation = tab.navigationGeneration
            await tab.scanTask?.value
            guard activeTab === tab, view.window == keyReviewWindow, tab.navigationGeneration == navigation else { return nil }
            return id
        }
        return view.navigation == tab.navigationGeneration && action.targets.count == 1 ? action.targets.first : nil
    }

    private func refreshReviewHistoryViews(_ targets: Set<String>, revealing reveal: String? = nil) {
        for tab in tabs where targets.contains(where: { tab.byID[$0] != nil }) {
            tab.updateVisible(marks: marksStore.localSnapshot, ratings: ratings, labels: portableLabels, knownLabelIDs: knownLabelIDs)
            if tab.sort == .custom { synchronizeCustomSort(in: tab, forceRefresh: true) }
            if tab === activeTab, let id = reveal, tab.position[id] != nil {
                tab.focus = id
                tab.selection = [id]
                if keyReviewWindow == .contactSheet { tab.contactSheetReveal = ContactSheetRevealRequest(captureID: id) }
            }
        }
        loadFocusedMetadata()
    }

    private func validateHistoryLabels(_ labels: [ReviewLocalLabelChange], direction: ReviewHistoryDirection) throws {
        for item in labels {
            let expected = direction == .undo ? item.after : item.before
            guard (marksStore.entry(for: item.id).localMark?.label ?? .none) == expected else { throw XMPStoreError.conflict }
        }
    }

    private func replayHistoryLabels(_ labels: [ReviewLocalLabelChange], action: ReviewHistoryAction,
                                     direction: ReviewHistoryDirection) async throws {
        let previous = marksStore.localSnapshot
        for item in labels {
            var mark = marksStore.entry(for: item.id).localMark ?? LocalMark()
            mark.label = direction == .undo ? item.before : item.after
            marksStore.setLocalMark(mark, for: item.id)
        }
        try await saveHistoryMarks(previous, ids: labels.map(\.id), action: action)
    }

    private func replayHistoryTags(_ changes: [ReviewTagChange], action: ReviewHistoryAction,
                                   direction: ReviewHistoryDirection) async throws {
        for change in changes {
            let expected = direction == .undo ? change.after : change.before
            guard change.capture.primary.isCurrent(),
                  (marksStore.entry(for: change.capture.id).localMark?.picked == true) == expected else {
                throw XMPStoreError.sourceChanged
            }
        }
        let previous = marksStore.localSnapshot
        for change in changes {
            var mark = previous[change.capture.id] ?? LocalMark()
            mark.picked = direction == .undo ? change.before : change.after
            mark.usesStemID = !change.capture.hasAmbiguousCompanions
            marksStore.setLocalMark(mark, for: change.capture.id)
        }
        try await saveHistoryMarks(previous, ids: changes.map(\.capture.id), action: action)
    }

    private func saveHistoryMarks(_ previous: [String: LocalMark], ids: [String], action: ReviewHistoryAction) async throws {
        saveTagChanges()
        if action.failedSavingMarks { retryTagSave() }
        await writeTask?.value
        if let issue = tagSaveIssue {
            for id in ids { marksStore.setLocalMark(previous[id], for: id) }
            saveWorkspace()
            action.failedSavingMarks = true
            throw HandoffAdmissionError(reason: issue)
        }
        action.failedSavingMarks = false
    }

    private func replayHistoryFiles(_ change: ReviewFileHistory, action: ReviewHistoryAction,
                                    direction: ReviewHistoryDirection, jobID: UUID) async throws {
        guard let operations, canAcceptFolderMove, transferCommitTask == nil else {
            throw HandoffAdmissionError(reason: "Wait for the current transfer to finish.")
        }
        reviewFileReplayID = jobID
        defer { reviewFileReplayID = nil }
        let job: FileJob
        if let id = change.jobID, let earlier = try await operations.job(id: id) {
            try await operations.validateFileHistoryReplay(earlier, receipt: change.receipt, direction: direction,
                                                            retiredSources: change.retired.withLock { $0 })
            job = earlier
        } else {
            job = try await operations.planFileHistoryReplay(change.receipt, direction: direction)
            change.jobID = job.id
        }
        let folders = Set(job.items.flatMap { [$0.source, $0.destination] }.map { $0.deletingLastPathComponent().resolvingSymlinksInPath() })
        defer {
            for tab in tabs where folders.contains(where: {
                Self.includesDirectory($0.pathComponents, under: reviewDirectory(for: tab.lease.url).pathComponents,
                                       includingSubfolders: tab.includesSubfolders)
            }) { scan(tab) }
        }
        reviewUndoProgress?.progress = .init(completed: job.completedCount, total: job.items.count)
        let completed = try await operations.runFileHistoryReplay(jobID: job.id) { [weak self] update in
            Task { @MainActor in
                guard self?.reviewUndoProgress?.id == jobID else { return }
                self?.reviewUndoProgress?.progress = .init(completed: update.completedCount, total: update.totalCount)
            }
        }
        guard completed.isComplete else {
            throw HandoffAdmissionError(reason: completed.items.first(where: { $0.status == .failed })?.error ?? "The file operation did not finish.")
        }
        let retired = change.retired
        let log = jobLog
        let receipt = try await operations.finishFileHistoryReplay(
            completed, receipt: change.receipt, direction: direction, retiredSources: retired.withLock { $0 }
        ) { item in
            retired.withLock { _ = $0.insert(item.id) }
            log.record(.init(jobID: jobID, workflow: .application, severity: .info,
                             step: "Verified move source retired", message: item.source.lastPathComponent, affectedPath: item.source.path))
        }
        for (old, new) in zip(change.receipt.members, receipt.members) {
            let expected = direction == .undo ? old.original : old.moved
            let actual = direction == .undo ? new.original : new.moved
            let state = reviewUndoHistory.hasMetadataReceipt(for: expected)
                ? try? await metadata.historyState(at: actual.url, matching: actual) : nil
            reviewUndoHistory.rebindMovedFile(expected, to: actual, state: state)
        }
        change.receipt = receipt
        change.jobID = nil
        retired.withLock { $0.removeAll() }
        updateMarksAfterRename(completed, tabs: tabs, selectionTab: nil)
    }

    private func replayHistoryFolders(_ changes: [ReviewFolderHistory], action: ReviewHistoryAction,
                                      direction: ReviewHistoryDirection, jobID: UUID) async throws {
        guard let operations, canAcceptFolderMove else { throw HandoffAdmissionError(reason: "Wait for the current file operation to finish.") }
        reviewFileReplayID = jobID
        defer { reviewFileReplayID = nil }
        let indices = direction == .undo ? Array(changes.indices.reversed()) : Array(changes.indices)
        var plannedMoves: [Int: ReviewFolderMove] = [:]
        for index in indices {
            let change = changes[index]
            let source = direction == .undo ? change.moved : change.original
            let destination = direction == .undo ? change.original : change.moved
            let location = action.replayedFolders.contains(index) ? destination : source
            guard FolderScanRootIdentity.identity(at: location) == change.identity,
                  FolderScanRootIdentity.identity(at: change.original.deletingLastPathComponent()) == change.originalParent,
                  FolderScanRootIdentity.identity(at: change.moved.deletingLastPathComponent()) == change.movedParent else {
                throw FileOperationError.changed(location)
            }
            if action.replayedFolders.contains(index) {
                guard !FileManager.default.fileExists(atPath: source.path) else { throw FileOperationError.changed(source) }
                continue
            }
            let prefix = source.path + "/"
            guard !drafts.contains(where: { $0.key.hasPrefix(prefix) && $0.value.isDirty }),
                  !metadataPending.contains(where: { $0.hasPrefix(prefix) }) else {
                throw HandoffAdmissionError(reason: "Finish saving metadata in this folder before moving it.")
            }
            if source.deletingLastPathComponent() != destination.deletingLastPathComponent() {
                let plan = try FileOperations.previewReviewFolderMove(source, into: destination.deletingLastPathComponent())
                guard plan.destination == destination else { throw FileOperationError.changed(destination) }
                plannedMoves[index] = plan
            } else if FileManager.default.fileExists(atPath: destination.path) {
                throw FileOperationError.duplicateDestination(destination)
            }
        }
        if let problem = folderMoveBlock(Array(plannedMoves.values)) {
            throw HandoffAdmissionError(reason: problem)
        }
        reviewUndoProgress?.progress = .init(completed: action.replayedFolders.count, total: indices.count)
        for index in indices where !action.replayedFolders.contains(index) {
            try Task.checkCancellation()
            let change = changes[index]
            let source = direction == .undo ? change.moved : change.original
            let destination = direction == .undo ? change.original : change.moved
            let destinationLease = direction == .undo ? change.originalLease : change.movedLease
            let canonical = reviewDirectory(for: source)
            let caseSensitive = PhotoLibrary.caseSensitiveNames(at: canonical)
            if let plan = plannedMoves[index] {
                try await operations.moveReviewFolder(plan)
            } else {
                try await operations.renameReviewFolder(source, to: destination, identity: change.identity)
            }
            action.replayedFolders.insert(index)
            reviewUndoProgress?.progress = .init(completed: action.replayedFolders.count, total: indices.count)
            relocateReviewFolder(from: source, into: FolderLease(destination, parent: destinationLease),
                                 canonicalSource: canonical, caseSensitive: caseSensitive)
            recordJobLog(jobID: jobID, workflow: .application, step: "Verified folder move", message: source.path, affectedPath: destination.path)
        }
        action.replayedFolders.removeAll()
    }
}
