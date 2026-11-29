import Foundation
import FrameReviewCore

struct AutoIngestDependencies {
    let readMount: @Sendable (URL) -> AutoIngestMount?
    let openRule: @MainActor (AutoIngestRule, AutoIngestMount) throws -> AutoIngestLeases
    let revalidateRule: @MainActor (AutoIngestLeases, AutoIngestRule, AutoIngestMount) throws -> Void
}

extension Workspace {
    func prepareAutoIngestRule(
        from sourcePreset: IngestPreset, completion: @escaping @MainActor (Result<AutoIngestRule, any Error>?) -> Void
    ) {
        let preset: IngestPreset
        do {
            preset = try freezeAutoIngestPreset(sourcePreset)
        } catch {
            completion(.failure(error))
            return
        }
        pickFolders("Choose a folder on the card", prompt: "Review Card and Destinations", onCancel: {
            completion(nil)
        }) { [weak self] urls in
            guard let self, let url = urls.first else { completion(nil); return }
            do {
                let rule = try access.makeAutoIngestRule(card: FolderLease(url), preset: preset)
                if saved.autoIngestRules?.contains(where: { $0.sourceVolumeUUID == rule.sourceVolumeUUID }) == true {
                    throw AutoIngestError.alreadyRegistered(rule.cardName)
                }
                completion(.success(rule))
            } catch {
                completion(.failure(error))
            }
        }
    }

    func freezeAutoIngestPreset(_ original: IngestPreset) throws -> IngestPreset {
        var preset = original
        preset.options.incremental = true
        if preset.options.metadata == .saved {
            preset.options.jobTemplate = try saved.resolveCaptionTemplate(id: preset.options.captionTemplateID)
            preset.options.metadata = .job
        }
        preset.options.captionTemplateID = nil
        if preset.options.metadata == .job {
            let template = preset.options.jobTemplate
            if let invalid = template.validationError { throw invalid }
            guard template.hasContent else { throw AutoIngestError.emptyTemplate }
        }
        return preset
    }

    func saveAutoIngestRule(_ rule: AutoIngestRule) {
        var rules = saved.autoIngestRules ?? []
        guard !rules.contains(where: { $0.sourceVolumeUUID == rule.sourceVolumeUUID }) else { return }
        var rule = rule
        rule.hasCheckedPriorTransfers = true
        rules.append(rule)
        saved.autoIngestRules = rules
        saveWorkspace()
    }

    func setAutoIngestRuleEnabled(_ id: UUID, enabled: Bool) {
        guard let index = saved.autoIngestRules?.firstIndex(where: { $0.id == id }) else { return }
        saved.autoIngestRules?[index].enabled = enabled
        saveWorkspace()
        startQueuedAutoIngest()
    }

    @discardableResult
    func reenablePausedAutoIngestRule(_ id: UUID) -> Task<Void, Never>? {
        guard !isQuitting, autoIngestTask == nil, !runningTransfer, transferCommitTask == nil,
              let index = saved.autoIngestRules?.firstIndex(where: { $0.id == id && $0.pause != nil }),
              let rule = saved.autoIngestRules?[index] else { return nil }
        guard tagSaveIssue == nil else {
            autoIngestStatus = "Auto Ingest is still paused for \(rule.cardName). Retry saving tags before re-enabling it."
            return nil
        }
        let task = Task {
            defer {
                autoIngestTask = nil
                startQueuedAutoIngest()
            }
            guard let index = saved.autoIngestRules?.firstIndex(of: rule) else { return }
            saved.autoIngestRules?[index].enabled = true
            saved.autoIngestRules?[index].pause = nil
            saved.autoIngestRules?[index].hasCheckedPriorTransfers = true
            saveWorkspace()
            await writeTask?.value
            guard let currentIndex = saved.autoIngestRules?.firstIndex(where: { $0.id == rule.id && $0.pause == nil }) else { return }
            if let error = workspaceSaveError {
                saved.autoIngestRules?[currentIndex].enabled = rule.enabled
                saved.autoIngestRules?[currentIndex].pause = rule.pause
                saved.autoIngestRules?[currentIndex].hasCheckedPriorTransfers = rule.hasCheckedPriorTransfers
                if tagSaveIssue != nil { saveWorkspace() }
                autoIngestStatus = "Auto Ingest is still paused for \(rule.cardName). \(error)"
                return
            }
            if let mount = AutoIngestMount.containing(URL(filePath: rule.source.path)),
               mount.volumeUUID == rule.sourceVolumeUUID {
                seenAutoIngestMounts[mount.url.path] = mount.volumeUUID
                queuedAutoIngestMounts.removeAll { $0.path == mount.url.path }
            }
            if saved.autoIngestRules?[currentIndex].enabled == true {
                autoIngestStatus = "Auto Ingest will check \(rule.cardName) the next time it mounts."
            }
        }
        autoIngestTask = task
        return task
    }

