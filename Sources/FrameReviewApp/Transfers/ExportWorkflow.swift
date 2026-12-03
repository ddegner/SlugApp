import Foundation
import FrameReviewCore
import Observation

struct ExportRetryRegistration: Codable, Sendable {
    let staging: ExportStagingRetryProof
    let plugin: ExportPluginIdentity
    let destination: ExportRetryDestination?
}

struct ExportRetryDestination: Codable, Sendable {
    let snapshot: IngestDirectorySnapshot
    let bookmark: Data
    let volumeUUID: String?
}

@MainActor @Observable
final class ExportDraft: Identifiable {
    struct Scope {
        let includedFiles: Int
        let omittedFiles: Int
        let incompatibleCaptures: Int
    }

    let id = UUID()
    let source: FolderLease
    private(set) var captures: [PhotoCapture]
    private let capturePositions: [String: Int]
    var plugins: [InstalledExportPlugin] = []
    var pluginIssues: [String] = []
    var pluginID: String?
    private(set) var destinationFolder: FolderLease?
    private(set) var destinationSnapshot: IngestDirectorySnapshot?
    var destinationText = ""
    var options: [String: ExportOptionValue] = [:]
    var embedSavedXMP: Bool
    var scope = Scope(includedFiles: 0, omittedFiles: 0, incompatibleCaptures: 0)
    var error: String?
    var pendingResendWarning: ExportResendWarning?

    init(source: FolderLease, captures: [PhotoCapture], embedSavedXMP: Bool = false) {
        self.source = source
        self.captures = captures
        capturePositions = Dictionary(captures.enumerated().map { ($0.element.id, $0.offset) },
                                      uniquingKeysWith: { first, _ in first })
        self.embedSavedXMP = embedSavedXMP
    }

    var plugin: InstalledExportPlugin? { plugins.first { $0.id == pluginID } }

    var offersSavedXMP: Bool {
        guard let kinds = plugin?.descriptor.acceptedFileKinds, kinds.contains(.raster), !kinds.contains(.xmp) else { return false }
        return captures.contains { $0.raster.flatMap(MetadataEmbeddingFormat.init(image:)) == .jpeg }
    }

    var destination: String {
        if plugin?.descriptor.effectiveDestinationKind == .folder { return destinationSnapshot?.url.path ?? "" }
        return destinationText
    }

    var resendWarning: ExportResendWarning? {
        guard let warning = pendingResendWarning, warning.exporterID == pluginID,
              warning.destination == destination else { return nil }
        return warning
    }

    var canStart: Bool {
        guard let descriptor = plugin?.descriptor, !destination.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              scope.includedFiles > 0, scope.incompatibleCaptures == 0 else { return false }
        return (try? descriptor.validateOptions(options)) != nil
    }

    func select(_ id: String?) {
        pluginID = id
        destinationFolder = nil
        destinationSnapshot = nil
        destinationText = ""
        error = nil
        pendingResendWarning = nil
        options = [:]
        scope = Scope(includedFiles: 0, omittedFiles: 0, incompatibleCaptures: 0)
        guard let descriptor = plugin?.descriptor else { return }
        options = Dictionary(uniqueKeysWithValues: descriptor.options.compactMap { definition in
            let value = definition.defaultValue ?? (definition.isRequired && definition.kind == .boolean ? .flag(false) : nil)
            return value.map { (definition.key, $0) }
        })
        updateScope()
    }

    func advanceMetadataCapture(_ id: String, updating update: (PhotoCapture) -> PhotoCapture) {
        guard let index = capturePositions[id] else { return }
        let capture = captures[index]
        let updated = update(capture)
        if updated != capture { captures[index] = updated }
    }

    func updateScope() {
        guard let descriptor = plugin?.descriptor else { return }
        let kinds = Set(descriptor.acceptedFileKinds)
        var included = 0
        var omitted = 0
        var incompatible = 0
        for capture in captures {
            var hasImage = false
            for file in capture.files {
                if kinds.contains(ExportFileKind(file.kind)) {
                    included += 1
                    hasImage = hasImage || file.kind.isImage
                } else {
                    omitted += 1
                }
            }
            if !hasImage { incompatible += 1 }
        }
        scope = Scope(includedFiles: included, omittedFiles: omitted, incompatibleCaptures: incompatible)
    }

