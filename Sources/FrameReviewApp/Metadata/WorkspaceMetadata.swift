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

struct InterruptedSidecarWrite {
    let id: UUID
    let folder: URL
    let capture: PhotoCapture
    let intendedVersion: XMPVersion
    let writtenDraftValue: XMPMetadata?
    var batch = false

    static let message = "\(AppMetadata.displayName) couldn’t confirm this XMP save. Check Result before writing again."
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
        editorialCopyTask?.cancel()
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

    /// Resolve the targets and display the intention now. Only a toggle needs
    /// the previous tag, read in order after earlier commands have settled.
    @discardableResult
    func registerReviewMark(
        _ value: ReviewMarkValue?, for targets: [PhotoCapture], in tab: ReviewTab, mode: ReviewMode,
        clearingFolder: Bool = false
    ) -> Task<Void, Never>? {
        guard let first = targets.first else { return nil }
        for capture in targets {
            if !canWriteMetadata(for: capture, in: tab) {
                let reason = sidecarWriteProblem(for: capture) ?? transferBlock(for: capture)
                    ?? (metadataSaves.recoveryTasks[tab.id] != nil ? Self.metadataInspectionMessage
                        : "\(capture.filename) needs unambiguous companion files and a writable volume.")
                if targets.count == 1 { notice = reason }
                else { reportMetadataSaveIssue(reason, at: capture.primary.url) }
                return nil
            }
            if let draft = draftStore.draft(for: capture.id), draft.isDirty, draft.source != capture.primary {
                marksStore.setError(XMPStoreError.sourceChanged.localizedDescription, for: capture.id)
                return nil
            }
        }
        let visible = value ?? .tag(targets.contains { !marksStore.entry(for: $0.id).displayedTag })
        let lease = tab.lease
        let inspecting = targets.count == 1 && activeTab === tab && tab.focus == first.id
            && (mode == .preview || mode == .compare)
        func changesSelection() -> Bool {
            if inspecting && preferences.autoAdvance && (visible.rating != nil || visible.tag != nil) { return true }
            if targets.contains(where: { hasPendingEditorialPaste(for: $0.id) }) { return true }
            if let picked = visible.tag, tab.mode == .survey || tab.scope.filtersByTag {
                var projected = marksStore.displaySnapshot
                for capture in targets { projected[capture.id, default: LocalMark()].picked = picked }
                return selectionMetadataScopeChanges(in: tab, marks: projected)
            }
            return visible.hidesFrame(in: tab) && targets.contains {
                tab.position[$0.id] != nil && tab.selection.contains($0.id)
            }
        }
        if deferSelectionMetadataDeparture(in: tab.id, when: changesSelection(), resume: { [weak self, weak tab] in
            guard let self, let tab, tab.lease === lease else { return }
            // Saving a batch may replace its sidecars or images. Follow just the
            // original IDs, including an unselected context-menu target.
            let current = targets.compactMap { tab.byID[$0.id] }
            guard current.count == targets.count else {
                self.notice = XMPStoreError.sourceChanged.localizedDescription
                return
            }
            self.registerReviewMark(value, for: current, in: tab, mode: mode, clearingFolder: clearingFolder)
        }) { return nil }
        for photo in targets { finishMetadataAutosave(for: photo.id) }
        let policy = preferences.metadataWriteMode
        let order = preferences.metadataReadOrder
        let field = visible.fieldName
        let name = targets.count > 1 ? "\(field) changes on \(targets.count) photos" : "\(field) change"
        let jobID = UUID()
        let journal = targets.count > 1 ? MetadataBatchJournal(root: batchUndoRoot, folder: lease.url, id: jobID) : nil
        let recorder = MetadataChangeRecorder(budget: reviewUndoHistory.budget, batch: journal)
        let history = beginReviewAction(name, leases: [lease], targets: Set(targets.map(\.id)), recorder: recorder, id: jobID)
        let task = enqueueMetadata(.save(history.id, policy), captures: targets) { [self] photos in
            var affected = photos[0]
            defer {
                finishMetadataReviewAction(history, succeeded: !history.writeFailed)
                var changed = false
                for photo in photos where marksStore.finishQueuedMark(history.id, for: photo.id) { changed = true }
                if changed, tab.lease === lease { updateAfterMark(in: tab, refresh: true, advance: nil) }
            }
            do {
                if tab.lease === lease, tab.isDriveDisconnected {
                    throw HandoffAdmissionError(reason: "The photo’s drive is disconnected.")
                }
                let mark: ReviewMarkValue
                let changes: [PhotoCapture]
                if visible.tag != nil {
                    let tags = try await tagsForEdit(photos, order: order)
                    let picked = value?.tag ?? tags.contains(false)
                    mark = .tag(picked)
                    changes = zip(photos, tags).compactMap { $0.1 == picked ? nil : $0.0 }
                } else {
                    mark = visible
                    changes = photos
                }
                guard !changes.isEmpty else { return }
                prepareMetadataReviewAction(history, captures: changes)
                for photo in changes {
                    affected = photo
                    try requireMetadataDestinations(for: photo, policy: policy)
                }
                let targets = try await metadata.planEdits(mark.patch, to: changes, policy: policy, readOrder: order)
                let writer = metadataWriter(in: tab, lease: lease, recordingChanges: recorder)
                let job = MetadataBatch(targets: targets, reviewed: false, writer: writer)
                let result = try await job.run(individualID: jobID, progress: { event in
                    await self.receiveMarkProgress(event, mark: mark, targets: targets, history: history, lease: lease)
                })
                history.writeFailed = !result.isSuccessful
                if let journal {
                    await finishMetadataBatch(result, targets: targets, journal: journal, workflow: .saveMetadata)
                } else if result.stopped {
                    showJobOutcome(JobStatus(id: jobID, workflow: .saveMetadata, phase: .stopped,
                                             destination: affected.primary.url.path, message: "Metadata save stopped."))
                }
            } catch {
                history.writeFailed = true
                if let failure = error as? XMPStore.PlanningFailure { affected = failure.capture }
                guard metadataSaves.interruptedSidecars[affected.id] == nil else { return }
                let message = error.localizedDescription
                let path = policy.writesSidecar(for: affected) ? affected.sidecar : policy.projectionTargets(in: affected).first?.url ?? affected.primary.url
                if !(error is CancellationError) {
                    marksStore.setError(message, for: affected.id, failedWrite: visible.patch)
                }
                if photos.count == 1, !(error is CancellationError) {
                    reportMetadataSaveIssue(message, at: path, jobID: jobID)
                } else {
                    await reportMetadataPreparationFailure(error, captures: photos, policy: policy,
                                                           jobID: jobID, workflow: .saveMetadata, destination: path)
                }
            }
        }
        for photo in targets { marksStore.showQueuedMark(visible, command: history.id, for: photo.id) }
        let advance: MarkAdvance = inspecting ? .focusedFrame : .removedSelection
        if inspecting { tab.cancelPendingReviewPosition() }
        switch visible {
        case .tag(let picked):
            if mode == .survey, !clearingFolder, !picked { tab.selection.subtract(targets.map(\.id)) }
            refreshTagProjection(in: tab, surfaceMode: mode, advance: clearingFolder ? nil : advance)
        case .rating:
            updateAfterMark(in: tab, refresh: tab.hasRatingFilter || tab.sort == .rating, advance: advance,
                            surfaceMode: mode, willHide: visible.hidesFrame(in: tab))
        case .label:
            if tab.hasColorFilter || tab.sort == .colorClass {
                updateAfterMark(in: tab, refresh: true, advance: .removedSelection, surfaceMode: mode)
            }
        }
        return task
    }