    func removeAutoIngestRule(_ id: UUID) {
        saved.autoIngestRules?.removeAll { $0.id == id }
        saveWorkspace()
    }

    func queueAutoIngestMount(at url: URL) {
        guard url.isFileURL, saved.autoIngestRules?.contains(where: { $0.enabled && $0.pause == nil }) == true else { return }
        let url = url.standardizedFileURL
        guard activeAutoIngestMount?.path != url.path,
              !queuedAutoIngestMounts.contains(where: { $0.path == url.path }) else { return }
        queuedAutoIngestMounts.append(url)
        startQueuedAutoIngest()
    }

    func removeAutoIngestMount(at url: URL) {
        let url = url.standardizedFileURL
        seenAutoIngestMounts.removeValue(forKey: url.path)
        queuedAutoIngestMounts.removeAll { $0.path == url.path }
        if activeAutoIngestMount?.path == url.path {
            activeAutoIngestMount = nil
            if transferCommitTask == nil { autoIngestTask?.cancel() }
        }
    }

    func startQueuedAutoIngest() {
        guard autoIngestTask == nil, let url = queuedAutoIngestMounts.first, canStartAutomaticTransfer,
              let operations else { return }
        queuedAutoIngestMounts.removeFirst()
        activeAutoIngestMount = url
        autoIngestTask = Task { [weak self] in
            guard let self else { return }
            defer {
                autoIngestTask = nil
                activeAutoIngestMount = nil
                if !runningTransfer || currentJob?.autoIngestRuleID != activeAutoIngestRuleID {
                    activeAutoIngestRuleID = nil
                }
                startQueuedAutoIngest()
            }
            let reader = autoIngestDependencies?.readMount ?? AutoIngestMount.read
            let mount = await Task.detached(priority: .utility) { reader(url) }.value
            guard !Task.isCancelled, let mount, activeAutoIngestMount != nil, seenAutoIngestMounts[url.path] != mount.volumeUUID,
                  let rule = saved.autoIngestRules?.first(where: {
                      $0.enabled && $0.pause == nil && $0.sourceVolumeUUID == mount.volumeUUID
                  }) else { return }
            activeAutoIngestRuleID = rule.id
            let consumed = await runAutomaticIngest(rule, mount: mount, operations: operations)
            guard !Task.isCancelled, activeAutoIngestMount != nil else { return }
            if consumed { seenAutoIngestMounts[url.path] = mount.volumeUUID }
            else {
                queuedAutoIngestMounts.insert(url, at: 0)
            }
        }
    }

    private var canStartAutomaticTransfer: Bool {
        !isQuitting && dialog == nil && !hasReviewModal && !runningTransfer && transferCommitTask == nil && !exports.isWorking
            && captureOneCatalogStatus == nil && transferReconnectPanel == nil && historyTask == nil
            && transferReservations != nil && metadataPending.isEmpty
    }