    func setDestinationFolder(_ url: URL) throws {
        let lease = FolderLease(url)
        guard let snapshot = IngestDirectorySnapshot(lease.url) else { throw CocoaError(.fileReadNoSuchFile) }
        destinationFolder = lease
        destinationSnapshot = snapshot
        error = nil
    }
}

@MainActor @Observable
final class ExportWorkflow {
    typealias PluginLauncher = @Sendable (InstalledExportPlugin, URL, URL, @Sendable () throws -> Void) async throws -> Void

    enum Activity: Equatable {
        case preparing(UUID, completed: Int, total: Int)
        case sending(UUID, stopRequested: Bool)

        var jobID: UUID {
            switch self {
            case let .preparing(id, _, _), let .sending(id, _): id
            }
        }
    }

    private struct Issue {
        let requestID = UUID()
        var message: String?
    }

    let store: ExportJobStore
    private let jobLog: JobLog
    var draft: ExportDraft?
    var activity: Activity?
    var waitingForMetadata = false
    private(set) var checkingResultID: UUID?
    var records: [ExportJobRecord] = []
    private var loadingPluginDraftID: UUID?
    private var jobIssues: [UUID: Issue] = [:]
    var windowVisible = false
    private(set) var pendingWindowDismissalID: UUID?
    @ObservationIgnored private var task: Task<Void, Never>?

    init(root: URL, jobLog: JobLog) {
        store = ExportJobStore(root: root)
        self.jobLog = jobLog
    }

    var isPreparing: Bool {
        if case .preparing = activity { return true }
        return false
    }
    var isWorking: Bool { activity != nil }
    var canPerformJobAction: Bool { !isWorking && checkingResultID == nil }
    var loadingPlugins: Bool { draft != nil && loadingPluginDraftID == draft?.id }

    func record(for jobID: UUID) -> ExportJobRecord? { records.first { $0.id == jobID } }
    func jobError(for jobID: UUID) -> String? { jobIssues[jobID]?.message }

    func loadPlugins() async {
        guard let draft, !loadingPlugins else { return }
        loadingPluginDraftID = draft.id
        defer { if loadingPluginDraftID == draft.id { loadingPluginDraftID = nil } }
        let result = await Task.detached(priority: .utility) {
            Result { try ExportPluginRunner.discover(in: ExportPluginRunner.scriptsDirectory()) }
        }.value
        guard self.draft === draft else { return }
        switch result {
        case .success(let discovery):
            let previous = draft.plugin
            let plugins = discovery.plugins
            draft.plugins = plugins
            draft.pluginIssues = discovery.issues
            if let previous, let match = plugins.first(where: { $0.id == previous.id }),
               match.descriptor == previous.descriptor { return }
            draft.select(plugins.first?.id)
        case .failure(let error):
            draft.plugins = []
            draft.pluginIssues = []
            draft.select(nil)
            draft.error = error.localizedDescription
        }
    }

    func loadRecord(_ id: UUID) async throws {
        let record = try await store.record(id)
        try Task.checkCancellation()
        upsert(record)
    }

    @discardableResult
    func checkResult(
        _ id: UUID, onSuccess: @escaping @MainActor (ExportJobRecord) -> Void = { _ in }
    ) -> Task<Void, Never>? {
        guard canPerformJobAction else { return nil }
        checkingResultID = id
        resetIssues(for: id)
        return Task {
            defer { checkingResultID = nil }
            do {
                let record = try await store.reconcile(id)
                upsert(record)
                onSuccess(record)
            } catch {
                jobIssues[id]?.message = logFailure(error, step: "Check Result", jobID: id)
            }
        }
    }