    private func tagsForEdit(_ captures: [PhotoCapture], order: MetadataReadOrder) async throws -> [Bool] {
        let results = try await readReviewMarkBatch(captures, forEditWith: order)
        guard results.count == captures.count else { throw XMPStoreError.sourceChanged }
        return try zip(captures, results).map { photo, marks in
            guard let marks else {
                throw HandoffAdmissionError(reason: "Couldn’t read the tag on \(photo.filename). Refresh the folder and try again.")
            }
            if order == preferences.metadataReadOrder { marksStore.setPortableTag(marks.tagged, for: photo.id) }
            return marks.tagged ?? marksStore.entry(for: photo.id).localMark?.picked ?? false
        }
    }

    func loadFocusedMetadata(force: Bool = false, advancing: Bool = false) {
        publishPreviewTargets()
        dismissEmptyPastesLeavingFocus()
        finishMetadataAutosavesLeavingFocus()
        guard let capture = focusedCapture, let lease = activeTab?.lease,
              permitsFocusedMetadataRead(for: capture.id) else {
            cancelFocusedMetadata()
            return
        }
        let version = metadataSignature(capture)
        let order = preferences.metadataReadOrder
        if let draft = draftStore.draft(for: capture.id), draft.isDirty {
            if draft.source != capture.primary {
                marksStore.setError(XMPStoreError.sourceChanged.localizedDescription, for: capture.id)
                cancelFocusedMetadata()
                return
            }
            if !draftStore.recoveredIDs.contains(capture.id) {
                cancelFocusedMetadata()
                return
            }
        } else if !force, draftStore.draft(for: capture.id) != nil, let revision = draftStore.session(for: capture.id).revision, revision.matches(version),
                  marksStore.error(for: capture.id) == nil {
            if revision.verified == version, revision.awaitingScanFrom != nil {
                draftStore.session(for: capture.id).revision = MetadataDraftRevision(verified: version)
            }
            cancelFocusedMetadata()
            return
        }
        if !force, focusedMetadataRequest?.captureID == capture.id,
           focusedMetadataRequest?.revision == version { return }

        cancelFocusedMetadata()
        let request = FocusedMetadataRequest(captureID: capture.id, revision: version)
        focusedMetadataRequest = request
        let writeGeneration = metadataSaves.generations[capture.id, default: 0]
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
                      let current = focusedCapture, current.id == capture.id,
                      metadataSignature(current) == version, permitsFocusedMetadataRead(for: capture.id),
                      metadataSaves.generations[capture.id, default: 0] == writeGeneration else { return nil }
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
                guard let current = currentCapture() else { return }
                ReviewTrace.record("metadata_read_resumed")
                let snapshot = review.snapshot
                let values = review.values
                let id = capture.id
                let writeProblem = recordSidecarWriteProblem(from: review, for: id)
                if let draft = draftStore.draft(for: id), draft.isDirty {
                    guard draftStore.recoveredIDs.remove(id) != nil, draft.source == current.primary else { return }
                    if let writeProblem {
                        marksStore.setError(writeProblem, for: id)
                    } else if draft.snapshot.version != snapshot.version {
                        let recovered = MetadataDraft(source: draft.source, snapshot: snapshot, baseline: values,
                                                      value: overlayEdits(from: draft, onto: values),
                                                      invalidKeywordInput: draft.invalidKeywordInput)
                        if recovered.isDirty {
                            marksStore.setError(XMPStoreError.conflict.localizedDescription, for: id)
                        } else {
                            // The verified sidecar can already contain the edits when Quit interrupted checkpoint cleanup.
                            setMetadataDraft(recovered, for: id)
                            draftStore.session(for: id).revision = MetadataDraftRevision(verified: version)
                            marksStore.removeError(for: id)
                        }
                    } else {
                        draftStore.session(for: id).revision = MetadataDraftRevision(verified: version)
                        marksStore.removeError(for: id)
                    }
                } else {
                    draftStore.setDraft(MetadataDraft(source: capture.primary, snapshot: snapshot, baseline: values, value: values), for: id)
                    draftStore.session(for: id).revision = MetadataDraftRevision(verified: version)
                    marksStore.removeError(for: id)
                }
                // A malformed sidecar blocks edits. Keep the last known marks until it can be read again.
                guard writeProblem == nil else { return }
                let rating = values.rating ?? 0
                let previousRating = marksStore.entry(for: id).rating
                if marksStore.entry(for: id).rating != rating { marksStore.setRating(rating, for: id) }
                let label = review.portableLabel
                let previousLabel = marksStore.entry(for: id).portableLabel
                let wasKnown = !knownLabelIDs.insert(id).inserted
                if previousLabel != label { marksStore.setPortableLabel(label, for: id) }
                let tagChanged = marksStore.setPortableTag(review.tagged, for: id)
                ratingVersions[id] = version
                if let tab = activeTab,
                   (tagChanged && (tab.scope.filtersByTag || tab.mode == .survey))
                    || ratingChangesProjection(from: previousRating, to: rating, in: tab)
                    || colorChangesProjection(from: previousLabel, wasKnown: wasKnown, to: label, id: id, in: tab) {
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
            let previousFocus = tab.focus
            // An overlapping tab can fill the shared cache while this pass is waiting for its reader.
            tab.updateVisible(marks: marksStore.displaySnapshot, ratings: ratings, labels: portableLabels, knownLabelIDs: knownLabelIDs)
            resolveReviewPosition(in: tab)
            if tab.id == activeID, tab.focus != previousFocus { loadFocusedMetadata() }
        }
    }

