import FrameReviewCore
import Foundation

struct FocusedMetadataRequest: Equatable {
    let captureID: String
    let revision: String
    let token = UUID()
}

struct MetadataDraftRevision: Equatable {
    let verified: String
    var awaitingScanFrom: String? = nil

    func matches(_ signature: String) -> Bool {
        verified == signature || awaitingScanFrom == signature
    }
}

extension XMPReviewMarks {
    var knownLabel: KnownLabel? { unreadable.contains(.label) ? nil : KnownLabel(portable: label) }
}

typealias ReviewMarkRead = XMPReviewMarks
typealias ReviewMarkBatchReader = @MainActor ([PhotoCapture]) async throws -> [ReviewMarkRead?]

private struct ReviewMarkReadRequest {
    let capture: PhotoCapture
    let signature: String
    let writeGeneration: Int
}

private struct PendingReviewMark {
    let request: ReviewMarkReadRequest
    let mark: ReviewMarkRead
}

@MainActor
private final class MainActorBox<Value> {
    var value: Value
    init(_ value: Value) { self.value = value }
}

extension Workspace {
    func setMetadataReadOrder(_ order: MetadataReadOrder) {
        guard preferences.metadataReadOrder != order else { return }
        preferences.metadataReadOrder = order
        savePreferences()
        if !exports.isWorking { exports.draft?.metadataReadOrder = order }
        if let draft = dialog as? IngestDraft, canEditTransferDraft(draft) {
            for work in draft.ingestSourceWork.values { work.task.cancel() }
            draft.ingestSourceWork.removeAll()
            for index in draft.ingestSources.indices { draft.ingestSources[index].gpsReports.removeAll() }
            draft.invalidateMetadataPlan()
            prepareIngestSources(draft)
            refreshIngestGPSLocations(draft)
        }
        metadataReads.clear()
        serverReview?.metadataReadOrderChanged()
        for tab in tabs {
            cancelAllReviewMarks(in: tab)
            if tab.usesFolderReviewMarks { loadAllReviewMarks(tab) }
            // A previously selected custom sort can keep its result while Filename is active.
            if let result = tab.customSortResult, let sort = try? result.preset.compiled(),
               sort.needsEditorialMetadata || sort.needsMarks || sort.needsCrop {
                tab.customSortResult = nil
            }
            if tab.sort == .custom {
                cancelCustomSort(in: tab)
                synchronizeCustomSort(in: tab)
            }
        }
        loadFocusedMetadata(force: true)
        if let scope = selectionMetadataScope, selectionMetadataSession(for: scope)?.isDirty != true {
            reloadSelectionMetadata(in: scope)
        }
    }

    private func readReviewMarkBatch(_ captures: [PhotoCapture], forEditWith order: MetadataReadOrder? = nil) async throws -> [ReviewMarkRead?] {
        if let reviewMarkBatchOverride { return try await reviewMarkBatchOverride(captures) }
        return try await ratingReader.readReviewMarks(for: captures, readOrder: order ?? preferences.metadataReadOrder,
                                                       forEdit: order != nil)
    }

    // Test reservations at acceptance. A rename, export or Trash request
    // that arrived later is already waiting for the earlier autosave.
    func metadataWriteProblem(for capture: PhotoCapture, in tab: ReviewTab,
                              finishingAcceptedEdit: Bool = false) -> String? {
        if !finishingAcceptedEdit {
            if let block = pendingMutationBlock(for: capture.id) { return block }
            if exports.reservation?.blocksMetadata(for: capture.primary.url) == true { return "Wait for Export to finish." }
        }
        guard tab.canReviewPhotos, tab.canWrite else {
            return tab.isDriveDisconnected ? "The photo’s drive is disconnected." : "Metadata needs a writable folder."
        }
        if capture.hasAmbiguousCompanions { return "Check ambiguous companion files." }
        return transferBlock(for: capture, afterAcceptedCommands: true) ?? sidecarWriteProblem(for: capture)
    }

    func canWriteMetadata(for capture: PhotoCapture, in tab: ReviewTab, finishingAcceptedEdit: Bool = false) -> Bool {
        metadataWriteProblem(for: capture, in: tab, finishingAcceptedEdit: finishingAcceptedEdit) == nil
    }

    func markWriteProblem(for capture: PhotoCapture, in tab: ReviewTab) -> String? {
        guard let source = photoSource(for: tab) else { return "Connect to the server." }
        return source.markProblem(for: capture, in: tab)
    }

    func markProblem(for capture: PhotoCapture, in tab: ReviewTab) -> String? {
        if let problem = metadataWriteProblem(for: capture, in: tab) { return "\(capture.filename). \(problem)" }
        if let draft = draftStore.draft(for: capture.id), draft.isDirty, !draft.matches(capture) {
            return "\(capture.filename). \(XMPStoreError.sourceChanged.localizedDescription)"
        }
        return nil
    }

    /// Resolve the targets and display the intention now. Only a toggle needs
    /// the previous tag, read in order after earlier commands have settled.
    @discardableResult
    func registerReviewMark(
        _ value: ReviewMarkValue?, for targets: [PhotoCapture], in tab: ReviewTab, mode: ReviewMode,
        clearingFolder: Bool = false
    ) -> Task<Void, Never>? {
        guard !targets.isEmpty else { return nil }
        for capture in targets {
            if let reason = markWriteProblem(for: capture, in: tab) {
                if targets.count == 1 { notice = reason }
                else { reportMetadataSaveIssue(reason, at: capture.primary.url) }
                return nil
            }
        }
        guard let source = photoSource(for: tab) else { return nil }
        let visible = value ?? .tag(MetadataMarkValue.toggledTag(targets.map { marksStore.entry(for: $0.id).displayedTag }))
        return source.submitReviewMark(value, visible: visible, targets: targets, tab: tab,
                                       mode: mode, clearingFolder: clearingFolder)
    }

    func markChangesSelection(_ visible: ReviewMarkValue, targets: [PhotoCapture], in tab: ReviewTab,
                              mode: ReviewMode, inspecting: Bool, holdFrame: Bool) -> Bool {
        if holdFrame { return false }
        if inspecting, preferences.autoAdvance, visible.rating != nil || visible.tag != nil,
           tab.navigationTarget(by: 1, surfaceMode: mode) != nil { return true }
        if let picked = visible.tag, tab.mode == .survey || tab.scope.filtersByTag {
            var projected = marksStore.displaySnapshot
            for capture in targets { projected[capture.id, default: LocalMark()].picked = picked }
            return selectionMetadataScopeChanges(in: tab, marks: projected)
        }
        return visible.hidesFrame(in: tab) && targets.contains {
            tab.position[$0.id] != nil && (tab.selection.contains($0.id) || hasPendingEditorialPaste(for: $0.id))
        }
    }

    func submitReviewMark(_ value: ReviewMarkValue?, visible: ReviewMarkValue, targets: [PhotoCapture],
                          tab: ReviewTab, mode: ReviewMode, clearingFolder: Bool) -> Task<Void, Never>? {
        guard let first = targets.first else { return nil }
        let lease = tab.lease
        let inspecting = targets.count == 1 && activeTab === tab && !tab.usesThumbnailSelection(in: mode)
            && tab.focused(in: mode)?.id == first.id
        let holdFrame = inspecting && !clearingFolder && !preferences.autoAdvance
        if deferPhotoCommand(retaining: targets, in: tab,
                             when: markChangesSelection(visible, targets: targets, in: tab, mode: mode,
                                                        inspecting: inspecting, holdFrame: holdFrame),
                             resume: { [weak self, weak tab] current in
            guard let self, let tab else { return }
            self.registerReviewMark(value, for: current, in: tab, mode: mode, clearingFolder: clearingFolder)
        }) { return nil }
        for photo in targets { finishMetadataAutosave(for: photo.id) }
        let policy = preferences.metadataWriteMode
        let order = preferences.metadataReadOrder
        let field = visible.fieldName
        let name = targets.count > 1 ? "\(field) changes on \(targets.count) photos" : "\(field) change"
        let jobID = UUID()
        let history = beginReviewAction(name, leases: [lease], targets: Set(targets.map(\.id)), id: jobID)
        let command = PendingMetadataEdit(.save(history.id, policy), captures: targets)
        let markState = MainActorBox<(mark: ReviewMarkValue, captures: [Int: PhotoCapture], outsideEdited: Set<Int>)>((visible, [:], []))
        let markOverride: (@Sendable ([PhotoCapture], MetadataReadOrder) async throws -> [XMPReviewMarks?])? = reviewMarkBatchOverride.map { custom in
            { @Sendable captures, _ in try await custom(captures) }
        }
        let hooks = makeMetadataWriteHooks(
            in: tab,
            lease: lease,
            onPreWrite: { _ in
                if tab.lease === lease, tab.isDriveDisconnected {
                    throw HandoffAdmissionError(reason: "The photo’s drive is disconnected.")
                }
            },
            onMarkResolved: { [self] resolvedCore, changes in
                if case .tag(let picked) = resolvedCore { markState.value.mark = .tag(picked) }
                if !changes.isEmpty { prepareMetadataReviewAction(history, captures: changes) }
            },
            onBatchProgress: { [self] event, plannedTargets in
                await receiveMarkProgress(event, mark: markState.value.mark, targets: plannedTargets, state: markState,
                                          readOrder: order, history: history, lease: lease, tab: tab)
            },
            readMarksOverride: markOverride,
            onTagsRead: { [self] pairs in
                guard order == preferences.metadataReadOrder else { return }
                for (photo, marks) in pairs {
                    marksStore.setPortableTag(marks.tagged, for: photo.id, version: metadataSignature(photo))
                }
            },
            fallbackTag: { [self] photo in
                marksStore.entry(for: photo.id).localMark?.picked ?? false
            },
            onFinished: { [self] result, _ in
                var changed = false
                let currentPhotos = command.captures
                for photo in currentPhotos where marksStore.finishQueuedMark(history.id, for: photo.id) {
                    changed = true
                    if var draft = draftStore.draft(for: photo.id), draft.matches(photo),
                       !marksStore.entry(for: photo.id).hasNewerPendingRating(than: nil),
                       draft.value.rating != draft.baseline.rating {
                        draft.value.rating = draft.baseline.rating
                        draftStore.setDraft(draft, for: photo.id)
                    }
                }
                if changed, tab.lease === lease { updateAfterMark(in: tab, refresh: true, advance: nil) }
                if let prepError = result.preparationError {
                    let failedOutcome = result.outcomes.first { $0.detail != nil } ?? result.outcomes.first { $0.status.needsAttention }
                    let affected = currentPhotos.first { !metadataSaves.worker.failedWrites(for: $0.id).isEmpty }
                        ?? failedOutcome.flatMap { outcome in currentPhotos.first { $0.id == outcome.id } }
                        ?? currentPhotos[0]
                    guard metadataSaves.interruptedSidecars[affected.id] == nil else { return }
                    let path = policy.writesSidecar(for: affected) ? affected.sidecar : policy.projectionTargets(in: affected).first?.url ?? affected.primary.url
                    if !result.stopped { marksStore.setError(prepError, for: affected.id) }
                    if currentPhotos.count == 1, !result.stopped {
                        reportMetadataSaveIssue(prepError, at: path, jobID: jobID)
                    } else {
                        await reportMetadataPreparationFailure(result, workflow: .saveMetadata, destination: path)
                    }
                } else if currentPhotos.count > 1 {
                    await finishMetadataBatch(result, folder: lease.url, workflow: .saveMetadata)
                } else if result.stopped {
                    showJobOutcome(JobStatus(id: jobID, workflow: .saveMetadata, phase: .stopped,
                                             destination: currentPhotos[0].primary.url.path, message: "Metadata save stopped."))
                }
            }
        )
        let task = registerMetadataWork(command, history: history, hooks: hooks) { workerHooks in
            metadataSaves.worker.submitMark(
                jobID: jobID, value: value?.coreValue, captures: targets, folder: lease.url,
                policy: policy, readOrder: order, clearingFolder: clearingFolder,
                recorder: history.recorder, hooks: workerHooks
            )
        }
        presentMark(visible, command: history.id, targets: targets, tab: tab, mode: mode,
                    clearingFolder: clearingFolder, inspecting: inspecting, holdFrame: holdFrame)
        return task
    }

