import FrameReviewCore
import Foundation

/// Complete each write in the history that accepted it, even after navigation.
struct ArrangementWrite {
    let history: ReviewUndoHistory
    let action: ReviewHistoryAction
    var change: ReviewArrangementChange
}

extension Workspace {
    private func layoutHistory(in tab: ReviewTab) -> ReviewUndoHistory {
        if let server = serverReview, server.tab === tab { return server.historyStore }
        return reviewUndoHistory
    }

    func resetArrangement(in tab: ReviewTab) {
        tab.arrangementTask?.cancel()
        tab.arrangementTask = nil
        tab.arrangementFolder = nil
        tab.arrangementGeneration = nil
        tab.requestedArrangementGeneration = nil
        tab.arrangement = nil
        tab.arrangementCaptures = []
        tab.arrangementIDs = []
        tab.arrangementReplacements = [:]
        tab.arrangementLoading = false
    }

    func synchronizeArrangement(in tab: ReviewTab) {
        guard tab.sort == .arrangement || tab.arrangement != nil,
              let folder = tab.arrangementFolderIdentity, !tab.isLoading, !replayingArrangement(in: tab),
              !tab.arrangementLoading || tab.requestedArrangementGeneration != nil else { return }
        if tab.arrangementFolder != folder {
            resetArrangement(in: tab)
            tab.arrangementFolder = folder
        }
        let generation = tab.captureGeneration
        guard tab.arrangementGeneration != generation, tab.requestedArrangementGeneration != generation else { return }
        tab.arrangementTask?.cancel()
        tab.requestedArrangementGeneration = generation
        tab.arrangementLoading = true
        let lease = tab.lease
        let captures = tab.captures
        let replacements = tab.arrangementReplacements
        let cached = tab.arrangement ?? pendingArrangements[folder]
        tab.arrangementTask = Task { [weak self, weak tab, arrangementStore] in
            guard let self, let tab else { return }
            defer {
                if tab.lease === lease, tab.arrangementFolder == folder, tab.requestedArrangementGeneration == generation {
                    tab.arrangementTask = nil
                    tab.requestedArrangementGeneration = nil
                    tab.arrangementLoading = false
                    if resolveReviewPosition(in: tab), tab.id == activeID { loadFocusedMetadata() }
                }
            }
            do {
                let previous: ReviewArrangement?
                if let cached { previous = cached }
                else { previous = try await arrangementStore.load(for: folder) }
                try Task.checkCancellation()
                let worker = Task.detached(priority: .utility) {
                    let (frames, stillObserved) = Self.arrangementCaptures(captures, replacing: replacements)
                    var arrangement = previous ?? ReviewArrangement(captures: frames)
                    let ids = previous == nil ? frames.map(\.id) : arrangement.reconcile(with: frames)
                    return (arrangement, frames, ids, stillObserved)
                }
                let (arrangement, frames, ids, stillObserved) = await withTaskCancellationHandler {
                    await worker.value
                } onCancel: {
                    worker.cancel()
                }
                try Task.checkCancellation()
                guard tab.lease === lease, tab.arrangementFolder == folder, tab.captureGeneration == generation,
                      tab.canReviewPhotos else { return }
                tab.arrangementReplacements = stillObserved
                installArrangement(arrangement, frames: frames, ids: ids, in: tab)
                if previous != arrangement { saveArrangement(arrangement, for: folder) }
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled, tab.id == activeID {
                    notice = "Couldn’t open the saved arrangement. \(error.localizedDescription)"
                }
            }
        }
    }

    func canMakeArrangement(in tab: ReviewTab) -> Bool {
        guard tab.arrangementFolderIdentity != nil else { return false }
        return tab.id == activeID && tab.canReviewPhotos && !tab.isLoading && !tab.arrangementLoading
            && !hasReviewModal && !isQuitting && !tab.visible.isEmpty && !replayingArrangement(in: tab)
    }