    func loadViewportReviewMarks(_ captures: [PhotoCapture], in tab: ReviewTab) async {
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
                                             writeGeneration: metadataSaves.generations[capture.id, default: 0])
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

    private func publishReviewMarks(_ pending: [PendingReviewMark], in tab: ReviewTab) {
        #if FRAME_REVIEW_PROFILE_PREVIEW
        let started = DispatchTime.now().uptimeNanoseconds
        #endif
        var changes: [String: Int] = [:]
        var changedLabels: [String: String?] = [:]
        var needsProjection = false
        for result in pending {
            let request = result.request
            let id = request.capture.id
            guard !marksStore.isWriting(id), ratingVersions[id] != request.signature,
                  tab.byID[id].map({ metadataSignature($0) }) == request.signature else { continue }
            guard metadataSaves.generations[id, default: 0] == request.writeGeneration else {
                if tab.allRatingsTask != nil { tab.needsReviewMarkRefresh = true }
                continue
            }
            ratingVersions[id] = request.signature
            let rating = result.mark.rating ?? 0
            if marksStore.entry(for: id).rating != rating {
                changes[id] = rating
                needsProjection = needsProjection || ratingChangesProjection(from: marksStore.entry(for: id).rating, to: rating, in: tab)
            }
            let label = result.mark.label
            let previousLabel = marksStore.entry(for: id).portableLabel
            let wasKnown = !knownLabelIDs.insert(id).inserted
            if previousLabel != label { changedLabels.updateValue(label, forKey: id) }
            let tagChanged = marksStore.setPortableTag(result.mark.tagged, for: id)
            needsProjection = needsProjection
                || (tagChanged && (tab.scope.filtersByTag || tab.mode == .survey))
                || colorChangesProjection(from: previousLabel, wasKnown: wasKnown, to: label, id: id, in: tab)
        }
        if !changes.isEmpty {
            marksStore.mergeRatings(changes)
        }
        if !changedLabels.isEmpty {
            var labels = portableLabels
            for (id, label) in changedLabels { labels[id] = label }
            marksStore.replaceLabels(labels)
        }
        if needsProjection {
            let previousFocus = tab.focus
            tab.updateVisible(marks: marksStore.displaySnapshot, ratings: ratings, labels: portableLabels, knownLabelIDs: knownLabelIDs)
            if tab.id == activeID, previousFocus != tab.focus { loadFocusedMetadata() }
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

    private func colorChangesProjection(from old: String?, wasKnown: Bool, to new: String?, id: String, in tab: ReviewTab) -> Bool {
        guard tab.hasColorFilter || tab.sort == .colorClass else { return false }
        let local = marksStore.entry(for: id).localMark?.label ?? .none
        if tab.sort == .colorClass,
           LocalLabel.effectiveClass(portable: old, local: local) != LocalLabel.effectiveClass(portable: new, local: local) {
            return true
        }
        return tab.includesColor(old, local: local, isKnown: wasKnown)
            != tab.includesColor(new, local: local, isKnown: true)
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
        draft.value.iptc = draft.value.iptc.filter { !$0.value.isEmptyForEditing }
        setMetadataDraft(draft, for: capture.id)
    }

    func inspectorDraft(for capture: PhotoCapture) -> MetadataDraft? {
        let session = draftStore.session(for: capture.id)
        _ = session.isDirty
        _ = session.baseline
        _ = session.invalidKeywordInput
        guard session.source == capture.primary, let draft = session.draft else { return nil }
        guard draft.isDirty || draftStore.session(for: capture.id).revision?.matches(metadataSignature(capture)) == true else { return nil }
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
        invalidateReadSelectionMetadata(for: id)
    }

    func publishMetadataImageRevision(_ updated: PhotoFile, replacing original: PhotoFile, for id: String) {
        let update: (PhotoCapture) -> PhotoCapture = { $0.replacingFile(original, with: updated) }
        advanceHandoffMetadataCapture(id, updating: update)
        // These commands discover XMPs on disk and follow only verified changes to the images.
        transferWorkflow.pendingClipboard?.advance(id, updating: update)
        transferWorkflow.pendingDrop?.advance(id, updating: update)
        transferWorkflow.pendingInlineRename?.advance(id, updating: update)
        renameDraft?.selection?.advance(id, updating: update)
        let request = draftStore.autosaves[id]
        if let request { request.capture = request.capture.replacingFile(original, with: updated) }
        let affectedTabs = if let tab = request?.tab, !tabs.contains(where: { $0 === tab }) { tabs + [tab] } else { tabs }
        for tab in affectedTabs {
            guard let previous = tab.byID[id], previous.files.contains(original) else { continue }
            tab.publishMetadataImage(updated, replacing: original, captureID: id)
            guard let current = tab.byID[id] else { continue }
            if let draft = draftStore.draft(for: id), draft.source == previous.primary {
                setMetadataDraft(MetadataDraft(source: current.primary, snapshot: draft.snapshot,
                                               baseline: draft.baseline, value: draft.value,
                                               invalidKeywordInput: draft.invalidKeywordInput), for: id)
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
            if ratingVersions[id] == metadataSignature(previous) { ratingVersions[id] = metadataSignature(current) }
        }
    }

    @discardableResult
    private func finishReviewMetadataEmbeddings(
        _ pending: PendingMetadataEmbedding?, capture: PhotoCapture, tab: ReviewTab, lease: FolderLease,
        recordingChanges: MetadataChangeRecorder? = nil
    ) async -> MetadataProjectionOutcome {
        let jobID = pending?.id ?? UUID()
        let embedded = await embedAcceptedMetadata(pending, for: capture, in: tab, lease: lease,
                                                   recordingChanges: recordingChanges)
        if let issue = embedded.problem { reportMetadataSaveIssue(issue, at: capture.sidecar, jobID: jobID) }
        return embedded
    }

    func reloadMetadata(_ capture: PhotoCapture) {
        guard !marksStore.isWriting(capture.id) else { return }
        cancelMetadataAutosave(for: capture.id)
        metadataSaves.advance(capture.id)
        setMetadataDraft(nil, for: capture.id)
        draftStore.session(for: capture.id).revision = nil
        marksStore.removeError(for: capture.id)
        loadFocusedMetadata(force: true)
    }

    @discardableResult
    func checkInterruptedSidecar(_ write: InterruptedSidecarWrite) -> Task<Void, Never>? {
        let capture = write.capture
        let id = capture.id
        guard metadataSaves.interruptedSidecars[id]?.id == write.id,
              let tab = tabs.first(where: { $0.lease.url == write.folder && $0.byID[id] != nil }),
              tab.canReviewPhotos, marksStore.beginWrite(id) else { return nil }
        let lease = tab.lease
        metadataSaves.advance(id)
        let task = Task {
            defer {
                withExtendedLifetime(lease) {}
                metadataSaves.sidecarChecks.removeValue(forKey: id)
                marksStore.endWrite(id)
            }
            do {
                let proof = try await metadata.verifyInterruptedSidecar(for: capture, intended: write.intendedVersion,
                                                                        readOrder: preferences.metadataReadOrder)
                guard metadataSaves.interruptedSidecars[id]?.id == write.id, tab.lease === lease,
                      tabs.contains(where: { $0 === tab }), let current = tab.byID[id],
                      MetadataAutosave.matches(capture, current) else { throw XMPStoreError.sourceChanged }
                let currentSidecar = current.files.first { $0.kind == .xmp }
                let update: (PhotoCapture) -> PhotoCapture = { $0.publishingSidecar(proof.sidecar, replacing: currentSidecar) }
                for affectedTab in tabs { affectedTab.publishMetadataCapture(id, updating: update) }
                advanceHandoffMetadataCapture(id, updating: update)

                let review = proof.review
                let latest = draftStore.draft(for: id)
                let retained = latest.map { draft in
                    let baseline = write.writtenDraftValue ?? draft.baseline
                    let laterEdits = MetadataDraft(source: draft.source, snapshot: draft.snapshot, baseline: baseline,
                                                   value: draft.value, invalidKeywordInput: draft.invalidKeywordInput)
                    return overlayEdits(from: laterEdits, onto: review.values)
                }
                let paste = editorialPastes.removeValue(forKey: id)
                setMetadataDraft(MetadataDraft(source: current.primary, snapshot: review.snapshot, baseline: review.values,
                                               value: paste == nil ? retained ?? review.values : review.values,
                                               invalidKeywordInput: latest?.invalidKeywordInput), for: id)
                let signature = metadataSignature(update(current))
                draftStore.session(for: id).revision = MetadataDraftRevision(verified: signature)
                ratingVersions[id] = signature
                let previousRating = marksStore.entry(for: id).rating
                marksStore.setRating(review.values.rating ?? 0, for: id)
                let previousLabel = marksStore.entry(for: id).portableLabel
                let wasKnown = !knownLabelIDs.insert(id).inserted
                marksStore.setPortableLabel(review.portableLabel, for: id)
                if review.snapshot.hasExplicitLabel, retireLocalLabel(for: id) { saveWorkspace() }
                if ratingChangesProjection(from: previousRating, to: marksStore.entry(for: id).rating, in: tab)
                    || colorChangesProjection(from: previousLabel, wasKnown: wasKnown, to: review.portableLabel, id: id, in: tab) {
                    updateAfterMark(in: tab, refresh: true, advance: nil)
                }
                metadataSaves.interruptedSidecars.removeValue(forKey: id)
                marksStore.removeError(for: id)
                if write.batch {
                    recordJobLog(jobID: write.id, workflow: .batchMetadata, step: "Sidecar saved",
                                 message: "XMP sidecar saved. The rest of the batch was left as recorded.",
                                 affectedPath: capture.sidecar.path)
                } else if let record = try await metadataSaves.journal.record(write.id, in: lease.url) {
                    reportInterruptedMetadataEmbedding(record, message: "XMP sidecar saved. Embedding was not attempted.",
                                                       canRetry: record.uncertain.isEmpty)
                } else {
                    showJobOutcome(JobStatus(id: write.id, workflow: .saveMetadata, phase: .done,
                                                     destination: capture.sidecar.path, message: "XMP sidecar saved."))
                }
            } catch {
                reportMetadataSaveIssue(error.localizedDescription, at: capture.sidecar, jobID: write.id)
            }
        }
        metadataSaves.sidecarChecks[id] = task
        return task
    }

    @discardableResult
    func recheckMetadataVersion(_ capture: PhotoCapture) -> Task<Void, Never>? {
        let id = capture.id
        guard let tab = activeTab, focusedCapture?.id == id, !capture.hasAmbiguousCompanions,
              let draft = draftStore.draft(for: id), draft.isDirty,
              !marksStore.isWriting(id) else { return nil }
        let lease = tab.lease
        let source = draft.source
        guard source == capture.primary else {
            marksStore.setError(XMPStoreError.sourceChanged.localizedDescription, for: id)
            return nil
        }
        let generation = metadataSaves.advance(id)
        return Task {
            defer { withExtendedLifetime(lease) {} }
            @MainActor func isCurrentRecheck() -> Bool {
                metadataSaves.generations[id] == generation && !marksStore.isWriting(id)
                    && tab.lease === lease && tabs.contains { $0 === tab }
            }
            do {
                let review = try await metadata.readReviewMetadata(for: capture, requiresExistingSidecar: false,
                                                                  readOrder: preferences.metadataReadOrder)
                guard isCurrentRecheck(), let draft = draftStore.draft(for: id) else { return }
                guard let current = tab.byID[id], !current.hasAmbiguousCompanions,
                      current.primary == source, current.sidecar == capture.sidecar, source.isCurrent() else {
                    marksStore.setError(XMPStoreError.sourceChanged.localizedDescription, for: id)
                    return
                }
                if let problem = recordSidecarWriteProblem(from: review, for: id) {
                    marksStore.setError(problem, for: id)
                    return
                }
                let newBaseline = review.values
                let rebased = overlayEdits(from: draft, onto: newBaseline)
                draftStore.setVerifiedDraft(
                    MetadataDraft(source: source, snapshot: review.snapshot, baseline: newBaseline, value: rebased,
                                  invalidKeywordInput: draft.invalidKeywordInput), for: id
                )
                let version = metadataSignature(current)
                draftStore.session(for: id).revision = MetadataDraftRevision(verified: version)
                ratingVersions[id] = version
                marksStore.removeError(for: id)
                let rating = newBaseline.rating ?? 0
                let label = review.portableLabel
                let previousRating = marksStore.entry(for: id).rating
                let previousLabel = marksStore.entry(for: id).portableLabel
                let wasKnown = !knownLabelIDs.insert(id).inserted
                if previousRating != rating { marksStore.setRating(rating, for: id) }
                if previousLabel != label { marksStore.setPortableLabel(label, for: id) }
                if ratingChangesProjection(from: previousRating, to: rating, in: tab)
                    || colorChangesProjection(from: previousLabel, wasKnown: wasKnown, to: label, id: id, in: tab) {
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
        direction: Int = 1, onAdvance: (@MainActor (String) -> Void)? = nil
    ) {
        let paste = editorialPastes[capture.id]
        guard canWriteMetadata(for: capture, in: tab, finishingAcceptedEdit: hasScheduledMetadataAutosave(for: capture)),
              let draft = draftStore.draft(for: capture.id),
              draft.invalidKeywordInput == nil, paste?.draft.canApply != false, paste.map({ !needsHiddenReview($0.draft) }) != false else { return }
        guard draft.source == capture.primary else {
            marksStore.setError(XMPStoreError.sourceChanged.localizedDescription, for: capture.id)
            return
        }
        if let paste, paste.tabID != tab.id || paste.capture != capture {
            marksStore.setError(XMPStoreError.sourceChanged.localizedDescription, for: capture.id)
            return
        }
        // A correction is relative to the last submitted value, even when it restores
        // a field to its original value before the first publication finishes.
        let id = capture.id
        let previous = submittedInspectorMetadata[id]
        let followsWrite = metadataSaves.hasAdmission(for: id)
        let submitted = MetadataDraft(source: draft.source, snapshot: draft.snapshot,
                                      baseline: previous ?? draft.baseline, value: draft.value)
        let sourceMode = surfaceMode ?? tab.mode
        func moveToDestination() {
            guard advance, activeTab === tab, tab.focused(in: sourceMode)?.id == id,
                  let next = advanceMetadata(in: tab, from: id, surfaceMode: sourceMode, direction: direction)
            else { return }
            // Navigation is synchronous. The focused loader owns verification of
            // prepared reads, and preserves any unsaved text at the destination.
            loadFocusedMetadata(force: draftStore.hasDraft(for: next), advancing: true)
            onAdvance?(next)
        }
        if !submitted.isDirty, paste == nil {
            guard inspectorDraft(for: capture) != nil, marksStore.error(for: id) == nil else { return }
            moveToDestination()
            return
        }
        guard !marksStore.isWriting(id) || (followsWrite && paste == nil && draftStore.autosaves[id]?.history != nil) else { return }
        let lease = tab.lease
        let patch = paste?.draft.patch ?? changedFields(submitted)
        let savedValue = paste?.draft.preview(on: draft.baseline) ?? draft.value
        if let paste { rememberMetadataPasteFields(paste.draft.checked) }
        let historyName = patch.caption == .unchanged || paste != nil ? "metadata edit" : "caption edit"
        let scheduled = takeMetadataAutosaveHistory(for: capture, in: tab)
        let history = scheduled ?? beginReviewAction(historyName, leases: [lease], targets: [id])
        history.name = historyName
        if paste == nil { checkpointInspectorUndo(captureID: id, value: savedValue) }
        let policy = preferences.metadataWriteMode
        let readOrder = preferences.metadataReadOrder
        // Copy reads a versioned snapshot of the current draft. Let an already requested copy
        // finish before our own save changes that version (autosave uses this same write path).
        let pendingEditorialCopy = editorialCopySource == capture ? editorialCopyTask : nil
        marksStore.removeError(for: id)
        ReviewTrace.record("metadata_save_queued")
        enqueueMetadata(.save(history.id, policy), captures: [capture]) { [self] photos in
            let capture = photos[0]
            prepareMetadataReviewAction(history, captures: photos)
            ReviewTrace.record("metadata_save_started")
            var succeeded = false
            defer {
                finishMetadataReviewAction(history, succeeded: succeeded)
                ReviewTrace.record("metadata_history_finished")
                #if FRAME_REVIEW_UI_TEST_HOST
                if advance {
                    ReviewUITestInputRecorder.didFinishSave(capture.filename, mode: policy, verified: succeeded)
                }
                #endif
                if submittedInspectorMetadata[id] == savedValue { submittedInspectorMetadata.removeValue(forKey: id) }
                if readOrder != preferences.metadataReadOrder || (policy.writesSidecar(for: capture) && readOrder.sources.first != .sidecar) {
                    draftStore.session(for: id).revision = nil
                    ratingVersions[id] = nil
                    invalidateReadSelectionMetadata(for: id)
                }
            }
            do {
                await pendingEditorialCopy?.value
                // Carry forward only Slug:'s own verified draft revision, retaining
                // the exact field patch submitted before the preceding write finished.
                let source = followsWrite ? draftStore.draft(for: id) ?? draft : draft
                guard source.source == capture.primary else { throw XMPStoreError.sourceChanged }
                try requireMetadataDestinations(for: capture, policy: policy)
                let expected = followsWrite ? overlayEdits(from: submitted, onto: source.baseline) : savedValue
                let plan: CaptureMetadataWritePlan
                if let paste {
                    plan = try await metadata.planCaptureEditorialPaste(
                        paste.clipboard.snapshot, fields: patch, to: capture, policy: policy,
                        expectedSidecarVersion: paste.expectedSidecarVersion, baseline: draft.snapshot, readOrder: readOrder
                    )
                } else {
                    plan = try await metadata.planCaptureWrite(
                        patch, to: capture, policy: policy, baseline: source.snapshot, readOrder: readOrder
                    )
                }
                let (write, pending) = try await commitCaptureMetadata(
                    plan, for: capture, in: tab, lease: lease,
                    writtenDraftValue: paste == nil || policy.writesSidecar(for: capture) ? expected : nil,
                    recordingChanges: history.recorder, jobID: history.id)

                if paste != nil { editorialPastes.removeValue(forKey: id) }
                let result = write.snapshot
                defer {
                    if write.previousVersion != source.snapshot.version {
                        invalidateAfterOutsideEdit(id, original: source.snapshot)
                    }
                }
                let savedCapture = write.imageOnlyCapture ?? capture
                var writtenLabel: WrittenReviewLabel?
                if patch.label != .unchanged || patch.iptc[.photoMechanicColorClass] != nil {
                    writtenLabel = await writtenReviewLabel(result, applying: patch, to: savedCapture)
                }
                withExtendedLifetime(lease) {}
                let latest = paste == nil ? draftStore.draft(for: id) : nil
                let baseline = policy.writesSidecar(for: capture) ? expected : result.metadata
                let updated = MetadataDraft(source: savedCapture.primary, snapshot: result, baseline: baseline,
                                            value: latest?.value ?? baseline, invalidKeywordInput: latest?.invalidKeywordInput)
                certifyDraftWrite(for: savedCapture, sidecarRevision: write.sidecarRevision)
                draftStore.setVerifiedDraft(updated, for: id)
                let previousRating = marksStore.entry(for: id).rating
                let rating = expected.rating ?? 0
                marksStore.setRating(rating, for: id)
                var labelChanged = false
                if let writtenLabel {
                    let becameKnown = knownLabelIDs.insert(id).inserted
                    labelChanged = marksStore.entry(for: id).portableLabel != writtenLabel.value || becameKnown
                    if marksStore.entry(for: id).portableLabel != writtenLabel.value { marksStore.setPortableLabel(writtenLabel.value, for: id) }
                    if writtenLabel.isExplicit, retireLocalLabel(for: id) { saveWorkspace() }
                }
                let previousFocus = tab.focus
                let refilterLabel = labelChanged && tab.hasColorFilter
                let reorderLabel = labelChanged && tab.sort == .colorClass
                let refilterRating = ratingChangesProjection(from: previousRating, to: rating, in: tab)
                let label = marksStore.entry(for: id).portableLabel
                let local = marksStore.entry(for: id).localMark?.label ?? .none
                let willHideCurrent = (refilterLabel || refilterRating)
                    && (!tab.includesRating(rating) || !tab.includesColor(label, local: local, isKnown: knownLabelIDs.contains(id)))
                if refilterRating || refilterLabel || reorderLabel {
                    tab.updateVisible(marks: marksStore.displaySnapshot, ratings: ratings, labels: portableLabels, knownLabelIDs: knownLabelIDs,
                                      afterMark: willHideCurrent && previousFocus == id ? .removedSelection : nil, surfaceMode: sourceMode)
                }
                if tab.id == activeID, tab.focus != previousFocus { loadFocusedMetadata() }
                if paste != nil { moveToDestination() }
                let current = write.publishingSidecar(in: savedCapture, reviewed: capture)
                let embedding = await finishReviewMetadataEmbeddings(pending, capture: current, tab: tab, lease: lease,
                                                                     recordingChanges: history.recorder)
                succeeded = embedding.problem == nil
                if succeeded { marksStore.verified(patch, for: id) }
                if embedding.problem != nil {
                    marksStore.setError(marksStore.error(for: id), for: id, failedWrite: patch)
                    cancelMetadataAutosave(for: id)
                }
            } catch {
                if metadataSaves.interruptedSidecars[id] == nil {
                    marksStore.setError(error.localizedDescription, for: id, failedWrite: patch)
                    let failure = error as? MetadataProjectionOutcome.Failure
                    reportMetadataSaveIssue(error.localizedDescription,
                                            at: policy.writesSidecar(for: capture) ? capture.sidecar : capture.primary.url,
                                            jobID: failure?.record.id ?? history.id)
                }
            }
        }
        if paste == nil { moveToDestination() }
    }

    private func advanceMetadata(in tab: ReviewTab, from id: String, surfaceMode: ReviewMode, direction: Int) -> String? {
        tab.advanceAfterCaption(from: id, surfaceMode: surfaceMode, direction: direction) { candidate in
            canAdvanceMetadata(to: candidate, in: tab)
        }
    }

    private func receiveMarkProgress(
        _ event: MetadataBatch.Progress, mark: ReviewMarkValue, targets: [MetadataBatchTarget],
        history: ReviewHistoryAction, lease: FolderLease
    ) {
        switch event {
        case .checked, .writing: break
        case .committed(let index, let write):
            let target = targets[index]
            let capture = target.capture
            let draft = draftStore.draft(for: capture.id)
            let saved = write.imageOnlyCapture ?? capture
            certifyDraftWrite(for: saved, sidecarRevision: write.sidecarRevision)
            displaySavedMark(write.snapshot, mark: mark, for: saved)
            let current = write.publishingSidecar(in: saved, reviewed: capture)
            advanceSelectionBaselineForMark(replacing: capture, version: target.write.expectedVersion,
                                             with: current, snapshot: write.snapshot)
            if let draft, draft.snapshot.version != write.previousVersion {
                invalidateAfterOutsideEdit(capture.id, original: draft.snapshot)
            }
        case .projected(let index, let write, let updated):
            let capture = targets[index].capture
            let current = write.publishingSidecar(in: capture, reviewed: capture)
            advanceSelectionBaselineForMark(replacing: current, version: write.snapshot.version,
                                             with: updated, snapshot: write.snapshot)
        case .verified(let index, _):
            marksStore.verified(mark.patch, for: targets[index].capture.id)
        case .failed(let index, let error):
            receiveMetadataFailure(error, target: targets[index], id: history.id, lease: lease, batch: history.recorder.batch != nil)
        }
    }

    func refreshMetadataAfterImageOnlyRecovery(_ capture: PhotoCapture, review: XMPReviewMetadata) {
        let id = capture.id
        let version = metadataSignature(capture)
        let problem = recordSidecarWriteProblem(from: review, for: id)
        if draftStore.draft(for: id)?.isDirty != true {
            let values = review.values
            setMetadataDraft(MetadataDraft(source: capture.primary, snapshot: review.snapshot, baseline: values, value: values), for: id)
            draftStore.session(for: id).revision = MetadataDraftRevision(verified: version)
        }
        if let problem { marksStore.setError(problem, for: id) }
        else { marksStore.removeError(for: id) }
        marksStore.setRating(review.values.rating ?? 0, for: id)
        marksStore.setPortableLabel(review.portableLabel, for: id)
        marksStore.setPortableTag(review.tagged, for: id)
        knownLabelIDs.insert(id)
        ratingVersions[id] = version
        invalidateReadSelectionMetadata(for: id)
    }

    private func displaySavedMark(_ snapshot: XMPSnapshot, mark: ReviewMarkValue, for capture: PhotoCapture) {
        let id = capture.id
        switch mark {
        case .rating: marksStore.setRating(snapshot.metadata.rating ?? 0, for: id)
        case .label:
            marksStore.setPortableLabel(snapshot.metadata.label ?? "", for: id)
            if retireLocalLabel(for: id) { saveWorkspace() }
        case .tag(let tag): marksStore.setPortableTag(tag, for: id)
        }
        guard var draft = draftStore.draft(for: id), draft.source == capture.primary else { return }
        draft.snapshot = snapshot
        switch mark {
        case .rating:
            draft.baseline.rating = snapshot.metadata.rating
            draft.value.rating = snapshot.metadata.rating
        case .label:
            let edited = draft.value.label != draft.baseline.label
            draft.baseline.label = snapshot.metadata.label
            if !edited { draft.value.label = snapshot.metadata.label }
        case .tag:
            draft.baseline.iptc[.photoMechanicTag] = snapshot.metadata.iptc[.photoMechanicTag]
            draft.value.iptc[.photoMechanicTag] = snapshot.metadata.iptc[.photoMechanicTag]
        }
        draftStore.setVerifiedDraft(draft, for: id)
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

    func deleteNamedCaptionTemplate(_ id: UUID) throws { try templateLibrary.deleteNamedCaptionTemplate(id) }

    func saveCurrentCaptionTemplate(_ template: CaptionTemplate) -> Bool {
        templateLibrary.saveCurrentCaptionTemplate(template)
    }

    func recordBatchTemplateMetadata(
        _ snapshot: XMPSnapshot, applying patch: XMPPatch, to capture: PhotoCapture, effects: inout BatchTemplateMetadataEffects
    ) async {
        if let rating = snapshot.metadata.rating, marksStore.entry(for: capture.id).rating != rating { effects.ratings[capture.id] = rating }
        if let label = await writtenReviewLabel(snapshot, applying: patch, to: capture) {
            effects.labels[capture.id] = label
        }
        if let tag = patch.iptc[.photoMechanicTag], tag != .unchanged {
            switch snapshot.metadata.iptc[.photoMechanicTag] {
            case .text(let value): effects.tags.updateValue(value.lowercased() == "true", forKey: capture.id)
            default: effects.tags.updateValue(nil, forKey: capture.id)
            }
        }
        if draftStore.draft(for: capture.id)?.isDirty != true {
            setMetadataDraft(nil, for: capture.id)
            draftStore.session(for: capture.id).revision = nil
        }
        metadataSaves.batchSidecarsReady.insert(capture.id)
    }

    private func writtenReviewLabel(
        _ snapshot: XMPSnapshot, applying patch: XMPPatch, to capture: PhotoCapture
    ) async -> WrittenReviewLabel? {
        if snapshot.hasExplicitLabel { return WrittenReviewLabel(value: snapshot.metadata.label ?? "", isExplicit: true) }
        guard let colorClass = patch.iptc[.photoMechanicColorClass], colorClass != .unchanged,
              let result = (try? await readReviewMarkBatch([capture]))?.first ?? nil else { return nil }
        // The reader also checks for an embedded label on either member of a RAW+JPEG pair.
        return WrittenReviewLabel(value: result.label, isExplicit: false)
    }

    func finishBatchTemplateMetadata(_ effects: BatchTemplateMetadataEffects, in tab: ReviewTab) {
        marksStore.mergeRatings(effects.ratings)
        var updatedLabels = portableLabels
        var changedLabelIDs = Set<String>()
        var retiredLabels = false
        for (id, label) in effects.labels {
            let becameKnown = knownLabelIDs.insert(id).inserted
            if updatedLabels[id] != label.value || becameKnown {
                updatedLabels[id] = label.value
                changedLabelIDs.insert(id)
            }
            if label.isExplicit, retireLocalLabel(for: id) { retiredLabels = true }
        }
        if !changedLabelIDs.isEmpty { marksStore.replaceLabels(updatedLabels) }
        let changedTagIDs = effects.tags.compactMap { id, value in marksStore.setPortableTag(value, for: id) ? id : nil }
        if retiredLabels { saveWorkspace() }
        for affectedTab in tabs {
            let refreshRatings = (affectedTab.hasRatingFilter || affectedTab.sort == .rating)
                && effects.ratings.keys.contains { affectedTab.byID[$0] != nil }
            let refreshLabels = (affectedTab.hasColorFilter || affectedTab.sort == .colorClass)
                && changedLabelIDs.contains { affectedTab.byID[$0] != nil }
            let refreshTags = (affectedTab.scope.filtersByTag || affectedTab.mode == .survey)
                && changedTagIDs.contains { affectedTab.byID[$0] != nil }
            guard refreshRatings || refreshLabels || refreshTags else { continue }
            affectedTab.updateVisible(marks: marksStore.displaySnapshot, ratings: ratings, labels: portableLabels, knownLabelIDs: knownLabelIDs,
                                      afterMark: affectedTab === tab ? .removedSelection : nil)
        }
        if let id = focusedCapture?.id, metadataSaves.batchSidecarsReady.contains(id) { loadFocusedMetadata() }
    }

    private func metadataSignature(_ capture: PhotoCapture) -> String {
        metadataSignature(capture, sidecarRevision: capture.files.first { $0.kind == .xmp }?.revision)
    }

    private func metadataSignature(_ capture: PhotoCapture, sidecarRevision: String?) -> String {
        let paired = capture.isPair ? capture.raster?.revision ?? "" : ""
        return preferences.metadataReadOrder.rawValue + ":" + capture.primary.revision + ":" + paired + ":" + (sidecarRevision ?? "")
    }

    /// A previous command can leave a destination uncertain. Stop before writing
    /// any part of this command, while allowing independent sidecar-only edits.
    func requireMetadataDestinations(for capture: PhotoCapture, policy: MetadataWritePolicy) throws {
        if let problem = sidecarWriteProblem(for: capture) { throw HandoffAdmissionError(reason: problem) }
        guard let issues = metadataSaves.embeddingIssues[capture.id] else { return }
        for target in policy.projectionTargets(in: capture) where issues[target.url]?.publicationUncertain == true {
            throw HandoffAdmissionError(reason: "Check the unconfirmed write to \(target.url.lastPathComponent) in Log.")
        }
    }

    func sidecarWriteProblem(for capture: PhotoCapture, recoveringImageOnlyWrite: Bool = false) -> String? {
        if metadataSaves.interruptedSidecars[capture.id] != nil { return InterruptedSidecarWrite.message }
        if !recoveringImageOnlyWrite, let problem = imageOnlyRecoveryBlock(for: capture) { return problem }
        guard capture.reviewSidecar != nil, let problem = sidecarWriteProblems[capture.id],
              capture.files.first(where: { $0.kind == .xmp })?.revision == problem.revision else { return nil }
        return problem.message
    }

    func imageOnlyRecoveryBlock(for capture: PhotoCapture) -> String? {
        guard metadataSaves.pendingEmbeddings.values.contains(where: {
            $0.record.imageOnly == true && $0.record.captureID == capture.id
        }) else { return nil }
        return "Check the interrupted metadata write for \(capture.filename) in Log."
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

    func restoreVerifiedImageOnlyDraft(_ saved: PendingMetadataEmbedding.EditorialDraft, for capture: PhotoCapture,
                                       review: XMPReviewMetadata) {
        let id = capture.id
        guard let latest = draftStore.draft(for: id), latest.isDirty,
              latest.source == saved.source || latest.source == capture.primary else { return }
        let pending = MetadataDraft(source: latest.source, snapshot: latest.snapshot, baseline: saved.writtenValue,
                                    value: latest.value, invalidKeywordInput: latest.invalidKeywordInput)
        let updated = MetadataDraft(source: capture.primary, snapshot: review.snapshot, baseline: review.values,
                                    value: overlayEdits(from: pending, onto: review.values), invalidKeywordInput: pending.invalidKeywordInput)
        draftStore.setVerifiedDraft(updated, for: id)
        draftStore.session(for: id).revision = MetadataDraftRevision(verified: metadataSignature(capture))
        marksStore.removeError(for: id)
    }

    private func overlayEdits(from draft: MetadataDraft, onto current: XMPMetadata) -> XMPMetadata {
        var result = current
        if draft.value.label != draft.baseline.label { result.label = draft.value.label }
        if draft.value.caption != draft.baseline.caption { result.caption = draft.value.caption }
        if draft.value.headline != draft.baseline.headline { result.headline = draft.value.headline }
        if let keywords = draft.changedKeywords { result.keywords = keywords }
        if draft.value.creator != draft.baseline.creator { result.creator = draft.value.creator }
        if draft.value.credit != draft.baseline.credit { result.credit = draft.value.credit }
        if draft.value.copyright != draft.baseline.copyright { result.copyright = draft.value.copyright }
        let changes = XMPPatch.iptcChanges(from: draft.baseline, to: draft.value)
        if !changes.isEmpty {
            var editorial = current.iptc
            let edited = draft.value.iptc
            for field in changes.keys { editorial[field] = edited[field] }
            result.iptc = editorial
        }
        return result
    }

    func changedFields(_ draft: MetadataDraft) -> XMPPatch {
        func text(_ new: String?, _ old: String?) -> XMPChange<String> {
            new == old ? .unchanged : .set(new ?? "")
        }
        return XMPPatch(
            label: draft.value.label == draft.baseline.label ? .unchanged : draft.value.label.map(XMPChange.set) ?? .clear,
            caption: text(draft.value.caption, draft.baseline.caption),
            headline: text(draft.value.headline, draft.baseline.headline),
            keywords: draft.changedKeywords.map(XMPKeywordsChange.replace) ?? .unchanged,
            creator: text(draft.value.creator, draft.baseline.creator),
            credit: text(draft.value.credit, draft.baseline.credit),
            copyright: text(draft.value.copyright, draft.baseline.copyright),
            iptc: XMPPatch.iptcChanges(from: draft.baseline, to: draft.value)
        )
    }
}

private extension IPTCValue {
    var isEmptyForEditing: Bool {
        switch self {
        case .text(let text): text.isEmpty
        case .list(let items): items.isEmpty
        case .records(let records): records.isEmpty
        }
    }
}
