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

    struct Opened: Sendable {
        let lease: FolderLease
        let snapshot: IngestDirectorySnapshot
        let volumeUUID: String?

        func validate() throws {
            guard IngestDirectorySnapshot(lease.url) == snapshot, lease.currentVolumeUUID == volumeUUID else {
                throw ExportRetryDestination.changedFolder
            }
        }
    }

    func open() throws -> Opened {
        let lease = try FolderAccess.openScopedFolderBookmark(bookmark)
        let currentVolumeUUID = lease.currentVolumeUUID
        guard let visible = IngestDirectorySnapshot(lease.url), matchesRestored(visible, volumeUUID: currentVolumeUUID) else {
            throw Self.changedFolder
        }
        return Opened(lease: lease, snapshot: visible, volumeUUID: currentVolumeUUID)
    }

    func matchesRestored(_ visible: IngestDirectorySnapshot, volumeUUID currentVolumeUUID: String?) -> Bool {
        guard currentVolumeUUID == volumeUUID else { return false }
        if visible == snapshot { return true }
        // macOS may give the same volume a different device number each time it mounts.
        return volumeUUID?.isEmpty == false && visible.url == snapshot.url && visible.inode == snapshot.inode &&
            visible.createdSeconds == snapshot.createdSeconds && visible.createdNanoseconds == snapshot.createdNanoseconds
    }

    private static var changedFolder: ExportProtocolError {
        .invalidManifest("The original export folder changed.")
    }
}

private extension ExportRetryRegistration {
    init?(staged: StagedExportJob, plugin: InstalledExportPlugin,
          folder: FolderLease?, snapshot: IngestDirectorySnapshot?) {
        guard plugin.descriptor.supportsRetry == true, plugin.identity.hasRetryProof else { return nil }
        if plugin.descriptor.effectiveDestinationKind == .folder {
            guard let folder, let snapshot, let bookmark = try? folder.bookmarkData(readOnly: true) else { return nil }
            destination = ExportRetryDestination(snapshot: snapshot, bookmark: bookmark, volumeUUID: folder.currentVolumeUUID)
        } else {
            destination = nil
        }
        staging = staged.retryProof
        self.plugin = plugin.identity
    }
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
        case checkingRetry(UUID)
        case sending(UUID, stopRequested: Bool)