    /// Returns false when a foreground operation needs to finish before trying this mount again.
    private func runAutomaticIngest(
        _ rule: AutoIngestRule, mount: AutoIngestMount, operations: FileOperations
    ) async -> Bool {
        guard canStartAutomaticTransfer else { return false }
        let attemptID = UUID()
        let writePolicy = preferences.metadataWriteMode
        do {
            // Arm a durable pause before planning. A process loss cannot turn an unfinished
            // attempt into another automatic write on the same card's next mount.
            var armed = rule
            armed.pause = AutoIngestPause(attemptID: attemptID)
            guard let index = saved.autoIngestRules?.firstIndex(of: rule) else { return true }
            saved.autoIngestRules?[index] = armed
            saveWorkspace()
            await writeTask?.value
            if let error = workspaceSaveError { throw AutoIngestError.pauseNotSaved(error) }
            try Task.checkCancellation()
            guard saved.autoIngestRules?.contains(armed) == true else {
                clearAutomaticIngestPause(rule.id, attemptID: attemptID)
                return true
            }
            guard canStartAutomaticTransfer else {
                clearAutomaticIngestPause(rule.id, attemptID: attemptID)
                return false
            }
            if armed.hasCheckedPriorTransfers != true {
                let previous = try await operations.historyReader.jobSummaries().first { $0.autoIngestRuleID == rule.id }
                try Task.checkCancellation()
                guard let currentIndex = saved.autoIngestRules?.firstIndex(of: armed) else {
                    clearAutomaticIngestPause(rule.id, attemptID: attemptID)
                    return true
                }
                armed.hasCheckedPriorTransfers = true
                saved.autoIngestRules?[currentIndex] = armed
                if let previous, !previous.isComplete {
                    let reason = "The previous Auto Ingest attempt did not finish."
                    updateAutomaticIngestPause(rule.id, attemptID: attemptID, jobID: previous.id, reason: reason)
                    let message = "Auto Ingest paused for \(rule.cardName). \(reason) Start a new manual Ingest from the original card."
                    autoIngestStatus = message
                    showJobOutcome(.transfer(previous, progress: nil, phase: .failed, message: message))
                    return true
                }
                guard canStartAutomaticTransfer else {
                    clearAutomaticIngestPause(rule.id, attemptID: attemptID)
                    return false
                }
            }
            let leases = try autoIngestDependencies?.openRule(rule, mount) ?? access.openAutoIngestRule(rule, on: mount)
            autoIngestStatus = "Reading \(rule.cardName) for Auto Ingest…"
            let source = try await Self.scanIngestSource(leases.source)
            try Task.checkCancellation()
            guard !source.captures.isEmpty else {
                clearAutomaticIngestPause(rule.id, attemptID: attemptID)
                autoIngestStatus = "\(rule.cardName) contains no photos to ingest."
                return true
            }
            let preview = try await planIngest(
                sources: [source], options: rule.options, patch: ingestCaptionTemplate(for: rule.options).patch,
                date: Date(), writePolicy: writePolicy, primary: leases.primary,
                backup: leases.backup, operations: operations
            )
            try Task.checkCancellation()
            guard saved.autoIngestRules?.contains(armed) == true else {
                clearAutomaticIngestPause(rule.id, attemptID: attemptID)
                return true
            }
            guard canStartAutomaticTransfer else {
                clearAutomaticIngestPause(rule.id, attemptID: attemptID)
                return false
            }
            guard !preview.items.isEmpty else {
                try validateAutomaticIngest(leases: leases, rule: rule, mount: mount)
                clearAutomaticIngestPause(rule.id, attemptID: attemptID)
                autoIngestStatus = "All captures from \(rule.cardName) already have verified copies at the approved destinations."
                return true
            }
            isConfirmingAutoIngest = true
            let commit = Task {
                var persisted: FileJob?
                defer {
                    isConfirmingAutoIngest = false
                    if transferTask == nil { refreshHistory() }
                    transferCommitTask = nil
                }
                do {
                    let job = try await confirmPreparedIngest(preview, sources: [source], finish: rule.options.finishAction,
                                                             operations: operations, autoIngestRuleID: rule.id) {
                        guard self.saved.autoIngestRules?.contains(armed) == true else { throw CancellationError() }
                        try self.validateAutomaticIngest(leases: leases, rule: rule, mount: mount)
                    }
                    persisted = job
                    updateAutomaticIngestPause(rule.id, attemptID: attemptID, jobID: job.id)
                    try launchConfirmedIngest(job, sources: [leases.source], primary: leases.primary, backup: leases.backup,
                                              ejectWhenComplete: rule.options.ejectWhenComplete)
                    autoIngestStatus = "Auto Ingest started for \(rule.cardName)."
                } catch is CancellationError {
                    if saved.autoIngestRules?.contains(armed) == true {
                        showAutoIngestError("The attempt was stopped.", rule: rule, mount: mount, attemptID: attemptID)
                    } else {
                        clearAutomaticIngestPause(rule.id, attemptID: attemptID)
                    }
                    return
                } catch {
                    showAutoIngestError(error.localizedDescription, rule: rule, mount: mount,
                                        attemptID: attemptID, job: persisted)
                }
            }
            transferCommitTask = commit
            await commit.value
            return true
        } catch is CancellationError {
            showAutoIngestError("The attempt was interrupted.", rule: rule, mount: mount, attemptID: attemptID)
            return true
        } catch {
            if saved.autoIngestRules?.contains(where: { $0.id == rule.id && $0.pause?.attemptID == attemptID }) == true {
                showAutoIngestError(error.localizedDescription, rule: rule, mount: mount, attemptID: attemptID,
                                    affectedPath: (error as? AutoIngestFolderOpenError)?.path)
            }
            return true
        }
    }