    func start(
        _ draft: ExportDraft, confirmingResend: ExportResendWarning? = nil,
        runPlugin: @escaping PluginLauncher = ExportPluginRunner.launch,
        prepareMetadata: @escaping @MainActor () async throws -> Void = {},
        admitRegistration: @escaping @MainActor () throws -> (@MainActor () -> Void) = { {} },
        onAccepted: @escaping @MainActor (ExportJobRecord) -> Void = { _ in },
        onOutcome: @escaping @MainActor (ExportJobRecord) -> Void = { _ in }
    ) {
        guard canPerformJobAction, self.draft === draft, draft.canStart, let plugin = draft.plugin else { return }
        let jobID = UUID()
        let destination = draft.destination
        let options = draft.options
        let embedSavedJPEG = draft.offersSavedXMP && draft.embedSavedXMP
        var source: FolderLease? = draft.source
        let destinationFolder = draft.destinationFolder
        let destinationSnapshot = draft.destinationSnapshot
        if let destinationSnapshot {
            let privatePaths = store.jobsRoot.deletingLastPathComponent().resolvingSymlinksInPath().pathComponents
            if destinationSnapshot.url.pathComponents.starts(with: privatePaths) {
                draft.error = "Choose a destination outside Frame Review’s export staging folder."
                return
            }
        }
        pendingWindowDismissalID = nil
        activity = .preparing(jobID, completed: 0, total: draft.captures.count)
        draft.error = nil
        draft.pendingResendWarning = nil
        resetIssues(for: jobID)
        task = Task { [weak self] in
            guard let self else { return }
            defer {
                publishOutcome(id: jobID, handler: onOutcome)
                activity = nil
                task = nil
                if !windowVisible { self.draft = nil }
                withExtendedLifetime(destinationFolder) {}
            }
            do {
                try await store.validateResend(exporterID: plugin.id, destination: destination, confirmation: confirmingResend)
                try await ExportPluginRunner.verifyInstallation(plugin)
                if let destinationFolder {
                    try await Self.validateDestination(destinationFolder, snapshot: destinationSnapshot)
                }
                try await prepareMetadata()
                try Task.checkCancellation()
                let captures = draft.captures
                guard draft.plugin?.descriptor == plugin.descriptor else {
                    throw HandoffAdmissionError(reason: "The exporter changed. Check the export setup and start again.")
                }
                draft.updateScope()
                let staged: StagedExportJob
                do {
                    defer { source = nil }
                    staged = try await prepare(captures, source: source, plugin: plugin, destination: destination,
                                               options: options, jobID: jobID, embedSavedJPEG: embedSavedJPEG)
                }
                let record: ExportJobRecord
                do {
                    if let destinationFolder {
                        try await Self.validateDestination(destinationFolder, snapshot: destinationSnapshot)
                    }
                    try Task.checkCancellation()
                    guard draft.captures == captures else {
                        throw HandoffAdmissionError(reason: "Metadata changed while preparing this export. Start the export again.")
                    }
                    guard draft.plugin?.descriptor == plugin.descriptor else {
                        throw HandoffAdmissionError(reason: "The exporter changed. Check the export setup and start again.")
                    }
                    let releaseAdmission = try admitRegistration()
                    defer { releaseAdmission() }
                    record = try await store.register(staged.manifest, exporterName: plugin.descriptor.displayName,
                                                      expectedStagingIdentity: staged.directoryIdentity,
                                                      preparedCopies: staged.preparedCopies,
                                                      resendConfirmation: confirmingResend)
                } catch {
                    await Task.detached(priority: .utility) { staged.discardBeforeLaunch() }.value
                    throw error
                }
                upsert(record)
                if Task.isCancelled {
                    upsert(try await store.finishBeforeLaunch(jobID, message: "Stopped before the exporter started."))
                    return
                }
                self.draft = nil
                activity = .sending(jobID, stopRequested: false)
                pendingWindowDismissalID = jobID
                onAccepted(record)
                do {
                    try await launch(plugin, jobID: jobID, runPlugin: runPlugin) {
                        try staged.revalidate()
                        if let destinationFolder, IngestDirectorySnapshot(destinationFolder.url) != destinationSnapshot {
                            throw ExportProtocolError.invalidManifest("The destination changed. Choose it again before exporting.")
                        }
                    }
                } catch let error as ExportPluginRunner.BeforeLaunch {
                    upsert(try await store.finishBeforeLaunch(jobID, message: error.localizedDescription, refused: true))
                    return
                }
            } catch let warning as ExportResendWarning {
                draft.pendingResendWarning = warning
            } catch is CancellationError {
                self.draft?.error = "Export preparation stopped."
            } catch {
                if let draft = self.draft { draft.error = error.localizedDescription }
                else { jobIssues[jobID]?.message = logFailure(error, step: "Finish Export", jobID: jobID) }
            }
        }
    }

    nonisolated private static func validateDestination(_ folder: FolderLease, snapshot: IngestDirectorySnapshot?) async throws {
        let current = await Task.detached(priority: .utility) { IngestDirectorySnapshot(folder.url) }.value
        guard let snapshot, current == snapshot else {
            throw ExportProtocolError.invalidManifest("The destination changed. Choose it again before exporting.")
        }
    }