    func presentMark(_ visible: ReviewMarkValue, command: UUID, targets: [PhotoCapture], tab: ReviewTab,
                     mode: ReviewMode, clearingFolder: Bool, inspecting: Bool, holdFrame: Bool) {
        for photo in targets { marksStore.showQueuedMark(visible, command: command, for: photo.id) }
        let advance: MarkAdvance = inspecting ? .focusedFrame : .removedSelection
        if inspecting { tab.cancelPendingReviewPosition() }
        if holdFrame, mode != .survey { tab.holdFocusedFrame() }
        if visible.tag == nil, tab.sort == .custom, (try? tab.customSortPreset?.compiled().needsMarks) == true {
            synchronizeCustomSort(in: tab, forceRefresh: true)
        }
        switch visible {
        case .tag(let picked):
            if mode == .survey, !clearingFolder, !picked { tab.removeFromSelection(Set(targets.map(\.id))) }
            refreshTagProjection(in: tab, surfaceMode: mode, advance: clearingFolder ? nil : advance)
        case .rating:
            updateAfterMark(in: tab, refresh: tab.usesRatings, advance: advance,
                            surfaceMode: mode, willHide: visible.hidesFrame(in: tab))
        case .label:
            if tab.usesColors {
                updateAfterMark(in: tab, refresh: true, advance: .removedSelection, surfaceMode: mode)
            }
        }
    }

    // While a group is in Details, keep the focused photo ready for
    // inspection. A single editor always needs its own photo's draft.
    private var metadataReadPhoto: PhotoCapture? {
        editingPhoto ?? focusedCapture
    }

    // A recovery popover can take key-window status. Read the photo in its
    // originating window and check that same target when the read completes.
    private func metadataReadPhoto(in window: ReviewWindow?) -> PhotoCapture? {
        if let window { return editingPhoto(in: window) }
        return metadataReadPhoto
    }

    func loadFocusedMetadata(force: Bool = false, advancing: Bool = false, in window: ReviewWindow? = nil) {
        publishPreviewTargets()
        dismissEmptyPastesLeavingFocus()
        if let tab = activeTab, let photo = editingPhoto(in: window),
           let paste = selectionMetadataState.failedPastes[photo.id], paste.capture.matchesEditTarget(photo),
           editorialPastes[photo.id] == nil, draftStore.draft(for: photo.id)?.isDirty != true {
            paste.tabID = tab.id
            paste.capture = photo
            paste.origin = window.map { reviewMode(for: $0) } ?? activeReviewMode
            editorialPastes[photo.id] = selectionMetadataState.failedPastes.removeValue(forKey: photo.id)
        }
        finishMetadataAutosavesLeavingFocus()
        if let serverReview {
            cancelFocusedMetadata()
            serverReview.requestTargetFields()
            return
        }
        guard let capture = metadataReadPhoto(in: window), let lease = activeTab?.lease,
              permitsFocusedMetadataRead(for: capture.id) else {
            cancelFocusedMetadata()
            return
        }
        let version = metadataSignature(capture)
        let order = preferences.metadataReadOrder
        // Rapid browsing can cancel this read before an editor ever needs a session.
        let session = draftStore.existingSession(for: capture.id)
        if let draft = session?.draft, draft.isDirty {
            if !draft.matches(capture) {
                marksStore.setError(XMPStoreError.sourceChanged.localizedDescription, for: capture.id)
            }
            cancelFocusedMetadata()
            return
        } else if !force, let session, session.readableDraft(for: capture) != nil,
                  let revision = session.revision, revision.matches(version),
                  marksStore.error(for: capture.id) == nil {
            if revision.verified == version, revision.awaitingScanFrom != nil {
                session.revision = MetadataDraftRevision(verified: version)
            }
            cancelFocusedMetadata()
            return
        }
        if !force, focusedMetadataRequest?.captureID == capture.id,
           focusedMetadataRequest?.revision == version { return }

        cancelFocusedMetadata()
        let request = FocusedMetadataRequest(captureID: capture.id, revision: version)
        focusedMetadataRequest = request
        let writeGeneration = metadataSaves.generation(for: capture.id)
        let priorRead = force ? nil : metadataReads.take(capture, lease: lease, workspace: self)
        // Only a cold read for rapid Fit browsing can wait. Keep prepared reads and edits immediate.
        let pause = !force && !advancing && priorRead == nil && captionFocusRequest == nil
            && previewPresentation.isActive && previewSession?.isSteppingFit == true
            ? previewSession?.navigationKeys.pause : nil
        focusedMetadataTask = Task.immediate { [weak self] in
            guard let self else { return }
            defer {
                withExtendedLifetime(lease) {}
                if focusedMetadataRequest == request {
                    focusedMetadataRequest = nil
                    focusedMetadataTask = nil
                }
            }
            @MainActor func currentCapture() -> PhotoCapture? {
                guard !Task.isCancelled, focusedMetadataRequest == request, activeTab?.lease === lease,
                      let current = metadataReadPhoto(in: window), current.id == capture.id,
                      metadataSignature(current) == version, permitsFocusedMetadataRead(for: capture.id),
                      metadataSaves.generation(for: capture.id) == writeGeneration else { return nil }
                return current
            }
            do {
                if let pause {
                    await pause.value
                    guard currentCapture() != nil else { return }
                }
                let review: XMPReviewMetadata
                if let priorRead, let cached = await priorRead.value() {
                    // A sidecar can change while the read is in flight. Let the scan
                    // resolve changed companions before making the new photo editable.
                    guard await MetadataReadCache.filesAreCurrent(capture) else {
                        guard currentCapture() != nil, let tab = activeTab else { return }
                        scheduleRefresh(tab, change: .files([capture.filename]), immediately: true)
                        return
                    }
                    review = cached
                } else {
                    if priorRead != nil, currentCapture() == nil { return }
                    review = try await focusedMetadataReader.readReviewMetadata(for: capture, readOrder: order)
                }
                guard currentCapture() != nil else { return }
                ReviewTrace.record("metadata_read_resumed")
                let snapshot = review.snapshot
                let values = review.values
                let id = capture.id
                _ = recordSidecarWriteProblem(from: review, for: id)
                guard draftStore.draft(for: id)?.isDirty != true else { return }
                draftStore.setDraft(MetadataDraft(capture: capture, snapshot: snapshot, baseline: values, value: values), for: id)
                draftStore.session(for: id).revision = MetadataDraftRevision(verified: version)
                if review.hasUnreadableJPEGIPTC {
                    marksStore.setError("Could not read legacy IPTC in this JPEG.", for: id)
                } else {
                    marksStore.removeError(for: id)
                }
                if let tab = activeTab, publishReviewMarks(review.marks, for: id, version: version, in: tab) {
                    updateAfterMark(in: tab, refresh: true, advance: nil)
                }
            } catch is CancellationError {
                return
            } catch {
                guard currentCapture() != nil else { return }
                marksStore.setError(error.localizedDescription, for: capture.id)
            }
        }
    }

