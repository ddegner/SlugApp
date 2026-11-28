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
        guard let tab = activeTab, let capture = tab.focused else { return nil }
        guard tab.canWrite, !capture.hasAmbiguousCompanions else {
            notice = "Color labels need an unambiguous capture on a writable APFS volume."
            return nil
        }
        if let block = transferBlock(for: capture) {
            notice = block
            return nil
        }
        if let problem = sidecarWriteProblem(for: capture) {
            notice = problem
            return nil
        }
        return writeLabel(label, for: capture, in: tab, surfaceMode: surfaceMode ?? tab.mode)
    }

    func migrateLocalLabels(in tab: ReviewTab) {
        guard tab.canWrite, tab.labelMigration == nil else { return }
        let candidates = saved.marks.compactMap { id, mark in
            mark.label != .none && tab.byID[id] != nil ? id : nil
        }
        guard !candidates.isEmpty else { return }
        tab.labelMigration = Task(priority: .utility) { [weak self, weak tab] in
            guard let self, let tab else { return }
            defer { tab.labelMigration = nil }
            do { try await Task.sleep(for: .milliseconds(300)) }
            catch { return }
            await historyTask?.value
            for id in candidates {
                guard !Task.isCancelled else { return }
                guard let capture = tab.byID[id], let label = saved.marks[id]?.label, label != .none,
                      drafts[id]?.isDirty != true, !hasReviewModal,
                      canWriteMetadata(for: capture, in: tab) else { continue }
                let lease = tab.lease
                do {
                    let snapshot = try await ratingReader.read(capture.sidecar)
                    var existing = snapshot.hasExplicitLabel ? (snapshot.metadata.label ?? "") : nil
                    if existing == nil {
                        existing = try await ratingReader.readReviewMarks(
                            sidecar: capture.sidecar, embedded: capture.primary.url,
                            pairedJPEG: capture.isPair ? capture.raster?.url : nil
                        ).label
                    }
                    if existing != nil, try await ratingReader.read(capture.sidecar).version != snapshot.version { continue }
                    guard !Task.isCancelled, !hasReviewModal, tab.lease === lease,
                          tabs.contains(where: { $0 === tab }), let current = tab.byID[id],
                          current.sidecar == capture.sidecar, metadataSignature(current) == metadataSignature(capture),
                          saved.marks[id]?.label == label, drafts[id]?.isDirty != true,
                          !metadataPending.contains(id), canWriteMetadata(for: current, in: tab) else { continue }
                    if let existing {
                        guard capture.files.filter({ $0.kind.isImage }).allSatisfy({ $0.isCurrent() }) else { continue }
                        displaySavedLabel(existing, snapshot: snapshot, for: current, in: tab, surfaceMode: tab.mode,
                                          followsRemovedFocus: false)
                    } else {
                        await writeLabel(label, for: current, in: tab, surfaceMode: tab.mode, migration: snapshot)?.value
                    }
                } catch {
                    // Keep the old local label when the portable state cannot be read.
                }
            }
        }
    }

    private func writeLabel(
        _ label: LocalLabel, for capture: PhotoCapture, in tab: ReviewTab,
        surfaceMode: ReviewMode, migration: XMPSnapshot? = nil
    ) -> Task<Void, Never>? {
        let id = capture.id
        let migrating = migration != nil
        guard canWriteMetadata(for: capture, in: tab), !metadataPending.contains(id) else { return nil }
        if let draft = drafts[id], draft.isDirty, draft.source != capture.primary {
            if !migrating { metadataErrors[id] = XMPStoreError.sourceChanged.localizedDescription }
            return nil
        }
        let lease = tab.lease
        let draft = drafts[id]
        let known = migration ?? (draft?.source == capture.primary ? draft?.snapshot : nil)
        metadataPending.insert(id)
        let policy: MetadataWritePolicy = migrating ? .sidecar : preferences.metadataWriteMode
        if !migrating { beginReviewMetadataWrite() }
        metadataWriteGeneration[id, default: 0] += 1
        if !migrating { metadataErrors.removeValue(forKey: id) }
        let task = Task {
            defer {
                withExtendedLifetime(lease) {}
                focusedMetadataWrites.removeValue(forKey: id)
                finishFocusedMetadataWrite(id, in: tab)
                if !migrating { endReviewMetadataWrite() }
            }
            do {
                let prior: XMPSnapshot
                if let known { prior = known }
                else { prior = try await metadata.read(capture.sidecar) }
                guard tab.lease === lease, tabs.contains(where: { $0 === tab }),
                      let current = tab.byID[id], current.sidecar == capture.sidecar,
                      metadataSignature(current) == metadataSignature(capture),
                      canWriteMetadata(for: current, in: tab) else { return }
                guard !migrating || (!hasReviewModal && saved.marks[id]?.label == label && drafts[id]?.isDirty != true) else { return }
                let value = label == .none ? "" : label.title
                let plan = try await metadata.planCaptureWrite(
                    XMPPatch(label: value.isEmpty ? .clear : .set(value)), to: capture,
                    policy: policy, expectedSidecarVersion: prior.version
                )
                let (write, pending) = try await commitCaptureMetadata(plan, for: capture, lease: lease)
                let result = write.snapshot
                guard result.hasExplicitLabel, (result.metadata.label ?? "") == value else {
                    throw XMPStoreError.invalidPacket
                }
                certifyDraftWrite(for: capture, sidecarRevision: write.sidecarRevision)
                displaySavedLabel(value, snapshot: result, for: capture, in: tab, surfaceMode: surfaceMode,
                                  followsRemovedFocus: !migrating)
                await finishReviewMetadataEmbeddings(pending, capture: capture, tab: tab, lease: lease, policy: policy)
            } catch {
                if !migrating {
                    metadataErrors[id] = error.localizedDescription
                    reportMetadataSaveIssue(error.localizedDescription, at: capture.sidecar)
                }
            }
        }
        focusedMetadataWrites[id] = task
        return task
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

    private func finishFocusedMetadataWrite(_ id: String, in tab: ReviewTab) {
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
    ) async -> PhotoCapture {
        let jobID = pending?.id ?? UUID()
        logUnsupportedMetadataTargets(for: capture, policy: policy, jobID: jobID, workflow: .saveMetadata)
        let embedded = await embedAcceptedMetadata(pending, for: capture, in: tab, lease: lease,
                                                   jobID: jobID, workflow: .saveMetadata)
        if let issue = embedded.problem { reportMetadataSaveIssue(issue, at: capture.sidecar, jobID: jobID) }
        return embedded.capture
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
            if advance, activeTab === tab, tab.focus == id, drafts[id]?.value == draft.value,
               let next = advanceMetadata(in: tab, from: id, surfaceMode: sourceMode, direction: direction) {
                loadFocusedMetadata()
                onAdvance?(next)
            }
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
                let (write, pending) = try await commitCaptureMetadata(plan, for: capture, lease: lease)
                if paste != nil { editorialPastes.removeValue(forKey: id) }
                let result = write.snapshot
                var writtenLabel: WrittenReviewLabel?
                if patch.label != .unchanged || patch.iptc[.photoMechanicColorClass] != nil {
                    writtenLabel = await writtenReviewLabel(result, applying: patch, to: capture)
                }
                withExtendedLifetime(lease) {}
                let latest = paste == nil ? drafts[id] : nil
                let updated = MetadataDraft(source: draft.source, snapshot: result, baseline: savedValue,
                                            value: latest?.value ?? savedValue, invalidKeywordInput: latest?.invalidKeywordInput)
                recoveredDraftIDs.remove(id)
                certifyDraftWrite(for: capture, sidecarRevision: write.sidecarRevision)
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
                await finishReviewMetadataEmbeddings(pending, capture: capture, tab: tab, lease: lease, policy: policy)
            } catch {
                metadataErrors[id] = error.localizedDescription
                reportMetadataSaveIssue(error.localizedDescription, at: capture.sidecar)
            }
        }
    }

    private func advanceMetadata(in tab: ReviewTab, from id: String, surfaceMode: ReviewMode, direction: Int) -> String? {
        tab.advanceAfterCaption(from: id, surfaceMode: surfaceMode, direction: direction) { candidate in
            !metadataPending.contains(candidate.id) && canWriteMetadata(for: candidate, in: tab)
        }
    }

    func toggleRating(_ number: Int, surfaceMode: ReviewMode? = nil) {
        guard let id = activeTab?.focused?.id else { return }
        let current = requestedRatings[id]?.number ?? ratings[id] ?? 0
        rate(current == number ? 0 : number, surfaceMode: surfaceMode)
    }

    func rate(_ number: Int, surfaceMode: ReviewMode? = nil) {
        guard let tab = activeTab, let capture = tab.focused else { return }
        guard tab.canWrite, !capture.hasAmbiguousCompanions else {
            notice = "Ratings need an unambiguous capture on a writable APFS volume."
            return
        }
        if let block = transferBlock(for: capture) {
            notice = block
            return
        }
        if let problem = sidecarWriteProblem(for: capture) {
            notice = problem
            return
        }
        let id = capture.id
        let draft = drafts[id]
        if let draft, draft.isDirty, draft.source != capture.primary {
            metadataErrors[id] = XMPStoreError.sourceChanged.localizedDescription
            return
        }
        let request = RatingRequest(number: number, surfaceMode: surfaceMode ?? tab.mode,
                                    policy: preferences.metadataWriteMode)
        if let previous = requestedRatings[id] {
            requestedRatings[id] = request
            if previous.number != request.number, previous.policy == request.policy, let write = queuedRatingEmbeddings[id] {
                metadataImageWriteQueue.supersedeIfWaiting(write)
            }
            return
        }
        guard metadataPending.insert(id).inserted else { return }
        requestedRatings[id] = request
        beginReviewMetadataWrite()
        let known = draft?.source == capture.primary ? draft?.snapshot : nil
        metadataWriteGeneration[id, default: 0] += 1
        metadataErrors.removeValue(forKey: id)
        let originalRating = ratings[id]
        // In Preview's stable order, accept the next shortcut against the next frame.
        let advancesImmediately = preferences.autoAdvance && request.surfaceMode == .preview
            && !tab.hasRatingFilter && tab.sort != .rating
        if advancesImmediately {
            showOptimisticRating(request, for: id, in: tab)
        }
        focusedMetadataWrites[id] = Task {
            await saveRequestedRatings(for: capture, in: tab, known: known, originalRating: originalRating,
                                       displayedOptimistically: advancesImmediately)
        }
    }

    func isRatingWritePending(_ captureID: String) -> Bool { requestedRatings[captureID] != nil }

    private func showOptimisticRating(_ request: RatingRequest, for id: String, in tab: ReviewTab) {
        ratings[id] = request.number
        updateAfterMark(in: tab, refresh: tab.hasRatingFilter || tab.sort == .rating,
                        advance: .focusedFrame, surfaceMode: request.surfaceMode)
    }

    private func saveRequestedRatings(
        for initial: PhotoCapture, in tab: ReviewTab, known: XMPSnapshot?, originalRating: Int?,
        displayedOptimistically: Bool
    ) async {
        let id = initial.id
        let lease = tab.lease
        defer {
            withExtendedLifetime(lease) {}
            requestedRatings.removeValue(forKey: id)
            queuedRatingEmbeddings.removeValue(forKey: id)
            focusedMetadataWrites.removeValue(forKey: id)
            finishFocusedMetadataWrite(id, in: tab)
            endReviewMetadataWrite()
        }
        var capture = initial
        var lastSaved: (snapshot: XMPSnapshot, mode: ReviewMode)?
        var superseding: (record: PendingMetadataEmbedding, policy: MetadataWritePolicy)?
        if !displayedOptimistically, let request = requestedRatings[id], tab.focus == id {
            showOptimisticRating(request, for: id, in: tab)
        }
        do {
            var previous: XMPSnapshot
            if let known { previous = known }
            else { previous = try await metadata.read(capture.sidecar) }

            while let request = requestedRatings[id] {
                guard canWriteMetadata(for: capture, in: tab) else {
                    if let lastSaved { displaySavedRating(lastSaved.snapshot, for: capture, in: tab, surfaceMode: lastSaved.mode) }
                    return
                }
                if let earlier = superseding, earlier.policy != request.policy {
                    superseding = nil
                    capture = await finishReviewMetadataEmbeddings(earlier.record, capture: capture, tab: tab,
                                                                   lease: lease, policy: earlier.policy)
                    continue
                }
                let plan = try await metadata.planCaptureWrite(XMPPatch(rating: .set(request.number)), to: capture,
                                                              policy: request.policy, expectedSidecarVersion: previous.version)
                let (write, pending) = try await commitCaptureMetadata(plan, for: capture, lease: lease,
                                                                       superseding: superseding?.record)
                superseding = nil
                let result = write.snapshot
                certifyDraftWrite(for: capture, sidecarRevision: write.sidecarRevision)
                lastSaved = (result, request.surfaceMode)
                // A correction must build on this verified write. Reading a fresh version here
                // could silently override a competing editor's change.
                previous = result
                if requestedRatings[id]?.number == request.number {
                    displaySavedRating(result, for: capture, in: tab, surfaceMode: request.surfaceMode)
                }
                let jobID = pending?.id ?? UUID()
                logUnsupportedMetadataTargets(for: capture, policy: request.policy, jobID: jobID, workflow: .saveMetadata)
                if let pending {
                    if let latest = requestedRatings[id], latest.number != request.number, latest.policy == request.policy {
                        superseding = (pending, request.policy)
                        continue
                    }
                    let imageWrite = enqueueMetadataEmbedding(pending, for: capture, in: tab, lease: lease,
                                                              jobID: jobID, workflow: .saveMetadata)
                    queuedRatingEmbeddings[id] = imageWrite.id
                    defer { queuedRatingEmbeddings.removeValue(forKey: id) }
                    do {
                        let outcome = try await imageWrite.value()
                        capture = outcome.capture
                        if let problem = outcome.problem { reportMetadataSaveIssue(problem, at: capture.sidecar, jobID: jobID) }
                    } catch is MetadataImageWriteSuperseded {
                        superseding = (pending, request.policy)
                        continue
                    }
                }
                if let latest = requestedRatings[id], latest.number == request.number, latest.policy == request.policy { return }
            }
        } catch {
            if let earlier = superseding, let target = earlier.record.remaining.first,
               (try? await metadata.read(target.sidecar).version) == target.sidecarVersion {
                // The replacement did not publish. Finish the last verified rating and its existing receipt.
                await finishReviewMetadataEmbeddings(earlier.record, capture: capture, tab: tab,
                                                     lease: lease, policy: earlier.policy)
            }
            if let lastSaved {
                displaySavedRating(lastSaved.snapshot, for: capture, in: tab, surfaceMode: lastSaved.mode)
            } else {
                let previous = ratings[id]
                ratings[id] = originalRating
                if ratingChangesProjection(from: previous, to: originalRating, in: tab) {
                    updateAfterMark(in: tab, refresh: true, advance: nil)
                }
            }
            metadataErrors[id] = error.localizedDescription
            reportMetadataSaveIssue(error.localizedDescription, at: capture.sidecar)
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
    func saveNamedCaptionTemplate(_ template: CaptionTemplate, named name: String) throws -> CaptionTemplatePreset {
        let name = try checkedCaptionTemplateName(name)
        if let invalid = template.validationError { throw invalid }
        guard template.hasStoredValues else { throw CaptionTemplateLibraryError.emptyTemplate }

        var templates = saved.namedCaptionTemplates
        let existing = templates.firstIndex { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        let id = existing.map { templates[$0].id } ?? UUID()
        let preset = CaptionTemplatePreset(id: id, name: name, template: template)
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

    @discardableResult
    func applyTemplate(
        expectedTabID: UUID? = nil, expectedCaptureIDs: Set<String>? = nil, stagedTemplate: CaptionTemplate? = nil,
        updateCurrentTemplate: Bool = true
    ) -> Bool {
        guard let tab = activeTab else { return false }
        let template = stagedTemplate ?? saved.template
        let captures = currentSelection
        if (expectedTabID.map { $0 != tab.id } ?? false)
            || (expectedCaptureIDs.map { $0 != Set(captures.map(\.id)) } ?? false) {
            notice = "The selected frames in view changed. Review the selection and apply the template again."
            return false
        }
        guard tab.canWrite else { return false }
        if let invalid = template.validationError {
            notice = invalid.localizedDescription
            return false
        }
        if let block = captures.lazy.compactMap({ self.transferBlock(for: $0) }).first {
            notice = block
            return false
        }
        guard !captures.isEmpty, template.hasContent, captures.allSatisfy({
            !metadataPending.contains($0.id) && drafts[$0.id]?.isDirty != true
                && editorialPastes[$0.id] == nil && !$0.hasAmbiguousCompanions
        }) else {
            notice = "Save unfinished captions and select unambiguous frames before applying the template."
            return false
        }
        let fixedDateTimeZone = TimeZone.current
        let patch = template.xmpPatch.resolvingToday(in: fixedDateTimeZone)
        let lease = tab.lease
        guard let taskID = captures.first?.id else { return false }
        let captureIDs = Set(captures.map(\.id))
        let policy = preferences.metadataWriteMode
        metadataPending.formUnion(captureIDs)
        beginReviewMetadataWrite()
        for capture in captures { metadataWriteGeneration[capture.id, default: 0] += 1 }
        if updateCurrentTemplate, let stagedTemplate { saved.template = stagedTemplate }
        saveWorkspace()
        focusedMetadataWrites[taskID] = Task {
            defer {
                focusedMetadataWrites.removeValue(forKey: taskID)
                metadataBatchSidecarsReady.subtract(captureIDs)
                metadataPending.subtract(captureIDs)
                loadFocusedMetadata()
                endReviewMetadataWrite()
            }
            var written = 0
            var failures: [String] = []
            var effects = BatchTemplateMetadataEffects()
            var embeddings: [(capture: PhotoCapture, jobID: UUID, write: MetadataImageWrite<MetadataProjectionOutcome>)] = []
            @MainActor func finishNextEmbedding() async {
                let (capture, jobID, write) = embeddings.removeFirst()
                let outcome = await metadataEmbeddingResult(write, for: capture)
                if let problem = outcome.problem { reportMetadataSaveIssue(problem, at: capture.sidecar, jobID: jobID) }
            }
            for (index, capture) in captures.enumerated() {
                if embeddings.count == MetadataImageWriteQueue.batchWindow { await finishNextEmbedding() }
                do {
                    let plan = try await metadata.planCaptureWrite(
                        patch, to: capture, policy: policy, fixedDateTimeZone: fixedDateTimeZone
                    )
                    let (write, pending) = try await commitCaptureMetadata(plan, for: capture, lease: lease)
                    let result = write.snapshot
                    if result.version != plan.expectedVersion { written += 1 }
                    await recordBatchTemplateMetadata(result, applying: patch, to: capture, effects: &effects)
                    let jobID = pending?.id ?? UUID()
                    logUnsupportedMetadataTargets(for: capture, policy: policy, jobID: jobID, workflow: .batchMetadata)
                    if let pending {
                        let embedding = enqueueMetadataEmbedding(pending, for: capture, in: tab, lease: lease,
                                                                jobID: jobID, workflow: .batchMetadata, priority: .batch)
                        embeddings.append((capture, jobID, embedding))
                    }
                } catch {
                    let errorMessage = error.localizedDescription
                    metadataErrors[capture.id] = errorMessage
                    failures.append("\(capture.filename) — \(errorMessage)")
                }
                if (index + 1).isMultiple(of: MetadataImageWriteQueue.batchWindow) || index == captures.count - 1 {
                    finishBatchTemplateMetadata(effects, in: tab)
                    effects = BatchTemplateMetadataEffects()
                }
            }
            while !embeddings.isEmpty { await finishNextEmbedding() }
            withExtendedLifetime(lease) {}
            let unchanged = captures.count - written - failures.count
            let unchangedSummary = unchanged > 0 ? " \(unchanged) unchanged." : ""
            if failures.isEmpty {
                notice = "Template saved to \(written) \(written == 1 ? "sidecar" : "sidecars")." + unchangedSummary
            } else {
                notice = "\(written) saved, \(failures.count) failed." + unchangedSummary + "\n\n" + failures.prefix(8).joined(separator: "\n")
            }
        }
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

    func sidecarWriteProblem(for capture: PhotoCapture) -> String? {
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