    private func publishOutcome(id: UUID, handler: (ExportJobRecord) -> Void) {
        guard let record = record(for: id) else { return }
        handler(record)
    }

    private func launch(
        _ plugin: InstalledExportPlugin, jobID: UUID, runPlugin: PluginLauncher,
        verifyStage: @escaping @Sendable () throws -> Void
    ) async throws {
        let directory = store.jobDirectory(jobID)
        let issue: String?
        do {
            try await runPlugin(plugin, directory.appending(path: "manifest.json"),
                                directory.appending(path: "result.json"), verifyStage)
            issue = nil
        } catch let error as ExportPluginRunner.BeforeLaunch {
            throw error
        } catch {
            issue = error.localizedDescription
        }
        upsert(try await store.reconcile(jobID, runnerReturned: true, runnerIssue: issue))
    }

    private func prepare(
        _ captures: [PhotoCapture], source: FolderLease?, plugin: InstalledExportPlugin, destination: String,
        options: [String: ExportOptionValue], jobID: UUID, embedSavedJPEG: Bool
    ) async throws -> StagedExportJob {
        defer { withExtendedLifetime(source) {} }
        return try await ExportJobStager.prepare(captures: captures, descriptor: plugin.descriptor,
                                                 destination: destination, options: options, jobID: jobID,
                                                 jobsRoot: store.jobsRoot, embedSavedJPEG: embedSavedJPEG) { [weak self] completed, total in
            Task { @MainActor in
                if case let .preparing(id, previous, _) = self?.activity, id == jobID, completed > previous {
                    self?.activity = .preparing(jobID, completed: completed, total: total)
                }
            }
        }
    }

    func stop(jobID: UUID? = nil) async {
        if let jobID, activity?.jobID != jobID { return }
        switch activity {
        case .preparing:
            task?.cancel()
            await task?.value
        case let .sending(id, false):
            await requestStop(id, alreadyRequested: false, forQuit: false)
        case .sending, nil:
            break
        }
    }

    func stopForQuit() async {
        guard case let .sending(id, stopRequested) = activity else {
            await stop()
            return
        }
        await requestStop(id, alreadyRequested: stopRequested, forQuit: true)
    }

    private func requestStop(_ id: UUID, alreadyRequested: Bool, forQuit: Bool) async {
        guard activity == .sending(id, stopRequested: alreadyRequested) else { return }
        let issueID = jobIssues[id]?.requestID
        jobIssues[id]?.message = nil
        activity = .sending(id, stopRequested: true)
        do {
            let record = try await store.requestStop(id, interruptingForQuit: forQuit)
            upsert(record)
            if forQuit ? record.interruptedOnQuit == true : record.cooperativeStopRequested == true {
                let message = forQuit ? "Requested a stop while quitting." : "Requested a cooperative stop."
                jobLog.record(.init(jobID: id, workflow: .export, step: "Stop requested",
                                    message: message, affectedPath: record.manifest.destination))
            }
        } catch {
            let message = logFailure(error, step: forQuit ? "Stop Export for Quit" : "Stop Export", jobID: id)
            guard jobIssues[id]?.requestID == issueID else { return }
            if activity == .sending(id, stopRequested: true) { activity = .sending(id, stopRequested: alreadyRequested) }
            jobIssues[id, default: Issue()].message = message
        }
    }

    private func resetIssues(for jobID: UUID) {
        jobIssues[jobID] = Issue()
    }

    private func logFailure(_ error: any Error, step: String, jobID: UUID? = nil) -> String {
        let message = error.localizedDescription
        let destination = jobID.flatMap { record(for: $0)?.manifest.destination }
        jobLog.record(.init(jobID: jobID, workflow: .export, severity: .error, step: step,
                            message: message, affectedPath: destination))
        return message
    }

    private func upsert(_ record: ExportJobRecord) {
        if let index = records.firstIndex(where: { $0.id == record.id }) {
            if records[index].revision <= record.revision { records[index] = record }
        } else {
            let index = records.firstIndex { $0.createdAt < record.createdAt } ?? records.endIndex
            records.insert(record, at: index)
        }
    }

    func consumePendingWindowDismissal(_ id: UUID) -> Bool {
        guard pendingWindowDismissalID == id, !isPreparing else { return false }
        pendingWindowDismissalID = nil
        return true
    }

    func clearPendingWindowDismissal() {
        pendingWindowDismissalID = nil
    }

