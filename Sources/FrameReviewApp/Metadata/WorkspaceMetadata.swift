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

    static let message = "The XMP write could not be verified. Check Result before writing again."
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
        captionNeighbors.removeAll()
        editorialCopyTask?.cancel()
        for tab in tabs {
            cancelAllReviewMarks(in: tab)
            if tab.usesFolderReviewMarks { loadAllReviewMarks(tab) }
            if tab.sort == .custom {
                cancelCustomSort(in: tab, clearResult: true)
                synchronizeCustomSort(in: tab, forceRefresh: true)
            }
        }
        loadFocusedMetadata(force: true)
        if let scope = selectionMetadataScope, selectionMetadataSession(for: scope)?.isDirty != true {
            reloadSelectionMetadata(in: scope)
        }
    }

    private func readReviewMarkBatch(_ captures: [PhotoCapture], order: MetadataReadOrder? = nil) async throws -> [ReviewMarkRead?] {
        if let reviewMarkBatchOverride { return try await reviewMarkBatchOverride(captures) }
        return try await ratingReader.readReviewMarks(for: captures, readOrder: order ?? preferences.metadataReadOrder)
    }

    /// A nil value is a toggle. Resolve it only after earlier edits to these
    /// photos finish. No later focus or selection is consulted to choose targets.
    @discardableResult
    func registerReviewMark(
        _ value: ReviewMarkValue?, for targets: [PhotoCapture], in tab: ReviewTab, mode: ReviewMode,
        clearingFolder: Bool = false
    ) -> Task<Void, Never>? {
        guard !targets.isEmpty else { return nil }
        let policy = preferences.metadataWriteMode
        let order = preferences.metadataReadOrder
        let readsTags = value == nil || value?.tag != nil
        let preflight = targets.count > 1 && (!policy.writesSidecar || order.sources.first != .sidecar)
        func needsTag(_ capture: PhotoCapture) -> Bool {
            guard readsTags else { return false }
            let marks = marksStore.entry(for: capture.id)
            // An explicit change to the displayed state needs no toggle lookup.
            if let picked = value?.tag, marks.isTagged != picked { return false }
            return (order != preferences.metadataReadOrder || ratingVersions[capture.id] != metadataSignature(capture))
                && marks.pendingTag == nil
        }
        let waits = preflight || targets.contains { capture in
            let id = capture.id
            return metadataSaves.hasAdmission(for: id) || needsTag(capture)
                || (metadataSaves.writes[id] != nil && metadataSaves.pendingMarks[id] == nil)
        }
        func resolve(_ photos: [PhotoCapture]) -> ReviewMarkValue {
            value ?? .tag(photos.contains { !marksStore.entry(for: $0.id).isTagged })
        }
        func submit(_ mark: ReviewMarkValue, _ photos: [PhotoCapture]) -> Task<Void, Never>? {
            if let picked = mark.tag {
                return applyResolvedTag(picked, for: photos, in: tab, surfaceMode: mode,
                                        clearingFolder: clearingFolder, policy: policy, order: order)
            }
            if photos.count > 1 {
                return submitSelectedReviewMarks(mark, selection: photos, in: tab, surfaceMode: mode,
                                                 policy: policy, order: order)
            }
            return submitReviewMark(mark, for: photos[0], in: tab, surfaceMode: mode, policy: policy, order: order)
        }
        if !waits { return submit(resolve(targets), targets) }

        let edit = PendingMetadataEdit(targets, value: value, mode: mode, policy: policy, order: order, lease: tab.lease)
        if let value {
            if !clearingFolder { for id in edit.ids { marksStore.showQueuedMark(value, for: id) } }
            if let corrected = metadataSaves.correct(edit) { return corrected }
        }
        return metadataSaves.enqueue(edit) {
            var affected = targets[0]
            @MainActor func validate(_ photos: [PhotoCapture]) throws {
                for photo in photos {
                    affected = photo
                    let id = photo.id
                    let draft = self.draftStore.session(for: id).draft
                    guard tab.lease === edit.lease, tab.byID[id] == photo,
                          self.canWriteMetadata(for: photo, in: tab), !self.marksStore.entry(for: id).isPending,
                          !self.pendingTrashCaptureIDs.contains(id), !self.trashingPhotoIDs.contains(id),
                          draft?.isDirty != true || draft?.source == photo.primary else {
                        throw XMPStoreError.sourceChanged
                    }
                    if let problem = self.marksStore.entry(for: id).error {
                        throw HandoffAdmissionError(reason: problem)
                    }
                }
            }
            do {
                let unread = edit.captures.filter(needsTag)
                var known: [String: Bool] = [:]
                var skipped = Set<String>()
                if !unread.isEmpty {
                    let results = try await self.readReviewMarkBatch(unread, order: edit.order)
                    guard results.count == unread.count else { throw XMPStoreError.sourceChanged }
                    for (photo, marks) in zip(unread, results) {
                        affected = photo
                        guard let marks, tab.byID[photo.id] == photo else {
                            if clearingFolder { skipped.insert(photo.id); continue }
                            throw HandoffAdmissionError(reason: "Couldn’t read the photo’s tag. Refresh the folder and try again.")
                        }
                        let entry = self.marksStore.entry(for: photo.id)
                        known[photo.id] = marks.tagged ?? entry.localMark?.picked ?? false
                        if edit.order == self.preferences.metadataReadOrder {
                            self.marksStore.setPortableTag(marks.tagged, for: photo.id)
                        }
                    }
                }
                if !skipped.isEmpty {
                    self.reportMetadataSaveIssue("Couldn’t read tags on \(skipped.count) photos. Their tags were left unchanged.",
                                                 at: edit.lease.url)
                }
                @MainActor func tagged(_ photo: PhotoCapture) -> Bool {
                    known[photo.id] ?? self.marksStore.entry(for: photo.id).isTagged
                }
                let mark = edit.value ?? .tag(edit.captures.contains { !tagged($0) })
                let photos = edit.captures.filter { photo in
                    !skipped.contains(photo.id) && (mark.tag.map { $0 != tagged(photo) } ?? true)
                }
                guard !photos.isEmpty else { return }
                try validate(photos)
                if preflight {
                    for photo in photos {
                        affected = photo
                        _ = try await self.metadata.planCaptureWrite(mark.patch, to: photo, policy: edit.policy, readOrder: edit.order)
                    }
                    try validate(photos)
                }
                if let write = submit(mark, photos) {
                    await write.value
                } else if self.selectionMetadataState.departure == nil {
                    throw XMPStoreError.sourceChanged
                }
            } catch {
                let message = "Couldn’t save the mark on \(affected.filename). \(error.localizedDescription)"
                if self.marksStore.entry(for: affected.id).error == nil { self.marksStore.setError(message, for: affected.id) }
                self.reportMetadataSaveIssue(message, at: affected.primary.url)
            }
        } finished: { id in
            self.marksStore.clearQueuedMarks(for: id)
            self.resumeMetadataAutosave(afterWriteTo: id)
        }
    }

    func loadFocusedMetadata(force: Bool = false) {
        loadFocusedMetadata(force: force, prepared: nil)
    }

    private func loadFocusedMetadata(force: Bool, prepared: CaptionDestinationRead?) {
        publishPreviewTargets()
        finishMetadataAutosavesLeavingFocus()
        guard let capture = focusedCapture, let lease = activeTab?.lease,
              permitsFocusedMetadataRead(for: capture.id) else {
            cancelFocusedMetadata()
            return
        }
        let version = metadataSignature(capture)
        let order = preferences.metadataReadOrder
        if let draft = draftStore.session(for: capture.id).draft, draft.isDirty {
            if draft.source != capture.primary {
                marksStore.setError(XMPStoreError.sourceChanged.localizedDescription, for: capture.id)
                cancelFocusedMetadata()
                return
            }
            if !draftStore.recoveredIDs.contains(capture.id) {
                cancelFocusedMetadata()
                return
            }
        } else if !force, draftStore.session(for: capture.id).draft != nil, let revision = draftStore.session(for: capture.id).revision, revision.matches(version),
                  marksStore.entry(for: capture.id).error == nil {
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
        // Normal navigation and clean Save & Next can use the editor's warm reads too.
        let neighbor = force ? nil : prepared ?? captionNeighbors.removeValue(forKey: capture.id)
        let priorRead = neighbor?.matches(capture, generation: writeGeneration, lease: lease, readOrder: order) == true
            ? neighbor?.take() : nil
        // Submit the read before SwiftUI lays out the destination's loading state.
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
                let review: XMPReviewMetadata
                if let priorRead {
                    // A save validates just before moving focus. Plain navigation
                    // validates here instead, without holding up the photo switch.
                    let current: Bool
                    if prepared != nil { current = true }
                    else { current = await CaptionDestinationRead.filesAreCurrent(capture) }
                    if !current {
                        priorRead.cancel()
                        guard currentCapture() != nil, let tab = activeTab else { return }
                        scheduleRefresh(tab, change: .files([capture.filename]), immediately: true)
                        review = try await focusedMetadataReader.readReviewMetadata(for: capture, readOrder: order)
                    } else {
                        review = try await withTaskCancellationHandler {
                            try await priorRead.value
                        } onCancel: {
                            priorRead.cancel()
                        }
                    }
                } else {
                    review = try await focusedMetadataReader.readReviewMetadata(for: capture, readOrder: order)
                }
                guard let current = currentCapture() else { return }
                ReviewTrace.record("metadata_read_resumed")
                let snapshot = review.snapshot
                let values = review.values
                let id = capture.id
                let writeProblem = recordSidecarWriteProblem(from: review, for: id)
                if let draft = draftStore.session(for: id).draft, draft.isDirty {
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
        !marksStore.entry(for: id).isPending || metadataSaves.batchSidecarsReady.contains(id)
    }

    private func cancelFocusedMetadata() {
        focusedMetadataTask?.cancel()
        focusedMetadataTask = nil
        focusedMetadataRequest = nil
    }

    func resetMetadataReadsAfterReauthorization(in tab: ReviewTab) {
        cancelAllReviewMarks(in: tab)
        if tab.id == activeID { cancelFocusedMetadata() }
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
                guard ratingVersions[capture.id] != signature, !marksStore.entry(for: capture.id).isPending,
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
            guard !marksStore.entry(for: id).isPending, ratingVersions[id] != request.signature,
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

    @discardableResult
    func setLabel(_ label: LocalLabel, surfaceMode: ReviewMode? = nil) -> Task<Void, Never>? {
        submitReviewMark(.label(label), surfaceMode: surfaceMode)
    }

    private func displaySavedLabel(
        _ value: String, snapshot: XMPSnapshot, for capture: PhotoCapture, in tab: ReviewTab,
        surfaceMode: ReviewMode
    ) {
        let id = capture.id
        if marksStore.entry(for: id).portableLabel != value { marksStore.setPortableLabel(value, for: id) }
        if retireLocalLabel(for: id) { saveWorkspace() }
        if var draft = draftStore.session(for: id).draft, draft.source == capture.primary {
            let labelWasDirty = draft.value.label != draft.baseline.label
            let verifiedLabel = value.isEmpty ? nil : value
            draft.snapshot = snapshot
            draft.baseline.label = verifiedLabel
            if !labelWasDirty { draft.value.label = verifiedLabel }
            draftStore.setVerifiedDraft(draft, for: id)
        }
        if tab.hasColorFilter || tab.sort == .colorClass {
            updateAfterMark(in: tab, refresh: true, advance: .removedSelection, surfaceMode: surfaceMode)
        }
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

    func finishFocusedMetadataWrite(_ id: String, in tab: ReviewTab) {
        marksStore.endWrite(id)
        resumeMetadataAutosave(afterWriteTo: id)
        guard activeTab === tab, let capture = focusedCapture, capture.id == id,
              marksStore.entry(for: id).error == nil, inspectorDraft(for: capture) == nil else { return }
        loadFocusedMetadata()
    }

    func publishMetadataImageRevision(_ updated: PhotoFile, replacing original: PhotoFile, for id: String) {
        advanceHandoffMetadataCapture(id) { $0.replacingFile(original, with: updated) }
        let request = draftStore.autosaves[id]
        if let request { request.capture = request.capture.replacingFile(original, with: updated) }
        let affectedTabs = if let tab = request?.tab, !tabs.contains(where: { $0 === tab }) { tabs + [tab] } else { tabs }
        for tab in affectedTabs {
            guard let previous = tab.byID[id], previous.files.contains(original) else { continue }
            tab.publishMetadataImage(updated, replacing: original, captureID: id)
            guard let current = tab.byID[id] else { continue }
            if let draft = draftStore.session(for: id).draft, draft.source == previous.primary {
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
        policy: MetadataWritePolicy, recordingChanges: MetadataChangeRecorder? = nil
    ) async -> MetadataProjectionOutcome {
        let jobID = pending?.id ?? UUID()
        logUnsupportedMetadataTargets(for: capture, policy: policy, jobID: jobID, workflow: .saveMetadata)
        let embedded = await embedAcceptedMetadata(pending, for: capture, in: tab, lease: lease,
                                                   jobID: jobID, workflow: .saveMetadata, recordingChanges: recordingChanges)
        if let issue = embedded.problem { reportMetadataSaveIssue(issue, at: capture.sidecar, jobID: jobID) }
        return embedded
    }

    func reloadMetadata(_ capture: PhotoCapture) {
        guard !marksStore.entry(for: capture.id).isPending else { return }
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
              tab.canReviewPhotos, marksStore.beginWrite(id).inserted else { return nil }
        let lease = tab.lease
        metadataSaves.advance(id)
        let task = Task {
            defer {
                withExtendedLifetime(lease) {}
                metadataSaves.writes.removeValue(forKey: id)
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
                let latest = draftStore.session(for: id).draft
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
                if let record = try await metadataSaves.journal.record(write.id, in: lease.url) {
                    reportInterruptedMetadataEmbedding(record, message: "XMP sidecar verified. Embedding was not attempted.",
                                                       canRetry: record.uncertain.isEmpty)
                } else {
                    showMetadataJobOutcome(JobStatus(id: write.id, workflow: .saveMetadata, phase: .done,
                                                     destination: capture.sidecar.path, message: "XMP sidecar verified."))
                }
            } catch {
                reportMetadataSaveIssue(error.localizedDescription, at: capture.sidecar, jobID: write.id)
            }
        }
        metadataSaves.writes[id] = task
        return task
    }

    @discardableResult
    func recheckMetadataVersion(_ capture: PhotoCapture) -> Task<Void, Never>? {
        let id = capture.id
        guard let tab = activeTab, focusedCapture?.id == id, !capture.hasAmbiguousCompanions,
              let draft = draftStore.session(for: id).draft, draft.isDirty,
              !marksStore.entry(for: id).isPending else { return nil }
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
                metadataSaves.generations[id] == generation && !marksStore.entry(for: id).isPending
                    && tab.lease === lease && tabs.contains { $0 === tab }
            }
            do {
                let review = try await metadata.readReviewMetadata(for: capture, requiresExistingSidecar: false,
                                                                  readOrder: preferences.metadataReadOrder)
                guard isCurrentRecheck(), let draft = draftStore.session(for: id).draft else { return }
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
        if metadataSaves.hasAdmission(for: capture.id), !advance, hasScheduledMetadataAutosave(for: capture) {
            finishMetadataAutosave(for: capture.id)
            return
        }
        if marksStore.entry(for: capture.id).isPending || metadataSaves.hasAdmission(for: capture.id),
           advance, hasScheduledMetadataAutosave(for: capture),
           tab.focused(in: surfaceMode ?? activeReviewMode)?.id == capture.id, draftStore.session(for: capture.id).draft?.invalidKeywordInput == nil {
            finishMetadataAutosave(for: capture.id)
            let sourceMode = surfaceMode ?? tab.mode
            if let next = advanceMetadata(in: tab, from: capture.id, surfaceMode: sourceMode, direction: direction) {
                loadFocusedMetadata()
                onAdvance?(next)
            }
            return
        }
        saveMetadata(capture, in: tab, advance: advance, surfaceMode: surfaceMode,
                     direction: direction, onAdvance: onAdvance)
    }

    func saveMetadata(
        _ capture: PhotoCapture, in tab: ReviewTab, advance: Bool = false, surfaceMode: ReviewMode?,
        direction: Int = 1, onAdvance: (@MainActor (String) -> Void)? = nil
    ) {
        let paste = editorialPastes[capture.id]
        guard canWriteMetadata(for: capture, in: tab), let draft = draftStore.session(for: capture.id).draft,
              draft.invalidKeywordInput == nil, paste?.draft.canApply != false else { return }
        guard draft.source == capture.primary else {
            marksStore.setError(XMPStoreError.sourceChanged.localizedDescription, for: capture.id)
            return
        }
        if let paste, paste.tabID != tab.id || paste.capture != capture {
            marksStore.setError(XMPStoreError.sourceChanged.localizedDescription, for: capture.id)
            return
        }
        if !draft.isDirty, paste == nil {
            guard advance, inspectorDraft(for: capture) != nil,
                  !marksStore.entry(for: capture.id).isPending, marksStore.entry(for: capture.id).error == nil,
                  tab.focused(in: surfaceMode ?? activeReviewMode)?.id == capture.id,
                  let next = advanceMetadata(
                      in: tab, from: capture.id, surfaceMode: surfaceMode ?? tab.mode, direction: direction
                  ) else { return }
            loadFocusedMetadata()
            onAdvance?(next)
            return
        }
        guard marksStore.beginWrite(capture.id).inserted else { return }
        let id = capture.id
        let lease = tab.lease
        let sourceMode = surfaceMode ?? tab.mode
        let patch = paste?.draft.patch ?? changedFields(draft)
        let savedValue = paste?.draft.preview(on: draft.baseline) ?? draft.value
        if let paste { rememberMetadataPasteFields(paste.draft.checked) }
        let historyName = patch.caption == .unchanged || paste != nil ? "metadata edit" : "caption edit"
        let scheduled = takeMetadataAutosaveHistory(for: capture, in: tab)
        let history = scheduled ?? beginReviewAction(historyName, leases: [lease], targets: [id])
        history.name = historyName
        prepareMetadataReviewAction(history, captures: [capture])
        if paste == nil { checkpointInspectorUndo(captureID: id, value: savedValue) }
        let policy = preferences.metadataWriteMode
        let readOrder = preferences.metadataReadOrder
        // Copy reads a versioned snapshot of the current draft. Let an already requested copy
        // finish before our own save changes that version (autosave uses this same write path).
        let pendingEditorialCopy = editorialCopyTask
        beginReviewMetadataWrite()
        metadataSaves.advance(id)
        marksStore.removeError(for: id)
        ReviewTrace.record("metadata_save_queued")
        metadataSaves.writes[id] = Task<Void, Never>.immediate {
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
                submittedInspectorMetadata.removeValue(forKey: id)
                metadataSaves.writes.removeValue(forKey: id)
                if readOrder != preferences.metadataReadOrder || (policy.writesSidecar && readOrder.sources.first != .sidecar) {
                    draftStore.session(for: id).revision = nil
                    ratingVersions[id] = nil
                    invalidateReadSelectionMetadata(for: id)
                }
                finishFocusedMetadataWrite(id, in: tab)
                endReviewMetadataWrite()
            }
            await pendingEditorialCopy?.value
            @MainActor func stillFocused() -> Bool {
                advance && activeTab === tab && tab.lease === lease && tab.focused(in: sourceMode)?.id == id
            }
            // A cold shortcut can start a read while the current photo is saving.
            let candidate = stillFocused() && paste == nil && patch.caption != .unchanged
                ? captionDestination(in: tab, from: id, surfaceMode: sourceMode, direction: direction) : nil
            let prepared = candidate.flatMap { captionRead(for: $0, in: tab) }
            @MainActor func advanceIfStillFocused() async {
                guard stillFocused() else { return }
                var stale = false
                if let candidate, tab.byID[candidate.id] == candidate,
                   draftStore.session(for: candidate.id).draft?.isDirty != true {
                    stale = await !CaptionDestinationRead.filesAreCurrent(candidate)
                    guard stillFocused() else { return }
                    if stale {
                        scheduleRefresh(tab, change: .files([candidate.filename]), immediately: true)
                    }
                }
                if paste == nil {
                    guard let current = draftStore.session(for: id).draft, current.value == draft.value,
                          current.invalidKeywordInput == nil else { return }
                }
                // Always resolve the live shortlist again. A filter, reservation, or user
                // navigation can change it while the writer and reader are working.
                guard let next = advanceMetadata(in: tab, from: id, surfaceMode: sourceMode, direction: direction)
                else { return }
                loadFocusedMetadata(force: stale, prepared: stale ? nil : prepared)
                onAdvance?(next)
            }
            @MainActor func commitDraft() async throws -> (CaptureMetadataSidecarResult, PendingMetadataEmbedding?) {
                if policy.writesSidecar, paste == nil {
                    let version = draft.snapshot.version
                    return try await commitReviewSidecar(
                        for: capture, folder: lease.url, previousVersion: version,
                        writtenDraftValue: savedValue, recordingChanges: history.recorder
                    ) { writer in
                        try writer.planCaptureWrite(patch, to: capture, policy: policy,
                                                    expectedSidecarVersion: version, readOrder: readOrder)
                    }
                }
                let plan: CaptureMetadataWritePlan
                if let paste {
                    plan = try await metadata.planCaptureEditorialPaste(
                        paste.clipboard.snapshot, fields: patch, to: capture, policy: policy,
                        expectedSidecarVersion: paste.expectedSidecarVersion, readOrder: readOrder
                    )
                } else {
                    plan = try await metadata.planCaptureWrite(
                        patch, to: capture, policy: policy, expectedSidecarVersion: draft.snapshot.version, readOrder: readOrder
                    )
                }
                return try await commitCaptureMetadata(
                    plan, for: capture, in: tab, lease: lease,
                    writtenDraftValue: paste == nil || policy.writesSidecar ? savedValue : nil,
                    recordingChanges: history.recorder)
            }
            do {
                let (write, pending): (CaptureMetadataSidecarResult, PendingMetadataEmbedding?)
                if advance && paste == nil {
                    // Navigation may be superseded by another edit in this turn. The
                    // submitted write, source draft and Undo record survive either way.
                    async let publication = commitDraft()
                    await Task.yield()
                    await advanceIfStillFocused()
                    (write, pending) = try await publication
                } else {
                    (write, pending) = try await commitDraft()
                }
                if paste != nil { editorialPastes.removeValue(forKey: id) }
                let result = write.snapshot
                let savedCapture = write.imageOnlyCapture ?? capture
                var writtenLabel: WrittenReviewLabel?
                if patch.label != .unchanged || patch.iptc[.photoMechanicColorClass] != nil {
                    writtenLabel = await writtenReviewLabel(result, applying: patch, to: savedCapture)
                }
                withExtendedLifetime(lease) {}
                let latest = paste == nil ? draftStore.session(for: id).draft : nil
                let baseline = policy.writesSidecar ? savedValue : result.metadata
                let updated = MetadataDraft(source: savedCapture.primary, snapshot: result, baseline: baseline,
                                            value: latest?.value ?? baseline, invalidKeywordInput: latest?.invalidKeywordInput)
                certifyDraftWrite(for: savedCapture, sidecarRevision: write.sidecarRevision)
                draftStore.setVerifiedDraft(updated, for: id)
                let previousRating = marksStore.entry(for: id).rating
                let rating = draft.value.rating ?? 0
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
                if advance && paste != nil { await advanceIfStillFocused() }
                let current = write.sidecarFile.map { savedCapture.publishingSidecar($0, replacing: write.previousSidecar) } ?? savedCapture
                let embedding = await finishReviewMetadataEmbeddings(pending, capture: current, tab: tab, lease: lease,
                                                                     policy: policy, recordingChanges: history.recorder)
                succeeded = embedding.problem == nil
                if embedding.problem != nil { cancelMetadataAutosave(for: id) }
            } catch {
                if metadataSaves.interruptedSidecars[id] == nil {
                    marksStore.setError(error.localizedDescription, for: id)
                    let failure = error as? ImageOnlyMetadataWriteFailure
                    reportMetadataSaveIssue(error.localizedDescription,
                                            at: policy.writesSidecar ? capture.sidecar : capture.primary.url,
                                            jobID: failure?.jobID ?? UUID())
                }
            }
        }
    }

    private func advanceMetadata(in tab: ReviewTab, from id: String, surfaceMode: ReviewMode, direction: Int) -> String? {
        tab.advanceAfterCaption(from: id, surfaceMode: surfaceMode, direction: direction) { candidate in
            canAdvanceMetadata(to: candidate, in: tab)
        }
    }

    func toggleRating(_ number: Int, surfaceMode: ReviewMode? = nil) {
        let mode = surfaceMode ?? activeReviewMode
        let targets = activeTab?.markingTargets(in: mode) ?? []
        guard !targets.isEmpty else { return }
        let alreadyRated = targets.allSatisfy { (requestedRating(for: $0.id) ?? marksStore.entry(for: $0.id).rating ?? 0) == number }
        rate(alreadyRated ? 0 : number, surfaceMode: mode)
    }

    @discardableResult
    func rate(_ number: Int, surfaceMode: ReviewMode? = nil) -> Task<Void, Never>? {
        submitReviewMark(.rating(number), surfaceMode: surfaceMode)
    }

    func requestedRating(for id: String) -> Int? {
        marksStore.entry(for: id).queuedRating ?? metadataSaves.pendingMarks[id]?.requestedRating
    }

    func isRatingWritePending(_ captureID: String) -> Bool { metadataSaves.pendingMarks[captureID]?.requestedRating != nil }

    @discardableResult
    func submitReviewMark(_ value: ReviewMarkValue, surfaceMode: ReviewMode?,
                          expecting expected: [PhotoCapture]? = nil) -> Task<Void, Never>? {
        guard let tab = activeTab else { return nil }
        let mode = surfaceMode ?? (tab.mode == .survey ? activeReviewMode : tab.mode)
        let selection = tab.markingTargets(in: mode)
        guard !selection.isEmpty, expected == nil || expected == selection else { return nil }
        let hidesPhoto = switch value {
        case .rating(let rating): !tab.includesRating(rating)
        case .label(let label): !tab.includesColor(label == .none ? "" : label.title, local: .none, isKnown: true)
        case .tag(let tagged): tab.scope.filtersByTag && tagged != (tab.scope == .picks)
        }
        // A single Preview mark can filter one member out of a batch being edited.
        if hidesPhoto, deferSelectionMetadataDeparture(in: tab.id, when: selection.contains {
            tab.position[$0.id] != nil && tab.selection.contains($0.id)
        }, resume: { [weak self, weak tab] in
            guard let tab, self?.activeTab === tab else { return }
            self?.submitReviewMark(value, surfaceMode: mode, expecting: selection)
        }) { return nil }
        if selection.count > 1 {
            let blocked = selection.first { capture in
                !canWriteMetadata(for: capture, in: tab)
                    || selectionMetadataWriteInProgress(for: capture)
                    || (draftStore.session(for: capture.id).draft?.isDirty == true && draftStore.session(for: capture.id).draft?.source != capture.primary)
            }
            if let blocked {
                let problem = transferBlock(for: blocked) ?? sidecarWriteProblem(for: blocked)
                    ?? "\(blocked.filename) is unavailable or has a metadata write in progress."
                reportMetadataSaveIssue(problem, at: blocked.primary.url)
                return nil
            }
        }
        return registerReviewMark(value, for: selection, in: tab, mode: mode)
    }

    func submitSelectedReviewMarks(
        _ value: ReviewMarkValue, selection: [PhotoCapture], in tab: ReviewTab, surfaceMode: ReviewMode?,
        policy: MetadataWritePolicy, order: MetadataReadOrder
    ) -> Task<Void, Never> {
        let history = beginMetadataReviewAction("\(value.fieldName) changes on \(selection.count) photos",
                                                captures: selection, lease: tab.lease)
        var writes: [Task<Void, Never>] = []
        for capture in selection {
            guard let write = submitReviewMark(value, for: capture, in: tab, surfaceMode: surfaceMode,
                                               history: history, after: writes.last, policy: policy, order: order) else {
                history.writeFailed = true
                break
            }
            writes.append(write)
        }
        return Task {
            for write in writes { await write.value }
            finishMetadataReviewAction(history, succeeded: !history.writeFailed)
        }
    }

    func submitReviewMark(
        _ value: ReviewMarkValue, for capture: PhotoCapture, in tab: ReviewTab, surfaceMode: ReviewMode?,
        history: ReviewHistoryAction? = nil, after previousWrite: Task<Void, Never>? = nil,
        policy: MetadataWritePolicy, order: MetadataReadOrder
    ) -> Task<Void, Never>? {
        guard !reviewHistoryBlocksWrites(to: capture.id),
              !pendingTrashCaptureIDs.contains(capture.id),
              !trashingPhotoIDs.contains(capture.id) else { return nil }
        if metadataSaves.recovering.contains(tab.id) {
            notice = Self.metadataInspectionMessage
            return nil
        }
        guard tab.canWrite, !capture.hasAmbiguousCompanions else {
            notice = "A \(value.fieldName) needs an unambiguous capture on a writable APFS volume."
            return nil
        }
        if let block = transferBlock(for: capture) ?? sidecarWriteProblem(for: capture) {
            notice = block
            return nil
        }
        let id = capture.id
        let draft = draftStore.session(for: id).draft
        if let draft, draft.isDirty, draft.source != capture.primary {
            marksStore.setError(XMPStoreError.sourceChanged.localizedDescription, for: id)
            return nil
        }
        let pending = metadataSaves.pendingMarks[id]
        guard pending != nil || marksStore.beginWrite(id).inserted else { return nil }
        let replacesCurrent = pending?.current.value.changesSameField(as: value) == true
        let queuedIndex = pending?.queued.firstIndex { $0.value.changesSameField(as: value) }
        let previous = replacesCurrent ? pending?.current : queuedIndex.flatMap { pending?.queued[$0] }
        let owner: ReviewMarkRequest.History
        if let previous {
            owner = previous.history
        } else if let history {
            owner = .selection(history)
        } else {
            let name = value.tag == nil ? "\(value.fieldName) change" : "tag change on one photo"
            owner = .individual(beginMetadataReviewAction(name,
                                                          captures: [capture], lease: tab.lease))
        }
        let mode = surfaceMode ?? tab.mode
        let advanceImmediately = activeTab === tab && tab.focus == id && policy.writesSidecar && history == nil && value.rating != nil && !isRatingWritePending(id)
            && preferences.autoAdvance && mode == .preview && !tab.hasRatingFilter && tab.sort != .rating
        let request = ReviewMarkRequest(value: value, surfaceMode: mode, policy: policy,
                                        readOrder: order, isSelection: history != nil,
                                        presentedRating: advanceImmediately || previous?.presentedRating == true, history: owner)
        if let tag = value.tag { marksStore.setPendingTag(tag, for: id) }
        if let pending {
            // Replace corrections in place. Other fields wait for the active image projection.
            if replacesCurrent {
                let active = pending.current
                pending.current = request
                if active.value != value, active.policy == policy, let write = pending.embeddingID {
                    metadataSaves.imageQueue.supersedeIfWaiting(write)
                }
            } else if let queuedIndex {
                pending.queued[queuedIndex] = request
            } else {
                pending.queued.append(request)
            }
            if advanceImmediately { showOptimisticRating(request, for: id, in: tab) }
            return metadataSaves.writes[id]
        }
        let originalRating = marksStore.entry(for: id).rating
        metadataSaves.pendingMarks[id] = ReviewMarkWrite(request)
        beginReviewMetadataWrite()
        metadataSaves.advance(id)
        marksStore.removeError(for: id)
        let known = draft?.source == capture.primary ? draft?.snapshot : nil
        let lease = tab.lease
        let action = owner.action
        if advanceImmediately { showOptimisticRating(request, for: id, in: tab) }
        let write = Task {
            await saveRequestedMarks(for: capture, in: tab, lease: lease, known: known,
                                     originalRating: originalRating, history: action, after: previousWrite)
            if case .individual = owner, !action.settled {
                finishMetadataReviewAction(action, succeeded: !action.writeFailed)
            }
        }
        metadataSaves.writes[id] = write
        return write
    }

    private func showOptimisticRating(_ request: ReviewMarkRequest, for id: String, in tab: ReviewTab) {
        guard let number = request.value.rating else { return }
        marksStore.setRating(number, for: id)
        updateAfterMark(in: tab, refresh: tab.hasRatingFilter || tab.sort == .rating,
                        advance: request.isSelection || activeTab !== tab || tab.focus != id ? nil : .focusedFrame,
                        surfaceMode: request.surfaceMode)
    }

    private func saveRequestedMarks(
        for initial: PhotoCapture, in tab: ReviewTab, lease: FolderLease, known: XMPSnapshot?, originalRating: Int?,
        history: ReviewHistoryAction, after previousWrite: Task<Void, Never>?
    ) async {
        let id = initial.id
        defer {
            withExtendedLifetime(lease) {}
            if let unsaved = metadataSaves.pendingMarks.removeValue(forKey: id) {
                // Only unfinished requests failed. A queued label can fail after this capture's
                // rating has already been verified for a selection that is still being saved.
                for owner in ([unsaved.current] + unsaved.queued).map(\.history) {
                    owner.action.writeFailed = true
                    if case .individual(let queued) = owner, queued !== history {
                        finishMetadataReviewAction(queued, succeeded: false)
                    }
                }
            }
            metadataSaves.writes.removeValue(forKey: id)
            if marksStore.setPendingTag(nil, for: id) { refreshTagProjection(in: tab) }
            finishFocusedMetadataWrite(id, in: tab)
            endReviewMetadataWrite()
        }
        await previousWrite?.value
        guard !history.writeFailed else { return }
        var capture = initial
        var lastSaved: (snapshot: XMPSnapshot, request: ReviewMarkRequest)?
        var verifiedRating = originalRating
        var superseding: (record: PendingMetadataEmbedding, policy: MetadataWritePolicy)?
        func showVerifiedMarks() {
            if let lastSaved, lastSaved.request.value.tag == nil {
                displaySavedMark(lastSaved.snapshot, request: lastSaved.request, for: capture, in: tab)
            }
            let previous = marksStore.entry(for: id).rating
            if previous != verifiedRating {
                marksStore.setRating(verifiedRating, for: id)
                if ratingChangesProjection(from: previous, to: verifiedRating, in: tab) {
                    updateAfterMark(in: tab, refresh: true, advance: nil)
                }
            }
        }
        if let request = metadataSaves.pendingMarks[id]?.current, !request.presentedRating, tab.focus == id {
            showOptimisticRating(request, for: id, in: tab)
        }
        do {
            var previous: XMPSnapshot
            if let known { previous = known }
            else { previous = try await metadata.read(capture.sidecar) }

            while let writer = metadataSaves.pendingMarks[id] {
                let request = writer.current
                let receipt = request.history.action.recorder
                guard canWriteMetadata(for: capture, in: tab) else {
                    let reason = sidecarWriteProblem(for: capture) ?? transferBlock(for: capture)
                        ?? (tab.isDriveDisconnected ? "The photo’s drive is disconnected." : "The folder is no longer writable.")
                    throw CocoaError(.fileWriteNoPermission, userInfo: [NSLocalizedDescriptionKey: reason])
                }
                if let earlier = superseding, earlier.policy != request.policy {
                    superseding = nil
                    let outcome = await finishReviewMetadataEmbeddings(earlier.record, capture: capture, tab: tab,
                                                                       lease: lease, policy: earlier.policy, recordingChanges: receipt)
                    capture = outcome.capture
                    if let problem = outcome.problem {
                        showVerifiedMarks()
                        marksStore.setError(problem + " The queued mark was not saved.", for: id)
                        return
                    }
                    continue
                }
                if case .label = request.value {
                    guard tab.lease === lease, tabs.contains(where: { $0 === tab }),
                          let current = tab.byID[id], current.sidecar == capture.sidecar,
                          metadataSignature(current) == metadataSignature(capture) else {
                        throw XMPStoreError.sourceChanged
                    }
                }
                let plan = try await metadata.planCaptureWrite(request.value.patch, to: capture, policy: request.policy,
                                                               expectedSidecarVersion: previous.version, readOrder: request.readOrder)
                let (write, pending) = try await commitCaptureMetadata(plan, for: capture, in: tab, lease: lease,
                                                                       superseding: superseding?.record, recordingChanges: receipt)
                superseding = nil
                let result = write.snapshot
                if case .label(let label) = request.value,
                   !result.hasExplicitLabel || (result.metadata.label ?? "") != (label == .none ? "" : label.title) {
                    throw XMPStoreError.invalidPacket
                }
                if let tag = request.value.tag,
                   result.metadata.iptc[.photoMechanicTag] != .text(tag ? "True" : "False") {
                    throw XMPStoreError.invalidPacket
                }
                let beforeMark = capture
                if let imageOnly = write.imageOnlyCapture { capture = imageOnly }
                certifyDraftWrite(for: capture, sidecarRevision: write.sidecarRevision)
                lastSaved = (result, request)
                if request.value.rating != nil { verifiedRating = result.metadata.rating ?? 0 }
                // Corrections and the next field both build on this verified write.
                previous = result
                if writer.current.value == request.value, request.value.tag == nil {
                    displaySavedMark(result, request: request, for: capture, in: tab)
                }
                if let sidecar = write.sidecarFile {
                    capture = capture.publishingSidecar(sidecar, replacing: write.previousSidecar)
                }
                advanceSelectionBaselineForMark(replacing: beforeMark, version: plan.expectedVersion,
                                                with: capture, version: result.version)
                let jobID = pending?.id ?? UUID()
                logUnsupportedMetadataTargets(for: capture, policy: request.policy, jobID: jobID, workflow: .saveMetadata)
                if let pending {
                    if writer.current.value != request.value, writer.current.policy == request.policy {
                        superseding = (pending, request.policy)
                        continue
                    }
                    let imageWrite = enqueueMetadataEmbedding(pending, for: capture, in: tab, lease: lease,
                                                              jobID: jobID, workflow: .saveMetadata, recordingChanges: receipt)
                    writer.embeddingID = imageWrite.id
                    defer { writer.embeddingID = nil }
                    do {
                        let outcome = try await imageWrite.value()
                        advanceSelectionBaselineForMark(replacing: capture, version: result.version,
                                                        with: outcome.capture, version: result.version)
                        capture = outcome.capture
                        if let problem = outcome.problem {
                            showVerifiedMarks()
                            cancelMetadataAutosave(for: id)
                            let hasQueuedMark = writer.current.value != request.value || !writer.queued.isEmpty
                            let message = hasQueuedMark ? problem + " The queued mark was not saved." : problem
                            if hasQueuedMark { marksStore.setError(message, for: id) }
                            reportMetadataSaveIssue(message, at: capture.sidecar, jobID: jobID)
                            return
                        }
                    } catch is MetadataImageWriteSuperseded {
                        superseding = (pending, request.policy)
                        continue
                    }
                }
                if let tag = request.value.tag {
                    marksStore.setPortableTag(tag, for: id)
                    displaySavedMark(result, request: request, for: capture, in: tab)
                }
                let latest = writer.current
                guard latest.value == request.value, latest.policy == request.policy,
                      latest.readOrder == request.readOrder else { continue }
                if case .individual(let action) = latest.history, action !== history || !writer.queued.isEmpty {
                    finishMetadataReviewAction(action, succeeded: true)
                }
                guard !writer.queued.isEmpty else {
                    metadataSaves.pendingMarks.removeValue(forKey: id)
                    break
                }
                let next = writer.queued.removeFirst()
                writer.current = next
                if case .individual(let queued) = next.history {
                    prepareMetadataReviewAction(queued, captures: [capture])
                }
                if !next.presentedRating, tab.focus == id { showOptimisticRating(next, for: id, in: tab) }
            }
        } catch {
            if let earlier = superseding?.record, let target = earlier.remaining.first {
                let currentVersion = try? await metadata.read(target.sidecar).version
                let canRetry = earlier.uncertain.isEmpty && currentVersion == target.sidecarVersion
                    && capture.files.filter { $0.kind.isImage } == earlier.expectedImages
                reportInterruptedMetadataEmbedding(
                    earlier, message: canRetry ? "XMP sidecar saved. Embedding was not attempted."
                        : "Verify the sidecar and image files before writing again.",
                    canRetry: canRetry
                )
            }
            showVerifiedMarks()
            if metadataSaves.interruptedSidecars[id] == nil {
                marksStore.setError(error.localizedDescription, for: id)
                reportMetadataSaveIssue(error.localizedDescription, at: capture.sidecar)
            }
        }
    }

    func refreshMetadataAfterImageOnlyRecovery(_ capture: PhotoCapture, review: XMPReviewMetadata) {
        let id = capture.id
        let version = metadataSignature(capture)
        let problem = recordSidecarWriteProblem(from: review, for: id)
        if draftStore.session(for: id).draft?.isDirty != true {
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

    private func displaySavedMark(_ snapshot: XMPSnapshot, request: ReviewMarkRequest, for capture: PhotoCapture, in tab: ReviewTab) {
        switch request.value {
        case .rating:
            displaySavedRating(snapshot, for: capture, in: tab, surfaceMode: request.surfaceMode)
        case .label:
            displaySavedLabel(snapshot.metadata.label ?? "", snapshot: snapshot, for: capture, in: tab,
                              surfaceMode: request.surfaceMode)
        case .tag:
            let id = capture.id
            if var draft = draftStore.session(for: id).draft, draft.source == capture.primary {
                draft.snapshot = snapshot
                draft.baseline.iptc[.photoMechanicTag] = snapshot.metadata.iptc[.photoMechanicTag]
                draft.value.iptc[.photoMechanicTag] = snapshot.metadata.iptc[.photoMechanicTag]
                draftStore.setVerifiedDraft(draft, for: id)
            }
        }
    }

    private func displaySavedRating(
        _ snapshot: XMPSnapshot, for capture: PhotoCapture, in tab: ReviewTab, surfaceMode: ReviewMode
    ) {
        let id = capture.id
        let previous = marksStore.entry(for: id).rating
        let verified = snapshot.metadata.rating ?? 0
        if previous != verified { marksStore.setRating(verified, for: id) }
        if var draft = draftStore.session(for: id).draft, draft.source == capture.primary {
            draft.snapshot = snapshot
            draft.baseline.rating = snapshot.metadata.rating
            draft.value.rating = snapshot.metadata.rating
            draftStore.setVerifiedDraft(draft, for: id)
        }
        if ratingChangesProjection(from: previous, to: verified, in: tab) {
            updateAfterMark(in: tab, refresh: true, advance: nil, surfaceMode: surfaceMode)
        }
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
        setMetadataDraft(nil, for: capture.id)
        draftStore.session(for: capture.id).revision = nil
        if marksStore.entry(for: capture.id).error != nil { marksStore.removeError(for: capture.id) }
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
        guard let latest = draftStore.session(for: id).draft, latest.isDirty,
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
