import CryptoKit
import Darwin
import Foundation
import FrameReviewMetadata

public struct StagedExportJob: Sendable {
    public let manifest: ExportJobManifest
    public let retryProof: ExportStagingRetryProof
    public let preparedCopies: ExportPreparedCopiesOwnership
    public var directoryIdentity: String { job.identity }

    private let root: ExportStageDirectory
    private let job: ExportStageDirectory
    private let files: ExportStageDirectory

    fileprivate init(
        manifest: ExportJobManifest, root: ExportStageDirectory, job: ExportStageDirectory,
        files: ExportStageDirectory, captures: [ExportStageCaptureProof], manifestProof: ExportStageManifestProof
    ) {
        self.manifest = manifest
        self.root = root
        self.job = job
        self.files = files
        preparedCopies = ExportPreparedCopiesOwnership(
            filesDirectory: files.identity,
            captureDirectories: Dictionary(uniqueKeysWithValues: captures.map { ($0.directory, $0.identity) })
        )
        retryProof = ExportStagingRetryProof(
            jobID: manifest.jobID, rootIdentity: root.identity, jobIdentity: job.identity,
            filesIdentity: files.identity, captures: captures, manifestProof: manifestProof
        )
    }

    /// Check the approved staging tree again immediately before handing it to the extension.
    /// This performs filesystem I/O and should run off the main actor.
    public func revalidate() throws {
        try retryProof.revalidate(root: root, job: job, files: files)
    }

    /// Remove this job's staging only while the caller can rule out a launch.
    public func discardBeforeLaunch() {
        guard root.isCurrent() else { return }
        job.removeIfOwned(in: root)
    }

    fileprivate static func verifyDirectories(
        root: ExportStageDirectory, job: ExportStageDirectory, files: ExportStageDirectory
    ) throws {
        guard root.isCurrent(), job.isLinked(in: root), files.isLinked(in: job) else {
            throw ExportJobStagingError.invalidStagingFolder
        }
    }

    fileprivate static func verifyCaptures(_ captures: [ExportStageCaptureProof], in files: ExportStageDirectory) throws {
        for capture in captures {
            try Task.checkCancellation()
            guard UUID(uuidString: capture.directory)?.uuidString == capture.directory,
                  let folder = try? files.openChild(capture.directory), folder.identity == capture.identity else {
                throw ExportJobStagingError.invalidStagingFolder
            }
            for member in capture.members {
                guard folder.containsUnchanged(member) else {
                    throw ExportJobStagingError.couldNotVerify(member.name)
                }
            }
            guard folder.isLinked(in: files) else { throw ExportJobStagingError.invalidStagingFolder }
        }
    }
}

public struct ExportPreparedCopiesOwnership: Codable, Sendable {
    public let filesDirectory: String
    public let captureDirectories: [String: String]
}

/// The identity and revisions of the private staging approved for one export job.
public struct ExportStagingRetryProof: Codable, Sendable {
    private let jobID: UUID
    private let rootIdentity: String
    private let jobIdentity: String
    private let filesIdentity: String
    private let captures: [ExportStageCaptureProof]
    private let manifestProof: ExportStageManifestProof

    fileprivate init(
        jobID: UUID, rootIdentity: String, jobIdentity: String, filesIdentity: String,
        captures: [ExportStageCaptureProof], manifestProof: ExportStageManifestProof
    ) {
        self.jobID = jobID
        self.rootIdentity = rootIdentity
        self.jobIdentity = jobIdentity
        self.filesIdentity = filesIdentity
        self.captures = captures
        self.manifestProof = manifestProof
    }

    /// Reopen and check the originally prepared staging before retrying. No paths are created.
    public func revalidate(jobsRoot: URL, jobID: UUID) throws {
        try Task.checkCancellation()
        guard self.jobID == jobID,
              let root = try? ExportStageDirectory.openExistingRoot(jobsRoot), root.identity == rootIdentity,
              let job = try? root.openChild(jobID.uuidString), job.identity == jobIdentity,
              let files = try? job.openChild("files"), files.identity == filesIdentity else {
            throw ExportJobStagingError.invalidStagingFolder
        }
        try revalidate(root: root, job: job, files: files)
    }

