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

typealias ReviewMarkRead = (rating: Int?, label: String?)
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
    func loadFocusedMetadata(force: Bool = false) {
        finishMetadataAutosavesLeavingFocus()
        guard let capture = focusedCapture, let lease = activeTab?.lease,
              permitsFocusedMetadataRead(for: capture.id) else {
            cancelFocusedMetadata()
            return
        }
        let version = metadataSignature(capture)
        if let draft = drafts[capture.id], draft.isDirty {
            if draft.source != capture.primary {
                metadataErrors[capture.id] = XMPStoreError.sourceChanged.localizedDescription
                cancelFocusedMetadata()
                return
            }
            if !recoveredDraftIDs.contains(capture.id) {
                cancelFocusedMetadata()
                return
            }
        } else if !force, drafts[capture.id] != nil, let revision = draftVersions[capture.id], revision.matches(version),
                  metadataErrors[capture.id] == nil {
            if revision.verified == version, revision.awaitingScanFrom != nil {
                draftVersions[capture.id] = MetadataDraftRevision(verified: version)
            }
            cancelFocusedMetadata()
            return
        }
        if !force, focusedMetadataRequest?.captureID == capture.id,
           focusedMetadataRequest?.revision == version { return }

        cancelFocusedMetadata()
        let request = FocusedMetadataRequest(captureID: capture.id, revision: version)
        focusedMetadataRequest = request
        let writeGeneration = metadataWriteGeneration[capture.id, default: 0]
        focusedMetadataTask = Task { [weak self] in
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
                      metadataWriteGeneration[capture.id, default: 0] == writeGeneration else { return nil }
                return current
            }
            do {
                let review = try await metadata.readReviewMetadata(for: capture)
                guard let current = currentCapture() else { return }
                let snapshot = review.snapshot
                let values = review.values
                let id = capture.id
                let writeProblem = recordSidecarWriteProblem(from: review, for: id)
                if let draft = drafts[id], draft.isDirty {
                    guard recoveredDraftIDs.remove(id) != nil, draft.source == current.primary else { return }
                    if let writeProblem {
                        metadataErrors[id] = writeProblem
                    } else if draft.snapshot.version != snapshot.version {
                        let recovered = MetadataDraft(source: draft.source, snapshot: snapshot, baseline: values,
                                                      value: overlayEdits(from: draft, onto: values),
                                                      invalidKeywordInput: draft.invalidKeywordInput)
                        if recovered.isDirty {
                            metadataErrors[id] = XMPStoreError.conflict.localizedDescription
                        } else {
                            // The verified sidecar can already contain the edits when Quit interrupted checkpoint cleanup.
                            setMetadataDraft(recovered, for: id)
                            draftVersions[id] = MetadataDraftRevision(verified: version)
                            metadataErrors.removeValue(forKey: id)
                        }
                    } else {
                        draftVersions[id] = MetadataDraftRevision(verified: version)
                        metadataErrors.removeValue(forKey: id)
                    }
                } else {
                    drafts[id] = MetadataDraft(source: capture.primary, snapshot: snapshot, baseline: values, value: values)
                    draftVersions[id] = MetadataDraftRevision(verified: version)
                    metadataErrors.removeValue(forKey: id)
                }
                let rating = values.rating ?? 0
                let previousRating = ratings[id]
                if ratings[id] != rating { ratings[id] = rating }
                let label = review.portableLabel
                let previousLabel = portableLabels[id]
                let wasKnown = !knownLabelIDs.insert(id).inserted
                if previousLabel != label { portableLabels[id] = label }
                ratingVersions[id] = version
                if let tab = activeTab,
                   ratingChangesProjection(from: previousRating, to: rating, in: tab)
                    || colorChangesProjection(from: previousLabel, wasKnown: wasKnown, to: label, id: id, in: tab) {
                    updateAfterMark(in: tab, refresh: true, advance: nil)
                }
            } catch is CancellationError {
                return
            } catch {
                guard currentCapture() != nil else { return }
                metadataErrors[capture.id] = error.localizedDescription
            }
        }
    }

    private func permitsFocusedMetadataRead(for id: String) -> Bool {
        !metadataPending.contains(id) || metadataBatchSidecarsReady.contains(id)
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
            tab.updateVisible(marks: saved.marks, ratings: ratings, labels: portableLabels, knownLabelIDs: knownLabelIDs)
            resolveReviewPosition(in: tab)
            if tab.id == activeID, tab.focus != previousFocus { loadFocusedMetadata() }
        }
    }

    func loadViewportReviewMarks(_ captures: [PhotoCapture], in tab: ReviewTab) async {
        await readReviewMarks(captures, in: tab, viewportOnly: true)
    }

    private func readReviewMarks(_ captures: [PhotoCapture], in tab: ReviewTab, viewportOnly: Bool) async {
        let lease = tab.lease
        defer { withExtendedLifetime(lease) {} }

        func isCurrent() -> Bool {
            !Task.isCancelled && tab.lease === lease && (!viewportOnly || (tab.id == activeID && !tab.metadataLoading))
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
                guard ratingVersions[capture.id] != signature, !metadataPending.contains(capture.id),
                      tab.byID[capture.id].map({ metadataSignature($0) }) == signature else { return nil }
                return ReviewMarkReadRequest(capture: capture, signature: signature,
                                             writeGeneration: metadataWriteGeneration[capture.id, default: 0])
            }
            if batch.isEmpty {
                // A follow-up can cross thousands of already cached captures without an I/O suspension.
                if start % 512 == 0 {
                    await Task.yield()
                    guard isCurrent() else { return }
                }
            } else {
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
            guard !metadataPending.contains(id), ratingVersions[id] != request.signature,
                  tab.byID[id].map({ metadataSignature($0) }) == request.signature else { continue }
            guard metadataWriteGeneration[id, default: 0] == request.writeGeneration else {
                if tab.allRatingsTask != nil { tab.needsReviewMarkRefresh = true }
                continue
            }
            ratingVersions[id] = request.signature
            let rating = result.mark.rating ?? 0
            if ratings[id] != rating {
                changes[id] = rating
                needsProjection = needsProjection || ratingChangesProjection(from: ratings[id], to: rating, in: tab)
            }
            let label = result.mark.label
            let previousLabel = portableLabels[id]
            let wasKnown = !knownLabelIDs.insert(id).inserted
            if previousLabel != label { changedLabels.updateValue(label, forKey: id) }
            needsProjection = needsProjection
                || colorChangesProjection(from: previousLabel, wasKnown: wasKnown, to: label, id: id, in: tab)
        }
        if !changes.isEmpty {
            ratings.merge(changes) { _, current in current }
        }
        if !changedLabels.isEmpty {
            var labels = portableLabels
            for (id, label) in changedLabels { labels[id] = label }
            portableLabels = labels
        }
        if needsProjection {
            let previousFocus = tab.focus
            tab.updateVisible(marks: saved.marks, ratings: ratings, labels: portableLabels, knownLabelIDs: knownLabelIDs)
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
        let local = saved.marks[id]?.label ?? .none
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
        surfaceMode: ReviewMode, followsRemovedFocus: Bool
    ) {
        let id = capture.id
        if portableLabels[id] != value { portableLabels[id] = value }
        if retireLocalLabel(for: id) { saveWorkspace() }
        if var draft = drafts[id], draft.source == capture.primary {
            draft.snapshot = snapshot
            draft.baseline.label = value.isEmpty ? nil : value
            draft.value.label = draft.baseline.label
            recoveredDraftIDs.remove(id)
            setMetadataDraft(draft, for: id)
        }
        if tab.hasColorFilter || tab.sort == .colorClass {
            let followsFocus = followsRemovedFocus && tab.id == activeID && tab.focus == id
            let advance: MarkAdvance = followsFocus ? .removedFocusedFrame : .removedSelection
            updateAfterMark(in: tab, refresh: true, advance: advance, surfaceMode: surfaceMode)
        }
    }

    private func retireLocalLabel(for id: String) -> Bool {
        guard var mark = saved.marks[id], mark.label != .none else { return false }
        mark.label = .none
        saved.marks[id] = mark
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
        guard let draft = drafts[capture.id], draft.source == capture.primary else { return nil }
        guard draft.isDirty || draftVersions[capture.id]?.matches(metadataSignature(capture)) == true else { return nil }
        return draft
    }

    private func certifyDraftWrite(for capture: PhotoCapture, sidecarRevision: String?) {
        let previous = metadataSignature(capture)
        // The published sidecar can only carry forward metadata read against these same image revisions.
        guard draftVersions[capture.id]?.matches(previous) == true else { return }
        let verified = metadataSignature(capture, sidecarRevision: sidecarRevision)
        draftVersions[capture.id] = MetadataDraftRevision(verified: verified, awaitingScanFrom: previous)
    }

    func finishFocusedMetadataWrite(_ id: String, in tab: ReviewTab) {
        metadataPending.remove(id)
        resumeMetadataAutosave(afterWriteTo: id)
        guard activeTab === tab, let capture = tab.focused, capture.id == id,
              metadataErrors[id] == nil, inspectorDraft(for: capture) == nil else { return }
        loadFocusedMetadata()
    }

    func publishMetadataImageRevision(_ updated: PhotoFile, replacing original: PhotoFile, for id: String) {
        advanceHandoffMetadataCapture(id) { $0.replacingFile(original, with: updated) }
        let request = metadataAutosaves[id]
        if let request { request.capture = request.capture.replacingFile(original, with: updated) }
        let affectedTabs = if let tab = request?.tab, !tabs.contains(where: { $0 === tab }) { tabs + [tab] } else { tabs }
        for tab in affectedTabs {
            guard let previous = tab.byID[id], previous.files.contains(original) else { continue }
            tab.publishMetadataImage(updated, replacing: original, captureID: id)
            guard let current = tab.byID[id] else { continue }
            if let draft = drafts[id], draft.source == previous.primary {
                setMetadataDraft(MetadataDraft(source: current.primary, snapshot: draft.snapshot,
                                               baseline: draft.baseline, value: draft.value,
                                               invalidKeywordInput: draft.invalidKeywordInput), for: id)
                let oldSignature = metadataSignature(previous)
                if let version = draftVersions[id], version.matches(oldSignature) {
                    let oldPrefix = metadataSignature(previous, sidecarRevision: nil)
                    if version.verified.hasPrefix(oldPrefix) {
                        let suffix = String(version.verified.dropFirst(oldPrefix.count))
                        let newSignature = metadataSignature(current, sidecarRevision: suffix)
                        draftVersions[id] = MetadataDraftRevision(verified: newSignature,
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
        policy: MetadataWritePolicy
    ) async -> MetadataProjectionOutcome {
        let jobID = pending?.id ?? UUID()
        logUnsupportedMetadataTargets(for: capture, policy: policy, jobID: jobID, workflow: .saveMetadata)
        let embedded = await embedAcceptedMetadata(pending, for: capture, in: tab, lease: lease,
                                                   jobID: jobID, workflow: .saveMetadata)
        if let issue = embedded.problem { reportMetadataSaveIssue(issue, at: capture.sidecar, jobID: jobID) }
        return embedded
    }

    func reloadMetadata(_ capture: PhotoCapture) {
        guard !metadataPending.contains(capture.id) else { return }
        cancelMetadataAutosave(for: capture.id)
        metadataWriteGeneration[capture.id, default: 0] += 1
        setMetadataDraft(nil, for: capture.id)
        draftVersions.removeValue(forKey: capture.id)
        metadataErrors.removeValue(forKey: capture.id)
        loadFocusedMetadata(force: true)
    }

    @discardableResult
    func checkInterruptedSidecar(_ write: InterruptedSidecarWrite) -> Task<Void, Never>? {
        let capture = write.capture
        let id = capture.id
        guard interruptedSidecarWrites[id]?.id == write.id,
              let tab = tabs.first(where: { $0.lease.url == write.folder && $0.byID[id] != nil }),
              tab.canReviewPhotos, metadataPending.insert(id).inserted else { return nil }
        let lease = tab.lease
        metadataWriteGeneration[id, default: 0] += 1
        let task = Task {
            defer {
                withExtendedLifetime(lease) {}
                focusedMetadataWrites.removeValue(forKey: id)
                metadataPending.remove(id)
            }
            do {
                let proof = try await metadata.verifyInterruptedSidecar(for: capture, intended: write.intendedVersion)
                guard interruptedSidecarWrites[id]?.id == write.id, tab.lease === lease,
                      tabs.contains(where: { $0 === tab }), let current = tab.byID[id],
                      MetadataAutosave.matches(capture, current) else { throw XMPStoreError.sourceChanged }
                let currentSidecar = current.files.first { $0.kind == .xmp }
                let update: (PhotoCapture) -> PhotoCapture = { $0.publishingSidecar(proof.sidecar, replacing: currentSidecar) }
                for affectedTab in tabs { affectedTab.publishMetadataCapture(id, updating: update) }
                advanceHandoffMetadataCapture(id, updating: update)

                let review = proof.review
                let latest = drafts[id]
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
                draftVersions[id] = MetadataDraftRevision(verified: signature)
                ratingVersions[id] = signature
                let previousRating = ratings.updateValue(review.values.rating ?? 0, forKey: id)
                let previousLabel = portableLabels[id]
                let wasKnown = !knownLabelIDs.insert(id).inserted
                portableLabels[id] = review.portableLabel
                if review.snapshot.hasExplicitLabel, retireLocalLabel(for: id) { saveWorkspace() }
                if ratingChangesProjection(from: previousRating, to: ratings[id], in: tab)
                    || colorChangesProjection(from: previousLabel, wasKnown: wasKnown, to: review.portableLabel, id: id, in: tab) {
                    updateAfterMark(in: tab, refresh: true, advance: nil)
                }
                interruptedSidecarWrites.removeValue(forKey: id)
                metadataErrors.removeValue(forKey: id)
                if let record = try await metadataEmbeddingJournal.record(write.id, in: lease.url) {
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
        focusedMetadataWrites[id] = task
        return task
    }

    @discardableResult
    func recheckMetadataVersion(_ capture: PhotoCapture) -> Task<Void, Never>? {
        let id = capture.id
        guard let tab = activeTab, tab.focused?.id == id, !capture.hasAmbiguousCompanions,
              let draft = drafts[id], draft.isDirty,
              !metadataPending.contains(id) else { return nil }
        let lease = tab.lease
        let source = draft.source
        guard source == capture.primary else {
            metadataErrors[id] = XMPStoreError.sourceChanged.localizedDescription
            return nil
        }
        let generation = metadataWriteGeneration[id, default: 0] + 1
        metadataWriteGeneration[id] = generation
        return Task {
            defer { withExtendedLifetime(lease) {} }
            @MainActor func isCurrentRecheck() -> Bool {
                metadataWriteGeneration[id] == generation && !metadataPending.contains(id)
                    && tab.lease === lease && tabs.contains { $0 === tab }
            }
            do {
                let review = try await metadata.readReviewMetadata(for: capture, requiresExistingSidecar: false)
                guard isCurrentRecheck(), let draft = drafts[id] else { return }
                guard let current = tab.byID[id], !current.hasAmbiguousCompanions,
                      current.primary == source, current.sidecar == capture.sidecar, source.isCurrent() else {
                    metadataErrors[id] = XMPStoreError.sourceChanged.localizedDescription
                    return
                }
                if let problem = recordSidecarWriteProblem(from: review, for: id) {
                    metadataErrors[id] = problem
                    return
                }
                let newBaseline = review.values
                let rebased = overlayEdits(from: draft, onto: newBaseline)
                recoveredDraftIDs.remove(id)
                setMetadataDraft(
                    MetadataDraft(source: source, snapshot: review.snapshot, baseline: newBaseline, value: rebased,
                                  invalidKeywordInput: draft.invalidKeywordInput), for: id
                )
                let version = metadataSignature(current)
                draftVersions[id] = MetadataDraftRevision(verified: version)
                ratingVersions[id] = version
                metadataErrors.removeValue(forKey: id)
                let rating = newBaseline.rating ?? 0
                let label = review.portableLabel
                let previousRating = ratings[id]
                let previousLabel = portableLabels[id]
                let wasKnown = !knownLabelIDs.insert(id).inserted
                if previousRating != rating { ratings[id] = rating }
                if previousLabel != label { portableLabels[id] = label }
                if ratingChangesProjection(from: previousRating, to: rating, in: tab)
                    || colorChangesProjection(from: previousLabel, wasKnown: wasKnown, to: label, id: id, in: tab) {
                    updateAfterMark(in: tab, refresh: true, advance: nil)
                }
            } catch {
                if isCurrentRecheck() { metadataErrors[id] = error.localizedDescription }
            }
        }
    }

    func saveMetadata(
        _ capture: PhotoCapture, advance: Bool = false, surfaceMode: ReviewMode? = nil,
        direction: Int = 1,
        onAdvance: (@MainActor (String) -> Void)? = nil
    ) {
        guard let tab = activeTab else { return }
        if metadataPending.contains(capture.id), advance, hasScheduledMetadataAutosave(for: capture),
           tab.focus == capture.id, drafts[capture.id]?.invalidKeywordInput == nil {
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
        guard canWriteMetadata(for: capture, in: tab), let draft = drafts[capture.id],
              draft.invalidKeywordInput == nil else { return }
        guard draft.source == capture.primary else {
            metadataErrors[capture.id] = XMPStoreError.sourceChanged.localizedDescription
            return
        }
        if let paste, paste.tabID != tab.id || paste.capture != capture {
            metadataErrors[capture.id] = XMPStoreError.sourceChanged.localizedDescription
            return
        }
        if !draft.isDirty, paste == nil {
            guard advance, inspectorDraft(for: capture) != nil,
                  !metadataPending.contains(capture.id), metadataErrors[capture.id] == nil,
                  tab.focused?.id == capture.id,
                  let next = advanceMetadata(
                      in: tab, from: capture.id, surfaceMode: surfaceMode ?? tab.mode, direction: direction
                  ) else { return }
            loadFocusedMetadata()
            onAdvance?(next)
            return
        }
        guard metadataPending.insert(capture.id).inserted else { return }
        let id = capture.id
        let lease = tab.lease
        let sourceMode = surfaceMode ?? tab.mode
        let patch = changedFields(draft)
        let savedValue = paste?.preview(on: draft.baseline) ?? draft.value
        let policy = preferences.metadataWriteMode
        beginReviewMetadataWrite()
        metadataWriteGeneration[id, default: 0] += 1
        metadataErrors.removeValue(forKey: id)
        focusedMetadataWrites[id] = Task {
            defer {
                focusedMetadataWrites.removeValue(forKey: id)
                finishFocusedMetadataWrite(id, in: tab)
                endReviewMetadataWrite()
            }
            @MainActor func advanceIfStillFocused() {
                guard advance, activeTab === tab, tab.focus == id,
                      let next = advanceMetadata(in: tab, from: id, surfaceMode: sourceMode, direction: direction)
                else { return }
                loadFocusedMetadata()
                onAdvance?(next)
            }
            if policy.writesSidecar, paste == nil, drafts[id]?.value == draft.value { advanceIfStillFocused() }
            do {
                let plan: CaptureMetadataWritePlan
                if let paste {
                    plan = try await metadata.planCaptureEditorialPaste(
                        paste.clipboard.snapshot, to: capture, policy: policy,
                        expectedSidecarVersion: paste.expectedSidecarVersion
                    )
                } else {
                    plan = try await metadata.planCaptureWrite(
                        patch, to: capture, policy: policy, expectedSidecarVersion: draft.snapshot.version
                    )
                }
                let (write, pending) = try await commitCaptureMetadata(plan, for: capture, in: tab, lease: lease,
                                                                       writtenDraftValue: paste == nil || policy.writesSidecar ? savedValue : nil)
                if paste != nil { editorialPastes.removeValue(forKey: id) }
                let result = write.snapshot
                let savedCapture = write.imageOnlyCapture ?? capture
                var writtenLabel: WrittenReviewLabel?
                if patch.label != .unchanged || patch.iptc[.photoMechanicColorClass] != nil {
                    writtenLabel = await writtenReviewLabel(result, applying: patch, to: savedCapture)
                }
                withExtendedLifetime(lease) {}
                let latest = paste == nil ? drafts[id] : nil
                let baseline = policy.writesSidecar ? savedValue : result.metadata
                let updated = MetadataDraft(source: savedCapture.primary, snapshot: result, baseline: baseline,
                                            value: latest?.value ?? baseline, invalidKeywordInput: latest?.invalidKeywordInput)
                recoveredDraftIDs.remove(id)
                certifyDraftWrite(for: savedCapture, sidecarRevision: write.sidecarRevision)
                setMetadataDraft(updated, for: id)
                let previousRating = ratings[id]
                let rating = draft.value.rating ?? 0
                ratings[id] = rating
                var labelChanged = false
                if let writtenLabel {
                    let becameKnown = knownLabelIDs.insert(id).inserted
                    labelChanged = portableLabels[id] != writtenLabel.value || becameKnown
                    if portableLabels[id] != writtenLabel.value { portableLabels[id] = writtenLabel.value }
                    if writtenLabel.isExplicit, retireLocalLabel(for: id) { saveWorkspace() }
                }
                let previousFocus = tab.focus
                let refilterLabel = labelChanged && tab.hasColorFilter
                let reorderLabel = labelChanged && tab.sort == .colorClass
                let refilterRating = ratingChangesProjection(from: previousRating, to: rating, in: tab)
                let label = portableLabels[id]
                let local = saved.marks[id]?.label ?? .none
                let willHideCurrent = (refilterLabel || refilterRating)
                    && (!tab.includesRating(rating) || !tab.includesColor(label, local: local, isKnown: knownLabelIDs.contains(id)))
                if refilterRating || refilterLabel || reorderLabel {
                    tab.updateVisible(marks: saved.marks, ratings: ratings, labels: portableLabels, knownLabelIDs: knownLabelIDs,
                                      afterMark: willHideCurrent && previousFocus == id ? .removedSelection : nil, surfaceMode: sourceMode)
                }
                if tab.id == activeID, tab.focus != previousFocus { loadFocusedMetadata() }
                if paste != nil || !policy.writesSidecar { advanceIfStillFocused() }
                let current = write.sidecarFile.map { savedCapture.publishingSidecar($0, replacing: write.previousSidecar) } ?? savedCapture
                let embedding = await finishReviewMetadataEmbeddings(pending, capture: current, tab: tab, lease: lease, policy: policy)
                if embedding.problem != nil { cancelMetadataAutosave(for: id) }
            } catch {
                if interruptedSidecarWrites[id] == nil {
                    metadataErrors[id] = error.localizedDescription
                    reportMetadataSaveIssue(error.localizedDescription, at: capture.sidecar)
                }
            }
        }
    }

    private func advanceMetadata(in tab: ReviewTab, from id: String, surfaceMode: ReviewMode, direction: Int) -> String? {
        tab.advanceAfterCaption(from: id, surfaceMode: surfaceMode, direction: direction) { candidate in
            !metadataPending.contains(candidate.id) && canWriteMetadata(for: candidate, in: tab)
        }
    }

    func toggleRating(_ number: Int, surfaceMode: ReviewMode? = nil) {
        let selection = currentSelection
        let targets = selection.isEmpty && activeTab?.selection.isEmpty == true ? focusedCapture.map { [$0] } ?? [] : selection
        guard !targets.isEmpty else { return }
        let alreadyRated = targets.allSatisfy { (requestedRating(for: $0.id) ?? ratings[$0.id] ?? 0) == number }
        rate(alreadyRated ? 0 : number, surfaceMode: surfaceMode)
    }

    @discardableResult
    func rate(_ number: Int, surfaceMode: ReviewMode? = nil) -> Task<Void, Never>? {
        submitReviewMark(.rating(number), surfaceMode: surfaceMode)
    }

    func requestedRating(for id: String) -> Int? {
        requestedMarks[id]?.value.rating ?? followingMarks[id]?.value.rating
    }

    func isRatingWritePending(_ captureID: String) -> Bool { requestedRating(for: captureID) != nil }

    @discardableResult
    private func submitReviewMark(_ value: ReviewMarkValue, surfaceMode: ReviewMode?) -> Task<Void, Never>? {
        guard let tab = activeTab else { return nil }
        let selection = currentSelection
        if selection.count > 1 {
            let hidesSelection = switch value {
            case .rating(let rating): !tab.includesRating(rating)
            case .label(let label): !tab.includesColor(label == .none ? "" : label.title, local: .none, isKnown: true)
            }
            if hidesSelection, deferSelectionMetadataDeparture(resume: { [weak self] in
                _ = self?.submitReviewMark(value, surfaceMode: surfaceMode)
            }) { return nil }
            let blocked = selection.first { capture in
                !canWriteMetadata(for: capture, in: tab)
                    || selectionMetadataWriteInProgress(for: capture)
                    || (metadataPending.contains(capture.id) && requestedMarks[capture.id] == nil)
                    || (drafts[capture.id]?.isDirty == true && drafts[capture.id]?.source != capture.primary)
            }
            if let blocked {
                let problem = transferBlock(for: blocked) ?? sidecarWriteProblem(for: blocked)
                    ?? "\(blocked.filename) is unavailable or has a metadata write in progress."
                reportMetadataSaveIssue(problem, at: blocked.primary.url)
                return nil
            }
            let policy = preferences.metadataWriteMode
            if !policy.writesSidecar {
                let lease = tab.lease
                return Task {
                    for capture in selection {
                        do {
                            _ = try await metadata.planCaptureWrite(value.patch, to: capture, policy: policy)
                        } catch {
                            reportMetadataSaveIssue("\(capture.filename). \(error.localizedDescription)", at: capture.primary.url)
                            return
                        }
                    }
                    guard activeTab === tab, tab.lease === lease, currentSelection == selection,
                          preferences.metadataWriteMode == policy,
                          selection.allSatisfy({ canWriteMetadata(for: $0, in: tab) && !metadataPending.contains($0.id) }) else {
                        reportMetadataSaveIssue("The selection changed while checking the metadata edit.", at: lease.url)
                        return
                    }
                    await submitSelectedReviewMarks(value, selection: selection, in: tab, surfaceMode: surfaceMode).value
                }
            }
            return submitSelectedReviewMarks(value, selection: selection, in: tab, surfaceMode: surfaceMode)
        }
        guard let capture = selection.first ?? (tab.selection.isEmpty ? tab.focused : nil) else { return nil }
        return submitReviewMark(value, for: capture, in: tab, surfaceMode: surfaceMode, isSelection: false)
    }

    private func submitSelectedReviewMarks(
        _ value: ReviewMarkValue, selection: [PhotoCapture], in tab: ReviewTab, surfaceMode: ReviewMode?
    ) -> Task<Void, Never> {
        let writes = selection.compactMap {
            submitReviewMark(value, for: $0, in: tab, surfaceMode: surfaceMode, isSelection: true)
        }
        return Task {
            for write in writes { await write.value }
        }
    }

    private func submitReviewMark(
        _ value: ReviewMarkValue, for capture: PhotoCapture, in tab: ReviewTab, surfaceMode: ReviewMode?, isSelection: Bool
    ) -> Task<Void, Never>? {
        if metadataRecoveryTasks[tab.id] != nil {
            notice = Self.metadataInspectionMessage
            return nil
        }
        guard tab.canWrite, !capture.hasAmbiguousCompanions else {
            let field = value.rating == nil ? "Color labels" : "Ratings"
            notice = "\(field) need an unambiguous capture on a writable APFS volume."
            return nil
        }
        if let block = transferBlock(for: capture) ?? sidecarWriteProblem(for: capture) {
            notice = block
            return nil
        }
        let id = capture.id
        let draft = drafts[id]
        if let draft, draft.isDirty, draft.source != capture.primary {
            metadataErrors[id] = XMPStoreError.sourceChanged.localizedDescription
            return nil
        }
        var request = ReviewMarkRequest(value: value, surfaceMode: surfaceMode ?? tab.mode,
                                        policy: preferences.metadataWriteMode, isSelection: isSelection)
        let firstRating = value.rating != nil && !isRatingWritePending(id)
        let advanceImmediately = request.policy.writesSidecar && !isSelection && firstRating
            && preferences.autoAdvance && request.surfaceMode == .preview
            && !tab.hasRatingFilter && tab.sort != .rating
        request.presentedRating = advanceImmediately
        if let previous = requestedMarks[id] {
            // A correction replaces the pending value of its own field. The other field
            // waits until the first field's sidecar and image projection have finished.
            if previous.value.changesSameField(as: value) {
                request.presentedRating = previous.presentedRating
                requestedMarks[id] = request
                if previous.value != value, previous.policy == request.policy, let write = queuedMarkEmbeddings[id] {
                    metadataImageWriteQueue.supersedeIfWaiting(write)
                }
            } else {
                request.presentedRating = request.presentedRating || followingMarks[id]?.presentedRating == true
                followingMarks[id] = request
            }
            if advanceImmediately { showOptimisticRating(request, for: id, in: tab) }
            return focusedMetadataWrites[id]
        }
        guard metadataPending.insert(id).inserted else { return nil }
        let originalRating = ratings[id]
        requestedMarks[id] = request
        beginReviewMetadataWrite()
        metadataWriteGeneration[id, default: 0] += 1
        metadataErrors.removeValue(forKey: id)
        let known = draft?.source == capture.primary ? draft?.snapshot : nil
        let lease = tab.lease
        if advanceImmediately { showOptimisticRating(request, for: id, in: tab) }
        let write = Task {
            await saveRequestedMarks(for: capture, in: tab, lease: lease, known: known, originalRating: originalRating)
        }
        focusedMetadataWrites[id] = write
        return write
    }

    private func showOptimisticRating(_ request: ReviewMarkRequest, for id: String, in tab: ReviewTab) {
        guard let number = request.value.rating else { return }
        ratings[id] = number
        updateAfterMark(in: tab, refresh: tab.hasRatingFilter || tab.sort == .rating,
                        advance: request.isSelection ? nil : .focusedFrame, surfaceMode: request.surfaceMode)
    }

    private func saveRequestedMarks(
        for initial: PhotoCapture, in tab: ReviewTab, lease: FolderLease, known: XMPSnapshot?, originalRating: Int?
    ) async {
        let id = initial.id
        defer {
            withExtendedLifetime(lease) {}
            requestedMarks.removeValue(forKey: id)
            followingMarks.removeValue(forKey: id)
            queuedMarkEmbeddings.removeValue(forKey: id)
            focusedMetadataWrites.removeValue(forKey: id)
            finishFocusedMetadataWrite(id, in: tab)
            endReviewMetadataWrite()
        }
        var capture = initial
        var lastSaved: (snapshot: XMPSnapshot, request: ReviewMarkRequest)?
        var verifiedRating = originalRating
        var superseding: (record: PendingMetadataEmbedding, policy: MetadataWritePolicy)?
        func showVerifiedMarks() {
            if let lastSaved { displaySavedMark(lastSaved.snapshot, request: lastSaved.request, for: capture, in: tab) }
            let previous = ratings[id]
            if previous != verifiedRating {
                ratings[id] = verifiedRating
                if ratingChangesProjection(from: previous, to: verifiedRating, in: tab) {
                    updateAfterMark(in: tab, refresh: true, advance: nil)
                }
            }
        }
        if let request = requestedMarks[id], !request.presentedRating, tab.focus == id {
            showOptimisticRating(request, for: id, in: tab)
        }
        do {
            var previous: XMPSnapshot
            if let known { previous = known }
            else { previous = try await metadata.read(capture.sidecar) }

            while let request = requestedMarks[id] {
                guard canWriteMetadata(for: capture, in: tab) else {
                    let reason = sidecarWriteProblem(for: capture) ?? transferBlock(for: capture)
                        ?? (tab.isDriveDisconnected ? "The photo’s drive is disconnected." : "The folder is no longer writable.")
                    throw CocoaError(.fileWriteNoPermission, userInfo: [NSLocalizedDescriptionKey: reason])
                }
                if let earlier = superseding, earlier.policy != request.policy {
                    superseding = nil
                    let outcome = await finishReviewMetadataEmbeddings(earlier.record, capture: capture, tab: tab,
                                                                       lease: lease, policy: earlier.policy)
                    capture = outcome.capture
                    if let problem = outcome.problem {
                        showVerifiedMarks()
                        metadataErrors[id] = problem + " The queued mark was not saved."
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
                                                               expectedSidecarVersion: previous.version)
                let (write, pending) = try await commitCaptureMetadata(plan, for: capture, in: tab, lease: lease,
                                                                       superseding: superseding?.record)
                superseding = nil
                let result = write.snapshot
                if case .label(let label) = request.value,
                   !result.hasExplicitLabel || (result.metadata.label ?? "") != (label == .none ? "" : label.title) {
                    throw XMPStoreError.invalidPacket
                }
                let beforeMark = capture
                if let imageOnly = write.imageOnlyCapture { capture = imageOnly }
                certifyDraftWrite(for: capture, sidecarRevision: write.sidecarRevision)
                lastSaved = (result, request)
                if request.value.rating != nil { verifiedRating = result.metadata.rating ?? 0 }
                // Corrections and the next field both build on this verified write.
                previous = result
                if requestedMarks[id]?.value == request.value {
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
                    if let latest = requestedMarks[id], latest.value != request.value, latest.policy == request.policy {
                        superseding = (pending, request.policy)
                        continue
                    }
                    let imageWrite = enqueueMetadataEmbedding(pending, for: capture, in: tab, lease: lease,
                                                              jobID: jobID, workflow: .saveMetadata)
                    queuedMarkEmbeddings[id] = imageWrite.id
                    defer { queuedMarkEmbeddings.removeValue(forKey: id) }
                    do {
                        let outcome = try await imageWrite.value()
                        advanceSelectionBaselineForMark(replacing: capture, version: result.version,
                                                        with: outcome.capture, version: result.version)
                        capture = outcome.capture
                        if let problem = outcome.problem {
                            showVerifiedMarks()
                            cancelMetadataAutosave(for: id)
                            let hasQueuedMark = requestedMarks[id]?.value != request.value || followingMarks[id] != nil
                            let message = hasQueuedMark ? problem + " The queued mark was not saved." : problem
                            if hasQueuedMark { metadataErrors[id] = message }
                            reportMetadataSaveIssue(message, at: capture.sidecar, jobID: jobID)
                            return
                        }
                    } catch is MetadataImageWriteSuperseded {
                        superseding = (pending, request.policy)
                        continue
                    }
                }
                if let latest = requestedMarks[id], latest.value == request.value, latest.policy == request.policy {
                    requestedMarks[id] = followingMarks.removeValue(forKey: id)
                    if let next = requestedMarks[id], !next.presentedRating, tab.focus == id {
                        showOptimisticRating(next, for: id, in: tab)
                    }
                }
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
            if interruptedSidecarWrites[id] == nil {
                metadataErrors[id] = error.localizedDescription
                reportMetadataSaveIssue(error.localizedDescription, at: capture.sidecar)
            }
        }
    }

    func refreshMetadataAfterImageOnlyRecovery(_ capture: PhotoCapture, review: XMPReviewMetadata) {
        let id = capture.id
        let version = metadataSignature(capture)
        let problem = recordSidecarWriteProblem(from: review, for: id)
        if drafts[id]?.isDirty != true {
            let values = review.values
            setMetadataDraft(MetadataDraft(source: capture.primary, snapshot: review.snapshot, baseline: values, value: values), for: id)
            draftVersions[id] = MetadataDraftRevision(verified: version)
        }
        if let problem { metadataErrors[id] = problem }
        else { metadataErrors.removeValue(forKey: id) }
        ratings[id] = review.values.rating ?? 0
        portableLabels[id] = review.portableLabel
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
                              surfaceMode: request.surfaceMode, followsRemovedFocus: !request.isSelection)
        }
    }

    private func displaySavedRating(
        _ snapshot: XMPSnapshot, for capture: PhotoCapture, in tab: ReviewTab, surfaceMode: ReviewMode
    ) {
        let id = capture.id
        let previous = ratings[id]
        let verified = snapshot.metadata.rating ?? 0
        if previous != verified { ratings[id] = verified }
        if var draft = drafts[id], draft.source == capture.primary {
            draft.snapshot = snapshot
            draft.baseline.rating = snapshot.metadata.rating
            draft.value.rating = snapshot.metadata.rating
            recoveredDraftIDs.remove(id)
            setMetadataDraft(draft, for: id)
        }
        if ratingChangesProjection(from: previous, to: verified, in: tab) {
            updateAfterMark(in: tab, refresh: true, advance: nil, surfaceMode: surfaceMode)
        }
    }

    @discardableResult
    func saveNamedCaptionTemplate(
        _ template: CaptionTemplate, named name: String, ingestLayout: MetadataTemplateLayout? = nil,
        ingestReverseGeocodesGPS: Bool? = nil
    ) throws -> CaptionTemplatePreset {
        let name = try checkedCaptionTemplateName(name)
        if let invalid = template.validationError { throw invalid }
        guard template.hasStoredValues || ingestLayout != nil else { throw CaptionTemplateLibraryError.emptyTemplate }

        var templates = saved.namedCaptionTemplates
        let existing = templates.firstIndex { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        let id = existing.map { templates[$0].id } ?? UUID()
        let layout = ingestLayout ?? existing.flatMap { templates[$0].ingestLayout }
        let reverseGeocodesGPS = ingestReverseGeocodesGPS ?? existing.flatMap { templates[$0].ingestReverseGeocodesGPS }
        let preset = CaptionTemplatePreset(id: id, name: name, template: template, ingestLayout: layout,
                                          ingestReverseGeocodesGPS: reverseGeocodesGPS)
        if let existing { templates[existing] = preset }
        else { templates.append(preset) }
        storeNamedCaptionTemplates(templates)
        return preset
    }

    @discardableResult
    func renameNamedCaptionTemplate(_ id: UUID, to name: String) throws -> CaptionTemplatePreset {
        let name = try checkedCaptionTemplateName(name)
        var templates = saved.namedCaptionTemplates
        guard let index = templates.firstIndex(where: { $0.id == id }) else {
            throw CaptionTemplateLibraryError.missing
        }
        guard !templates.contains(where: { $0.id != id && $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            throw CaptionTemplateLibraryError.duplicateName
        }
        templates[index].name = name
        let preset = templates[index]
        storeNamedCaptionTemplates(templates)
        return preset
    }

    func deleteNamedCaptionTemplate(_ id: UUID) throws {
        var templates = saved.namedCaptionTemplates
        guard let index = templates.firstIndex(where: { $0.id == id }) else {
            throw CaptionTemplateLibraryError.missing
        }
        templates.remove(at: index)
        storeNamedCaptionTemplates(templates)
    }

    private func checkedCaptionTemplateName(_ name: String) throws -> String {
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty, label.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else {
            throw CaptionTemplateLibraryError.invalidName
        }
        return label
    }

    private func storeNamedCaptionTemplates(_ templates: [CaptionTemplatePreset]) {
        saved.captionTemplates = templates.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        saveWorkspace()
    }

    func saveCurrentCaptionTemplate(_ template: CaptionTemplate) -> Bool {
        guard template.validationError == nil else { return false }
        saved.template = template
        saveWorkspace()
        return true
    }

    func recordBatchTemplateMetadata(
        _ snapshot: XMPSnapshot, applying patch: XMPPatch, to capture: PhotoCapture, effects: inout BatchTemplateMetadataEffects
    ) async {
        if let rating = snapshot.metadata.rating, ratings[capture.id] != rating { effects.ratings[capture.id] = rating }
        if let label = await writtenReviewLabel(snapshot, applying: patch, to: capture) {
            effects.labels[capture.id] = label
        }
        setMetadataDraft(nil, for: capture.id)
        draftVersions.removeValue(forKey: capture.id)
        if metadataErrors[capture.id] != nil { metadataErrors.removeValue(forKey: capture.id) }
        metadataBatchSidecarsReady.insert(capture.id)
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
        ratings.merge(effects.ratings) { _, verified in verified }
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
        if !changedLabelIDs.isEmpty { portableLabels = updatedLabels }
        if retiredLabels { saveWorkspace() }
        for affectedTab in tabs {
            let refreshRatings = (affectedTab.hasRatingFilter || affectedTab.sort == .rating)
                && effects.ratings.keys.contains { affectedTab.byID[$0] != nil }
            let refreshLabels = (affectedTab.hasColorFilter || affectedTab.sort == .colorClass)
                && changedLabelIDs.contains { affectedTab.byID[$0] != nil }
            guard refreshRatings || refreshLabels else { continue }
            affectedTab.updateVisible(marks: saved.marks, ratings: ratings, labels: portableLabels, knownLabelIDs: knownLabelIDs,
                                      afterMark: affectedTab === tab ? .removedSelection : nil)
        }
        if let id = focusedCapture?.id, metadataBatchSidecarsReady.contains(id) { loadFocusedMetadata() }
    }

    private func metadataSignature(_ capture: PhotoCapture) -> String {
        metadataSignature(capture, sidecarRevision: capture.files.first { $0.kind == .xmp }?.revision)
    }

    private func metadataSignature(_ capture: PhotoCapture, sidecarRevision: String?) -> String {
        let paired = capture.isPair ? capture.raster?.revision ?? "" : ""
        return capture.primary.revision + ":" + paired + ":" + (sidecarRevision ?? "")
    }

    func sidecarWriteProblem(for capture: PhotoCapture, recoveringImageOnlyWrite: Bool = false) -> String? {
        if interruptedSidecarWrites[capture.id] != nil { return InterruptedSidecarWrite.message }
        if !recoveringImageOnlyWrite, let problem = imageOnlyRecoveryBlock(for: capture) { return problem }
        guard capture.reviewSidecar != nil, let problem = sidecarWriteProblems[capture.id],
              capture.files.first(where: { $0.kind == .xmp })?.revision == problem.revision else { return nil }
        return problem.message
    }

    func imageOnlyRecoveryBlock(for capture: PhotoCapture) -> String? {
        guard interruptedMetadataEmbeddings.values.contains(where: {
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
        guard let latest = drafts[id], latest.isDirty,
              latest.source == saved.source || latest.source == capture.primary else { return }
        let pending = MetadataDraft(source: latest.source, snapshot: latest.snapshot, baseline: saved.writtenValue,
                                    value: latest.value, invalidKeywordInput: latest.invalidKeywordInput)
        let updated = MetadataDraft(source: capture.primary, snapshot: review.snapshot, baseline: review.values,
                                    value: overlayEdits(from: pending, onto: review.values), invalidKeywordInput: pending.invalidKeywordInput)
        recoveredDraftIDs.remove(id)
        setMetadataDraft(updated, for: id)
        draftVersions[id] = MetadataDraftRevision(verified: metadataSignature(capture))
        metadataErrors.removeValue(forKey: id)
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