    private func permitsFocusedMetadataRead(for id: String) -> Bool {
        !marksStore.isWriting(id) || metadataSaves.batchSidecarsReady.contains(id)
    }

    private func cancelFocusedMetadata() {
        focusedMetadataTask?.cancel()
        focusedMetadataTask = nil
        focusedMetadataRequest = nil
    }

    func resetMetadataReadsAfterReauthorization(in tab: ReviewTab) {
        cancelAllReviewMarks(in: tab)
        if tab.id == activeID {
            metadataReads.clear()
            cancelFocusedMetadata()
        }
    }

    func cancelAllReviewMarks(in tab: ReviewTab) {
        tab.allRatingsTask?.cancel()
        tab.allRatingsTask = nil
        tab.needsReviewMarkRefresh = false
        tab.metadataLoading = false
    }

    func loadReleasedReviewMarks(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        for tab in tabs where tab.usesFolderReviewMarks {
            if ids.contains(where: { id in
                tab.byID[id].map { ratingVersions[id] != metadataSignature($0) } ?? false
            }) {
                loadAllReviewMarks(tab)
            }
        }
    }

    func loadAllReviewMarks(_ tab: ReviewTab) {
        guard !tab.isRemote else { return }
        if tab.allRatingsTask != nil {
            // Let completed batches stand. Recheck the latest capture list once this pass has drained.
            tab.needsReviewMarkRefresh = true
            return
        }
        guard tab.captures.contains(where: { ratingVersions[$0.id] != metadataSignature($0) }) else { return }
        tab.metadataLoading = true
        let lease = tab.lease
        tab.allRatingsTask = Task(priority: .utility) { [weak self, weak tab] in
            guard let self, let tab, !Task.isCancelled, tab.lease === lease else { return }
            repeat {
                tab.needsReviewMarkRefresh = false
                await readReviewMarks(tab.captures, in: tab, viewportOnly: false)
            } while !Task.isCancelled && tab.lease === lease && tab.needsReviewMarkRefresh
            guard !Task.isCancelled, tab.lease === lease else { return }
            tab.allRatingsTask = nil
            tab.metadataLoading = false
            let previousPhoto = metadataReadPhoto?.id
            // An overlapping tab can fill the shared cache while this pass is waiting for its reader.
            updateVisible(in: tab)
            resolveReviewPosition(in: tab)
            if tab.id == activeID, metadataReadPhoto?.id != previousPhoto { loadFocusedMetadata() }
        }
    }

    func loadViewportReviewMarks(_ captures: [PhotoCapture], in tab: ReviewTab) async {
        if tab.isRemote {
            // A prefetched thumbnail can display without a foreground image request.
            guard !Task.isCancelled, let server = serverReview, server.tab === tab else { return }
            server.requestViewportFields(captures.compactMap { tab.byID[$0.id] == $0 ? $0.id : nil })
            return
        }
        await readReviewMarks(captures, in: tab, viewportOnly: true)
    }

    private func readReviewMarks(_ captures: [PhotoCapture], in tab: ReviewTab, viewportOnly: Bool) async {
        let lease = tab.lease
        let order = preferences.metadataReadOrder
        defer { withExtendedLifetime(lease) {} }

        func isCurrent() -> Bool {
            !Task.isCancelled && tab.lease === lease && preferences.metadataReadOrder == order
                && (!viewportOnly || (tab.id == activeID && !tab.metadataLoading))
        }

        var ready: [PendingReviewMark] = []
        var nextPublication = ContinuousClock.now
        let publicationInterval: Duration = .milliseconds(120)
        let batchSize = 16
        #if FRAME_REVIEW_PROFILE_PREVIEW
        ReviewLatencyProfile.record("review_marks_pass", key: viewportOnly ? 1 : 0, count: captures.count)
        #endif
        for start in stride(from: 0, to: captures.count, by: batchSize) {
            guard isCurrent() else { return }
            let batch = captures[start..<min(start + batchSize, captures.count)].compactMap { capture
                -> ReviewMarkReadRequest? in
                let signature = metadataSignature(capture)
                guard ratingVersions[capture.id] != signature, !marksStore.isWriting(capture.id),
                      tab.byID[capture.id].map({ metadataSignature($0) }) == signature else { return nil }
                return ReviewMarkReadRequest(capture: capture, signature: signature,
                                             writeGeneration: metadataSaves.generation(for: capture.id))
            }
            if batch.isEmpty {
                // A follow-up can cross thousands of already cached captures without an I/O suspension.
                if start % 512 == 0 {
                    await Task.yield()
                    guard isCurrent() else { return }
                }
            } else {
                let readingIDs = batch.map { $0.capture.id }
                let readToken = marksStore.beginRead(readingIDs)
                defer { marksStore.endRead(readingIDs, token: readToken) }
                #if FRAME_REVIEW_PROFILE_PREVIEW
                let readStarted = DispatchTime.now().uptimeNanoseconds
                #endif
                guard let marks = try? await readReviewMarkBatch(batch.map(\.capture)) else { break }
                guard isCurrent() else { return }
                #if FRAME_REVIEW_PROFILE_PREVIEW
                ReviewLatencyProfile.record("review_marks_batch", index: start, key: viewportOnly ? 1 : 0,
                                            duration: DispatchTime.now().uptimeNanoseconds - readStarted, count: batch.count)
                #endif
                for (request, mark) in zip(batch, marks) {
                    if let mark { ready.append(PendingReviewMark(request: request, mark: mark)) }
                }
            }
            if !ready.isEmpty, ContinuousClock.now >= nextPublication {
                publishReviewMarks(ready, in: tab)
                ready.removeAll(keepingCapacity: true)
                nextPublication = .now + publicationInterval
            }
        }
        if isCurrent(), !ready.isEmpty { publishReviewMarks(ready, in: tab) }
    }

    /// The grid and inspector publish the same independently readable fields.
    /// Leave an unknown value untouched and keep the revision eligible for a later read.
    @discardableResult
    private func publishReviewMarks(_ read: ReviewMarkRead, for id: String, version: String, in tab: ReviewTab? = nil) -> Bool {
        let entry = marksStore.entry(for: id)
        let previousRating = entry.rating
        let previousLabel = entry.savedLabel
        if !read.unreadable.contains(.rating) { marksStore.setRating(read.rating ?? 0, for: id) }
        if let label = read.knownLabel { marksStore.setLabel(label, for: id) }
        let tagChanged: Bool
        if read.unreadable.contains(.tag) {
            marksStore.invalidateTagRead(for: id)
            tagChanged = false
        } else {
            tagChanged = marksStore.setPortableTag(read.tagged, for: id, version: version)
        }
        ratingVersions[id] = read.unreadable.isEmpty ? version : nil
        guard let tab else { return false }
        return (tagChanged && (tab.scope.filtersByTag || tab.mode == .survey))
            || ratingChangesProjection(from: previousRating, to: entry.rating, in: tab)
            || colorChangesProjection(from: previousLabel, to: entry.savedLabel, local: entry.localMark?.label ?? .none, in: tab)
    }

    private func publishReviewMarks(_ pending: [PendingReviewMark], in tab: ReviewTab) {
        #if FRAME_REVIEW_PROFILE_PREVIEW
        let started = DispatchTime.now().uptimeNanoseconds
        #endif
        var needsProjection = false
        for result in pending {
            let request = result.request
            let id = request.capture.id
            guard !marksStore.isWriting(id), ratingVersions[id] != request.signature,
                  tab.byID[id].map({ metadataSignature($0) }) == request.signature else { continue }
            guard metadataSaves.generation(for: id) == request.writeGeneration else {
                if tab.allRatingsTask != nil { tab.needsReviewMarkRefresh = true }
                continue
            }
            if publishReviewMarks(result.mark, for: id, version: request.signature, in: tab) { needsProjection = true }
        }
        if needsProjection {
            let previousPhoto = metadataReadPhoto?.id
            updateVisible(in: tab)
            if tab.id == activeID, metadataReadPhoto?.id != previousPhoto { loadFocusedMetadata() }
        }
        #if FRAME_REVIEW_PROFILE_PREVIEW
        ReviewLatencyProfile.record("review_marks_publish", key: needsProjection ? 1 : 0,
                                    duration: DispatchTime.now().uptimeNanoseconds - started, count: pending.count)
        #endif
    }

    private func ratingChangesProjection(from old: Int?, to new: Int?, in tab: ReviewTab) -> Bool {
        (tab.sort == .rating && (old ?? 0) != (new ?? 0))
            || tab.includesRating(old) != tab.includesRating(new)
    }

    private func colorChangesProjection(from old: KnownLabel?, to new: KnownLabel?, local: LocalLabel, in tab: ReviewTab) -> Bool {
        guard old != new, tab.usesColors else { return false }
        if tab.sort == .colorClass,
           LocalLabel.effectiveClass(portable: old?.portable, local: local) != LocalLabel.effectiveClass(portable: new?.portable, local: local) {
            return true
        }
        return tab.includesColor(old, local: local) != tab.includesColor(new, local: local)
    }

    private func retireLocalLabel(for id: String) -> Bool {
        guard var mark = marksStore.entry(for: id).localMark, mark.label != .none else { return false }
        mark.label = .none
        marksStore.setLocalMark(mark, for: id)
        return true
    }