    func makeArrangement(in tab: ReviewTab) {
        guard canMakeArrangement(in: tab), let folder = tab.arrangementFolderIdentity else { return }
        let visible = tab.visible
        let identities = Self.arrangementCaptures(tab.captures, replacing: tab.arrangementReplacements).frames
        let idsByCapture = Dictionary(uniqueKeysWithValues: identities.map { ($0.id, $0) })
        let ordered = visible.map(\.id) + identities.lazy.filter { tab.position[$0.id] == nil }.map(\.id)
        let arrangement = ReviewArrangement(captures: ordered.compactMap { idsByCapture[$0] })
        let before = tab.arrangement
        tab.cancelPendingReviewPosition()
        tab.sort = .arrangement
        tab.reverse = false
        tab.arrangementFolder = folder
        installArrangement(arrangement, frames: identities, ids: ordered, in: tab)
        saveArrangement(arrangement, for: folder, history: recordArrangementAction(before: before, after: arrangement, in: tab, folder: folder))
        changeFilters()
    }

    func canReorderArrangement(in tab: ReviewTab) -> Bool {
        tab.sort == .arrangement && tab.arrangementGeneration == tab.captureGeneration && tab.arrangement != nil
            && canMakeArrangement(in: tab)
    }

    @discardableResult
    func moveArrangement(_ ids: Set<String>, to boundary: Int, in tab: ReviewTab) -> Bool {
        guard canReorderArrangement(in: tab), let folder = tab.arrangementFolder,
              let before = tab.arrangement, var arrangement = tab.arrangement,
              let ordered = arrangement.move(ids, to: boundary, visible: tab.visible.map(\.id),
                                             captures: tab.arrangementCaptures, reversed: tab.reverse) else { return false }
        tab.cancelPendingReviewPosition()
        installArrangement(arrangement, frames: tab.arrangementCaptures, ids: ordered, in: tab)
        saveArrangement(arrangement, for: folder, history: recordArrangementAction(before: before, after: arrangement, in: tab, folder: folder))
        return true
    }

    var resetLightTableGroupsTitle: String {
        "Reset \(ShortcutCommand.survey.title) \(preferences.lightTableOrientation.title)"
    }

    func resetSurveyRows() {
        guard let tab = activeTab, tab.mode == .survey, tab.survey.grouping.rows != nil,
              !hasReviewModal, !isQuitting, !tab.arrangementLoading else { return }
        changeSurveyRows(SurveyRowChange(tab.survey.grouping, rows: nil), in: tab)
    }

    private func changeSurveyRows(_ change: SurveyRowChange, in tab: ReviewTab) {
        let history = layoutHistory(in: tab)
        guard history.replaying == nil else { return }
        let action = history.begin("\(ReviewMode.survey.rawValue) layout", leases: [], targets: [])
        change.apply(.redo)
        history.finish(action, with: .surveyRows(change))
    }

