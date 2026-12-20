import AppKit
import FrameReviewCore
import Observation

extension ExportJobRecord {
    var logJob: JobLogSnapshot.Job {
        let group = batchID == nil ? nil : deliveryFolder.split(separator: "/").last
        let title = group.map { "\(exporterName) · \($0)" } ?? exporterName
        return .init(id: id, workflow: .export, date: createdAt, destination: title)
    }
}

extension ExportJobStore {
    @concurrent nonisolated func jobsForLog() async throws -> [JobLogSnapshot.Job] {
        try await recent(includingActionable: true).map(\.logJob)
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
    var reviewWindow: ReviewWindow = .contactSheet
    var sourceMode: ReviewMode = .grid
    var destinations = ExportDestinations()
    @ObservationIgnored var metadataErrorRevision: UInt64?
    @ObservationIgnored var metadataErrorAtOpen: String?
    var filenamePattern = ""
    let namingDate: Date
    let namingTimeZone: TimeZone
    private(set) var captures: [PhotoCapture]
    private let capturePositions: [String: Int]
    var plugins: [InstalledExportPlugin] = []
    var pluginIssues: [String] = []
    var nativePackages: [ExportNativePackage] = []
    var enabledFields = Set<ExportMetadataField>()
    var ingestHistory: FileTransferHistoryReader?
    var fileTypes = Set<ExportFileType>() {
        didSet { if fileTypes != oldValue { updateScope() } }
    }
    var subfolderPattern = ""
    var resolution = ExportResolution()
    var valuePrompt: ExportValuePrompt?
    var pluginID: String?
    private(set) var destinationFolder: FolderLease?
    private(set) var destinationSnapshot: IngestDirectorySnapshot?
    var destinationText = ""
    var options: [String: ExportOptionValue] = [:]
    let defaultEmbedSavedXMP: Bool
    var embedSavedXMP: Bool
    var metadataReadOrder: MetadataReadOrder = .default
    var scope = Scope(includedFiles: 0, omittedFiles: 0, incompatibleCaptures: 0)
    var error: String?

    init(source: FolderLease, captures: [PhotoCapture], embedSavedXMP: Bool = false,
         namingDate: Date = Date(), namingTimeZone: TimeZone = .current) {
        self.source = source
        self.captures = captures
        self.namingDate = namingDate
        self.namingTimeZone = namingTimeZone
        capturePositions = Dictionary(captures.enumerated().map { ($0.element.id, $0.offset) },
                                      uniquingKeysWith: { first, _ in first })
        self.defaultEmbedSavedXMP = embedSavedXMP
        self.embedSavedXMP = embedSavedXMP
    }

    var plugin: InstalledExportPlugin? { plugins.first { $0.id == pluginID } }

    var offersSavedXMP: Bool {
        guard fileTypes.contains(.jpeg), !fileTypes.contains(.xmp) else { return false }
        return captures.contains { $0.raster.flatMap(MetadataEmbeddingFormat.init(image:)) == .jpeg }
    }

    var destination: String {
        if plugin?.descriptor.effectiveDestinationKind == .folder { return destinationSnapshot?.url.path ?? "" }
        return destinationText
    }

    var expectsShareURL: Bool {
        guard let descriptor = plugin?.descriptor else { return false }
        guard descriptor.providesShareURL == true else { return false }
        if let option = descriptor.options.first(where: { $0.noShareValue != nil }), let value = option.noShareValue {
            return options[option.key] != .text(value)
        }
        return true
    }

    var canStart: Bool {
        guard let descriptor = plugin?.descriptor, !destination.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              scope.includedFiles > 0, scope.incompatibleCaptures == 0 else { return false }
        return (try? descriptor.validateSelection(fileTypes)) != nil && (try? descriptor.validateOptions(options)) != nil
    }

    func select(_ id: String?) {
        pluginID = id
        destinationFolder = nil
        destinationSnapshot = nil
        destinationText = ""
        error = nil
        options = [:]
        enabledFields = []
        fileTypes = []
        subfolderPattern = ""
        scope = Scope(includedFiles: 0, omittedFiles: 0, incompatibleCaptures: 0)
        guard let descriptor = plugin?.descriptor else { return }
        fileTypes = descriptor.defaultTypes
        if descriptor.directDestination != nil { destinationText = "{folder}" }
        options = Dictionary(uniqueKeysWithValues: descriptor.options.compactMap { definition in
            let value = definition.defaultValue ?? (definition.isRequired && definition.kind == .boolean ? .flag(false) : nil)
            return value.map { (definition.key, $0) }
        })
    }

    func advanceMetadataCapture(_ id: String, updating update: (PhotoCapture) -> PhotoCapture) {
        guard let index = capturePositions[id] else { return }
        let capture = captures[index]
        let updated = update(capture)
        if updated != capture { captures[index] = updated }
    }

    func updateScope() {
        guard plugin != nil else { return }
        var included = 0
        var omitted = 0
        var incompatible = 0
        for capture in captures {
            var hasMatch = false
            for file in capture.files {
                if fileTypes.contains(ExportFileType(file)) {
                    included += 1
                    hasMatch = true
                } else {
                    omitted += 1
                }
            }
            if !hasMatch { incompatible += 1 }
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

    func clearDestinationFolder() {
        destinationFolder = nil
        destinationSnapshot = nil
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
    private(set) var reservation: ExportReservation?
    var applicationMoveTask: Task<Void, Error>?
    var openingApplication = false
    var waitingForMetadata = false
    var records: [ExportJobRecord] = []
    private var loadingPluginDraftID: UUID?
    private var jobIssues: [UUID: Issue] = [:]
    var windowVisible = false
    @ObservationIgnored weak var pickerWindow: NSWindow?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored var copyLinks: @MainActor (String) -> Bool = { text in
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setString(text, forType: .string)
    }
    var copiedStatus: (text: String, job: UUID, single: Bool)?

    init(root: URL, jobLog: JobLog) {
        store = ExportJobStore(root: root)
        self.jobLog = jobLog
    }

    var isPreparing: Bool {
        if case .preparing = activity { return true }
        return false
    }
    var isWorking: Bool { activity != nil }
    private var stopRequested: Bool {
        if case .sending(_, true) = activity { return true }
        return false
    }
    var canPerformJobAction: Bool { !isWorking && applicationMoveTask == nil }
    var canChangeDestination: Bool { canPerformJobAction && !openingApplication }
    var loadingPlugins: Bool { draft != nil && loadingPluginDraftID == draft?.id }

    func record(for jobID: UUID) -> ExportJobRecord? { records.first { $0.id == jobID } }
    func jobError(for jobID: UUID) -> String? { jobIssues[jobID]?.message }

    func inspectInterruptedExports() {
        let launch = Date()
        Task(priority: .utility) { [weak self, store] in
            do {
                for record in try await store.interrupted(before: launch) {
                    guard let self else { return }
                    upsert(record)
                    let event = JobLogEvent(jobID: record.id, workflow: .export, severity: .warning,
                                            step: "Interrupted Export", message: JobStatus.exportOutcome(record).message
                                                ?? "Check the destination before exporting again.",
                                            affectedPath: record.manifest.destination, id: record.id, attention: .untilAcknowledged)
                    let entries = await jobLog.snapshot(matching: .init(jobID: record.id)).entries
                    if !entries.contains(where: { $0.id == event.id }) { jobLog.record(event) }
                }
            } catch {
                self?.jobLog.record(.init(jobID: nil, workflow: .export, severity: .error,
                                          step: "Inspect interrupted exports", message: error.localizedDescription))
            }
        }
    }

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
            draft.plugins = discovery.plugins
            draft.nativePackages = discovery.native
            draft.pluginIssues = discovery.issues
            draft.chooseDestination(draft.destinations.selection)
        case .failure(let error):
            draft.plugins = []
            draft.nativePackages = []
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

    func start(
        _ draft: ExportDraft,
        runPlugin: @escaping PluginLauncher = ExportPluginRunner.launch,
        prepareMetadata: @escaping @MainActor () async throws -> Void = {},
        admitRegistration: @escaping @MainActor () throws -> (@MainActor () -> Void) = { {} },
        onFailure: @escaping @MainActor (UUID, String) -> Void = { _, _ in },
        onAccepted: @escaping @MainActor (ExportJobRecord) -> Void = { _ in },
        onOutcome: @escaping @MainActor (ExportJobRecord) -> Void = { _ in },
        onBatchOutcome: @escaping @MainActor (JobStatus) -> Void = { _ in },
        onLinksCopied: @escaping @MainActor (UUID, Int) -> Void = { _, _ in }
    ) {
        guard canPerformJobAction, self.draft === draft, draft.canStart, let plugin = draft.plugin else { return }
        let jobID = UUID()
        let naming = draft.exportNaming()
        let displayName = draft.destinations.selected?.plugin?.descriptor.identifier == plugin.id
            ? draft.destinations.selected?.name ?? plugin.descriptor.displayName : plugin.descriptor.displayName
        let embedSavedJPEG = draft.offersSavedXMP && draft.embedSavedXMP
        let expectsShareURL = draft.expectsShareURL
        let autoCopy = expectsShareURL &&
            draft.destinations.selected?.plugin?.descriptor == plugin.descriptor &&
            draft.destinations.selected?.copyLinkAutomatically == true
        let destinationFolder = draft.destinationFolder
        let destinationSnapshot = draft.destinationSnapshot
        reservation = ExportReservation(captures: draft.captures, destination: destinationSnapshot?.url)
        activity = .preparing(jobID, completed: 0, total: draft.captures.count)
        draft.error = nil
        resetIssues(for: jobID)
        task = Task { [weak self] in
            guard let self else { return }
            var prepared: [(job: StagedExportJob, folder: IngestDirectorySnapshot?)] = []
            var registered = 0
            var groupDestinations: [String] = []
            var batchError: String?
            defer {
                activity = nil
                reservation = nil
                task = nil
                draft.resolution = .init()
                if !(pickerWindow?.isVisible ?? windowVisible), self.draft === draft { self.draft = nil }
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
                guard draft.plugin?.descriptor == plugin.descriptor, draft.fileTypes == naming.fileTypes else {
                    throw HandoffAdmissionError(reason: "The exporter changed. Check the export setup and start again.")
                }
                draft.updateScope()
                guard draft.scope.incompatibleCaptures == 0 else {
                    throw HandoffAdmissionError(reason: "Some photos have no matching files. Check the file selection.")
                }
                let groups = try await naming.groups(captures, history: draft.ingestHistory)
                let batchID = groups.count > 1 ? jobID : nil
                if batchID != nil { groupDestinations = groups.map(\.destination) }
                let privateDirectory = store.jobsRoot.deletingLastPathComponent().resolvingSymlinksInPath()
                for group in groups {
                    try plugin.descriptor.validateOptions(group.options)
                }
                // Finish preparing every group before sending the first one.
                var count = 0
                for (index, group) in groups.enumerated() {
                    try Task.checkCancellation()
                    let folder: IngestDirectorySnapshot?
                    if let destinationSnapshot {
                        folder = try await ExportSubfolder.prepare(group.destination, in: destinationSnapshot,
                                                                   excluding: privateDirectory)
                    } else { folder = nil }
                    let disclosure = ExportDisclosure(enabled: naming.enabled, context: group.context, photos: group.metadata)
                    let staged = try await ExportJobStager.prepare(
                        captures: group.captures, descriptor: plugin.descriptor, destination: group.destination,
                        options: group.options, jobID: batchID == nil && index == 0 ? jobID : UUID(), jobsRoot: store.jobsRoot,
                        embedSavedJPEG: embedSavedJPEG, filenameStem: group.filenameStem, disclosure: disclosure,
                        batchID: batchID, fileTypes: naming.fileTypes
                    ) { [weak self, count] completed, _ in
                        Task { @MainActor in
                            if case let .preparing(id, previous, total) = self?.activity, id == jobID,
                               count + completed > previous {
                                self?.activity = .preparing(jobID, completed: count + completed, total: total)
                            }
                        }
                    }
                    count += group.captures.count
                    prepared.append((staged, folder))
                }
                for (staged, folder) in prepared {
                    try Task.checkCancellation()
                    if case .sending(_, true) = activity { break }
                    let id = staged.manifest.jobID
                    if let destinationFolder { try await Self.validateDestination(destinationFolder, snapshot: destinationSnapshot) }
                    guard draft.captures == captures, draft.plugin?.descriptor == plugin.descriptor,
                          draft.fileTypes == naming.fileTypes else {
                        throw HandoffAdmissionError(reason: "Metadata or plugin changed during export. Review the selection.")
                    }
                    if case .sending(_, true) = activity { break }
                    let record: ExportJobRecord
                    do {
                        let release = try admitRegistration()
                        defer { release() }
                        record = try await store.register(staged.manifest, exporterName: displayName,
                                                          expectedStagingIdentity: staged.directoryIdentity,
                                                          preparedCopies: staged.preparedCopies, batchID: batchID,
                                                          expectsShareURL: expectsShareURL)
                    }
                    registered += 1
                    upsert(record)
                    defer { publishOutcome(id: id, handler: onOutcome) }
                    if Task.isCancelled || stopRequested {
                        upsert(try await store.finishBeforeLaunch(id, message: "Stopped before the exporter started."))
                        break
                    }
                    activity = .sending(id, stopRequested: false)
                    // Dismiss the actual picker while it still has content. A SwiftUI
                    // dismissal request can be ignored while the close button is disabled.
                    if registered == 1, self.draft === draft {
                        pickerWindow?.close()
                        self.draft = nil
                    }
                    onAccepted(record)
                    do {
                        try await launch(plugin, jobID: id, runPlugin: runPlugin) {
                            try staged.revalidate()
                            if let folder, IngestDirectorySnapshot(folder.url) != folder {
                                throw ExportProtocolError.invalidManifest("The destination changed. Choose it again before exporting.")
                            }
                        }
                    } catch let error as ExportPluginRunner.BeforeLaunch {
                        upsert(try await store.finishBeforeLaunch(id, message: error.localizedDescription, refused: true))
                        break
                    }
                    guard let outcome = self.record(for: id), outcome.hasConfirmedDelivery else { break }
                    if outcome.expectsShareURL == true && outcome.finishedLinks.isEmpty { break }
                }
                // Only the live, complete batch may change the clipboard. Never copy from history.
                if autoCopy, !stopRequested, !Task.isCancelled, registered == prepared.count,
                   let last = prepared.last?.job.manifest.jobID {
                    let groups = prepared.map { self.record(for: $0.job.manifest.jobID)?.finishedLinks ?? [] }
                    let links = groups.flatMap { $0 }
                    if groups.allSatisfy({ !$0.isEmpty }), Set(links).count == links.count {
                        if copyLinks(links.joined(separator: "\n")) {
                            onLinksCopied(last, links.count)
                        } else {
                            jobIssues[last, default: Issue()].message = "Clipboard unavailable. Use Copy Link in the Log."
                            jobLog.record(.init(jobID: last, workflow: .export, severity: .error,
                                                step: "Copy Link", message: "Could not copy the verified link."))
                        }
                    }
                }
            } catch let prompt as ExportValuePrompt {
                draft.valuePrompt = prompt
            } catch is CancellationError {
                self.draft?.error = "Export preparation stopped."
            } catch {
                if groupDestinations.isEmpty { onFailure(jobID, error.localizedDescription) }
                else { batchError = error.localizedDescription }
                if let draft = self.draft {
                    draft.error = error.localizedDescription
                    pickerWindow?.close()
                } else {
                    jobIssues[jobID]?.message = error.localizedDescription
                }
            }
            if !groupDestinations.isEmpty {
                let children = prepared.prefix(registered).map { record(for: $0.job.manifest.jobID) }
                let status = exportBatchStatus(id: jobID, destinations: groupDestinations, children: children,
                                               stopped: Task.isCancelled || stopRequested, error: batchError)
                onBatchOutcome(status)
            }
            if registered < prepared.count {
                let unused = prepared.dropFirst(registered).map(\.job)
                if registered > 0 {
                    jobLog.record(.init(jobID: jobID, workflow: .export, step: "Remaining destinations",
                                        message: "\(unused.count) destinations were not sent."))
                }
                await Task.detached(priority: .utility) { unused.forEach { $0.discardBeforeLaunch() } }.value
            }
        }
    }

    nonisolated private static func validateDestination(_ folder: FolderLease, snapshot: IngestDirectorySnapshot?) async throws {
        let current = await Task.detached(priority: .utility) { IngestDirectorySnapshot(folder.url) }.value
        guard let snapshot, current == snapshot else {
            throw ExportProtocolError.invalidManifest("The destination changed. Choose it again before exporting.")
        }
    }

    private func exportBatchStatus(id: UUID, destinations: [String], children: [ExportJobRecord?],
                                   stopped: Bool, error: String?) -> JobStatus {
        var accepted = 0, failed = 0, uncertain = 0, unsent = 0
        var reason = error
        var affected: String?
        for (index, destination) in destinations.enumerated() {
            let status: String
            if index >= children.count || children[index]?.stoppedBeforeLaunch == true {
                unsent += 1
                status = "Unsent"
            } else if let child = children[index], child.failed > 0 || child.refusedBeforeLaunch == true {
                failed += 1
                status = "Failed"
            } else if let child = children[index], child.allCapturesAccepted,
                      child.expectsShareURL != true || !child.finishedLinks.isEmpty {
                accepted += 1
                status = "Accepted"
            } else {
                uncertain += 1
                status = "Unconfirmed"
            }
            let child = index < children.count ? children[index] : nil
            if status != "Accepted", affected == nil {
                affected = destination
                reason = reason ?? child?.message
            }
            let receipt = child.map { " Receipt \($0.id.uuidString)." } ?? ""
            jobLog.record(.init(jobID: id, workflow: .export, step: status,
                                message: "Group \(index + 1) of \(destinations.count).\(receipt)", affectedPath: destination))
        }
        let summary = "\(accepted) accepted · \(failed) failed · \(uncertain) unconfirmed · \(unsent) unsent"
        let phase: JobStatus.Phase
        if failed > 0 || uncertain > 0 || error != nil { phase = .failed }
        else if stopped { phase = .stopped }
        else if accepted == destinations.count { phase = .done }
        else { phase = .failed }
        return JobStatus(id: id, workflow: .export, phase: phase,
                         progress: .init(completed: accepted, total: destinations.count), destination: affected,
                         message: [reason, summary].compactMap { $0 }.joined(separator: "\n"))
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

    func upsert(_ record: ExportJobRecord) {
        if let index = records.firstIndex(where: { $0.id == record.id }) {
            if records[index].revision <= record.revision { records[index] = record }
        } else {
            let index = records.firstIndex { $0.createdAt < record.createdAt } ?? records.endIndex
            records.insert(record, at: index)
        }
    }

    func windowClosed(_ window: NSWindow) {
        guard pickerWindow === window else { return }
        windowVisible = false
        if !isWorking { draft = nil }
    }
}

extension Workspace {
    var canBeginExport: Bool { canBeginExport(in: activeReviewMode) }

    func canBeginExport(in mode: ReviewMode) -> Bool {
        canBeginExport(for: fileTargets(in: mode))
    }

    func canBeginExport(for captures: [PhotoCapture]) -> Bool {
        !isQuitting && !hasReviewModal && captureOneCatalogStatus == nil
            && (exports.draft != nil || exports.isWorking || canDeliver(captures, exporting: true))
    }

    func beginExport(in mode: ReviewMode? = nil, selecting slot: ExportDestinationSlot = .primary,
                     destinationID: UUID? = nil, targets: [PhotoCapture]? = nil) {
        let mode = mode ?? activeReviewMode
        let photos = targets ?? fileTargets(in: mode)
        guard canBeginExport(for: photos) else { return }
        if let activity = exports.activity {
            if case .preparing = activity { presentExportWindow?() }
            else { openJobLog(jobID: activity.jobID) }
            return
        }
        if let draft = exports.draft {
            if let destinationID, !draft.destinations.items.contains(where: { $0.id == destinationID }) { return }
            let selection = destinationID ?? draft.destinations.id(at: slot)
            if exports.canChangeDestination, exports.pickerWindow?.attachedSheet == nil,
               draft.valuePrompt == nil, draft.destinations.selection != selection {
                draft.chooseDestination(selection)
            }
        } else if let tab = activeTab {
            let draft = ExportDraft(source: tab.lease, captures: photos,
                                    embedSavedXMP: preferences.metadataWriteMode.embedsJPEG)
            draft.ingestHistory = operations?.historyReader
            draft.sourceMode = mode
            draft.metadataErrorRevision = marksStore.errorRevision
            draft.metadataErrorAtOpen = marksStore.deliveryError(for: draft.captures)
            draft.metadataReadOrder = preferences.metadataReadOrder
            draft.reviewWindow = mode == .grid ? .contactSheet : .preview
            draft.destinations = .load(from: saved)
            if let destinationID, !draft.destinations.items.contains(where: { $0.id == destinationID }) { return }
            draft.destinations.selection = destinationID ?? draft.destinations.id(at: slot)
            exports.draft = draft
        }
        if exports.draft != nil { presentExportWindow?() }
    }

    // A refresh can clear a failed save from the inspector while Export is open.
    // Acknowledge it once for this attempt. A live error still blocks every retry.
    func checkExportMetadata(_ draft: ExportDraft) throws {
        if let message = draft.metadataErrorAtOpen
            ?? marksStore.deliveryError(for: draft.captures, since: draft.metadataErrorRevision) {
            draft.metadataErrorAtOpen = nil
            draft.metadataErrorRevision = marksStore.errorRevision
            throw HandoffAdmissionError(reason: message)
        }
    }

    func startExport(
        _ draft: ExportDraft,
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
            try checkExportMetadata(draft)
            if runningTransfer, let job = currentJob, let reservation = exports.reservation {
                // Ingest releases each verified destination group as soon as
                // it can be reviewed. The card and output tree stay protected.
                let waiting = transferReservations?[job.id]?.captureIDs ?? []
                for item in job.items {
                    let released = !waiting.contains(CopyDestinations.captureID(for: item.destination))
                    if reservation.conflicts(with: item.source) || reservation.conflicts(with: item.destination, released: released) {
                        throw HandoffAdmissionError(reason: "Wait for Ingest to finish using this source or destination.")
                    }
                }
            }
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
        }, onFailure: { [weak self] id, reason in
            self?.showJobOutcome(JobStatus(id: id, workflow: .export, phase: .failed, message: reason))
        }, onAccepted: { [weak self] record in
            guard let self else { return }
            recordJobLog(jobID: record.id, workflow: .export, step: "Start",
                         message: "Prepared \(record.manifest.captures.count) photos for \(record.exporterName).",
                         affectedPath: record.manifest.destination)
        }, onOutcome: { [weak self] record in
            self?.finishExportJob(record)
        }, onBatchOutcome: { [weak self] status in
            self?.showJobOutcome(status)
        }, onLinksCopied: { [weak self] job, count in
            let text = count == 1 ? "Link copied" : "\(count) links copied"
            self?.exports.copiedStatus = (text, job, count == 1)
            self?.postReviewStatus(text, duration: .seconds(6))
        })
    }

    private func finishExportJob(_ record: ExportJobRecord) {
        let issues = Dictionary(uniqueKeysWithValues: record.outcomes.filter { $0.status != .accepted }.map { ($0.id, $0) })
        for capture in record.manifest.captures {
            guard let issue = issues[capture.id], issue.status == .failed || issue.message != nil else { continue }
            let name = capture.files.first(where: { $0.kind == .raster || $0.kind == .raw })?.path.split(separator: "/").last
            let severity: JobLogSeverity = issue.status == .failed ? .error : .warning
            recordJobLog(jobID: record.batchID ?? record.id, workflow: .export, severity: severity, step: "Photo delivery",
                         message: issue.message ?? "The exporter reported a failure for \(name ?? "a photo").",
                         affectedPath: record.manifest.destination)
        }
        if record.batchID == nil { showJobOutcome(.exportOutcome(record)) }
    }

    var canStartExport: Bool {
        !isQuitting && exports.applicationMoveTask == nil && exportPrerequisitesMet
    }

    /// An admitted Move and Open must still validate its inputs while quit waits for it.
    var exportPrerequisitesMet: Bool {
        !hasReviewModal && dialog == nil && allowsExportAlongsideTransfer && transferCommitTask == nil
            && captureOneCatalogStatus == nil
    }

}
