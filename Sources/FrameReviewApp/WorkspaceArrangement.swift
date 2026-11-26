import FrameReviewCore
import Foundation

extension Workspace {
    func resetArrangement(in tab: ReviewTab) {
        tab.arrangementTask?.cancel()
        tab.arrangementTask = nil
        tab.arrangementFolder = nil
        tab.arrangementGeneration = nil
        tab.requestedArrangementGeneration = nil
        tab.arrangement = nil
        tab.arrangementCaptures = []
        tab.arrangementIDs = []
        tab.arrangementLoading = false
    }

    func synchronizeArrangement(in tab: ReviewTab) {
        guard tab.sort == .arrangement || tab.arrangement != nil,
              let folder = tab.arrangementFolderIdentity, !tab.isLoading else { return }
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
                    let frames = Self.arrangementCaptures(captures)
                    var arrangement = previous ?? ReviewArrangement(captures: frames)
                    let ids = previous == nil ? frames.map(\.id) : arrangement.reconcile(with: frames)
                    return (arrangement, frames, ids)
                }
                let (arrangement, frames, ids) = await withTaskCancellationHandler {
                    await worker.value
                } onCancel: {
                    worker.cancel()
                }
                try Task.checkCancellation()
                guard tab.lease === lease, tab.arrangementFolder == folder, tab.captureGeneration == generation,
                      tab.canReviewPhotos else { return }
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
        tab.id == activeID && tab.canReviewPhotos && !tab.isLoading && !tab.arrangementLoading
            && !hasReviewModal && !isQuitting && !tab.visible.isEmpty && tab.arrangementFolderIdentity != nil
    }

    func makeArrangement(in tab: ReviewTab) {
        guard canMakeArrangement(in: tab), let folder = tab.arrangementFolderIdentity else { return }
        let visible = tab.visible
        let identities = Self.arrangementCaptures(tab.captures)
        let idsByCapture = Dictionary(uniqueKeysWithValues: identities.map { ($0.id, $0) })
        let ordered = visible.map(\.id) + identities.lazy.filter { tab.position[$0.id] == nil }.map(\.id)
        let arrangement = ReviewArrangement(captures: ordered.compactMap { idsByCapture[$0] })
        tab.cancelPendingReviewPosition()
        tab.sort = .arrangement
        tab.reverse = false
        tab.arrangementFolder = folder
        installArrangement(arrangement, frames: identities, ids: ordered, in: tab)
        saveArrangement(arrangement, for: folder)
        changeFilters()
    }

    func canReorderArrangement(in tab: ReviewTab) -> Bool {
        tab.sort == .arrangement && tab.arrangementGeneration == tab.captureGeneration && tab.arrangement != nil
            && canMakeArrangement(in: tab)
    }

    @discardableResult
    func moveArrangement(_ ids: Set<String>, to boundary: Int, in tab: ReviewTab) -> Bool {
        guard canReorderArrangement(in: tab), let folder = tab.arrangementFolder,
              var arrangement = tab.arrangement,
              let ordered = arrangement.move(ids, to: boundary, visible: tab.visible.map(\.id),
                                             captures: tab.arrangementCaptures, reversed: tab.reverse) else { return false }
        tab.cancelPendingReviewPosition()
        installArrangement(arrangement, frames: tab.arrangementCaptures, ids: ordered, in: tab)
        saveArrangement(arrangement, for: folder)
        return true
    }

    func flushArrangementSaves() async -> Bool {
        for (folder, arrangement) in pendingArrangements where arrangementWrites[folder] == nil {
            saveArrangement(arrangement, for: folder)
        }
        while let write = arrangementWrites.values.first { await write.value }
        return pendingArrangements.isEmpty
    }

    private func installArrangement(
        _ arrangement: ReviewArrangement, frames: [ReviewArrangement.Capture], ids: [String], in tab: ReviewTab
    ) {
        tab.arrangement = arrangement
        tab.arrangementCaptures = frames
        tab.arrangementIDs = ids
        tab.arrangementGeneration = tab.captureGeneration
        if tab.sort == .arrangement {
            tab.updateVisible(marks: saved.marks, ratings: ratings, labels: portableLabels, knownLabelIDs: knownLabelIDs)
        }
    }

    private func saveArrangement(_ arrangement: ReviewArrangement, for folder: String) {
        pendingArrangements[folder] = arrangement
        guard arrangementWrites[folder] == nil else { return }
        arrangementWrites[folder] = Task { [weak self, arrangementStore] in
            guard let self else { return }
            defer { arrangementWrites[folder] = nil }
            while let snapshot = pendingArrangements[folder] {
                do {
                    try await arrangementStore.save(snapshot, for: folder)
                    if pendingArrangements[folder] == snapshot { pendingArrangements[folder] = nil }
                } catch {
                    notice = "Couldn’t save the arrangement. \(error.localizedDescription)"
                    return
                }
            }
        }
    }

    nonisolated private static func arrangementCaptures(_ captures: [PhotoCapture]) -> [ReviewArrangement.Capture] {
        captures.map { capture in
            let identities = capture.files.lazy.filter { $0.kind.isImage }.map { file in
                file.physicalIdentity ?? "revision/\(file.revision)"
            }
            return ReviewArrangement.Capture(id: capture.id, imageIdentities: Set(identities))
        }
    }
}