    @discardableResult
    func moveSurveyPhotos(into rows: [[String]], in tab: ReviewTab) -> Bool {
        guard tab === activeTab, tab.canReviewPhotos, tab.mode == .survey,
              !tab.isLoading, !tab.arrangementLoading, !hasReviewModal, !isQuitting,
              !rows.isEmpty, !rows.contains(where: \.isEmpty) else { return false }
        let order = rows.flatMap { $0 }
        guard order.count == tab.survey.frames.count, Set(order) == Set(tab.survey.position.keys) else { return false }
        let rowChange = SurveyRowChange(tab.survey.grouping, rows: rows)
        if order == tab.survey.frames.map(\.id) {
            guard rows.map(\.count) != tab.survey.rowCounts else { return false }
            // Moving the first photo down or the last photo up can change only a row break.
            changeSurveyRows(rowChange, in: tab)
            return true
        }
        guard let folder = tab.arrangementFolderIdentity, !replayingArrangement(in: tab) else { return false }
        let generation = tab.captureGeneration, lease = tab.lease
        let sort = tab.sort, reverse = tab.reverse, slot = tab.customSortSlot
        let current = tab.survey.frames
        tab.arrangementLoading = true
        let task = Task { [weak self, weak tab] in
            guard let self, let tab else { return }
            defer {
                if !Task.isCancelled, tab.lease === lease {
                    tab.arrangementLoading = false
                    tab.arrangementTask = nil
                    synchronizeArrangement(in: tab)
                }
            }
            do {
                let before: ReviewArrangement?
                if let cached = pendingArrangements[folder] ?? tab.arrangement { before = cached }
                else { before = try await arrangementStore.load(for: folder) }
                guard !Task.isCancelled, tab === activeTab, tab.lease === lease, tab.mode == .survey,
                      tab.sort == sort, tab.reverse == reverse, tab.customSortSlot == slot, tab.canReviewPhotos,
                      tab.captureGeneration == generation, tab.survey.frames == current,
                      rowChange.grouping === tab.survey.grouping,
                      tab.arrangementFolderIdentity == folder, !tab.isLoading, !isQuitting else { return }
                let frames = Self.arrangementCaptures(tab.captures, replacing: tab.arrangementReplacements).frames
                var next: ReviewArrangement
                if let before { next = before }
                else {
                    let all = tab.survey.folderOrder
                    let byID = Dictionary(uniqueKeysWithValues: frames.map { ($0.id, $0) })
                    next = ReviewArrangement(captures: (reverse ? Array(all.reversed()) : all).compactMap { byID[$0.id] })
                }
                guard let ids = next.arrangeSurvey(order, captures: frames, reversed: reverse) else { return }
                tab.cancelPendingReviewPosition()
                tab.sort = .arrangement
                tab.arrangementFolder = folder
                installArrangement(next, frames: frames, ids: ids, in: tab)
                var history = recordArrangementAction(before: before, after: next, in: tab, folder: folder)
                rowChange.apply(.redo)
                history.change.surveyRows = rowChange
                history.change.surveySort = sort
                history.change.surveyReverse = reverse
                history.change.surveyCustomSlot = slot
                saveArrangement(next, for: folder, history: history)
                changeFilters()
            } catch {
                if !Task.isCancelled { notice = "Couldn’t open the saved arrangement. \(error.localizedDescription)" }
            }
        }
        tab.arrangementTask = task
        return true
    }

    func flushArrangementSaves() async -> Bool {
        for (folder, arrangement) in pendingArrangements where arrangementWrites[folder] == nil {
            saveArrangement(arrangement, for: folder)
        }
        while let write = arrangementWrites.values.first { await write.value }
        return pendingArrangements.isEmpty
    }

    /// A recovered receipt may be the first thing we see after reopening a
    /// folder. Its previous revisions can still be in the Mac's saved order.
    func retainServerArrangement(_ revisions: [String: String], in tab: ReviewTab) async {
        guard !revisions.isEmpty, serverReview?.tab === tab, let folder = tab.arrangementFolderIdentity else { return }
        await tab.arrangementTask?.value
        var saved: ReviewArrangement?
        if tab.arrangement == nil, pendingArrangements[folder] == nil {
            do { saved = try await arrangementStore.load(for: folder) }
            catch {
                notice = "Couldn’t open the saved arrangement. \(error.localizedDescription)"
                return
            }
        }
        guard serverReview?.tab === tab, tab.arrangementFolderIdentity == folder,
              var arrangement = tab.arrangement ?? pendingArrangements[folder] ?? saved else { return }
        let updates = Dictionary(uniqueKeysWithValues: revisions.map {
            ("revision/" + $0.key, "revision/" + $0.value)
        })
        guard arrangement.replaceVerifiedImages(updates) else { return }
        tab.arrangementTask?.cancel()
        tab.arrangementTask = nil
        tab.arrangementLoading = false
        tab.requestedArrangementGeneration = nil
        tab.arrangementFolder = folder
        tab.arrangement = arrangement
        tab.arrangementGeneration = nil
        saveArrangement(arrangement, for: folder)
    }