    fileprivate func revalidate(root: ExportStageDirectory, job: ExportStageDirectory, files: ExportStageDirectory) throws {
        try Task.checkCancellation()
        try StagedExportJob.verifyDirectories(root: root, job: job, files: files)
        try StagedExportJob.verifyCaptures(captures, in: files)
        try job.verifyManifest(manifestProof)
        try StagedExportJob.verifyDirectories(root: root, job: job, files: files)
        try Task.checkCancellation()
    }
}

public enum ExportJobStager {
    public typealias FilenameStem = @Sendable (PhotoCapture, Int) throws -> String

    /// The caller retains the reviewed source-folder grants until staging finishes.
    /// Progress reports the number of verified captures, with intermediate updates coalesced.
    public static func prepare(
        captures: [PhotoCapture], descriptor: ExportPluginDescriptor, destination: String,
        options: [String: ExportOptionValue], jobID: UUID, jobsRoot: URL, embedSavedJPEG: Bool = false,
        filenameStem: FilenameStem? = nil, disclosure: ExportDisclosure = .init(), batchID: UUID? = nil,
        fileTypes: Set<ExportFileType>? = nil,
        progress: @escaping @Sendable (Int, Int) -> Void = { _, _ in }
    ) async throws -> StagedExportJob {
        let worker = Task.detached(priority: .utility) {
            try await prepareOnWorker(captures: captures, descriptor: descriptor, destination: destination,
                                      options: options, jobID: jobID, jobsRoot: jobsRoot, embedSavedJPEG: embedSavedJPEG,
                                      filenameStem: filenameStem, disclosure: disclosure, batchID: batchID,
                                      fileTypes: fileTypes, progress: progress)
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private static func prepareOnWorker(
        captures: [PhotoCapture], descriptor: ExportPluginDescriptor, destination: String,
        options: [String: ExportOptionValue], jobID: UUID, jobsRoot: URL, embedSavedJPEG: Bool,
        filenameStem: FilenameStem?, disclosure: ExportDisclosure, batchID: UUID?, fileTypes: Set<ExportFileType>?,
        progress: @Sendable (Int, Int) -> Void
    ) async throws -> StagedExportJob {
        try Task.checkCancellation()
        try descriptor.validate()
        try disclosure.validate(descriptor)
        guard (1...ExportProtocol.maximumCaptureCount).contains(captures.count),
              Set(captures.map(\.id)).count == captures.count else {
            throw ExportProtocolError.invalidManifest("Choose a valid set of photos to export.")
        }
        let selected = fileTypes ?? descriptor.defaultTypes
        try descriptor.validateSelection(selected)
        var renamedFiles: Set<String> = []
        let plans = try captures.enumerated().map { index, capture in
            try Task.checkCancellation()
            guard !capture.hasAmbiguousCompanions else {
                throw ExportJobStagingError.changedCapture(capture.filename)
            }
            let members = capture.files.filter { selected.contains(ExportFileType($0)) }
            guard !members.isEmpty else {
                throw ExportJobStagingError.unsupportedCapture(capture.filename)
            }
            let sidecar = embedSavedJPEG && selected.contains(.jpeg) && !selected.contains(.xmp) ? capture.sidecar : nil
            let stem = try filenameStem?(capture, index)
            let names = try members.map { file in
                guard let stem else { return file.url.lastPathComponent }
                let name = stem + "." + file.url.pathExtension
                guard !stem.isEmpty, renamedFiles.insert(name.folding(options: .caseInsensitive, locale: nil)).inserted else {
                    throw ExportProtocolError.invalidManifest("Choose a unique filename pattern. Try adding {sequence}.")
                }
                return name
            }
            return CapturePlan(id: UUID(), members: members, names: names, sidecarToEmbed: sidecar,
                               metadata: disclosure.photos[capture.id])
        }
        func makeManifest(for captures: [ExportPreparedCapture]) throws -> ExportJobManifest {
            let manifest = ExportJobManifest(protocolVersion: descriptor.protocolVersion, jobID: jobID,
                                             extensionIdentifier: descriptor.identifier, destination: destination,
                                             options: options, captures: captures,
                                             context: disclosure.context.isEmpty ? nil : disclosure.context,
                                             batchID: descriptor.protocolVersion == 2 ? batchID : nil)
            try manifest.validate(against: descriptor)
            return manifest
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        func encode(_ manifest: ExportJobManifest) throws -> Data {
            let data = try encoder.encode(manifest)
            guard data.count <= ExportProtocol.maximumEncodedBytes else {
                throw ExportProtocolError.invalidManifest("This export has too many files for one job.")
            }
            return data
        }
        let originalManifest = try makeManifest(for: plans.map { $0.prepared() })
        let originalManifestData = try encode(originalManifest)
        try recheck(captures)

        let root = try ExportStageDirectory.openRoot(jobsRoot)
        let job = try root.create(jobID.uuidString)
        var published = false
        defer { if !published { job.removeIfOwned(in: root) } }
        let files = try job.create("files")
        var stagedCaptures = [ExportStageCaptureProof?](repeating: nil, count: plans.count)
        var changedCaptures: [Int: ExportPreparedCapture] = [:]
        progress(0, plans.count)
        try await withThrowingTaskGroup(of: IndexedStage.self) { group in
            func submit(_ index: Int) {
                let plan = plans[index]
                group.addTask { try stage(plan, index: index, in: files) }
            }
            let concurrency = min(4, plans.count)
            var next = concurrency
            for index in 0..<concurrency { submit(index) }
            var lastProgress = ContinuousClock.now
            var complete = 0
            while let staged = try await group.next() {
                stagedCaptures[staged.index] = staged.proof
                changedCaptures[staged.index] = staged.updatedCapture
                if next < plans.count {
                    submit(next)
                    next += 1
                }
                complete += 1
                let now = ContinuousClock.now
                if complete == 1 || complete == plans.count || lastProgress.duration(to: now) >= .milliseconds(150) {
                    lastProgress = now
                    progress(complete, plans.count)
                }
            }
        }

        let orderedProofs = stagedCaptures.compactMap { $0 }
        guard orderedProofs.count == plans.count else { throw ExportJobStagingError.invalidStagingFolder }
        try recheck(captures)
        try StagedExportJob.verifyDirectories(root: root, job: job, files: files)
        try StagedExportJob.verifyCaptures(orderedProofs, in: files)
        try files.synchronize()
        let manifest = try changedCaptures.isEmpty ? originalManifest : makeManifest(
            for: originalManifest.captures.enumerated().map { changedCaptures[$0.offset] ?? $0.element }
        )
        let manifestData = try changedCaptures.isEmpty ? originalManifestData : encode(manifest)
        let manifestProof = try job.writeManifest(manifestData)
        try root.synchronize()
        try Task.checkCancellation()
        try StagedExportJob.verifyDirectories(root: root, job: job, files: files)
        published = true
        return StagedExportJob(manifest: manifest, root: root, job: job, files: files,
                               captures: orderedProofs, manifestProof: manifestProof)
    }

    private struct IndexedStage: Sendable {
        let index: Int
        let proof: ExportStageCaptureProof
        let updatedCapture: ExportPreparedCapture?
    }

    private static func stage(_ plan: CapturePlan, index: Int, in files: ExportStageDirectory) throws -> IndexedStage {
        try Task.checkCancellation()
        let directory = plan.id.uuidString
        let folder = try files.create(directory)
        let members = try zip(plan.members, plan.names).map {
            try copy($0, named: $1, to: folder, savedSidecar: plan.sidecarToEmbed)
        }
        try folder.synchronize()
        let proof = ExportStageCaptureProof(directory: directory, identity: folder.identity, members: members.map(\.proof))
        let updatedCapture = zip(members, plan.members).contains { $0.byteCount != $1.bytes }
            ? plan.prepared(byteCounts: members.map(\.byteCount)) : nil
        return IndexedStage(index: index, proof: proof, updatedCapture: updatedCapture)
    }

    private struct CapturePlan: Sendable {
        let id: UUID
        let members: [PhotoFile]
        let names: [String]
        let sidecarToEmbed: URL?
        let metadata: [String: [String]]?

        func prepared(byteCounts: [Int64]? = nil) -> ExportPreparedCapture {
            ExportPreparedCapture(id: id, files: members.enumerated().map { index, member in
                ExportPreparedFile(path: "files/\(id.uuidString)/\(names[index])",
                                   kind: ExportFileKind(member.kind), byteCount: byteCounts?[index] ?? member.bytes)
            }, metadata: metadata)
        }
    }

    private static func recheck(_ captures: [PhotoCapture]) throws {
        if let changed = try PhotoLibrary.firstChangedReviewedCapture(captures) {
            throw ExportJobStagingError.changedCapture(changed.filename)
        }
    }

    private static func copy(
        _ source: PhotoFile, named leaf: String, to folder: ExportStageDirectory, savedSidecar: URL?
    ) throws -> (proof: ExportStageMemberProof, byteCount: Int64) {
        let sourceFD = open(source.url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard sourceFD >= 0 else { throw ExportJobStagingError.changedCapture(source.url.lastPathComponent) }
        defer { close(sourceFD) }
        func sourceIsCurrent() -> Bool {
            var state = stat()
            return fstat(sourceFD, &state) == 0 && state.st_mode & S_IFMT == S_IFREG
                && PhotoFile(url: source.url, kind: source.kind, fileState: state).revision == source.revision
        }
        guard sourceIsCurrent() else { throw ExportJobStagingError.changedCapture(leaf) }
        let destination = try folder.createFile(leaf)
        defer { close(destination) }
        let reader = FileHandle(fileDescriptor: sourceFD, closeOnDealloc: false)
        let writer = FileHandle(fileDescriptor: destination, closeOnDealloc: false)
        var expected = SHA256()
        var byteCount: Int64 = 0
        let rendered: Data?
        do {
            rendered = if let savedSidecar, MetadataEmbeddingFormat(image: source) == .jpeg {
                try XMPStore.renderSavedJPEGMetadata(from: savedSidecar, in: source)
            } else {
                nil
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ExportJobStagingError.jpegMetadata(leaf, error.localizedDescription)
        }
        if let bytes = rendered {
            byteCount = Int64(bytes.count)
            expected.update(data: bytes)
            try writer.write(contentsOf: bytes)
        } else {
            while let bytes = try reader.read(upToCount: 1024 * 1024), !bytes.isEmpty {
                try Task.checkCancellation()
                byteCount += Int64(bytes.count)
                guard byteCount <= source.bytes else { throw ExportJobStagingError.changedCapture(leaf) }
                expected.update(data: bytes)
                try writer.write(contentsOf: bytes)
            }
        }
        guard rendered != nil || byteCount == source.bytes, sourceIsCurrent(), source.isCurrent() else {
            throw ExportJobStagingError.changedCapture(leaf)
        }
        try writer.synchronize()
        try writer.seek(toOffset: 0)
        var actual = SHA256()
        var verifiedBytes: Int64 = 0
        while let bytes = try writer.read(upToCount: 1024 * 1024), !bytes.isEmpty {
            try Task.checkCancellation()
            verifiedBytes += Int64(bytes.count)
            guard verifiedBytes <= byteCount else { throw ExportJobStagingError.couldNotVerify(leaf) }
            actual.update(data: bytes)
        }
        var state = stat()
        guard verifiedBytes == byteCount, expected.finalize() == actual.finalize(),
              fstat(destination, &state) == 0, state.st_size == byteCount else {
            throw ExportJobStagingError.couldNotVerify(leaf)
        }
        let url = folder.url.appendingPathComponent(leaf, isDirectory: false)
        let revision = PhotoFile(url: url, kind: source.kind, fileState: state).revision
        let verified = ExportStageMemberProof(name: leaf, kind: source.kind, revision: revision)
        guard folder.containsUnchanged(verified) else { throw ExportJobStagingError.couldNotVerify(leaf) }
        return (verified, byteCount)
    }
}

public enum ExportJobStagingError: LocalizedError, Equatable, Sendable {
    case changedCapture(String)
    case unsupportedCapture(String)
    case invalidStagingFolder
    case couldNotVerify(String)
    case jpegMetadata(String, String)

    public var errorDescription: String? {
        switch self {
        case .changedCapture(let name): "\(name) changed while preparing the export. Review the selection and try again."
        case .unsupportedCapture(let name): "No file matches the destination’s file selection for \(name)."
        case .invalidStagingFolder: "\(AppMetadata.displayName) could not open the private export folder."
        case .couldNotVerify(let name): "\(AppMetadata.displayName) could not verify its export copy of \(name)."
        case .jpegMetadata(let name, let reason): "Couldn’t embed saved XMP in \(name). \(reason)"
        }
    }
}

private struct ExportStageCaptureProof: Codable, Sendable {
    let directory: String
    let identity: String
    let members: [ExportStageMemberProof]
}

private struct ExportStageMemberProof: Codable, Sendable {
    let name: String
    let kind: PhotoFile.Kind
    let revision: String
}

private struct ExportStageManifestProof: Codable, Sendable {
    let device: Int32
    let inode: UInt64
    let byteCount: Int
    let digest: Data
}

private final class ExportStageDirectory: Sendable {
    let url: URL
    private let descriptor: Int32
    private let state: stat

    var identity: String {
        "\(state.st_dev):\(state.st_ino):\(state.st_birthtimespec.tv_sec):\(state.st_birthtimespec.tv_nsec)"
    }

    private init(url: URL, descriptor: Int32) throws {
        var state = stat()
        guard descriptor >= 0 else { throw Self.ioError() }
        guard fstat(descriptor, &state) == 0, state.st_mode & S_IFMT == S_IFDIR else {
            close(descriptor)
            throw ExportJobStagingError.invalidStagingFolder
        }
        self.url = url
        self.descriptor = descriptor
        self.state = state
    }

    deinit { close(descriptor) }

    static func openRoot(_ url: URL) throws -> ExportStageDirectory {
        guard url.isFileURL else { throw ExportJobStagingError.invalidStagingFolder }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return try openExistingRoot(url)
    }

    static func openExistingRoot(_ url: URL) throws -> ExportStageDirectory {
        guard url.isFileURL else { throw ExportJobStagingError.invalidStagingFolder }
        let directory = try Self(url: url, descriptor: open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
        guard directory.isCurrent() else { throw ExportJobStagingError.invalidStagingFolder }
        return directory
    }

    func create(_ name: String) throws -> ExportStageDirectory {
        guard mkdirat(descriptor, name, 0o700) == 0 else { throw Self.ioError() }
        var created = stat()
        guard fstatat(descriptor, name, &created, AT_SYMLINK_NOFOLLOW) == 0,
              created.st_mode & S_IFMT == S_IFDIR else { throw ExportJobStagingError.invalidStagingFolder }
        do {
            let child = try openChild(name)
            guard Self.matches(created, child.state), child.isLinked(in: self),
                  fchmod(child.descriptor, 0o700) == 0 else {
                throw ExportJobStagingError.invalidStagingFolder
            }
            return child
        } catch {
            var linked = stat()
            if fstatat(descriptor, name, &linked, AT_SYMLINK_NOFOLLOW) == 0, Self.matches(linked, created) {
                unlinkat(descriptor, name, AT_REMOVEDIR)
            }
            throw error
        }
    }

    func openChild(_ name: String) throws -> ExportStageDirectory {
        let url = url.appendingPathComponent(name, isDirectory: true)
        return try Self(url: url, descriptor: openat(descriptor, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
    }

    func createFile(_ name: String) throws -> Int32 {
        let file = openat(descriptor, name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw Self.ioError() }
        return file
    }

    func synchronize() throws {
        if let code = syncDirectoryDescriptor(descriptor) { throw Self.ioError(code) }
    }

    func isCurrent() -> Bool {
        var current = stat()
        return lstat(url.path, &current) == 0 && Self.matches(current, state)
    }

    func isLinked(in parent: ExportStageDirectory) -> Bool {
        var linked = stat()
        return fstatat(parent.descriptor, url.lastPathComponent, &linked, AT_SYMLINK_NOFOLLOW) == 0 && Self.matches(linked, state)
    }

    func containsUnchanged(_ file: ExportStageMemberProof) -> Bool {
        var current = stat()
        let name = file.name
        let bytes = name.utf8
        guard (1...255).contains(bytes.count), bytes.allSatisfy({ $0 != 0 && $0 != 47 && $0 != 58 }),
              name != ".", name != "..",
              fstatat(descriptor, name, &current, AT_SYMLINK_NOFOLLOW) == 0, current.st_mode & S_IFMT == S_IFREG else {
            return false
        }
        let member = url.appendingPathComponent(name, isDirectory: false)
        return PhotoFile(url: member, kind: file.kind, fileState: current).revision == file.revision
    }

    /// Walk only the opened attempt directory, including when a destination name is concurrently replaced.
    func removeIfOwned(in parent: ExportStageDirectory) {
        guard isLinked(in: parent) else { return }
        let listing = openat(descriptor, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard listing >= 0 else { return }
        guard let entries = fdopendir(listing) else {
            close(listing)
            return
        }
        var names: [String] = []
        while let entry = readdir(entries) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) { name in
                name.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) {
                    String(validatingCString: $0)
                }
            }
            guard let name, name != ".", name != ".." else { continue }
            names.append(name)
        }
        closedir(entries)
        for name in names {
            if let child = try? openChild(name) {
                child.removeIfOwned(in: self)
            } else {
                unlinkat(descriptor, name, 0)
            }
        }
        if isLinked(in: parent) {
            unlinkat(parent.descriptor, url.lastPathComponent, AT_REMOVEDIR)
        }
    }

    private static func matches(_ candidate: stat, _ state: stat) -> Bool {
        candidate.st_mode & S_IFMT == S_IFDIR && candidate.st_dev == state.st_dev && candidate.st_ino == state.st_ino
            && candidate.st_birthtimespec.tv_sec == state.st_birthtimespec.tv_sec
            && candidate.st_birthtimespec.tv_nsec == state.st_birthtimespec.tv_nsec
    }

    func writeManifest(_ data: Data) throws -> ExportStageManifestProof {
        let temporary = ".manifest-\(UUID().uuidString).partial"
        let manifest = "manifest.json"
        let file = try createFile(temporary)
        defer { close(file) }
        let writer = FileHandle(fileDescriptor: file, closeOnDealloc: false)
        try writer.write(contentsOf: data)
        try writer.synchronize()
        try Task.checkCancellation()
        guard renameatx_np(descriptor, temporary, descriptor, manifest, UInt32(RENAME_EXCL)) == 0 else {
            throw Self.ioError()
        }
        try synchronize()
        var written = stat()
        guard fstat(file, &written) == 0 else { throw Self.ioError() }
        let proof = ExportStageManifestProof(device: written.st_dev, inode: written.st_ino, byteCount: data.count,
                                             digest: Data(SHA256.hash(data: data)))
        try verifyManifest(proof)
        return proof
    }

    func verifyManifest(_ proof: ExportStageManifestProof) throws {
        let manifest = "manifest.json"
        guard (1...ExportProtocol.maximumEncodedBytes).contains(proof.byteCount) else {
            throw ExportJobStagingError.couldNotVerify(manifest)
        }
        let committed = openat(descriptor, manifest, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard committed >= 0 else { throw ExportJobStagingError.couldNotVerify(manifest) }
        defer { close(committed) }
        var visible = stat()
        guard fstat(committed, &visible) == 0, visible.st_mode & S_IFMT == S_IFREG,
              visible.st_dev == proof.device, visible.st_ino == proof.inode,
              visible.st_size == proof.byteCount else { throw ExportJobStagingError.couldNotVerify(manifest) }
        let reader = FileHandle(fileDescriptor: committed, closeOnDealloc: false)
        var linked = stat()
        guard let bytes = try reader.read(upToCount: proof.byteCount + 1), bytes.count == proof.byteCount,
              Data(SHA256.hash(data: bytes)) == proof.digest,
              fstatat(descriptor, manifest, &linked, AT_SYMLINK_NOFOLLOW) == 0,
              linked.st_mode & S_IFMT == S_IFREG, linked.st_dev == visible.st_dev, linked.st_ino == visible.st_ino,
              linked.st_ctimespec.tv_sec == visible.st_ctimespec.tv_sec,
              linked.st_ctimespec.tv_nsec == visible.st_ctimespec.tv_nsec else {
            throw ExportJobStagingError.couldNotVerify(manifest)
        }
    }

    private static func ioError(_ code: Int32 = errno) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
}
