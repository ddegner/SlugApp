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
        let pending = unfinishedTransferJobs.last { $0.autoIngestRuleID == rule.id }
        do {
            let leases = try autoIngestDependencies?.openRule(rule, mount) ?? access.openAutoIngestRule(rule, on: mount)
            if let pending {
                try validateAutomaticIngest(leases: leases, rule: rule, mount: mount)
                guard leases.covers(pending) else { throw AutoIngestError.changedRecoveryPaths }
                jobLeases[pending.id] = [leases.source, leases.primary] + [leases.backup].compactMap { $0 }
                retry(pending) { reason in
                    guard let reason else { return }
                    self.showAutoIngestError(reason, card: rule.cardName, mount: mount, attemptID: attemptID, job: pending)
                }
                if transferTask != nil { autoIngestStatus = "Resuming Auto Ingest for \(rule.cardName)." }
                return true
            }

            autoIngestStatus = "Reading \(rule.cardName) for Auto Ingest…"
            var source = IngestSourceEntry(lease: leases.source)
            for try await scan in PhotoLibrary.scan(leases.source.url, recursive: true) where scan.isComplete {
                source.captures = scan.captures
            }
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
            guard canStartAutomaticTransfer,
                  !unfinishedTransferJobs.contains(where: { $0.autoIngestRuleID == rule.id }) else { return false }
            try validateAutomaticIngest(leases: leases, rule: rule, mount: mount)
            if let block = newTransferPlanBlock(for: preview.items.lazy.flatMap({ [$0.source, $0.destination] })) {
                throw AutoIngestError.reserved(block)
            }
            guard !preview.items.isEmpty else {
                autoIngestStatus = "All captures from \(rule.cardName) already have verified copies at the approved destinations."
                return true
            }
            let draft = TransferDraft(purpose: .ingest, prefix: "")
            draft.ingestSources = [IngestSourceEntry(lease: leases.source)]
            draft.primary = leases.primary
            draft.backup = leases.backup
            draft.ingestOptions = rule.options
            isConfirmingAutoIngest = true
            let commit = Task {
                defer {
                    isConfirmingAutoIngest = false
                    if transferTask == nil { refreshHistory() }
                    transferCommitTask = nil
                }
                do {
                    let job = try await operations.confirmIngest(preview, after: rule.options.finishAction, autoIngestRuleID: rule.id)
                    guard startConfirmedTransfer(draft, job: job, alreadyPersisted: true) != nil else {
                        let reason = draft.error ?? "Resume the transfer from Log."
                        showAutoIngestError(reason, card: rule.cardName, mount: mount, attemptID: attemptID, job: job)
                        return
                    }
                    autoIngestStatus = "Auto Ingest started for \(rule.cardName)."
                } catch is CancellationError {
                    return
                } catch {
                    showAutoIngestError(error.localizedDescription, card: rule.cardName, mount: mount, attemptID: attemptID)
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
                                    job: pending, affectedPath: (error as? AutoIngestFolderOpenError)?.path)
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
        var outcome = job.map { JobStatus.transfer($0.summary, progress: nil, phase: .needsAttention, message: message) }
            ?? JobStatus(id: attemptID, workflow: .autoIngest, phase: .needsAttention,
                         destination: mount.url.path, message: message)
        if let affectedPath { outcome.destination = affectedPath }
        showJobOutcome(outcome)
    }

    func reportAutomaticIngestCompletion(_ job: FileJob) {
        guard let id = job.autoIngestRuleID, let rule = saved.autoIngestRules?.first(where: { $0.id == id }) else { return }
        autoIngestStatus = job.isComplete ? "Auto Ingest verified all copies from \(rule.cardName)."
            : "Auto Ingest for \(rule.cardName) has unfinished files. Continue from Log."
    }
}

private extension AutoIngestLeases {
    func covers(_ job: FileJob) -> Bool {
        func isWithin(_ url: URL, directory: [String]) -> Bool {
            let path = url.pathComponents
            return path.count > directory.count && path.starts(with: directory)
        }
        let source = source.url.resolvingSymlinksInPath().pathComponents
        let primary = primary.url.resolvingSymlinksInPath().pathComponents
        let backup = backup?.url.resolvingSymlinksInPath().pathComponents
        return job.items.allSatisfy { item in
            let root = item.role == .primary ? primary : backup
            return isWithin(item.source, directory: source)
                && root.map { isWithin(item.destination, directory: $0) } == true
        }
    }
}

private enum AutoIngestError: LocalizedError {
    case emptyTemplate
    case alreadyRegistered(String)
    case changedRecoveryPaths
    case reserved(String)

    var errorDescription: String? {
        switch self {
        case .emptyTemplate: "The selected preset needs a caption template."
        case .alreadyRegistered(let name): "Remove the existing Auto Ingest rule for \(name) before adding a new one."
        case .changedRecoveryPaths: "An unfinished ingest uses different paths. Reconnect its original folders and resume it in Log."
        case .reserved(let message): message
        }
    }
}
