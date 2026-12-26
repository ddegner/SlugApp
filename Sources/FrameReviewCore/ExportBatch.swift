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

    /// Only the local command needs the order and identity of every handoff.
    /// A plugin receives its own manifest, never another destination's details.
    public struct Target: Codable, Sendable {
        public let id: UUID
        public let destination: String
    }

    public struct Result: Sendable {
        public let id: UUID
        public let targets: [Target]
        /// Registered receipts are a prefix of the plan. Later targets are unsent.
        public internal(set) var records: [ExportJobRecord] = []
        public internal(set) var problem: String?
        public internal(set) var stopped = false
        public var isSuccessful: Bool {
            !stopped && problem == nil && !targets.isEmpty && records.count == targets.count
                && records.allSatisfy(\.hasConfirmedDelivery)
        }

        /// A stop can arrive just as the last handoff returns. The command
        /// still stops even when its signal to the exporter failed.
        public mutating func recordStop(signalFailure: String?) {
            stopped = true
            problem = problem ?? signalFailure
        }

        /// A returned exporter with an incomplete receipt is a known failure.
        /// Only an unfinished invocation or a gap between successful groups
        /// leaves the command without a conclusion.
        public var isInterrupted: Bool {
            guard !stopped, problem == nil, let last = records.last, !last.stoppedBeforeLaunch else { return false }
            return !last.runnerReturned || (last.allCapturesAccepted && records.count < targets.count)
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
        let batchID = groups.count > 1 ? id : nil
        let targets = groups.map { Target(id: batchID == nil ? id : UUID(), destination: $0.destination) }
        var result = Result(id: id, targets: targets)
        var prepared: [(StagedExportJob, IngestDirectorySnapshot?)] = []
        // Registration hands ownership to the durable store. A missing result
        // after launch never authorizes removing those staged files or retrying.
        defer { for (stage, _) in prepared.dropFirst(result.records.count) { stage.discardBeforeLaunch() } }
        do {
            try await ExportPluginRunner.verifyInstallation(plugin)
            let privateDirectory = store.jobsRoot.deletingLastPathComponent().resolvingSymlinksInPath()
            var count = 0
            for (group, target) in zip(groups, targets) {
                try Task.checkCancellation()
                if await stopped() { throw CancellationError() }
                let output: IngestDirectorySnapshot?
                if let folder {
                    output = try await ExportSubfolder.prepare(group.destination, in: folder, excluding: privateDirectory)
                } else { output = nil }
                let disclosure = ExportDisclosure(enabled: fields, context: group.context, photos: group.metadata)
                let stage = try await ExportJobStager.prepare(
                    captures: group.captures, descriptor: plugin.descriptor, destination: group.destination,
                    options: group.options, jobID: target.id, jobsRoot: store.jobsRoot,
                    embedSavedJPEG: embedSavedJPEG, filenameStem: group.filenameStem, disclosure: disclosure,
                    batchID: batchID, fileTypes: fileTypes, fieldsRead: group.fieldsRead
                ) { [count] completed, _ in progress(count + completed) }
                count += group.captures.count
                prepared.append((stage, output))
            }
            // Only this exporter publishes the manifest's exact leaves into one flat folder.
            if plugin.id == "org.framereview.local-folder", plugin.descriptor.protocolVersion == 2,
               plugin.descriptor.effectiveDestinationKind == .folder {
                for (url, stages) in Dictionary(grouping: prepared, by: { $0.1?.url }) {
                    guard let url else { throw ExportProtocolError.invalidManifest("Choose a destination folder.") }
                    try ExportSubfolder.checkPhotoNames(stages.flatMap { $0.0.manifest.captures }, in: url)
                }
            }
            for (stage, output) in prepared {
                try Task.checkCancellation()
                if await stopped() { throw CancellationError() }
                let record = try await store.register(stage.manifest, exporterName: name,
                                                      expectedStagingIdentity: stage.directoryIdentity,
                                                      preparedCopies: stage.preparedCopies, batchID: batchID,
                                                      expectsShareURL: expectsShareURL,
                                                      openBatch: targets)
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