    func updateMetadata(_ capture: PhotoCapture, edit: (inout XMPMetadata) -> Void) {
        guard !capture.hasAmbiguousCompanions, !handoffAdmissionCaptureIDs.contains(capture.id),
              var draft = inspectorDraft(for: capture) else { return }
        let previousCaption = draft.value.caption
        edit(&draft.value)
        if draft.value.caption != previousCaption, let caption = draft.value.caption {
            draft.value.caption = normalizeCaptionLineEndings(caption)
        }
        if draft.value.label == "" { draft.value.label = nil }
        draft.value.iptc = draft.value.iptc.compactMapValues(\.nonemptyEdit)
        draftStore.recordEdits(draft, for: capture.id)
    }

    func inspectorDraft(for capture: PhotoCapture) -> MetadataDraft? {
        let session = draftStore.session(for: capture.id)
        _ = session.isDirty
        _ = session.baseline
        _ = session.invalidKeywordInput
        guard let draft = session.readableDraft(for: capture) else { return nil }
        guard draft.isDirty || session.revision?.matches(metadataSignature(capture)) == true else { return nil }
        return draft
    }

    private func certifyDraftWrite(for capture: PhotoCapture, sidecarRevision: String?) {
        let previous = metadataSignature(capture)
        // The published sidecar can only carry forward metadata read against these same image revisions.
        guard draftStore.session(for: capture.id).revision?.matches(previous) == true else { return }
        let verified = metadataSignature(capture, sidecarRevision: sidecarRevision)
        draftStore.session(for: capture.id).revision = MetadataDraftRevision(verified: verified, awaitingScanFrom: previous)
    }

    /// The old inspector values no longer describe the whole sidecar. A pending
    /// edit still needs its original snapshot to detect a change to its own field.
    private func invalidateAfterOutsideEdit(_ id: String, original: XMPSnapshot) {
        if var draft = draftStore.draft(for: id), draft.isDirty {
            draft.snapshot = original
            draftStore.setDraft(draft, for: id)
        } else {
            setMetadataDraft(nil, for: id)
        }
        draftStore.session(for: id).revision = nil
        ratingVersions[id] = nil
        marksStore.invalidateTagRead(for: id)
        invalidateReadSelectionMetadata(for: id)
    }

    func publishMetadataImageRevision(_ updated: PhotoFile, replacing original: PhotoFile, for id: String,
                                      in origin: ReviewTab? = nil, workerAlreadyAdvanced: Bool = false) {
        let update: @Sendable (PhotoCapture) -> PhotoCapture = { $0.replacingFile(original, with: updated) }
        advanceHandoffPhoto(id, updating: update, workerAlreadyAdvanced: workerAlreadyAdvanced)
        if let paste = editorialPastes[id] { paste.capture = update(paste.capture) }
        let request = draftStore.autosaves[id]
        if let request { request.capture = update(request.capture) }
        for command in metadataSaves.fileCommands.values {
            if let snapshot = command.provisionalAutosaves[id] {
                snapshot.request.capture = update(snapshot.request.capture)
            }
        }
        let affectedTabs = if let tab = origin ?? request?.tab, !tabs.contains(where: { $0 === tab }) { tabs + [tab] } else { tabs }
        for tab in affectedTabs {
            guard let previous = tab.byID[id], previous.files.contains(original) else { continue }
            tab.publishMetadataImage(updated, replacing: original, captureID: id)
            guard let current = tab.byID[id] else { continue }
            if var draft = draftStore.draft(for: id), draft.matches(previous) {
                draft.capture = current
                setMetadataDraft(draft, for: id)
                let oldSignature = metadataSignature(previous)
                if let version = draftStore.session(for: id).revision, version.matches(oldSignature) {
                    let oldPrefix = metadataSignature(previous, sidecarRevision: nil)
                    if version.verified.hasPrefix(oldPrefix) {
                        let suffix = String(version.verified.dropFirst(oldPrefix.count))
                        let newSignature = metadataSignature(current, sidecarRevision: suffix)
                        draftStore.session(for: id).revision = MetadataDraftRevision(verified: newSignature,
                                                                  awaitingScanFrom: metadataSignature(current))
                    }
                }
            }
            let before = metadataSignature(previous), after = metadataSignature(current)
            if ratingVersions[id] == before { ratingVersions[id] = after }
            marksStore.advanceTagRead(for: id, from: before, to: after)
        }
    }

    func reloadMetadata(_ capture: PhotoCapture, in window: ReviewWindow? = nil) {
        if let window, editingPhoto(in: window) != capture { return }
        guard !marksStore.isWriting(capture.id) else { return }
        cancelMetadataAutosave(for: capture.id)
        metadataSaves.advance(capture.id)
        setMetadataDraft(nil, for: capture.id)
        draftStore.session(for: capture.id).revision = nil
        marksStore.removeError(for: capture.id)
        loadFocusedMetadata(force: true, in: window)
    }

    func interruptedSidecar(forJobID jobID: UUID) -> InterruptedSidecarWrite? {
        metadataSaves.interruptedSidecars.values.first { $0.id == jobID }
    }

    func canCheckInterruptedSidecar(forJobID jobID: UUID) -> Bool {
        guard let write = interruptedSidecar(forJobID: jobID) else { return false }
        let openTab = tabs.first { $0.lease.url == write.folder && $0.byID[write.capture.id] != nil }
        guard metadataSaves.recoveryLeases[write.id] != nil || openTab?.lease != nil else { return false }
        return !marksStore.entry(for: write.capture.id).isPending
    }

    @discardableResult
    func checkInterruptedSidecar(_ write: InterruptedSidecarWrite) -> Task<Void, Never>? {
        let capture = write.capture
        let id = capture.id
        guard metadataSaves.interruptedSidecars[id]?.id == write.id else { return nil }
        let openTab = tabs.first(where: { $0.lease.url == write.folder && $0.byID[id] != nil })
        guard let lease = metadataSaves.recoveryLeases[write.id] ?? openTab?.lease ?? FolderLease.droppedFolder(write.folder),
              marksStore.beginWrite(id) else { return nil }
        metadataSaves.retainRecoveryLease(lease, for: write.id)
        metadataSaves.sidecarCheckWrites[id] = write
        let readOrder = preferences.metadataReadOrder
        let coreTask = metadataSaves.worker.verifyInterruptedSidecar(write, readOrder: readOrder)
        let task = Task {
            defer {
                withExtendedLifetime(lease) {}
                metadataSaves.sidecarChecks.removeValue(forKey: id)
                metadataSaves.sidecarCheckWrites.removeValue(forKey: id)
                marksStore.endWrite(id)
            }
            switch await coreTask.value {
            case .success(let outcome):
                let proof = outcome.proof
                let verified = outcome.capture
                // Filter open tabs for UI projection only; real disk identity was already verified by Core.
                let matchingTabs = tabs.filter {
                    $0.lease.url == write.folder && $0.byID[id].map { capture.matchesEditTarget($0) } == true
                }
                let currentSidecar = capture.files.first { $0.kind == .xmp }
                let update: @Sendable (PhotoCapture) -> PhotoCapture = { $0.publishingSidecar(proof.sidecar, replacing: currentSidecar) }
                for affectedTab in matchingTabs { affectedTab.publishMetadataCapture(id, updating: update) }
                advanceHandoffMetadataCapture(id, updating: update, workerAlreadyAdvanced: true)

                let review = proof.review
                let latest = draftStore.draft(for: id)
                let retained = latest.map { draft in
                    let baseline = write.writtenDraftValue ?? draft.baseline
                    return InspectorEdits(from: baseline, to: draft.value).applying(to: review.values)
                }
                let paste = editorialPastes[id]
                paste?.capture = verified
                paste?.expectedSidecarVersion = review.snapshot.version
                if latest != nil || !matchingTabs.isEmpty {
                    setMetadataDraft(MetadataDraft(capture: verified, snapshot: review.snapshot, baseline: review.values,
                                                   value: paste == nil ? retained ?? review.values : review.values,
                                                   invalidKeywordInput: latest?.invalidKeywordInput), for: id)
                    let signature = metadataSignature(verified)
                    draftStore.session(for: id).revision = MetadataDraftRevision(verified: signature)
                }
                let signature = metadataSignature(verified)
                if matchingTabs.isEmpty {
                    _ = publishReviewMarks(review.marks, for: id, version: signature, in: nil)
                } else {
                    for affectedTab in matchingTabs {
                        if publishReviewMarks(review.marks, for: id, version: signature, in: affectedTab) {
                            updateAfterMark(in: affectedTab, refresh: true, advance: nil)
                        }
                    }
                }
                if review.snapshot.hasExplicitLabel, retireLocalLabel(for: id) { saveWorkspace() }
                metadataSaves.syncFromWorker(captureIDs: [id], marks: marksStore)
                marksStore.removeError(for: id)
                let images = write.embedding?.remaining.map(\.image.url) ?? []
                let saved = "\(MetadataReadOrder.Source.sidecar.title) saved"
                if outcome.remainingEmbedding != nil, let first = images.first {
                    let message = "\(saved). Embedding was not attempted."
                    reportMetadataSaveIssue(message, at: first, jobID: write.id)
                } else if write.batch {
                    metadataSaves.pruneRecoveryLease(for: write.id)
                    recordJobLog(jobID: write.id, workflow: .batchMetadata, step: saved,
                                 message: "\(saved). The rest of the batch was left as recorded.",
                                 affectedPath: capture.sidecar.path)
                } else {
                    metadataSaves.pruneRecoveryLease(for: write.id)
                    editorialPastes[id] = nil
                    showJobOutcome(JobStatus(id: write.id, workflow: .saveMetadata, phase: .done,
                                           destination: capture.sidecar.path, message: "\(saved)."))
                }
            case .failure(let error):
                reportMetadataSaveIssue(error.localizedDescription, at: capture.sidecar, jobID: write.id)
            }
        }
        metadataSaves.sidecarChecks[id] = task
        return task
    }