    // A saved arrangement can exist even when this tab opened using Filename.
    func prepareArrangementForEmbedding(in tab: ReviewTab, lease: FolderLease) async {
        guard tab.arrangement == nil, tab.canReviewPhotos, let folder = tab.arrangementFolderIdentity else { return }
        await tab.arrangementTask?.value
        guard !Task.isCancelled, tab.lease === lease, tab.arrangement == nil else { return }
        let stored: ReviewArrangement?
        if let pending = pendingArrangements[folder] {
            stored = pending
        } else {
            stored = try? await arrangementStore.load(for: folder)
        }
        guard !Task.isCancelled, tab.lease === lease, tab.canReviewPhotos, tab.arrangementFolderIdentity == folder,
              tabs.contains(where: { $0 === tab }), tab.arrangement == nil,
              let arrangement = pendingArrangements[folder] ?? stored else { return }
        tab.arrangementFolder = folder
        tab.arrangement = arrangement
    }

    func retainArrangementAfterEmbedding(
        original: PhotoFile, published: PhotoFile, capture: PhotoCapture, in tab: ReviewTab, lease: FolderLease
    ) {
        guard let folder = tab.arrangementFolder, folder == tab.arrangementFolderIdentity, tab.lease === lease,
              tab.canReviewPhotos,
              tabs.contains(where: { $0 === tab }), let current = tab.byID[capture.id],
              var arrangement = tab.arrangement, original.kind.isImage,
              published.url == original.url, published.kind == original.kind else { return }
        let originals = capture.files.filter { $0.kind.isImage }
        let currentImages = current.files.filter { $0.kind.isImage }
        guard originals.contains(original),
              currentImages == originals || currentImages == originals.map({ $0 == original ? published : $0 }),
              arrangement.replaceVerifiedImage(in: capture.id, from: Self.arrangementIdentity(original),
                                               to: Self.arrangementIdentity(published)) else { return }
        tab.arrangementTask?.cancel()
        tab.arrangementTask = nil
        tab.requestedArrangementGeneration = nil
        tab.arrangementGeneration = nil
        tab.arrangementLoading = false
        tab.arrangement = arrangement
        // A scan already in flight can still carry the original descriptor.
        tab.arrangementReplacements[original] = published
        saveArrangement(arrangement, for: folder)
    }

    private func installArrangement(
        _ arrangement: ReviewArrangement, frames: [ReviewArrangement.Capture], ids: [String], in tab: ReviewTab
    ) {
        tab.arrangement = arrangement
        tab.arrangementCaptures = frames
        tab.arrangementIDs = ids
        tab.arrangementGeneration = tab.captureGeneration
        if tab.sort == .arrangement {
            updateVisible(in: tab)
        }
    }

    private func recordArrangementAction(before: ReviewArrangement?, after: ReviewArrangement, in tab: ReviewTab,
                                         folder: String) -> ArrangementWrite {
        let history = layoutHistory(in: tab)
        let action = history.begin("photo arrangement", leases: [tab.lease], targets: [])
        return ArrangementWrite(history: history, action: action,
                                change: ReviewArrangementChange(folder: folder, before: before, after: after))
    }

    private func replayingArrangement(in tab: ReviewTab) -> Bool {
        guard case .arrangement(let change) = layoutHistory(in: tab).replaying?.effect else { return false }
        return change.folder == tab.arrangementFolderIdentity
    }

    private func arrangementTabs(for folder: String) -> [ReviewTab] {
        if let remote = serverReview?.tab, remote.arrangementFolderIdentity == folder { return [remote] }
        return tabs.filter { $0.arrangementFolderIdentity == folder }
    }

