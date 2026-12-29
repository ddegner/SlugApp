import AppKit
import CryptoKit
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
    @concurrent nonisolated func jobsForLog() async throws -> JobLogCatalog.ExportIndex {
        let index = try await receiptIndex(includingActionable: true)
        return .init(jobs: index.recent.map(\.logJob), receiptIDs: index.ids)
    }
}

@MainActor @Observable
final class ExportDraft: Identifiable {
    let id = UUID()
    private let selection: PhotoFileSelection
    let remote: ServerExportSource?
    var source: FolderLease { selection.lease }
    var reviewWindow: ReviewWindow = .contactSheet
    var destinations = ExportDestinations()
    var filenamePattern = ""
    let namingDate: Date
    let namingTimeZone: TimeZone
    var captures: [PhotoCapture] { selection.captures }
    var plugins: [InstalledExportPlugin] = []
    var pluginIssues: [String] = []
    var nativePackages: [ExportNativePackage] = []
    var enabledFields = Set<ExportMetadataField>()
    var ingestHistory: FileTransferHistoryReader?
    var fileTypes = Set<ExportFileType>() {
        didSet { if fileTypes != oldValue || pluginID == nil { updateScope() } }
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
    private(set) var excludedIDs = Set<String>()
    var eligibleCount: Int { captures.count - excludedIDs.count }
    private var originalFiles: ExternalEditorFiles? {
        guard pluginID == nil, let item = destinations.selected,
              item.nativePlugin == .openInApplication || item.nativePlugin == .captureOneCatalog else { return nil }
        return item.files ?? .primaryOriginal
    }
    var hasFileSelection: Bool { originalFiles != nil || plugin != nil }
    var error: String?

    /// Reserve the approved subset before earlier metadata writes settle.
    func captures(excluding excluded: Set<String>) -> [PhotoCapture] {
        excluded.isEmpty ? captures : captures.filter { !excluded.contains($0.id) }
    }

    init(source: FolderLease, captures: [PhotoCapture], embedSavedXMP: Bool = false,
         namingDate: Date = Date(), namingTimeZone: TimeZone = .current, server: ServerReview? = nil) {
        let inputs = PhotoFileSelection(captures, lease: source)
        selection = inputs
        remote = server.map { ServerExportSource(server: $0, inputs: inputs) }
        self.namingDate = namingDate
        self.namingTimeZone = namingTimeZone
        self.defaultEmbedSavedXMP = embedSavedXMP
        self.embedSavedXMP = embedSavedXMP
    }

    var plugin: InstalledExportPlugin? { plugins.first { $0.id == pluginID } }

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
              eligibleCount > 0 else { return false }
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
        subfolderPattern = ""
        guard let descriptor = plugin?.descriptor else { fileTypes = []; return }
        fileTypes = descriptor.defaultTypes
        if descriptor.directDestination != nil { destinationText = "{folder}" }
        options = Dictionary(uniqueKeysWithValues: descriptor.options.compactMap { definition in
            let value = definition.defaultValue ?? (definition.isRequired && definition.kind == .boolean ? .flag(false) : nil)
            return value.map { (definition.key, $0) }
        })
    }

    private var excludes: ((PhotoCapture) -> Bool)? {
        if let originalFiles { return { originalFiles.files(for: $0).isEmpty } }
        guard plugin != nil else { return nil }
        return { [fileTypes] in $0.files(matching: fileTypes).isEmpty }
    }

    func advanceMetadataCapture(_ id: String, updating update: (PhotoCapture) -> PhotoCapture) {
        guard let (_, updated) = selection.advance(id, updating: update) else { return }
        refreshEligibility(id, updated)
    }

    func refreshEligibility(_ id: String, _ updated: PhotoCapture) {
        excludedIDs.remove(id)
        if excludes?(updated) == true { excludedIDs.insert(updated.id) }
    }

    func followRename(_ moves: [String: PhotoCapture], from source: PhotoFileSelection) {
        selection.followRename(moves, from: source)
        updateScope()
    }