    func windowClosed() {
        windowVisible = false
        pendingWindowDismissalID = nil
        if !isWorking { draft = nil }
    }
}

extension Workspace {
    var canBeginExport: Bool {
        !isQuitting && !hasReviewModal && captureOneCatalogStatus == nil
            && (exports.draft != nil || exports.isWorking || canBeginDelivery)
    }

    func beginExport() {
        guard canBeginExport else { return }
        if let activity = exports.activity {
            if case .preparing = activity { presentExportWindow?() }
            else { openJobLog(jobID: activity.jobID) }
            return
        }
        exports.clearPendingWindowDismissal()
        if exports.draft == nil, let tab = activeTab {
            exports.draft = ExportDraft(source: tab.lease, captures: currentSelection,
                                        embedSavedXMP: preferences.metadataWriteMode.embedsJPEG)
        }
        presentExportWindow?()
    }

    func startExport(
        _ draft: ExportDraft, confirmingResend: ExportResendWarning? = nil,
        runPlugin: @escaping ExportWorkflow.PluginLauncher = ExportPluginRunner.launch
    ) {
        guard exports.draft === draft, exports.canPerformJobAction else { return }
        guard canStartExport else {
            draft.error = "Finish the current operation before starting the export."
            return
        }
        let deliversJPEGWithoutXMP = draft.offersSavedXMP
        let embedsSavedXMP = draft.embedSavedXMP
        let validate = { @MainActor [weak self] in
            guard let self else { throw CancellationError() }
            if let block = draft.captures.lazy.compactMap({ self.deliveryHandoffBlock(for: $0)
                ?? (deliversJPEGWithoutXMP ? self.jpegDeliveryBlock(for: $0, embedsSavedXMP: embedsSavedXMP) : nil)
            }).first {
                throw HandoffAdmissionError(reason: block)
            }
        }
        exports.start(draft, confirmingResend: confirmingResend, runPlugin: runPlugin, prepareMetadata: { [weak self] in
            guard let self else { throw CancellationError() }
            if needsDeliveryMetadataWait(for: draft.captures) {
                exports.waitingForMetadata = true
                defer { exports.waitingForMetadata = false }
                try await awaitMetadataForDelivery(draft.captures)
            }
            try validate()
        }, admitRegistration: { [weak self] in
            guard let self else { throw CancellationError() }
            try validate()
            try admitHandoff(draft.captures)
            return { [weak self] in self?.releaseHandoffAdmission() }
        }, onAccepted: { [weak self] record in
            guard let self else { return }
            recordJobLog(jobID: record.id, workflow: .export, step: "Start",
                         message: "Prepared \(record.manifest.captures.count) photos for \(record.exporterName).",
                         affectedPath: record.manifest.destination)
        }, onOutcome: { [weak self] record in
            self?.finishExportJob(record)
        })
    }

    func checkExportResult(_ id: UUID) {
        guard !isQuitting else { return }
        exports.checkResult(id) { [weak self] record in
            self?.updateCheckedExport(record)
        }
    }

    private func updateCheckedExport(_ record: ExportJobRecord) {
        if let draft = exports.draft, draft.pendingResendWarning?.jobID == record.id {
            draft.pendingResendWarning = record.resendWarning
        }
        let status = JobStatus.exportOutcome(record)
        recordJobLog(jobID: record.id, workflow: .export, step: "Check Result", message: status.message ?? status.headline,
                     affectedPath: record.manifest.destination)
        if jobOutcomes.first(where: { $0.id == record.id }) != status {
            showJobOutcome(status)
        }
    }

    private func finishExportJob(_ record: ExportJobRecord) {
        let failures = Dictionary(uniqueKeysWithValues: record.outcomes.filter { $0.status == .failed }.map { ($0.id, $0) })
        for capture in record.manifest.captures {
            guard let failed = failures[capture.id] else { continue }
            let name = capture.files.first(where: { $0.kind == .raster || $0.kind == .raw })?.path.split(separator: "/").last
            recordJobLog(jobID: record.id, workflow: .export, severity: .error, step: "Photo delivery",
                         message: failed.message ?? "The exporter reported a failure for \(name ?? "a photo").",
                         affectedPath: record.manifest.destination)
        }
        showJobOutcome(.exportOutcome(record))
    }

    var canStartExport: Bool {
        !isQuitting && !hasReviewModal && dialog == nil && !runningTransfer && transferCommitTask == nil
            && captureOneCatalogStatus == nil
    }

}
