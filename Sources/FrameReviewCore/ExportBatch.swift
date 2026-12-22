import Foundation

public struct ExportGroup: Sendable {
    public let destination: String
    public let options: [String: ExportOptionValue]
    /// Includes naming inputs, even when a field was blank or was not disclosed.
    public var fieldsRead = Set<ExportMetadataField>()
    public var captures: [PhotoCapture] = []
    public var stems: [String: String] = [:]
    public var metadata: [String: [String: [String]]] = [:]
    public var context: [String: String] = [:]
    public init(destination: String, options: [String: ExportOptionValue], fieldsRead: Set<ExportMetadataField>,
                context: [String: String]) {
        self.destination = destination
        self.options = options
        self.fieldsRead = fieldsRead
        self.context = context
    }

    public var filenameStem: ExportJobStager.FilenameStem? {
        guard !stems.isEmpty else { return nil }
        return { [stems] capture, _ in
            guard let stem = stems[capture.id] else { throw TransferNamingError.invalidName }
            return stem
        }
    }
}

/// The command owns all groups. Each plugin invocation has a separate receipt
/// because a prior destination can succeed even if the next one refuses the job.
public struct ExportBatch: Sendable {
    public typealias Launcher = @Sendable (InstalledExportPlugin, URL, URL, @Sendable () throws -> Void) async throws -> Void
    public enum Event: Sendable {
        case sending(ExportJobRecord)
        case finished(ExportJobRecord)
    }

    public struct Result: Sendable {
        public let id: UUID
        public fileprivate(set) var records: [ExportJobRecord] = []
        public fileprivate(set) var problem: String?
        public fileprivate(set) var stopped = false
        public var isSuccessful: Bool {
            !stopped && problem == nil && !records.isEmpty && records.allSatisfy(\.hasConfirmedDelivery)
        }
    }

    private let id: UUID
    private let groups: [ExportGroup]
    private let plugin: InstalledExportPlugin
    private let name: String
    private let folder: IngestDirectorySnapshot?
    private let embedSavedJPEG: Bool
    private let fields: Set<ExportMetadataField>
    private let fileTypes: Set<ExportFileType>
    private let expectsShareURL: Bool

    public init(id: UUID, groups: [ExportGroup], plugin: InstalledExportPlugin, name: String,
                destination: IngestDirectorySnapshot?, embedSavedJPEG: Bool, fields: Set<ExportMetadataField>,
                fileTypes: Set<ExportFileType>, expectsShareURL: Bool) {
        self.id = id
        self.groups = groups
        self.plugin = plugin
        self.name = name
        folder = destination
        self.embedSavedJPEG = embedSavedJPEG
        self.fields = fields
        self.fileTypes = fileTypes
        self.expectsShareURL = expectsShareURL
    }

    @concurrent public func run(
        store: ExportJobStore, launch: @escaping Launcher = ExportPluginRunner.launch,
        stopped: @Sendable () async -> Bool = { false },
        progress: @escaping @Sendable (Int) -> Void = { _ in },
        observe: @Sendable (Event) async -> Void = { _ in }
    ) async -> Result {
        var result = Result(id: id)
        let batchID = groups.count > 1 ? id : nil
        var prepared: [(StagedExportJob, IngestDirectorySnapshot?)] = []
        // Registration hands ownership to the durable store. A missing result
        // after launch never authorizes removing those staged files or retrying.
        defer { for (stage, _) in prepared.dropFirst(result.records.count) { stage.discardBeforeLaunch() } }
        do {
            try await ExportPluginRunner.verifyInstallation(plugin)
            let privateDirectory = store.jobsRoot.deletingLastPathComponent().resolvingSymlinksInPath()
            var count = 0
            for group in groups {
                try Task.checkCancellation()
                if await stopped() { throw CancellationError() }
                let output: IngestDirectorySnapshot?
                if let folder {
                    output = try await ExportSubfolder.prepare(group.destination, in: folder, excluding: privateDirectory)
                } else { output = nil }
                let disclosure = ExportDisclosure(enabled: fields, context: group.context, photos: group.metadata)
                let stage = try await ExportJobStager.prepare(
                    captures: group.captures, descriptor: plugin.descriptor, destination: group.destination,
                    options: group.options, jobID: batchID == nil ? id : UUID(), jobsRoot: store.jobsRoot,
                    embedSavedJPEG: embedSavedJPEG, filenameStem: group.filenameStem, disclosure: disclosure,
                    batchID: batchID, fileTypes: fileTypes, fieldsRead: group.fieldsRead
                ) { [count] completed, _ in progress(count + completed) }
                count += group.captures.count
                prepared.append((stage, output))
            }
            for (stage, output) in prepared {
                try Task.checkCancellation()
                if await stopped() { throw CancellationError() }
                let record = try await store.register(stage.manifest, exporterName: name,
                                                      expectedStagingIdentity: stage.directoryIdentity,
                                                      preparedCopies: stage.preparedCopies, batchID: batchID,
                                                      expectsShareURL: expectsShareURL)
                result.records.append(record)
                // The observer can suspend while Stop is requested. Check again at launch.
                if !Task.isCancelled, !(await stopped()) { await observe(.sending(record)) }
                let outcome: ExportJobRecord
                if await stopped() || Task.isCancelled {
                    outcome = try await store.finishBeforeLaunch(record.id, message: "Stopped before the exporter started.")
                } else {
                    outcome = try await send(stage, output: output, store: store, launch: launch)
                }
                result.records[result.records.count - 1] = outcome
                await observe(.finished(outcome))
                if outcome.groupOutcome == .failed { break }
                if await stopped() || Task.isCancelled || outcome.stoppedBeforeLaunch
                    || outcome.cooperativeStopRequested == true || outcome.interruptedOnQuit == true {
                    result.stopped = true
                    break
                }
                if !outcome.allCapturesAccepted { break }
            }
        } catch is CancellationError {
            result.stopped = true
        } catch {
            result.problem = error.localizedDescription
        }
        return result
    }

    private func send(_ stage: StagedExportJob, output: IngestDirectorySnapshot?,
                      store: ExportJobStore, launch: Launcher) async throws -> ExportJobRecord {
        let id = stage.manifest.jobID
        let directory = store.jobDirectory(id)
        let issue: String?
        do {
            try await launch(plugin, directory.appending(path: "manifest.json"),
                             directory.appending(path: "result.json")) {
                try stage.revalidate()
                if let output, IngestDirectorySnapshot(output.url) != output {
                    throw ExportProtocolError.invalidManifest("The destination changed. Choose it again before exporting.")
                }
            }
            issue = nil
        } catch let error as ExportPluginRunner.BeforeLaunch {
            return try await store.finishBeforeLaunch(id, message: error.localizedDescription, refused: true)
        } catch {
            issue = error.localizedDescription
        }
        return try await store.reconcile(id, runnerReturned: true, runnerIssue: issue)
    }
}