    func updateScope() {
        guard let excludes else { excludedIDs = []; return }
        excludedIDs = Set(captures.lazy.filter(excludes).map(\.id))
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

/// The plugin receives staged copies. Only the output folder needs to stay
/// reserved after staging. Opening originals holds the read until macOS replies.
@MainActor
struct ExportReservation {
    typealias BeginRead = @MainActor (PhotoFileSelection) -> (@MainActor () -> Void)

    let selection: PhotoFileSelection
    private var inputs: Set<String>
    private let destination: URL?
    private var endRead: (@MainActor () -> Void)?

    init(_ selection: PhotoFileSelection, destination: URL?, beginRead: BeginRead?) {
        self.selection = selection
        inputs = Self.groups(in: selection)
        self.destination = destination
        endRead = beginRead?(selection)
    }

    private static func group(_ file: URL) -> String {
        CopyDestinations.captureID(for: file.standardizedFileURL)
    }

    private static func groups(in selection: PhotoFileSelection) -> Set<String> {
        guard selection.lease.url.isFileURL else { return [] }
        return Set(selection.captures.lazy.flatMap(\.files).map { group($0.url) })
    }

    mutating func refreshSources() {
        guard !inputs.isEmpty else { return }
        inputs = Self.groups(in: selection)
    }

    func conflicts(with file: URL, released: Bool = false) -> Bool {
        if !released && inputs.contains(Self.group(file)) { return true }
        guard let destination else { return false }
        return PhotoLibrary.fileURL(file, isWithin: destination, allowsEqual: true, caseSensitive: false)
    }

    func blocksMetadata(for file: URL) -> Bool {
        // An ordered read delays later writes to originals, never the edit.
        // Moves and catalog dispatch also need exclusive access to originals.
        conflicts(with: file, released: endRead != nil)
    }

    mutating func releaseSources() {
        inputs.removeAll()
        endRead?()
        endRead = nil
    }
}

@MainActor @Observable
final class ExportWorkflow {
    typealias PluginLauncher = ExportBatch.Launcher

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
    var activeCommandID: UUID? {
        guard let id = activity?.jobID else { return nil }
        return record(for: id)?.commandID ?? id
    }
    private(set) var reservation: ExportReservation?
    var applicationOpenTask: Task<Void, Error>?
    var serverHandoff: JobStatus?
    var chooseServerFolder: @MainActor (ExportDestination, Int) -> URL? = ServerExportSource.chooseFolder

    /// Retain only the approved members. Earlier accepted edits can update
    /// their verified revisions even after the picker has been dismissed.
    func reserve(_ draft: ExportDraft, excluding excluded: Set<String>, destination: URL?,
                 beginRead: ExportReservation.BeginRead? = nil) -> PhotoFileSelection {
        let inputs = PhotoFileSelection(draft.captures(excluding: excluded), lease: draft.source)
        reservation = ExportReservation(inputs, destination: destination, beginRead: beginRead)
        return inputs
    }

    func advance(_ id: String, updating update: (PhotoCapture) -> PhotoCapture) {
        draft?.advanceMetadataCapture(id, updating: update)
    }

    func followRename(_ moves: [String: PhotoCapture], from source: PhotoFileSelection) {
        // The queue already advanced its accepted subset. Never reselect from
        // the draft, which can include photos the photographer omitted.
        reservation?.refreshSources()
        draft?.followRename(moves, from: source)
    }

    func release(_ selection: PhotoFileSelection) {
        guard reservation?.selection === selection else { return }
        reservation?.releaseSources()
        reservation = nil
    }
    var applicationMoveTask: Task<Void, Error>?
    var openingApplication = false
    var waitingForMetadata = false
    private(set) var stoppingPreparation = false
    var records: [ExportJobRecord] = []
    private var loadingPluginDraftID: UUID?
    private var jobIssues: [UUID: Issue] = [:]
    var windowVisible = false
    @ObservationIgnored weak var pickerWindow: NSWindow?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored var clipboardChangeCount: @MainActor () -> Int = { NSPasteboard.general.changeCount }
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
    var canPerformJobAction: Bool { !isWorking && applicationMoveTask == nil && applicationOpenTask == nil }
    var canChangeDestination: Bool { canPerformJobAction && !openingApplication }
    var loadingPlugins: Bool { draft != nil && loadingPluginDraftID == draft?.id }

    func record(for jobID: UUID) -> ExportJobRecord? { records.first { $0.id == jobID } }
    func jobError(for jobID: UUID) -> String? { jobIssues[record(for: jobID)?.commandID ?? jobID]?.message }

    @discardableResult
    func inspectInterruptedExports() -> Task<Void, Never> {
        let launch = Date()
        return Task(priority: .utility) { [weak self, store, jobLog] in
            @Sendable func reportFailure(_ command: UUID, _ receipt: UUID, _ error: any Error) {
                // Reopening the same damaged receipt is one issue. Keep the
                // command and group IDs available for their eventual reports.
                let problem = error as NSError
                let key = ["Export inspection", receipt.uuidString, problem.domain, String(problem.code), problem.localizedDescription]
                let digest = SHA256.hash(data: Data(key.joined(separator: "\u{0}").utf8))
                let occurrence = digest.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
                let event = JobLogEvent(jobID: command, workflow: .export, severity: .error, step: "Inspect interrupted exports",
                                        message: problem.localizedDescription, id: occurrence)
                jobLog.recordReport([event]) { _ in }
            }
            do {
                let reports = try await store.pendingReports(before: launch, onFailure: reportFailure)
                for result in reports {
                    guard let self else { return }
                    for record in result.records { upsert(record) }
                    let (status, details) = exportReport(result)
                    let event = result.isInterrupted
                        ? JobLogEvent(jobID: result.id, workflow: .export, severity: .warning, step: "Interrupted Export",
                                      message: status.message ?? "Check the destination before exporting again.",
                                      affectedPath: status.destination, id: result.id, attention: .untilAcknowledged)
                        : status.outcomeEvent()
                    await finishReport(result, details: details, event: event)
                }
            } catch {
                jobLog.record(.init(jobID: nil, workflow: .export, severity: .error,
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
        _ draft: ExportDraft, excluding excluded: Set<String> = [],
        runPlugin: @escaping PluginLauncher = ExportPluginRunner.launch,
        beginRead: ExportReservation.BeginRead? = nil,
        prepareMetadata: @escaping @MainActor (PhotoFileSelection, Set<ExportFileType>?, Bool) async throws -> Void = { _, _, _ in },
        onAccepted: @escaping @MainActor (ExportJobRecord) -> Void = { _ in },
        onOutcome: @escaping @MainActor (ExportJobRecord) -> Void = { _ in },
        onStatus: @escaping @MainActor (JobStatus) -> JobLogEvent? = { _ in nil },
        onLinksCopied: @escaping @MainActor (UUID, Int) -> Void = { _, _ in }
    ) {
        guard canPerformJobAction, self.draft === draft, draft.canStart, draft.excludedIDs == excluded,
              let plugin = draft.plugin else { return }
        let jobID = UUID()
        let naming = draft.exportNaming()
        let ingestHistory = draft.ingestHistory
        let displayName = draft.destinations.selected?.plugin?.descriptor.identifier == plugin.id
            ? draft.destinations.selected?.name ?? plugin.descriptor.displayName : plugin.descriptor.displayName
        let embedSavedJPEG = draft.embedSavedXMP
        let expectsShareURL = draft.expectsShareURL
        let autoCopy = expectsShareURL &&
            draft.destinations.selected?.plugin?.descriptor == plugin.descriptor &&
            draft.destinations.selected?.copyLinkAutomatically == true
        let clipboardAtStart = autoCopy ? clipboardChangeCount() : nil
        let destinationFolder = draft.destinationFolder
        let destinationSnapshot = draft.destinationSnapshot
        let source = draft.remote
        let inputs = reserve(draft, excluding: excluded, destination: destinationSnapshot?.url,
                             beginRead: source == nil ? beginRead : nil)
        source?.reserve(inputs)
        let downloads = source == nil ? 0 : inputs.captures.count
        let steps = inputs.captures.count + downloads
        activity = .preparing(jobID, completed: 0, total: steps)
        draft.error = nil
        resetIssues(for: jobID)
        task = Task { [weak self] in
            guard let self else { return }
            defer {
                source?.release()
                activity = nil
                stoppingPreparation = false
                release(inputs)
                task = nil
                draft.resolution = .init()
                if !(pickerWindow?.isVisible ?? windowVisible), self.draft === draft { self.draft = nil }
                withExtendedLifetime(destinationFolder) {}
            }
            do {
                try await prepareMetadata(inputs, naming.filesOnly, embedSavedJPEG)
                try Task.checkCancellation()
                let remote = try await source?.prepare(inputs, use: .delivery(naming.fileTypes, embed: embedSavedJPEG),
                                                     naming: naming) { completed in
                    self.activity = .preparing(jobID, completed: completed, total: steps)
                }
                defer { remote?.stage.remove() }
                let captures = remote?.captures ?? inputs.captures
                let groups = try await naming.groups(captures, history: ingestHistory, remote: remote)
                let batch = ExportBatch(id: jobID, groups: groups, plugin: plugin, name: displayName,
                                        destination: destinationSnapshot, embedSavedJPEG: embedSavedJPEG,
                                        fields: naming.enabled, fileTypes: naming.fileTypes, expectsShareURL: expectsShareURL)
                var result = await batch.run(store: store, launch: runPlugin, stopped: { await self.stopRequested },
                                             progress: { [weak self] completed in
                    Task { @MainActor in
                        if case let .preparing(id, previous, total) = self?.activity, id == jobID, completed + downloads > previous {
                            self?.activity = .preparing(jobID, completed: completed + downloads, total: total)
                        }
                    }
                }, observe: { @MainActor [self] event in
                    switch event {
                    case .sending(let record):
                        // ExportBatch prepares every group before announcing the first.
                        // The launch check reads only staged files and the output folder.
                        if isPreparing {
                            reservation?.releaseSources()
                            await remote?.stage.discardInputs()
                        }
                        upsert(record)
                        guard !stopRequested, !Task.isCancelled else { return }
                        activity = .sending(record.id, stopRequested: false)
                        if self.draft === draft {
                            pickerWindow?.close()
                            self.draft = nil
                        }
                        onAccepted(record)
                    case .finished(let record):
                        upsert(record)
                        onOutcome(record)
                    }
                })
                if Task.isCancelled || stopRequested { result.recordStop(signalFailure: jobError(for: jobID)) }
                if let problem = result.problem {
                    for record in result.records { upsert(record) }
                    if self.draft === draft {
                        draft.error = problem
                        pickerWindow?.close()
                    } else { jobIssues[jobID]?.message = problem }
                }
                if result.stopped || result.problem != nil {
                    do { try await store.recordBatchDecision(result) }
                    catch {
                        jobLog.record(.init(jobID: jobID, workflow: .export, severity: .error,
                                            step: "Save export outcome", message: error.localizedDescription))
                    }
                }
                let (status, details) = exportReport(result)
                if result.stopped, result.records.isEmpty, self.draft === draft { draft.error = status.message }
                let event = onStatus(status)
                // Only this live, completely verified command may change the clipboard.
                if let clipboardAtStart, clipboardAtStart == clipboardChangeCount(),
                   status.phase == .done, result.isSuccessful {
                    let sets = result.records.map(\.finishedLinks)
                    let links = sets.flatMap { $0 }
                    if !sets.isEmpty, sets.allSatisfy({ !$0.isEmpty }), Set(links).count == links.count {
                        if copyLinks(links.joined(separator: "\n")) {
                            onLinksCopied(jobID, links.count)
                        } else {
                            jobIssues[jobID, default: Issue()].message = "Clipboard unavailable. Use Copy Link in the Log."
                            jobLog.record(.init(jobID: jobID, workflow: .export, severity: .error,
                                                step: "Copy Link", message: "Could not copy the link."))
                        }
                    }
                }
                if let event { await finishReport(result, details: details, event: event) }
            } catch let prompt as ExportValuePrompt {
                draft.valuePrompt = prompt
            } catch {
                let stopped = error is CancellationError
                let message = stopped ? "Export preparation stopped." : error.localizedDescription
                let status = JobStatus(id: jobID, workflow: .export, phase: stopped ? .stopped : .failed, message: message)
                if let event = onStatus(status) { jobLog.record(event) }
                if self.draft === draft {
                    draft.error = message
                    if !stopped { pickerWindow?.close() }
                }
            }
        }
    }

    private func finishReport(_ result: ExportBatch.Result, details: [JobLogEvent], event: JobLogEvent) async {
        do {
            try await jobLog.recordReport(details + [event])
            if let first = try await store.finishBatchReport(result) { upsert(first) }
        } catch {
            jobLog.record(.init(jobID: result.id, workflow: .export, severity: .error,
                                step: "Finish export report", message: error.localizedDescription))
        }
    }

    /// Live completion and launch inspection account for the same ordered handoffs.
    private func exportReport(_ result: ExportBatch.Result) -> (JobStatus, [JobLogEvent]) {
        let id = result.id
        let groups = result.targets
        let problem = result.problem
        if groups.count == 1 {
            guard let record = result.records.first else {
                return (JobStatus(id: id, workflow: .export, phase: JobStatus.exportPhase(nil, command: result),
                                  message: problem ?? "Export preparation stopped."), [])
            }
            var status = JobStatus.exportOutcome(record, command: result)
            if let problem {
                status.message = [problem, status.message].compactMap { $0 }.joined(separator: "\n")
            }
            return (status, [])
        }
        var details: [JobLogEvent] = []
        var counts = DeliveryCounts(total: groups.count)
        var reason = problem
        var affected: String?
        for (index, group) in groups.enumerated() {
            let child = index < result.records.count ? result.records[index] : nil
            let outcome = child?.groupOutcome ?? .unattempted
            counts.include(outcome)
            if outcome != .verified, affected == nil {
                affected = group.destination
                reason = reason ?? child?.failureReason
            }
            let receipt = child.map { " Receipt \($0.id.uuidString)." } ?? ""
            details.append(.init(jobID: id, workflow: .export, step: outcome.deliveryStep,
                                 message: "Group \(index + 1) of \(groups.count).\(receipt)",
                                 affectedPath: group.destination, id: group.id))
        }
        let phase = JobStatus.exportPhase(result.records.last, command: result)
        let status = JobStatus(id: id, workflow: .export, phase: phase,
                               progress: .init(completed: counts.accepted, total: groups.count), destination: affected,
                               message: [reason, counts.summary].compactMap { $0 }.joined(separator: "\n"), reportID: id)
        return (status, details)
    }

    func stop(jobID: UUID? = nil) async {
        if let jobID, let current = activity?.jobID, jobID != current, record(for: current)?.batchID != jobID { return }
        switch activity {
        case .preparing:
            stoppingPreparation = true
            task?.cancel()
            await task?.value
        case let .sending(id, false):
            await requestStop(id, alreadyRequested: false, forQuit: false)
        case .sending, nil:
            break
        }
    }

    func waitForCompletion() async {
        await task?.value
    }

    func stopForQuit() async {
        // Once submitted, macOS owns the handoff. Wait for its acknowledgment.
        if serverHandoff?.canStop == true { applicationOpenTask?.cancel() }
        if let applicationOpenTask { _ = await applicationOpenTask.result }
        guard case let .sending(id, stopRequested) = activity else {
            await stop()
            return
        }
        await requestStop(id, alreadyRequested: stopRequested, forQuit: true)
    }

    private func requestStop(_ id: UUID, alreadyRequested: Bool, forQuit: Bool) async {
        guard activity == .sending(id, stopRequested: alreadyRequested) else { return }
        let current = record(for: id)
        let command = current?.commandID ?? id
        let issueID = jobIssues[command]?.requestID
        // Stop scheduling immediately. The signal only concerns the handoff already in progress.
        activity = .sending(id, stopRequested: true)
        do {
            let record = try await store.requestStop(id, interruptingForQuit: forQuit)
            upsert(record)
            if forQuit ? record.interruptedOnQuit == true : record.cooperativeStopRequested == true {
                let message = forQuit ? "Requested a stop while quitting." : "Requested a cooperative stop."
                jobLog.record(.init(jobID: record.commandID, workflow: .export, step: "Stop requested",
                                    message: message, affectedPath: record.manifest.destination))
            }
        } catch {
            let message = "Could not signal the exporter to stop. " + error.localizedDescription
            jobLog.record(.init(jobID: command, workflow: .export, severity: .error,
                                step: forQuit ? "Stop Export for Quit" : "Stop Export",
                                message: message, affectedPath: current?.manifest.destination))
            guard jobIssues[command]?.requestID == issueID else { return }
            jobIssues[command, default: Issue()].message = message
        }
    }

    private func resetIssues(for jobID: UUID) {
        jobIssues[jobID] = Issue()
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
        if !isWorking && !openingApplication { draft = nil }
    }
}

extension Workspace {
    var canBeginExport: Bool { canBeginExport(in: activeReviewMode) }

    func canBeginExport(in mode: ReviewMode) -> Bool {
        canBeginExport(for: selection(in: mode))
    }

    func canBeginExport(for captures: [PhotoCapture]) -> Bool {
        // Setup does not transfer files. The destination decides which inputs it needs.
        !isQuitting && !hasReviewModal && !transferReconnectIsKey && captureOneCatalogStatus == nil
            && (exports.draft != nil || exports.isWorking || !captures.isEmpty)
    }

    func beginExport(in mode: ReviewMode? = nil, selecting slot: ExportDestinationSlot? = nil,
                     destinationID: UUID? = nil, targets: [PhotoCapture]? = nil, source: FolderLease? = nil) {
        let mode = mode ?? activeReviewMode
        let photos = targets ?? selection(in: mode)
        guard canBeginExport(for: photos) else { return }
        if let activity = exports.activity {
            if case .preparing = activity { presentExportWindow?() }
            else { openJobLog(jobID: exports.activeCommandID ?? activity.jobID) }
            return
        }
        if let draft = exports.draft {
            if let destinationID, !draft.destinations.items.contains(where: { $0.id == destinationID }) { return }
            // Bringing Export forward keeps the photographer's in-progress choice.
            let selection = destinationID ?? slot.flatMap { draft.destinations.id(at: $0) }
            if slot != nil || destinationID != nil, exports.canChangeDestination, exports.pickerWindow?.attachedSheet == nil,
               draft.valuePrompt == nil, draft.destinations.selection != selection {
                draft.chooseDestination(selection)
            }
        } else if let source = source ?? activeTab?.lease {
            let remote = source.url.isFileURL ? nil : serverReview
            if !source.url.isFileURL {
                guard let remote, remote.tab.lease === source, remote.hasSession,
                      remote.imageReadProblem(for: photos) == nil,
                      photos.allSatisfy({ remote.tab.byID[$0.id] == $0 }) else {
                    notice = "Check the connected folder and selection before exporting."
                    return
                }
            }
            let draft = ExportDraft(source: source, captures: photos,
                                    embedSavedXMP: (remote?.policy ?? preferences.metadataWriteMode).embedsDevelopedImage,
                                    server: remote)
            if remote == nil { draft.ingestHistory = operations?.historyReader }
            draft.metadataReadOrder = preferences.metadataReadOrder
            draft.reviewWindow = mode.window
            draft.destinations = .load(from: saved)
            if let destinationID, !draft.destinations.items.contains(where: { $0.id == destinationID }) { return }
            draft.destinations.selection = destinationID ?? slot.flatMap { draft.destinations.id(at: $0) }
            draft.updateScope()
            exports.draft = draft
        }
        if exports.draft != nil { presentExportWindow?() }
    }

    func beginExportRead(_ inputs: PhotoFileSelection) -> @MainActor () -> Void {
        acceptFileCommand(inputs)
        return { [weak self] in self?.finishFileCommand(inputs) }
    }

    func checkExportTransferConflict() throws {
        guard transferTask != nil, let job = currentJob, let reservation = exports.reservation else { return }
        // Ingest releases each verified destination group for review.
        let waiting = transferReservations?[job.id]?.captureIDs ?? []
        for item in job.items {
            let released = job.isIngest && !waiting.contains(CopyDestinations.captureID(for: item.destination))
            if reservation.conflicts(with: item.source) || reservation.conflicts(with: item.destination, released: released) {
                throw HandoffAdmissionError(reason: "Wait for \(job.summary.workflow.rawValue) to finish using this source or destination.")
            }
        }
    }

    func startExport(
        _ draft: ExportDraft, excluding excluded: Set<String> = [],
        runPlugin: @escaping ExportWorkflow.PluginLauncher = ExportPluginRunner.launch
    ) {
        guard exports.draft === draft, exports.canPerformJobAction else { return }
        guard canStartExport else {
            draft.error = "Finish the current operation before starting the export."
            return
        }
        exports.start(draft, excluding: excluded, runPlugin: runPlugin, beginRead: beginExportRead,
                      prepareMetadata: { [weak self] inputs, filesOnly, embed in
            guard let self else { throw CancellationError() }
            if draft.remote != nil {
                try checkExportTransferConflict()
                return
            }
            exports.waitingForMetadata = needsDeliveryMetadataWait(for: inputs.captures)
            defer { exports.waitingForMetadata = false }
            try await awaitEarlierMetadata(for: inputs)
            try checkExportTransferConflict()
            for capture in inputs.captures {
                var required = filesOnly
                if required?.sidecarToEmbed(for: capture, requested: embed) != nil { required?.insert(.xmp) }
                if let block = executionHandoffBlock(for: capture, filesOnly: required) {
                    throw HandoffAdmissionError(reason: block)
                }
            }
        }, onAccepted: { [weak self] record in
            guard let self else { return }
            recordJobLog(jobID: record.commandID, workflow: .export, step: "Start",
                         message: "Prepared \(record.manifest.captures.count) photos for \(record.exporterName).",
                         affectedPath: record.manifest.destination)
        }, onOutcome: { [weak self] record in
            self?.finishExportJob(record)
        }, onStatus: { [weak self] status in
            self?.presentJobOutcome(status)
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
            let name = capture.displayFilename
            let severity: JobLogSeverity = issue.status == .failed ? .error : .warning
            recordJobLog(jobID: record.commandID, workflow: .export, severity: severity, step: "Photo delivery",
                         message: issue.message ?? "The exporter reported a failure for \(name ?? "a photo").",
                         affectedPath: record.manifest.destination)
        }
    }

    var canStartExport: Bool {
        !isQuitting && exports.canPerformJobAction && exportPrerequisitesMet
    }

    /// An admitted Move and Open must still validate its inputs while quit waits for it.
    var exportPrerequisitesMet: Bool {
        !hasReviewModal && (dialog == nil || dialog?.acceptedInputs != nil)
            && allowsExportAlongsideTransfer && captureOneCatalogStatus == nil
            && (transferWorkflow.commitTask == nil || dialog?.acceptedInputs != nil)
    }

}