    @discardableResult
    func recheckMetadataVersion(_ capture: PhotoCapture, in window: ReviewWindow? = nil) -> Task<Void, Never>? {
        let id = capture.id
        guard let tab = activeTab, editingPhoto(in: window) == capture, !capture.hasAmbiguousCompanions,
              let draft = draftStore.draft(for: id), draft.isDirty,
              !marksStore.isWriting(id) else { return nil }
        let lease = tab.lease
        guard draft.matches(capture) else {
            marksStore.setError(XMPStoreError.sourceChanged.localizedDescription, for: id)
            return nil
        }
        let generation = metadataSaves.advance(id)
        return Task {
            defer { withExtendedLifetime(lease) {} }
            @MainActor func isCurrentRecheck() -> Bool {
                metadataSaves.generation(for: id) == generation && !marksStore.isWriting(id)
                    && tab.lease === lease && tabs.contains { $0 === tab }
            }
            do {
                let review = try await metadata.readReviewMetadata(for: capture, requiresExistingSidecar: false,
                                                                  readOrder: preferences.metadataReadOrder)
                guard isCurrentRecheck(), let initialDraft = draftStore.draft(for: id) else { return }
                guard let current = tab.byID[id], initialDraft.matches(current), capture.matchesEditTarget(current) else {
                    marksStore.setError(XMPStoreError.sourceChanged.localizedDescription, for: id)
                    return
                }
                let imagesCurrent = await Task.detached(priority: .utility) {
                    current.files.allSatisfy { !$0.kind.isImage || $0.isCurrent() }
                }.value
                guard isCurrentRecheck(), let draft = draftStore.draft(for: id) else { return }
                guard let latestCurrent = tab.byID[id], latestCurrent == current, draft.matches(latestCurrent),
                      capture.matchesEditTarget(latestCurrent), imagesCurrent else {
                    marksStore.setError(XMPStoreError.sourceChanged.localizedDescription, for: id)
                    return
                }
                if let problem = recordSidecarWriteProblem(from: review, for: id) {
                    marksStore.setError(problem, for: id)
                    return
                }
                let newBaseline = review.values
                let rebased = draft.edits.applying(to: newBaseline)
                draftStore.setDraft(
                    MetadataDraft(capture: current, snapshot: review.snapshot, baseline: newBaseline, value: rebased,
                                  invalidKeywordInput: draft.invalidKeywordInput), for: id
                )
                let version = metadataSignature(current)
                draftStore.session(for: id).revision = MetadataDraftRevision(verified: version)
                marksStore.removeError(for: id)
                if publishReviewMarks(review.marks, for: id, version: version, in: tab) {
                    updateAfterMark(in: tab, refresh: true, advance: nil)
                }
            } catch {
                if isCurrentRecheck() { marksStore.setError(error.localizedDescription, for: id) }
            }
        }
    }

    func saveMetadata(
        _ capture: PhotoCapture, advance: Bool = false, surfaceMode: ReviewMode? = nil,
        direction: Int = 1,
        onAdvance: (@MainActor (String) -> Void)? = nil
    ) {
        guard let tab = activeTab else { return }
        saveMetadata(capture, in: tab, advance: advance, surfaceMode: surfaceMode,
                     direction: direction, onAdvance: onAdvance)
    }

    func saveMetadata(
        _ capture: PhotoCapture, in tab: ReviewTab, advance: Bool = false, surfaceMode: ReviewMode?,
        direction: Int = 1, aheadOfBarrier: UUID? = nil, onAdvance: (@MainActor (String) -> Void)? = nil
    ) {
        if let server = serverReview, server.tab === tab {
            let mode = surfaceMode ?? activeReviewMode
            if advance {
                server.saveAndAdvance(capture, in: mode, direction: direction, onAdvance: onAdvance)
            } else if server.draftTargets == [capture.id] {
                server.applyMetadata()
            }
            return
        }
        let paste = editorialPastes[capture.id]
        guard canWriteMetadata(for: capture, in: tab, finishingAcceptedEdit: hasScheduledMetadataAutosave(for: capture)),
              let draft = draftStore.draft(for: capture.id),
              draft.invalidKeywordInput == nil, paste?.draft.canApply != false, paste.map({ !needsHiddenReview($0.draft) }) != false else { return }
        guard draft.matches(capture) else {
            marksStore.setError(XMPStoreError.sourceChanged.localizedDescription, for: capture.id)
            return
        }
        if let paste, paste.tabID != tab.id || paste.capture != capture {
            marksStore.setError(XMPStoreError.sourceChanged.localizedDescription, for: capture.id)
            return
        }
        let id = capture.id
        let session = draftStore.session(for: id)
        let edits = paste?.draft.checkedEdits ?? session.editsToSave
        let followsWrite = metadataSaves.hasAdmission(for: id)
        let sourceMode = surfaceMode ?? tab.mode
        func moveToDestination() {
            guard advance, activeTab === tab, tab.editingTarget(in: sourceMode).photo?.id == id,
                  let next = advanceMetadata(in: tab, from: id, surfaceMode: sourceMode, direction: direction)
            else { return }
            // Navigation is synchronous. The focused loader owns verification of
            // prepared reads, and preserves any unsaved text at the destination.
            loadFocusedMetadata(force: draftStore.hasDraft(for: next), advancing: true)
            onAdvance?(next)
        }
        if edits.isEmpty {
            if !advance, !marksStore.isWriting(id), let record = retryableInspectorWrite(for: capture) {
                retryInspectorWrite(record, for: capture, in: tab)
            } else if advance, inspectorDraft(for: capture) != nil, marksStore.error(for: id) == nil {
                moveToDestination()
            }
            return
        }
        guard !marksStore.isWriting(id) || (followsWrite && (paste?.canFollowMark(in: marksStore) ?? !session.unsent.isEmpty)) else { return }
        let patch = edits.patch
        let historyName = patch.caption == .unchanged || paste != nil ? "metadata edit" : "caption edit"
        let scheduled = takeMetadataAutosaveHistory(for: capture, in: tab)
        let history = scheduled ?? beginReviewAction(historyName, leases: [tab.lease], targets: [id])
        history.name = historyName
        submitInspectorSaveDraft(
            capture, in: tab, sourceMode: sourceMode, draft: draft, edits: edits, paste: paste,
            history: history, policy: preferences.metadataWriteMode, readOrder: preferences.metadataReadOrder,
            aheadOfBarrier: aheadOfBarrier, advance: advance, moveToDestination: moveToDestination
        )
    }

    func submitFrozenInspectorSave(
        _ capture: PhotoCapture, in tab: ReviewTab, surfaceMode: ReviewMode,
        draft: MetadataDraft, edits: InspectorEdits, history: ReviewHistoryAction,
        policy: MetadataWritePolicy, readOrder: MetadataReadOrder, aheadOfBarrier: UUID?
    ) {
        let id = capture.id
        let followsWrite = metadataSaves.hasAdmission(for: id)
        guard !edits.isEmpty, !marksStore.isWriting(id) || followsWrite else {
            reviewUndoHistory.finish(history, with: nil)
            return
        }
        let patch = edits.patch
        history.name = patch.caption == .unchanged ? "metadata edit" : "caption edit"
        let session = draftStore.session(for: id)
        let reverted = session.retainRevertsAfterCopy(edits, baseline: draft.baseline)
        submitInspectorSaveDraft(
            capture, in: tab, sourceMode: surfaceMode, draft: draft, edits: edits, paste: nil,
            history: history, policy: policy, readOrder: readOrder,
            aheadOfBarrier: aheadOfBarrier, advance: false, moveToDestination: {}
        )
        if reverted, draftStore.autosaves[id] == nil {
            scheduleMetadataAutosave(capture, in: tab, surfaceMode: surfaceMode)
        }
    }