    func replayHistoryArrangement(_ change: ReviewArrangementChange, direction: ReviewHistoryDirection) async throws {
        let openTabs = arrangementTabs(for: change.folder)
        for tab in openTabs { await tab.arrangementTask?.value }
        await arrangementWrites[change.folder]?.value
        guard pendingArrangements[change.folder] == nil else {
            throw HandoffAdmissionError(reason: "The arrangement has an unsaved change.")
        }
        let before = direction == .undo ? change.after : change.before
        let after = direction == .undo ? change.before : change.after
        let restored = try await arrangementStore.restore(
            after, replacing: before, for: change.folder, includingArrivals: openTabs.first?.arrangement
        )
        for tab in arrangementTabs(for: change.folder) {
            if let prior = change.surveySort {
                tab.sort = direction == .undo ? prior : .arrangement
                tab.reverse = change.surveyReverse
                tab.customSortSlot = change.surveyCustomSlot
            }
            if let restored {
                tab.arrangementFolder = change.folder
                if change.before == nil, direction == .redo, tab.sort == .filename { tab.sort = .arrangement }
                let frames = Self.arrangementCaptures(tab.captures, replacing: tab.arrangementReplacements).frames
                installArrangement(restored, frames: frames, ids: restored.orderedIDs(in: frames), in: tab)
            } else {
                resetArrangement(in: tab)
                if tab.sort == .arrangement {
                    tab.sort = .filename
                    updateVisible(in: tab)
                }
            }
            if change.surveySort != nil, tab.sort != .arrangement {
                updateVisible(in: tab)
                synchronizeCustomSort(in: tab)
            }
        }
    }

    private func saveArrangement(_ arrangement: ReviewArrangement, for folder: String,
                                 history: ArrangementWrite? = nil) {
        if let history { arrangementUndoWrites[folder, default: []].append(history) }
        pendingArrangements[folder] = arrangement
        guard arrangementWrites[folder] == nil else { return }
        arrangementWrites[folder] = Task { [weak self, arrangementStore] in
            guard let self else { return }
            defer { arrangementWrites[folder] = nil }
            while let snapshot = pendingArrangements[folder] {
                let histories = arrangementUndoWrites.removeValue(forKey: folder) ?? []
                do {
                    var stored = histories.isEmpty ? nil : try await arrangementStore.load(for: folder)
                    try await arrangementStore.save(snapshot, for: folder)
                    if !histories.isEmpty, try await arrangementStore.load(for: folder) != snapshot {
                        throw CocoaError(.fileWriteUnknown)
                    }
                    for write in histories {
                        let change = write.change
                        let verified = ReviewArrangementChange(folder: folder, before: stored, after: change.after,
                                                              surveySort: change.surveySort, surveyReverse: change.surveyReverse,
                                                              surveyCustomSlot: change.surveyCustomSlot,
                                                              surveyRows: change.surveyRows)
                        write.history.finish(write.action, with: .arrangement(verified))
                        stored = change.after
                    }
                    if pendingArrangements[folder] == snapshot { pendingArrangements[folder] = nil }
                } catch {
                    for write in histories + (arrangementUndoWrites.removeValue(forKey: folder) ?? []) {
                        write.history.finish(write.action, with: nil)
                    }
                    notice = "Couldn’t save the arrangement. \(error.localizedDescription)"
                    return
                }
            }
        }
    }

    nonisolated private static func arrangementCaptures(
        _ captures: [PhotoCapture], replacing replacements: [PhotoFile: PhotoFile]
    ) -> (frames: [ReviewArrangement.Capture], stillObserved: [PhotoFile: PhotoFile]) {
        var stillObserved = [PhotoFile: PhotoFile]()
        let frames = captures.map { capture in
            var identities = Set<String>()
            for file in capture.files where file.kind.isImage {
                var current = file
                while let replacement = replacements[current] {
                    stillObserved[current] = replacement
                    current = replacement
                }
                identities.insert(arrangementIdentity(current))
            }
            return ReviewArrangement.Capture(id: capture.id, imageIdentities: identities)
        }
        return (frames, stillObserved)
    }

    nonisolated private static func arrangementIdentity(_ file: PhotoFile) -> String {
        file.physicalIdentity ?? "revision/\(file.revision)"
    }
}