    private func validateAutomaticIngest(leases: AutoIngestLeases, rule: AutoIngestRule, mount: AutoIngestMount) throws {
        if let dependencies = autoIngestDependencies {
            try dependencies.revalidateRule(leases, rule, mount)
        } else {
            try leases.revalidate(for: rule, on: mount)
        }
    }

    private func showAutoIngestError(
        _ reason: String, rule: AutoIngestRule, mount: AutoIngestMount, attemptID: UUID,
        job: FileJob? = nil, affectedPath: String? = nil
    ) {
        guard updateAutomaticIngestPause(rule.id, attemptID: attemptID, jobID: job?.id, reason: reason) else { return }
        let message = "Auto Ingest paused for \(rule.cardName). \(reason) Start a new manual Ingest from the original card."
        autoIngestStatus = message
        var outcome = job.map { JobStatus.transfer($0.summary, progress: nil, phase: .failed, message: message) }
            ?? JobStatus(id: attemptID, workflow: .autoIngest, phase: .failed,
                         destination: mount.url.path, message: message)
        if let affectedPath { outcome.destination = affectedPath }
        showJobOutcome(outcome)
    }

    func reportAutomaticIngestCompletion(_ job: FileJob, error: String? = nil) {
        guard let id = job.autoIngestRuleID else { return }
        if activeAutoIngestRuleID == id { activeAutoIngestRuleID = nil }
        guard let rule = saved.autoIngestRules?.first(where: { $0.id == id }),
              let pause = rule.pause, pause.jobID == job.id else { return }
        if job.isComplete, error == nil {
            clearAutomaticIngestPause(id, attemptID: pause.attemptID)
            autoIngestStatus = "Auto Ingest verified all copies from \(rule.cardName)."
        } else {
            let reason = error ?? job.items.first(where: { $0.error != nil })?.error ?? "Some files could not be verified."
            updateAutomaticIngestPause(id, attemptID: pause.attemptID, jobID: job.id, reason: reason)
            autoIngestStatus = "Auto Ingest paused for \(rule.cardName). \(reason) Start a new manual Ingest from the original card."
        }
    }

    @discardableResult
    private func updateAutomaticIngestPause(_ id: UUID, attemptID: UUID, jobID: UUID?, reason: String? = nil) -> Bool {
        guard let index = saved.autoIngestRules?.firstIndex(where: { $0.id == id && $0.pause?.attemptID == attemptID }) else {
            return false
        }
        saved.autoIngestRules?[index].pause?.jobID = jobID
        saved.autoIngestRules?[index].pause?.reason = reason
        saveWorkspace()
        return true
    }

    private func clearAutomaticIngestPause(_ id: UUID, attemptID: UUID) {
        guard let index = saved.autoIngestRules?.firstIndex(where: { $0.id == id && $0.pause?.attemptID == attemptID }) else { return }
        saved.autoIngestRules?[index].pause = nil
        saveWorkspace()
    }
}

private enum AutoIngestError: LocalizedError {
    case emptyTemplate
    case alreadyRegistered(String)
    case pauseNotSaved(String)

    var errorDescription: String? {
        switch self {
        case .emptyTemplate: "The selected preset needs a caption template."
        case .alreadyRegistered(let name): "Remove the existing Auto Ingest rule for \(name) before adding a new one."
        case .pauseNotSaved(let reason): "Couldn’t save the Auto Ingest rule’s safety state. \(reason)"
        }
    }
}