    private func submitInspectorSaveDraft(
        _ capture: PhotoCapture, in tab: ReviewTab, sourceMode: ReviewMode,
        draft: MetadataDraft, edits: InspectorEdits, paste: SingleEditorialPaste?,
        history: ReviewHistoryAction, policy: MetadataWritePolicy, readOrder: MetadataReadOrder,
        aheadOfBarrier: UUID?, advance: Bool, moveToDestination: @escaping @MainActor () -> Void
    ) {
        let id = capture.id
        let session = draftStore.session(for: id)
        let lease = tab.lease
        let patch = edits.patch
        if paste != nil {
            // Hand the checked paste to the same editor that tracks typing
            // after a direct Save. Its completion must preserve newer text.
            editorialPastes[id] = nil
            var displayed = draft
            displayed.value = edits.applying(to: draft.value)
            setMetadataDraft(displayed, for: id)
        }
        session.submit(edits, id: history.id)
        checkpointInspectorUndo(captureID: id)
        let command = PendingMetadataEdit(.save(history.id, policy), captures: [capture])
        ReviewTrace.record("metadata_save_queued")
        let pasteInput = paste.map {
            EditorialPasteInput(snapshot: $0.clipboard.snapshot, expectedSidecarVersion: $0.expectedSidecarVersion)
        }
        let initialExpected = edits.applying(to: draft.baseline)
        let input = InspectorSaveInput(
            capture: capture,
            patch: patch,
            baseline: draft.snapshot,
            writtenDraftValue: paste == nil ? initialExpected : nil,
            paste: pasteInput,
            policy: policy,
            readOrder: readOrder
        )
        let saveState = MainActorBox<(write: CaptureMetadataSidecarResult?, capture: PhotoCapture, source: MetadataDraft, expected: XMPMetadata, effectiveBaseline: XMPSnapshot)>((nil, capture, draft, initialExpected, draft.snapshot))
        let hooks = makeMetadataWriteHooks(
            in: tab,
            lease: lease,
            onPreWrite: { [self] photos in
                prepareMetadataReviewAction(history, captures: photos)
                ReviewTrace.record("metadata_save_started")
                let current = photos[0]
                let currentSource = session.draft.flatMap { $0.matches(current) ? $0 : nil } ?? draft
                saveState.value.capture = current
                saveState.value.source = currentSource
                saveState.value.expected = edits.applying(to: currentSource.baseline)
            },
            onInspectorBaseline: { rebased in
                saveState.value.effectiveBaseline = rebased
            },
            onBatchProgress: { [self] event, targets in
                let target = targets[0]
                let currentID = target.capture.id
                switch event {
                case .committed(_, let write):
                    saveState.value.write = write
                    let savedCapture = write.imageOnlyCapture ?? target.capture
                    let latestCapture = write.publishingSidecar(in: savedCapture, reviewed: target.capture)
                    saveState.value.capture = latestCapture
                    paste?.capture = latestCapture
                    paste?.expectedSidecarVersion = write.snapshot.version
                    certifyDraftWrite(for: savedCapture, sidecarRevision: write.sidecarRevision)
                    if write.previousVersion != saveState.value.effectiveBaseline.version {
                        invalidateAfterOutsideEdit(currentID, original: saveState.value.effectiveBaseline)
                    }
                case .projected(_, _, let updated):
                    saveState.value.capture = updated
                    paste?.capture = updated
                case .verified(_, let write):
                    session.finish(history.id)
                    if target.write.needsOrderedRead || readOrder != preferences.metadataReadOrder {
                        await rereadInspectorWrite(write, latestCapture: saveState.value.capture, target: target,
                                                   expected: saveState.value.expected, paste: paste, partial: false,
                                                   readOrder: preferences.metadataReadOrder, in: tab, mode: sourceMode)
                    } else {
                        await displayInspectorWrite(write, latestCapture: saveState.value.capture, target: target,
                                                    source: saveState.value.source, expected: saveState.value.expected,
                                                    paste: paste, in: tab, mode: sourceMode)
                    }
                case .failed(_, let outcome, let error):
                    receiveMetadataFailure(error, outcome: outcome, target: target, id: history.id, lease: lease, batch: false)
                    if let write = saveState.value.write, outcome.status == .partial || (error as? MetadataProjectionFailure)?.record.imageOnly == false {
                        session.finish(history.id)
                        await rereadInspectorWrite(
                            write, latestCapture: saveState.value.capture, target: target,
                            expected: saveState.value.expected, paste: paste, partial: true, readOrder: readOrder, in: tab, mode: sourceMode
                        )
                    } else if outcome.status == .conflict || outcome.status == .failed || outcome.status == .uncertain {
                        await captureConflictSnapshot(for: saveState.value.capture, proposed: saveState.value.expected,
                                                      editedFields: patch.writtenTemplateFields, readOrder: readOrder)
                    }
                case .checked, .writing: break
                }
            },
            onFinished: { [self] result, _ in
                let current = saveState.value.capture
                let currentID = current.id
                session.finish(history.id)
                if let paste, !result.isSuccessful {
                    if var latest = draftStore.draft(for: currentID), latest.matches(current),
                       latest.value == saveState.value.expected {
                        latest.value = latest.baseline
                        setMetadataDraft(latest, for: currentID)
                    }
                    if activeTab === tab, tab.editingTarget(in: paste.origin).photo == current,
                       editorialPastes[currentID] == nil, draftStore.draft(for: currentID)?.isDirty != true {
                        editorialPastes[currentID] = paste
                    } else {
                        selectionMetadataState.failedPastes[currentID] = paste
                    }
                }
                if readOrder != preferences.metadataReadOrder {
                    draftStore.session(for: currentID).revision = nil
                    ratingVersions[currentID] = nil
                    invalidateReadSelectionMetadata(for: currentID)
                }
                if result.isSuccessful {
                    if let paste {
                        rememberMetadataPaste(paste.clipboard, edits: edits)
                    }
                    marksStore.setConflict(nil, for: currentID)
                } else if let prepError = result.preparationError {
                    marksStore.setError(prepError, for: currentID)
                    if result.outcomes.first?.status == .conflict
                        || prepError == XMPStoreError.conflict.localizedDescription
                        || prepError == XMPStoreError.sourceChanged.localizedDescription {
                        let expected = edits.applying(to: (draftStore.draft(for: currentID) ?? draft).baseline)
                        await captureConflictSnapshot(for: current, proposed: expected,
                                                      editedFields: patch.writtenTemplateFields, readOrder: readOrder)
                    }
                    reportMetadataSaveIssue(prepError,
                                            at: policy.writesSidecar(for: current) ? current.sidecar : current.primary.url,
                                            jobID: history.id)
                }
            }
        )
        registerMetadataWork(command, history: history, advancing: advance, hooks: hooks) { workerHooks in
            metadataSaves.worker.submitInspectorSave(
                jobID: history.id, input: input, folder: lease.url,
                recorder: history.recorder, aheadOfBarrier: aheadOfBarrier, hooks: workerHooks
            )
        }
        moveToDestination()
    }

    private func displayInspectorWrite(
        _ write: CaptureMetadataSidecarResult, latestCapture: PhotoCapture, target: MetadataBatchTarget, source: MetadataDraft,
        expected: XMPMetadata, paste: SingleEditorialPaste?, in tab: ReviewTab, mode sourceMode: ReviewMode
    ) async {
        let capture = target.capture
        let id = capture.id
        let patch = target.patch
        let savedCapture = latestCapture
        let result = write.snapshot
        paste?.capture = latestCapture
        paste?.expectedSidecarVersion = result.version
        let latest = draftStore.draft(for: id)
        let pending = latest.map { InspectorEdits(from: expected, to: $0.value) } ?? [:]
        let entry = marksStore.entry(for: id)
        var displayedExpected = expected
        if entry.hasNewerPendingRating(than: nil), let queued = entry.displayedRating { displayedExpected.rating = queued }
        let updated = MetadataDraft(capture: savedCapture, snapshot: result, baseline: expected,
                                    value: pending.applying(to: displayedExpected), invalidKeywordInput: latest?.invalidKeywordInput)
        if draftStore.session(for: id).revision?.matches(metadataSignature(savedCapture)) != true {
            certifyDraftWrite(for: savedCapture, sidecarRevision: savedCapture.files.first(where: { $0.kind == .xmp })?.revision ?? write.sidecarRevision)
        }
        draftStore.setDraft(updated, for: id)
        if write.previousVersion != source.snapshot.version {
            invalidateAfterOutsideEdit(id, original: source.snapshot)
        }
        let writtenLabel = await writtenReviewLabel(result, applying: patch, to: savedCapture)
        let previousRating = entry.rating
        let rating = expected.rating ?? 0
        marksStore.setRating(rating, for: id)
        let labelChanged = writtenLabel.map { marksStore.setLabel($0.label, for: id) } ?? false
        if writtenLabel?.isExplicit == true, retireLocalLabel(for: id) { saveWorkspace() }
        let refilterLabel = labelChanged && tab.hasColorFilter
        let reorderLabel = labelChanged && tab.sort == .colorClass
        let refilterRating = ratingChangesProjection(from: previousRating, to: rating, in: tab)
        let effectiveRating = entry.displayedRating ?? rating
        let effectiveLabel = entry.reviewLabel ?? entry.savedLabel
        let willHideCurrent = (refilterLabel || refilterRating)
            && (!tab.includesRating(effectiveRating) || !tab.includesColor(effectiveLabel, local: entry.localMark?.label ?? .none))
        if refilterRating || refilterLabel || reorderLabel {
            let previousPhoto = metadataReadPhoto?.id
            updateVisible(in: tab, afterMark: willHideCurrent && tab.focus == id ? .removedSelection : nil, surfaceMode: sourceMode)
            if tab.id == activeID, metadataReadPhoto?.id != previousPhoto { loadFocusedMetadata() }
        }
    }

    private func captureConflictSnapshot(
        for capture: PhotoCapture, proposed: XMPMetadata, editedFields: Set<MetadataTemplateField>,
        readOrder: MetadataReadOrder
    ) async {
        let id = capture.id
        let generation = metadataSaves.generation(for: id)
        let snapshot: MetadataConflictSnapshot
        do {
            let review = try await metadata.readReviewMetadata(for: capture, requiresExistingSidecar: false, readOrder: readOrder)
            snapshot = .comparing(review: review, proposed: proposed, editedFields: editedFields)
        } catch {
            snapshot = .unknown(error.localizedDescription)
        }
        guard metadataSaves.generation(for: id) == generation else { return }
        marksStore.setConflict(snapshot, for: id)
    }