        var jobID: UUID {
            switch self {
            case let .preparing(id, _, _), let .checkingRetry(id), let .sending(id, _): id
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
    @ObservationIgnored private var task: Task<Void, Never>?

    init(root: URL, jobLog: JobLog) {
        store = ExportJobStore(root: root)
        self.jobLog = jobLog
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
        _ draft: ExportDraft, runPlugin: @escaping PluginLauncher = ExportPluginRunner.launch,
        prepareMetadata: @escaping @MainActor () async throws -> Void = {},
        admitRegistration: @escaping @MainActor () throws -> (@MainActor () -> Void) = { {} },
        onAccepted: @escaping @MainActor (ExportJobRecord) -> Void = { _ in },
        onOutcome: @escaping @MainActor (ExportJobRecord) -> Void = { _ in },
        onSettled: @escaping @MainActor () -> Void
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
        activity = .preparing(jobID, completed: 0, total: draft.captures.count)
        draft.error = nil
        resetIssues(for: jobID)
        task = Task { [weak self] in
            guard let self else { return }
            defer {
                publishOutcome(id: jobID, handler: onOutcome)
                activity = nil
                task = nil
                if !windowVisible { self.draft = nil }
                onSettled()
                withExtendedLifetime(destinationFolder) {}
            }
            do {
                try await ExportPluginRunner.verifyInstallation(plugin)
                if let destinationFolder {
                    try await Self.validateDestination(destinationFolder, snapshot: destinationSnapshot)
                }
                try await prepareMetadata()
                try Task.checkCancellation()
                let captures = draft.captures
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
                    let retry = await Task.detached(priority: .utility) {
                        ExportRetryRegistration(staged: staged, plugin: plugin, folder: destinationFolder, snapshot: destinationSnapshot)
                    }.value
                    try Task.checkCancellation()
                    guard draft.captures == captures else {
                        throw HandoffAdmissionError(reason: "Metadata changed while preparing this export. Start the export again.")
                    }
                    let releaseAdmission = try admitRegistration()
                    defer { releaseAdmission() }
                    record = try await store.register(staged.manifest, exporterName: plugin.descriptor.displayName,
                                                      expectedStagingIdentity: staged.directoryIdentity, retry: retry)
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

    func retry(_ id: UUID, onOutcome: @escaping @MainActor (ExportJobRecord) -> Void = { _ in },
               onSettled: @escaping @MainActor () -> Void) {
        guard canPerformJobAction, let record = record(for: id), record.canRetry, let retry = record.retry else { return }
        resetIssues(for: id)
        activity = .checkingRetry(id)
        task = Task { [weak self] in
            guard let self else { return }
            defer {
                activity = nil
                task = nil
                if !windowVisible { draft = nil }
                onSettled()
            }
            do {
                let identifier = record.manifest.extensionIdentifier
                let (plugin, destination) = try await Task.detached(priority: .utility) {
                    let discovered = try ExportPluginRunner.discover(in: ExportPluginRunner.scriptsDirectory())
                    guard let plugin = discovered.plugins.first(where: { $0.id == identifier }),
                          plugin.descriptor.supportsRetry == true, plugin.identity == retry.plugin else {
                        throw ExportProtocolError.invalidDescriptor("The original exporter changed or is unavailable.")
                    }
                    return (plugin, try retry.destination?.open())
                }.value
                defer { withExtendedLifetime(destination) {} }
                try Task.checkCancellation()
                upsert(try await store.beginRetry(id, plugin: plugin.identity))
                if Task.isCancelled {
                    let message = "Retry stopped before the exporter started."
                    upsert(try await store.finishRetryBeforeLaunch(id, message: message))
                    jobIssues[id]?.message = message
                    return
                }
                activity = .sending(id, stopRequested: false)
                let store = self.store
                do {
                    try await launch(plugin, jobID: id) {
                        try retry.staging.revalidate(jobsRoot: store.jobsRoot, jobID: id)
                        try store.validateRetryReceipt(id)
                        try destination?.validate()
                    }
                    publishOutcome(id: id, handler: onOutcome)
                } catch let error as ExportPluginRunner.BeforeLaunch {
                    upsert(try await store.finishRetryBeforeLaunch(id, message: error.localizedDescription))
                    jobIssues[id]?.message = logFailure(error, step: "Retry Export", jobID: id)
                }
            } catch is CancellationError {
                jobIssues[id]?.message = "Retry stopped before the exporter started."
            } catch {
                if let current = try? await store.record(id) { upsert(current) }
                jobIssues[id]?.message = logFailure(error, step: "Retry Export", jobID: id)
            }
        }
    }

    private func publishOutcome(id: UUID, handler: (ExportJobRecord) -> Void) {
        guard let record = record(for: id) else { return }
        handler(record)
    }

    private func launch(
        _ plugin: InstalledExportPlugin, jobID: UUID, runPlugin: PluginLauncher = ExportPluginRunner.launch,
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
        case .preparing, .checkingRetry:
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

    func windowClosed() {
        windowVisible = false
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
        if exports.draft == nil, let tab = activeTab {
            exports.draft = ExportDraft(source: tab.lease, captures: currentSelection,
                                        embedSavedXMP: preferences.metadataWriteMode.embedsJPEG)
        }
        presentExportWindow?()
    }

    func startExport(_ draft: ExportDraft, runPlugin: @escaping ExportWorkflow.PluginLauncher = ExportPluginRunner.launch) {
        guard exports.draft === draft, exports.canPerformJobAction else { return }
        guard canRetryExport else {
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
        exports.start(draft, runPlugin: runPlugin, prepareMetadata: { [weak self] in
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
            if let exportWindow {
                exportWindow.close()
            } else {
                dismissExportWindow?()
            }
        }, onOutcome: { [weak self] record in
            self?.finishExportJob(record)
        }, onSettled: { [weak self] in
            self?.startQueuedAutoIngest()
        })
    }

    func checkExportResult(_ id: UUID) {
        guard !isQuitting else { return }
        exports.checkResult(id) { [weak self] record in
            self?.updateCheckedExport(record)
        }
    }

    private func updateCheckedExport(_ record: ExportJobRecord) {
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

    var canRetryExport: Bool {
        !isQuitting && !hasReviewModal && dialog == nil && !runningTransfer && transferCommitTask == nil
            && captureOneCatalogStatus == nil
    }

    func retryExport(_ id: UUID) {
        guard canRetryExport else { return }
        exports.retry(id, onOutcome: { [weak self] record in
            self?.finishExportJob(record)
        }) { [weak self] in self?.startQueuedAutoIngest() }
    }
}
