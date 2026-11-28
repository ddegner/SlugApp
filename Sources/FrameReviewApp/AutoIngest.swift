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

    func removeAutoIngestRule(_ id: UUID) {
        saved.autoIngestRules?.removeAll { $0.id == id }
        saveWorkspace()
    }

    func queueAutoIngestMount(at url: URL) {
        guard url.isFileURL, saved.autoIngestRules?.contains(where: \.enabled) == true else { return }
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
                startQueuedAutoIngest()
            }
            let reader = autoIngestDependencies?.readMount ?? AutoIngestMount.read
            let mount = await Task.detached(priority: .utility) { reader(url) }.value
            guard !Task.isCancelled, let mount, activeAutoIngestMount != nil, seenAutoIngestMounts[url.path] != mount.volumeUUID,
                  let rule = saved.autoIngestRules?.first(where: { $0.enabled && $0.sourceVolumeUUID == mount.volumeUUID }) else { return }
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
            let leases = try autoIngestDependencies?.openRule(rule, mount) ?? access.openAutoIngestRule(rule, on: mount)
            autoIngestStatus = "Reading \(rule.cardName) for Auto Ingest…"
            let source = try await Self.scanIngestSource(leases.source)
            try Task.checkCancellation()
            guard !source.captures.isEmpty else {
                autoIngestStatus = "\(rule.cardName) contains no photos to ingest."
                return true
            }
            let preview = try await planIngest(
                sources: [source], options: rule.options, patch: ingestCaptionTemplate(for: rule.options).patch,
                date: Date(), writePolicy: writePolicy, primary: leases.primary,
                backup: leases.backup, operations: operations
            )
            try Task.checkCancellation()
            guard saved.autoIngestRules?.contains(rule) == true else { return true }
            guard canStartAutomaticTransfer else { return false }
            guard !preview.items.isEmpty else {
                try validateAutomaticIngest(leases: leases, rule: rule, mount: mount)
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
                        guard self.saved.autoIngestRules?.contains(rule) == true else { throw CancellationError() }
                        try self.validateAutomaticIngest(leases: leases, rule: rule, mount: mount)
                    }
                    persisted = job
                    try launchConfirmedIngest(job, sources: [leases.source], primary: leases.primary, backup: leases.backup,
                                              ejectWhenComplete: rule.options.ejectWhenComplete)
                    autoIngestStatus = "Auto Ingest started for \(rule.cardName)."
                } catch is CancellationError {
                    return
                } catch {
                    showAutoIngestError(error.localizedDescription, card: rule.cardName, mount: mount,
                                        attemptID: attemptID, job: persisted)
                }
            }
            transferCommitTask = commit
            await commit.value
            return true
        } catch is CancellationError {
            return true
        } catch {
            if !Task.isCancelled, saved.autoIngestRules?.contains(rule) == true {
                showAutoIngestError(error.localizedDescription, card: rule.cardName, mount: mount, attemptID: attemptID,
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
        _ reason: String, card: String, mount: AutoIngestMount, attemptID: UUID,
        job: FileJob? = nil, affectedPath: String? = nil
    ) {
        let message = "Auto Ingest did not start for \(card). \(reason)"
        autoIngestStatus = message
        var outcome = job.map { JobStatus.transfer($0.summary, progress: nil, phase: .failed, message: message) }
            ?? JobStatus(id: attemptID, workflow: .autoIngest, phase: .failed,
                         destination: mount.url.path, message: message)
        if let affectedPath { outcome.destination = affectedPath }
        showJobOutcome(outcome)
    }

    func reportAutomaticIngestCompletion(_ job: FileJob) {
        guard let id = job.autoIngestRuleID, let rule = saved.autoIngestRules?.first(where: { $0.id == id }) else { return }
        autoIngestStatus = job.isComplete ? "Auto Ingest verified all copies from \(rule.cardName)."
            : "Auto Ingest for \(rule.cardName) failed. See Log for details."
    }
}

private enum AutoIngestError: LocalizedError {
    case emptyTemplate
    case alreadyRegistered(String)

    var errorDescription: String? {
        switch self {
        case .emptyTemplate: "The selected preset needs a caption template."
        case .alreadyRegistered(let name): "Remove the existing Auto Ingest rule for \(name) before adding a new one."
        }
    }
}