    private func rereadInspectorWrite(
        _ write: CaptureMetadataSidecarResult, latestCapture: PhotoCapture, target: MetadataBatchTarget,
        expected: XMPMetadata, paste: SingleEditorialPaste?, partial: Bool,
        readOrder: MetadataReadOrder, in tab: ReviewTab, mode sourceMode: ReviewMode
    ) async {
        let id = latestCapture.id
        paste?.capture = latestCapture
        paste?.expectedSidecarVersion = write.snapshot.version
        let readGeneration = metadataSaves.generation(for: id)
        let resolved: XMPReviewMetadata?
        let readError: String?
        do {
            resolved = try await metadata.readReviewMetadata(for: latestCapture, requiresExistingSidecar: false, readOrder: readOrder)
            readError = nil
        } catch {
            resolved = nil
            readError = error.localizedDescription
        }
        // Re-check current draft, capture identity, generation, and read order AFTER awaiting disk readback.
        let currentCapture = tabs.lazy.compactMap { $0.byID[id] }.first ?? latestCapture
        let latest = draftStore.draft(for: id)
        let pending = latest.map { InspectorEdits(from: expected, to: $0.value) } ?? [:]
        let conflictSnapshot = resolved.map {
            MetadataConflictSnapshot.comparing(review: $0, proposed: expected, editedFields: target.patch.writtenTemplateFields)
        } ?? .unknown(readError ?? "Current file metadata could not be read reliably.")
        guard let resolved,
              resolved.sidecarWriteError == nil,
              preferences.metadataReadOrder == readOrder,
              metadataSaves.generation(for: id) == readGeneration,
              currentCapture.matchesEditTarget(latestCapture) else {
            // Never stamp expected values as verified when readback failed, damaged, or became stale.
            // Preserve newer typing and keep the committed XMP snapshot only when still matching.
            if var draft = latest, draft.matches(latestCapture) {
                draft.capture = currentCapture.matchesEditTarget(latestCapture) ? currentCapture : latestCapture
                draft.snapshot = write.snapshot
                draftStore.setDraft(draft, for: id)
            }
            if let resolved, resolved.sidecarWriteError != nil {
                _ = recordSidecarWriteProblem(from: resolved, for: id)
            }
            if readError != nil || resolved?.sidecarWriteError != nil {
                marksStore.setConflict(conflictSnapshot, for: id)
            }
            draftStore.session(for: id).revision = nil
            ratingVersions[id] = nil
            marksStore.invalidateTagRead(for: id)
            return
        }
        if partial { marksStore.setConflict(conflictSnapshot, for: id) }
        let resolvedBaseline = resolved.values
        let entry = marksStore.entry(for: id)
        var baseValue = resolvedBaseline
        if entry.hasNewerPendingRating(than: nil), let queued = entry.displayedRating { baseValue.rating = queued }
        let updated = MetadataDraft(capture: currentCapture, snapshot: resolved.snapshot, baseline: resolvedBaseline,
                                    value: pending.applying(to: baseValue), invalidKeywordInput: latest?.invalidKeywordInput)
        draftStore.setDraft(updated, for: id)
        let signature = metadataSignature(currentCapture)
        draftStore.session(for: id).revision = resolved.marks.unreadable.isEmpty ? MetadataDraftRevision(verified: signature) : nil
        let activeTabMatch = tabs.contains(where: { $0 === tab }) ? tab : nil
        let needsProjection = publishReviewMarks(resolved.marks, for: id, version: signature, in: activeTabMatch)
        if needsProjection, let activeTabMatch {
            let previousPhoto = metadataReadPhoto?.id
            updateVisible(in: activeTabMatch, surfaceMode: sourceMode)
            if activeTabMatch.id == activeID, metadataReadPhoto?.id != previousPhoto { loadFocusedMetadata() }
        }
    }

    func reconcilePartialMarks(
        for capture: PhotoCapture, sidecarSnapshot: XMPSnapshot?, readOrder: MetadataReadOrder,
        commandID: UUID?, in tab: ReviewTab?
    ) async {
        let id = capture.id
        let readGeneration = metadataSaves.generation(for: id)
        let resolved = (try? await metadata.readReviewMarks(for: [capture], readOrder: readOrder))?.first ?? nil
        let currentCapture = tabs.lazy.compactMap { $0.byID[id] }.first ?? capture
        guard let resolved,
              preferences.metadataReadOrder == readOrder,
              metadataSaves.generation(for: id) == readGeneration,
              currentCapture.matchesEditTarget(capture) else {
            ratingVersions[id] = nil
            marksStore.invalidateTagRead(for: id)
            return
        }
        let signature = metadataSignature(currentCapture)
        let activeTabMatch = tab.flatMap { t in tabs.contains(where: { $0 === t }) ? t : nil }
        let needsProjection = publishReviewMarks(resolved, for: id, version: signature, in: activeTabMatch)
        if needsProjection, let activeTabMatch {
            updateAfterMark(in: activeTabMatch, refresh: true, advance: nil)
        }
        if var draft = draftStore.draft(for: id), draft.matches(currentCapture) {
            if let sidecarSnapshot { draft.snapshot = sidecarSnapshot }
            let entry = marksStore.entry(for: id)
            if !resolved.unreadable.contains(.rating) {
                draft.baseline.rating = resolved.rating
                draft.value.rating = entry.hasNewerPendingRating(than: commandID) ? entry.displayedRating : resolved.rating
            }
            if let label = resolved.knownLabel {
                let normalized = label.portable.flatMap { $0.isEmpty ? nil : $0 }
                let edited = draftStore.session(for: id).owns(.metadata(.label)) || draft.value.label != draft.baseline.label
                draft.baseline.label = normalized
                if !edited { draft.value.label = normalized }
            }
            if !resolved.unreadable.contains(.tag) {
                let tagValue = resolved.tagged.map { IPTCValue.text($0 ? "True" : "False") }
                draft.baseline.iptc[.photoMechanicTag] = tagValue
                draft.value.iptc[.photoMechanicTag] = tagValue
            }
            draftStore.setDraft(draft, for: id)
        }
    }

    private func advanceMetadata(in tab: ReviewTab, from id: String, surfaceMode: ReviewMode, direction: Int) -> String? {
        tab.advanceAfterCaption(from: id, surfaceMode: surfaceMode, direction: direction) { candidate in
            canAdvanceMetadata(to: candidate, in: tab)
        }
    }

    private func receiveMarkProgress(
        _ event: MetadataBatch.Progress, mark: ReviewMarkValue, targets: [MetadataBatchTarget],
        state: MainActorBox<(mark: ReviewMarkValue, captures: [Int: PhotoCapture], outsideEdited: Set<Int>)>, readOrder: MetadataReadOrder,
        history: ReviewHistoryAction, lease: FolderLease, tab: ReviewTab
    ) async {
        switch event {
        case .checked, .writing: break
        case .committed(let index, let write):
            let target = targets[index]
            let capture = target.capture
            let draft = draftStore.draft(for: capture.id)
            let saved = write.imageOnlyCapture ?? capture
            certifyDraftWrite(for: saved, sidecarRevision: write.sidecarRevision)
            let current = write.publishingSidecar(in: saved, reviewed: capture)
            state.value.captures[index] = current
            // Follow only the version this mark actually replaced. An intervening
            // outside edit must still conflict when the photographer applies the paste.
            if let paste = editorialPastes[capture.id], paste.capture == capture || paste.capture == current {
                paste.capture = current
                if paste.expectedSidecarVersion == write.previousVersion {
                    paste.expectedSidecarVersion = write.snapshot.version
                }
            }
            if let draft, draft.snapshot.version != write.previousVersion {
                state.value.outsideEdited.insert(index)
                invalidateAfterOutsideEdit(capture.id, original: draft.snapshot)
            } else if var existing = draft, existing.matches(current) {
                existing.capture = current
                existing.snapshot = write.snapshot
                draftStore.setDraft(existing, for: capture.id)
            }
            advanceSelectionBaselineForMark(replacing: capture, version: target.write.expectedVersion,
                                             with: current, snapshot: write.snapshot)
        case .projected(let index, let write, let updated):
            let capture = targets[index].capture
            let current = write.publishingSidecar(in: capture, reviewed: capture)
            state.value.captures[index] = updated
            advanceSelectionBaselineForMark(replacing: current, version: write.snapshot.version,
                                             with: updated, snapshot: write.snapshot)
        case .verified(let index, let write):
            let capture = targets[index].capture
            let saved = write.imageOnlyCapture ?? capture
            let current = state.value.captures[index] ?? write.publishingSidecar(in: saved, reviewed: capture)
            if targets[index].write.needsOrderedRead || readOrder != preferences.metadataReadOrder {
                await reconcilePartialMarks(for: current, sidecarSnapshot: nil, readOrder: preferences.metadataReadOrder,
                                            commandID: history.id, in: tab)
            } else {
                displaySavedMark(write.snapshot, mark: mark, commandID: history.id,
                                 outsideEdited: state.value.outsideEdited.contains(index), for: current)
            }
        case .failed(let index, let outcome, let error):
            receiveMetadataFailure(error, outcome: outcome, target: targets[index], id: history.id, lease: lease, batch: targets.count > 1)
            if outcome.status == .partial || (error as? MetadataProjectionFailure)?.record.imageOnly == false {
                let current = state.value.captures[index] ?? targets[index].capture
                let sidecarSnapshot = state.value.outsideEdited.contains(index) ? nil : draftStore.draft(for: current.id)?.snapshot
                await reconcilePartialMarks(for: current, sidecarSnapshot: sidecarSnapshot,
                                            readOrder: readOrder, commandID: history.id, in: tab)
            }
        }
    }

    func refreshMetadataAfterUndo(_ capture: PhotoCapture, review: XMPReviewMetadata) {
        let id = capture.id
        let version = metadataSignature(capture)
        let problem = recordSidecarWriteProblem(from: review, for: id)
        if draftStore.draft(for: id)?.isDirty != true {
            let values = review.values
            setMetadataDraft(MetadataDraft(capture: capture, snapshot: review.snapshot, baseline: values, value: values), for: id)
            draftStore.session(for: id).revision = MetadataDraftRevision(verified: version)
        }
        if let problem { marksStore.setError(problem, for: id) }
        else { marksStore.removeError(for: id) }
        publishReviewMarks(review.marks, for: id, version: version)
        invalidateReadSelectionMetadata(for: id)
    }

    private func displaySavedMark(_ snapshot: XMPSnapshot, mark: ReviewMarkValue, commandID: UUID,
                                  outsideEdited: Bool, for capture: PhotoCapture) {
        let id = capture.id
        let entry = marksStore.entry(for: id)
        switch mark {
        case .rating: marksStore.setRating(snapshot.metadata.rating ?? 0, for: id)
        case .label:
            marksStore.setLabel(KnownLabel(portable: snapshot.metadata.label ?? ""), for: id)
            if retireLocalLabel(for: id) { saveWorkspace() }
        case .tag(let tag): marksStore.setPortableTag(tag, for: id, version: metadataSignature(capture))
        }
        guard var draft = draftStore.draft(for: id), draft.matches(capture) else { return }
        if !outsideEdited { draft.snapshot = snapshot }
        switch mark {
        case .rating:
            draft.baseline.rating = snapshot.metadata.rating
            draft.value.rating = entry.hasNewerPendingRating(than: commandID) ? entry.displayedRating : snapshot.metadata.rating
        case .label:
            let edited = draftStore.session(for: id).owns(.metadata(.label)) || draft.value.label != draft.baseline.label
            draft.baseline.label = snapshot.metadata.label
            if !edited { draft.value.label = snapshot.metadata.label }
        case .tag:
            draft.baseline.iptc[.photoMechanicTag] = snapshot.metadata.iptc[.photoMechanicTag]
            draft.value.iptc[.photoMechanicTag] = snapshot.metadata.iptc[.photoMechanicTag]
        }
        draftStore.setDraft(draft, for: id)
    }

    @discardableResult
    func saveNamedCaptionTemplate(_ template: CaptionTemplate, named name: String,
                                  ingestLayout: MetadataTemplateLayout? = nil,
                                  ingestReverseGeocodesGPS: Bool? = nil) throws -> CaptionTemplatePreset {
        try templateLibrary.saveNamedCaptionTemplate(template, named: name, ingestLayout: ingestLayout,
                                                      ingestReverseGeocodesGPS: ingestReverseGeocodesGPS)
    }

    @discardableResult
    func renameNamedCaptionTemplate(_ id: UUID, to name: String) throws -> CaptionTemplatePreset {
        try templateLibrary.renameNamedCaptionTemplate(id, to: name)
    }

    func deleteNamedCaptionTemplate(_ id: UUID) throws {
        guard let preset = templateLibrary.namedPresets.first(where: { $0.id == id }) else {
            throw CaptionTemplateLibraryError.missing
        }
        let deletion = CaptionTemplateDeletion(preset, in: self)
        try deletion.apply(.redo, in: self)
        let action = beginReviewAction("Delete Template", leases: [], targets: [])
        reviewUndoHistory.finish(action, with: .templateDeletion(deletion))
    }

    func saveCurrentCaptionTemplate(_ template: CaptionTemplate) -> Bool {
        templateLibrary.saveCurrentCaptionTemplate(template)
    }

    func recordBatchTemplateMetadata(
        _ snapshot: XMPSnapshot, applying edit: MetadataProjectionRecipe, to capture: PhotoCapture,
        needsOrderedRead: Bool, effects: inout BatchTemplateMetadataEffects
    ) async {
        let patch = edit.patch
        if needsOrderedRead {
            if let marks = (try? await readReviewMarkBatch([capture]))?.first ?? nil {
                if !marks.unreadable.contains(.rating) { effects.ratings[capture.id] = marks.rating ?? 0 }
                if let label = marks.knownLabel {
                    effects.labels[capture.id] = WrittenReviewLabel(label: label, isExplicit: patch.label != .unchanged)
                }
                if !marks.unreadable.contains(.tag) { effects.tags.updateValue(marks.tagged, forKey: capture.id) }
            }
        } else {
            await recordWrittenMarks(snapshot, applying: edit, to: capture, effects: &effects)
        }
        if draftStore.draft(for: capture.id)?.isDirty != true {
            setMetadataDraft(nil, for: capture.id)
            draftStore.session(for: capture.id).revision = nil
        }
        metadataSaves.batchSidecarsReady.insert(capture.id)
    }

    private func recordWrittenMarks(_ snapshot: XMPSnapshot, applying edit: MetadataProjectionRecipe,
                                    to capture: PhotoCapture, effects: inout BatchTemplateMetadataEffects) async {
        let patch = edit.patch
        if patch.rating != .unchanged || edit.fractionalRating != nil { effects.ratings[capture.id] = snapshot.metadata.rating ?? 0 }
        if let label = await writtenReviewLabel(snapshot, applying: patch, to: capture) { effects.labels[capture.id] = label }
        if let tag = patch.iptc[.photoMechanicTag], tag != .unchanged {
            switch snapshot.metadata.iptc[.photoMechanicTag] {
            case .text(let value): effects.tags.updateValue(value.lowercased() == "true", forKey: capture.id)
            default: effects.tags.updateValue(nil, forKey: capture.id)
            }
        }
    }

    private func writtenReviewLabel(
        _ snapshot: XMPSnapshot, applying patch: XMPPatch, to capture: PhotoCapture
    ) async -> WrittenReviewLabel? {
        guard patch.label != .unchanged || patch.iptc[.photoMechanicColorClass] != nil else { return nil }
        if snapshot.hasExplicitLabel {
            return WrittenReviewLabel(label: KnownLabel(portable: snapshot.metadata.label ?? ""), isExplicit: true)
        }
        guard let colorClass = patch.iptc[.photoMechanicColorClass], colorClass != .unchanged,
              let result = (try? await readReviewMarkBatch([capture]))?.first ?? nil,
              let label = result.knownLabel else { return nil }
        // The reader also checks for an embedded label on either member of a RAW+JPEG pair.
        return WrittenReviewLabel(label: label, isExplicit: false)
    }

    func finishBatchTemplateMetadata(_ effects: BatchTemplateMetadataEffects, in tab: ReviewTab) {
        marksStore.mergeRatings(effects.ratings)
        var changedLabelIDs = Set<String>()
        var retiredLabels = false
        for (id, written) in effects.labels {
            if marksStore.setLabel(written.label, for: id) { changedLabelIDs.insert(id) }
            if written.isExplicit, retireLocalLabel(for: id) { retiredLabels = true }
        }
        let changedTagIDs = effects.tags.compactMap { id, value in
            marksStore.setPortableTag(value, for: id, version: tab.byID[id].map(metadataSignature)) ? id : nil
        }
        if retiredLabels { saveWorkspace() }
        for affectedTab in tabs {
            let refreshRatings = affectedTab.usesRatings
                && effects.ratings.keys.contains { affectedTab.byID[$0] != nil }
            let refreshLabels = affectedTab.usesColors
                && changedLabelIDs.contains { affectedTab.byID[$0] != nil }
            let refreshTags = (affectedTab.scope.filtersByTag || affectedTab.mode == .survey)
                && changedTagIDs.contains { affectedTab.byID[$0] != nil }
            guard refreshRatings || refreshLabels || refreshTags else { continue }
            updateVisible(in: affectedTab, afterMark: affectedTab === tab ? .removedSelection : nil)
        }
        if let id = metadataReadPhoto?.id, metadataSaves.batchSidecarsReady.contains(id) { loadFocusedMetadata() }
    }

    func knownTagCount(in tab: ReviewTab) -> Int? {
        guard !tab.isLoading, tab.canReviewPhotos else { return nil }
        if let server = serverReview, tab === server.tab {
            guard server.hasReadAllMarks else { return nil }
            return marksStore.knownTagCount(in: tab.captures) { server.rows[$0.id]?.revision ?? "" }
        }
        return marksStore.knownTagCount(in: tab.captures, version: metadataSignature)
    }

    /// Keep a known tag through our own unrelated edits only if we wrote over the
    /// exact sidecar that was read. An outside edit still needs a new read.
    func advanceTagRead(for capture: PhotoCapture, after commit: CaptureMetadataSidecarResult) {
        guard let sidecar = commit.sidecarFile,
              capture.files.first(where: { $0.kind == .xmp }) == commit.previousSidecar else { return }
        marksStore.advanceTagRead(for: capture.id, from: metadataSignature(capture),
                                  to: metadataSignature(capture, sidecarRevision: sidecar.revision))
    }

    private func metadataSignature(_ capture: PhotoCapture) -> String {
        metadataSignature(capture, sidecarRevision: capture.files.first { $0.kind == .xmp }?.revision)
    }

    private func metadataSignature(_ capture: PhotoCapture, sidecarRevision: String?) -> String {
        let paired = capture.isPair ? capture.raster?.revision ?? "" : ""
        return preferences.metadataReadOrder.rawValue + ":" + capture.primary.revision + ":" + paired + ":" + (sidecarRevision ?? "")
    }

    func sidecarWriteProblem(for capture: PhotoCapture) -> String? {
        if metadataSaves.interruptedSidecars[capture.id] != nil { return InterruptedSidecarWrite.message }
        guard capture.reviewSidecar != nil, let problem = sidecarWriteProblems[capture.id],
              capture.files.first(where: { $0.kind == .xmp })?.revision == problem.revision else { return nil }
        return problem.message
    }

    private func recordSidecarWriteProblem(from review: XMPReviewMetadata, for id: String) -> String? {
        guard let error = review.sidecarWriteError, let revision = review.blockedSidecarRevision else {
            if sidecarWriteProblems[id] != nil { sidecarWriteProblems.removeValue(forKey: id) }
            return nil
        }
        let message = error.localizedDescription
        if sidecarWriteProblems[id]?.revision != revision || sidecarWriteProblems[id]?.message != message {
            sidecarWriteProblems[id] = (revision, message)
        }
        return message
    }
}
