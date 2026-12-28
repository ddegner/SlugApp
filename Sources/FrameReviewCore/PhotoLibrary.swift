import Foundation
import FrameReviewMetadata
import ImageIO
import os

extension URL {
    public var captureFileExtension: String { MediaFileKind.companionExtension(lastPathComponent as NSString) }
}

public struct PhotoFile: Codable, Hashable, Sendable, CaptureMember {
    public typealias Kind = MediaFileKind
    public enum WriteRestriction: Sendable {
        case locked, appendOnly, readOnly
    }

    public private(set) var url: URL
    package var name: String { url.lastPathComponent }
    public let kind: Kind
    public var role: Kind.Role { kind.role }
    public let bytes: Int64
    public let modified: Date?
    public let revision: String
    private var inodeBirth: PhysicalFileIdentity? = nil
    private var remoteCreationDate: Date? = nil
    /// A hint from the folder scan, never a substitute for checking access at write time.
    public private(set) var writeRestriction: WriteRestriction? = nil

    private enum CodingKeys: String, CodingKey {
        case url, kind, bytes, modified, revision
    }

    public static func == (lhs: PhotoFile, rhs: PhotoFile) -> Bool {
        lhs.url == rhs.url && lhs.kind == rhs.kind && lhs.bytes == rhs.bytes
            && lhs.modified == rhs.modified && lhs.revision == rhs.revision
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(url)
        hasher.combine(kind)
        hasher.combine(bytes)
        hasher.combine(modified)
        hasher.combine(revision)
    }

    /// An inode and birth time remain stable through renames. Scope this value to the verified folder volume.
    public var physicalIdentity: String? { inodeBirth?.key }
    var inode: UInt64? { inodeBirth?.inode }

    func usingPath(_ path: URL) -> Self {
        var file = self
        file.url = path
        return file
    }

    public var created: Date? {
        inodeBirth.map {
            Date(timeIntervalSince1970: Double($0.birthSeconds) + Double($0.birthNanoseconds) * 1e-9)
        } ?? remoteCreationDate
    }

    init?(url: URL, kind: Kind) {
        var info = stat()
        let result = url.withUnsafeFileSystemRepresentation { path in
            path.map { lstat($0, &info) } ?? -1
        }
        guard result == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        self.init(url: url, kind: kind, fileState: info)
    }

    init(url: URL, kind: Kind, fileState info: stat) {
        self.url = url
        self.kind = kind
        bytes = info.st_size
        modified = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) * 1e-9)
        revision = "\(info.st_dev):\(info.st_ino):\(info.st_size):\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec):\(info.st_ctimespec.tv_sec):\(info.st_ctimespec.tv_nsec)"
        inodeBirth = PhysicalFileIdentity(info)
        if info.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE) != 0 {
            writeRestriction = .locked
        } else if info.st_flags & UInt32(UF_APPEND | SF_APPEND) != 0 {
            writeRestriction = .appendOnly
        } else if info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o222 == 0 {
            writeRestriction = .readOnly
        }
    }

    init(url: URL, kind: Kind, version: FileVersion, device: Int32) {
        var state = stat()
        state.st_dev = device
        state.st_ino = version.identity.inode
        state.st_birthtimespec = version.identity.created.raw
        state.st_size = version.byteCount
        state.st_mtimespec = version.modified.raw
        state.st_ctimespec = version.changed.raw
        self.init(url: url, kind: kind, fileState: state)
    }

    public func isCurrent() -> Bool {
        PhotoFile(url: url, kind: kind)?.revision == revision
    }

    // A move or an attribute update can advance ctime without editing the file.
    func matchesAfterMove(_ other: PhotoFile) -> Bool {
        self == other || (url == other.url && kind == other.kind && inodeBirth != nil && inodeBirth == other.inodeBirth
            && revision.hasPrefix(other.revisionWithoutChangeTime))
    }

    fileprivate var revisionWithoutChangeTime: String {
        revision.split(separator: ":").dropLast(2).joined(separator: ":") + ":"
    }
}

private struct PhysicalFileIdentity: Codable, Equatable, Sendable {
    let inode: UInt64
    let birthSeconds: Int
    let birthNanoseconds: Int

    init?(_ state: stat) {
        guard state.st_ino != 0, state.st_birthtimespec.tv_sec != 0 || state.st_birthtimespec.tv_nsec != 0 else { return nil }
        inode = state.st_ino
        birthSeconds = state.st_birthtimespec.tv_sec
        birthNanoseconds = state.st_birthtimespec.tv_nsec
    }

    var key: String { "\(inode):\(birthSeconds):\(birthNanoseconds)" }
}

/// Identifies this writer's verified staging inode while the exchange is being checked.
public struct StagedMetadataEmbedding: Sendable {
    let original: PhotoFile
    private let stagedRevisionPrefix: String

    init(original: PhotoFile, staged: stat) {
        self.original = original
        // APFS updates ctime during the swap. The full revision is known only after publication.
        stagedRevisionPrefix = PhotoFile(url: original.url, kind: original.kind, fileState: staged).revisionWithoutChangeTime
    }

    func matches(_ file: PhotoFile) -> Bool {
        file.url == original.url && file.kind == original.kind && file.revision.hasPrefix(stagedRevisionPrefix)
    }

    public func representsExchange(from source: PhotoFile, to published: PhotoFile) -> Bool {
        source == original && source.revision != published.revision && matches(published)
    }

    public func retainingOriginal(in capture: PhotoCapture, from previous: PhotoCapture) -> PhotoCapture? {
        guard previous.files.contains(original), let index = capture.files.firstIndex(where: matches) else { return nil }
        var files = capture.files
        files[index] = original
        return capture.withFiles(files)
    }
}

extension Array where Element: CaptureMember {
    /// Local export inputs and issued server members use the same file types.
    /// A primary-only choice narrows the images, leaving requested companions intact.
    func matching(_ types: Set<ExportFileType>, primaryOnly primary: String? = nil) -> [Element] {
        filter { member in
            if let primary, member.kind.isImage, member.name != primary { return false }
            return types.contains(ExportFileType(kind: .init(member.kind), extension: (member.name as NSString).pathExtension))
        }
    }
}

private extension Array where Element == PhotoFile {
    var primaryImage: PhotoFile? {
        first { $0.role == .raw } ?? first { $0.role == .developedImage }
    }
}

public struct PhotoCapture: Identifiable, Hashable, Sendable {
    public struct ImageIdentity: Equatable, Hashable, Sendable {
        public let id: String
        public let primary: PhotoFile
        public let raster: PhotoFile?
    }

    public typealias ImageSidecarReason = MetadataWritePolicy.SidecarReason

    public let id: String
    public private(set) var files: [PhotoFile]
    public let directory: URL
    public let storageStem: String
    public let hasAmbiguousCompanions: Bool
    /// Same-stem developed photos have distinct identities and never share an XMP.
    private(set) var isIndependentImage = false
    public private(set) var imageSidecarReason: ImageSidecarReason? = nil
    public var requiresImageSidecar: Bool { imageSidecarReason != nil }

    public var primary: PhotoFile { files.primaryImage! }
    public var raster: PhotoFile? { files.first { $0.role == .developedImage } }
    public var imageIdentity: ImageIdentity { ImageIdentity(id: id, primary: primary, raster: raster) }
    public var filename: String { primary.url.lastPathComponent }
    /// Split photographs keep their existing IDs when a companion arrives or leaves.
    public var usesFilenameID: Bool { hasAmbiguousCompanions || isIndependentImage }
    private static let fileIDPrefix = "ambiguous-file:"
    public static func fileID(_ url: URL) -> String {
        // A restore receipt can name the developed image's dedicated XMP.
        let dedicated = MediaFileKind.isDevelopedImageSidecar(url.lastPathComponent as NSString)
        return fileIDPrefix + (dedicated ? url.deletingPathExtension() : url).path
    }
    public static func filenamePath(for id: String) -> String? {
        id.hasPrefix(fileIDPrefix) ? String(id.dropFirst(fileIDPrefix.count)) : nil
    }

    /// A draft is scoped to its review key. Both draft rebasing and the worker
    /// require the same owner and members. The writer versions XMP separately.
    public func matchesEditTarget(_ current: PhotoCapture) -> Bool {
        id == current.id && matchesMembers(of: current, comparing: .reviewed)
    }

    fileprivate func matchesMembers(of current: PhotoCapture, comparing comparison: PhotoLibrary.CaptureComparison) -> Bool {
        guard !hasAmbiguousCompanions, !current.hasAmbiguousCompanions, primary.url == current.primary.url else { return false }
        if self == current { return true }
        if case .selected(let types) = comparison {
            return Set(current.files(matching: types)) == Set(files(matching: types))
        }
        guard current.isIndependentImage == isIndependentImage,
              current.imageSidecarReason == imageSidecarReason else { return false }
        if comparison == .history {
            return current.files.count == files.count && files.allSatisfy { file in
                current.files.contains { $0.matchesAfterMove(file) }
            }
        }
        if comparison == .reviewed, current.sidecar != sidecar { return false }
        func requiresExactVersion(_ file: PhotoFile) -> Bool {
            comparison == .carryingFiles ? file.role != .sidecar : file.kind != .xmp
        }
        return Set(current.files.filter(requiresExactVersion)) == Set(files.filter(requiresExactVersion))
    }

    /// Compare a moved folder's next scan with the exact revisions last reviewed.
    public func relocated(to directory: URL, id: String) -> Self {
        let moved = files.map { $0.usingPath(directory.appendingPathComponent($0.name, isDirectory: false)) }
        return Self(id: id, files: moved, directory: directory, storageStem: storageStem,
                    hasAmbiguousCompanions: hasAmbiguousCompanions, isIndependentImage: isIndependentImage,
                    imageSidecarReason: imageSidecarReason)
    }

    public var sidecar: URL {
        if let existing = files.first(where: { $0.kind == .xmp }) { return existing.url }
        let base = primary.role == .developedImage ? primary.url : directory.appendingPathComponent(storageStem)
        return base.appendingPathExtension("xmp")
    }
    /// Only return a path when this photograph owns the sidecar.
    public var reviewSidecar: URL? {
        guard !hasAmbiguousCompanions else { return nil }
        let url = sidecar
        // Frame.jpg.xmp is reserved for Frame.jpg even when Frame.jpg.NEF
        // arrives first. A new sidecar must survive the scanner's ownership rules.
        if primary.role == .raw, MediaFileKind.isDevelopedImageSidecar(url.lastPathComponent as NSString) { return nil }
        return url
    }

    func requireReviewSidecar() throws -> URL {
        guard !hasAmbiguousCompanions else { throw XMPStoreError.sourceChanged }
        guard let reviewSidecar else { throw XMPStoreError.ambiguousSidecar(filename) }
        return reviewSidecar
    }

    public var totalBytes: Int64 { files.reduce(0) { $0 + $1.bytes } }
    public var isPair: Bool { files.contains { $0.role == .raw } && raster != nil }

    public func files(matching types: Set<ExportFileType>) -> [PhotoFile] {
        files.matching(types)
    }

    /// A quick check for known image revisions and a new, changed or removed sidecar.
    /// Full companion discovery and byte verification still belong to scan and save.
    public func metadataFilesAreCurrent() -> Bool {
        guard !hasAmbiguousCompanions, primary.isCurrent(),
              !isPair || raster?.isCurrent() == true else { return false }
        return sidecarIsCurrent()
    }

    func sidecarIsCurrent() -> Bool {
        if let file = files.first(where: { $0.kind == .xmp }) { return file.isCurrent() }
        guard let url = reviewSidecar else { return !hasAmbiguousCompanions }
        var state = stat()
        return lstat(url.path, &state) == -1 && errno == ENOENT
    }

    public var formatLabel: String {
        if isPair, let raster { return "\(primary.url.pathExtension.uppercased()) + \(raster.url.pathExtension.uppercased())" }
        return primary.url.pathExtension.uppercased()
    }

    fileprivate func withFiles(_ files: [PhotoFile]) -> PhotoCapture {
        var result = self
        result.files = files
        return result
    }

    /// A sibling changed the display ID. Keep the files and revisions the
    /// command actually reviewed, including any earlier sidecar version.
    public func followingGrouping(of scanned: PhotoCapture) -> Self {
        guard id != scanned.id, primary.url == scanned.primary.url,
              !hasAmbiguousCompanions, !scanned.hasAmbiguousCompanions,
              imageSidecarReason == scanned.imageSidecarReason,
              reviewSidecar == scanned.reviewSidecar else { return self }
        return scanned.withFiles(files)
    }

    public func replacingFile(_ original: PhotoFile, with updated: PhotoFile) -> PhotoCapture {
        guard original.url == updated.url, original.kind == updated.kind,
              let index = files.firstIndex(of: original) else { return self }
        var revised = files
        revised[index] = updated
        return withFiles(revised)
    }

    public func restoringMetadataFile(_ updated: PhotoFile?, replacing original: PhotoFile?) -> PhotoCapture {
        if let updated {
            if updated.kind == .xmp { return publishingSidecar(updated, replacing: original) }
            if let original { return replacingFile(original, with: updated) }
        } else if let original, original.kind == .xmp, files.contains(original) {
            return withFiles(files.filter { $0 != original })
        }
        return self
    }

    public func publishingSidecar(_ updated: PhotoFile, replacing original: PhotoFile?) -> PhotoCapture {
        guard reviewSidecar == updated.url, updated.kind == .xmp,
              files.first(where: { $0.kind == .xmp }) == original else { return self }
        if let original { return replacingFile(original, with: updated) }
        let images = files.filter { $0.kind.isImage }
        let companions = (files.filter { !$0.kind.isImage } + [updated])
            .sorted { $0.url.lastPathComponent < $1.url.lastPathComponent }
        return withFiles(images + companions)
    }
}

public struct FolderScanRootIdentity: Codable, Equatable, Sendable {
    private let device: Int32
    private let identity: PhysicalFileIdentity

    fileprivate init?(_ state: stat) {
        guard state.st_mode & S_IFMT == S_IFDIR, let identity = PhysicalFileIdentity(state) else { return nil }
        device = state.st_dev
        self.identity = identity
    }

    public func physicalKey(volumeUUID: String?) -> String {
        "\(volumeUUID ?? "device-\(device)")/\(identity.key)"
    }

    public static func identity(at root: URL) -> FolderScanRootIdentity? {
        FolderScanRootIdentity(root.resolvingSymlinksInPath())
    }

    fileprivate init?(_ root: URL) {
        guard let state = Self.observe(root) else { return nil }
        self.init(state)
    }

    fileprivate static func observe(_ root: URL) -> stat? {
        guard root.isFileURL else { return nil }
        var state = stat()
        guard lstat(root.path, &state) == 0, state.st_mode & S_IFMT == S_IFDIR else { return nil }
        return state
    }

    fileprivate static func unchanged(_ root: URL, since initial: stat) -> Self? {
        guard let current = observe(root), let identity = Self(initial), Self(current) == identity,
              current.st_mtimespec.tv_sec == initial.st_mtimespec.tv_sec,
              current.st_mtimespec.tv_nsec == initial.st_mtimespec.tv_nsec,
              current.st_ctimespec.tv_sec == initial.st_ctimespec.tv_sec,
              current.st_ctimespec.tv_nsec == initial.st_ctimespec.tv_nsec else { return nil }
        return identity
    }
}

public struct FolderDirectoryRevision: Equatable, Sendable {
    private let device: Int32
    private let inode: UInt64
    private let modifiedSeconds: Int
    private let modifiedNanoseconds: Int
    private let changedSeconds: Int
    private let changedNanoseconds: Int

    fileprivate init?(_ root: URL) {
        var state = stat()
        let result = root.withUnsafeFileSystemRepresentation { path in
            path.map { stat($0, &state) } ?? -1
        }
        guard result == 0, state.st_mode & S_IFMT == S_IFDIR else { return nil }
        self.init(state)
    }

    fileprivate init(_ state: stat) {
        device = state.st_dev
        inode = state.st_ino
        modifiedSeconds = state.st_mtimespec.tv_sec
        modifiedNanoseconds = state.st_mtimespec.tv_nsec
        changedSeconds = state.st_ctimespec.tv_sec
        changedNanoseconds = state.st_ctimespec.tv_nsec
    }
}

public struct FolderScan: Sendable {
    public let captures: [PhotoCapture]
    public let isComplete: Bool
    public let isUnchanged: Bool
    public let rootIdentity: FolderScanRootIdentity?
    public let directoryRevision: FolderDirectoryRevision?

    fileprivate init(captures: [PhotoCapture], isComplete: Bool, isUnchanged: Bool = false,
                     rootIdentity: FolderScanRootIdentity? = nil, directoryRevision: FolderDirectoryRevision? = nil) {
        self.captures = captures
        self.isComplete = isComplete
        self.isUnchanged = isUnchanged
        self.rootIdentity = rootIdentity
        self.directoryRevision = directoryRevision
    }
}

public enum FolderScanMilestone: Sendable {
    case workerStarted
    case firstBatchProduced(count: Int)
}

/// A scan can change the grouping ID. Only a verified file operation can
/// change the path or revision of the image behind a review.
public struct ReviewImageReference: Codable, Hashable, Sendable {
    public var path: String
    public let revision: String

    public init(_ image: PhotoFile) {
        path = image.url.path
        revision = image.revision
    }
}

public enum PhotoLibrary {
    static let signposter = OSSignposter(subsystem: "com.degner.framereview", category: "Library")

    public struct ReviewMatches: Sendable {
        public fileprivate(set) var moves = [String: PhotoCapture]()
        public fileprivate(set) var replaced = Set<String>()
        public init() {}
    }

    /// Match primary images across grouping changes. A surviving member of a
    /// camera pair can also keep the existing ID when its partner arrives.
    public static func matchReviewPhotos(
        in photos: [PhotoCapture], previous: [String: PhotoCapture] = [:],
        saved: [String: ReviewImageReference] = [:], published: [ReviewImageReference: String] = [:]
    ) -> ReviewMatches {
        var result = ReviewMatches()
        guard !previous.isEmpty || !saved.isEmpty || !published.isEmpty else { return result }
        // Index only changed groups on a live refresh, and only referenced
        // revisions on the first scan of a large folder.
        let revisions = previous.isEmpty ? Set(saved.values.map(\.revision) + published.keys.map(\.revision)) : nil
        var changed = [ReviewImageReference: PhotoCapture]()
        for photo in photos {
            let primary = photo.primary
            if previous[photo.id]?.primary == primary { continue }
            if let old = saved[photo.id] ?? previous[photo.id].map({ ReviewImageReference($0.primary) }),
               !photo.files.contains(where: { $0.kind.isImage && ReviewImageReference($0) == old }) {
                result.replaced.insert(photo.id)
            }
            if let revisions, !revisions.contains(primary.revision) { continue }
            changed[ReviewImageReference(primary)] = photo
        }
        guard !changed.isEmpty else { return result }
        func match(_ image: ReviewImageReference, _ id: String) {
            if let photo = changed[image], id != photo.id { result.moves[id] = photo }
        }
        if !previous.isEmpty {
            // A single arrival should not materialize every path in a live folder.
            let changedRevisions = Set(changed.keys.map(\.revision))
            for (id, photo) in previous where changedRevisions.contains(photo.primary.revision) {
                match(ReviewImageReference(photo.primary), id)
            }
        }
        for (id, image) in saved { match(image, id) }
        for (image, id) in published { match(image, id) }
        // Translate all moves together before dropping any reused keys.
        result.replaced.subtract(result.moves.keys)
        result.replaced.subtract(result.moves.values.map(\.id))
        return result
    }

    /// Checks the directory entry and the supplied files without enumerating or decoding anything.
    public static func reviewChanges(
        in root: URL, since revision: FolderDirectoryRevision, checking captures: [PhotoCapture]
    ) throws -> FolderEvents.Change? {
        try Task.checkCancellation()
        guard FolderDirectoryRevision(root) == revision else { return .fullScan }
        var changed: Set<String> = []
        for capture in captures {
            for file in capture.files {
                try Task.checkCancellation()
                if !file.isCurrent() { changed.insert(file.url.lastPathComponent) }
            }
        }
        return changed.isEmpty ? nil : .files(changed)
    }

    /// Milestones are delivered synchronously on the worker. The first batch marker precedes publication.
    /// A refresh with a previous snapshot publishes one complete result and compares it on the worker.
    /// Including subfolders uses Contact Sheet filename ordering. Recursive Ingest keeps its path ordering.
    /// A recursive Contact Sheet does not issue a flat directory revision or use a changed-name shortcut.
    public static func scan(
        _ root: URL,
        recursive: Bool = false,
        previousCaptures: [PhotoCapture]? = nil,
        includingSubfolders: Bool = false,
        observe: (@Sendable (FolderScanMilestone) -> Void)? = nil,
        changedNames: Set<String>? = nil,
        expectedRoot: FolderScanRootIdentity? = nil
    ) -> AsyncThrowingStream<FolderScan, any Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingNewest(2)) { continuation in
            let work = Task.detached(priority: .userInitiated) {
                observe?(.workerStarted)
                var directoryRevision: FolderDirectoryRevision?
                var firstBatchObserver = observe
                var flatRootAtStart: stat?
                func publish(_ batch: FolderScan) {
                    if let observer = firstBatchObserver {
                        firstBatchObserver = nil
                        observer(.firstBatchProduced(count: batch.captures.count))
                    }
                    guard batch.isComplete else {
                        continuation.yield(batch)
                        return
                    }
                    let identity = batch.rootIdentity ?? flatRootAtStart.flatMap {
                        FolderScanRootIdentity.unchanged(root, since: $0)
                    }
                    if let previousCaptures, batch.captures == previousCaptures {
                        continuation.yield(FolderScan(captures: previousCaptures, isComplete: true, isUnchanged: true,
                                                      rootIdentity: identity, directoryRevision: directoryRevision))
                    } else {
                        continuation.yield(FolderScan(captures: batch.captures, isComplete: true, rootIdentity: identity,
                                                      directoryRevision: directoryRevision))
                    }
                }

                do {
                    let interval = signposter.beginInterval("FolderScan", id: signposter.makeSignpostID())
                    defer { signposter.endInterval("FolderScan", interval) }
                    if !recursive, !includingSubfolders, let previousCaptures, let expectedRoot, let changedNames, !changedNames.isEmpty {
                        let targeted = try? refresh(root, previous: previousCaptures, changedNames: changedNames,
                                                    expectedRoot: expectedRoot)
                        try Task.checkCancellation()
                        if let targeted, FolderScanRootIdentity(root) == expectedRoot {
                            publish(FolderScan(captures: targeted, isComplete: true, rootIdentity: expectedRoot))
                            continuation.finish()
                            return
                        }
                    }
                    let manager = FileManager.default
                    let caseSensitive = caseSensitiveNames(at: root)
                    if recursive || includingSubfolders {
                        try scanRecursively(root, caseSensitive: caseSensitive, manager: manager,
                                            reviewOrder: includingSubfolders,
                                            progressive: includingSubfolders && previousCaptures == nil, publish: publish)
                    } else {
                        flatRootAtStart = FolderScanRootIdentity.observe(root)
                        // A targeted refresh cannot certify the other names in the folder.
                        directoryRevision = flatRootAtStart.map(FolderDirectoryRevision.init) ?? FolderDirectoryRevision(root)
                        let urls = try manager.contentsOfDirectory(
                            at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
                        )
                        try publishFlatScan(urls, caseSensitive: caseSensitive,
                                            progressive: previousCaptures == nil, publish: publish)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in work.cancel() }
        }
    }

    /// Refreshes the named capture groups in an ordered, complete flat scan of the same folder.
    /// Use a full scan if the root changed or the event stream may have missed changes.
    public static func refresh(
        _ root: URL, previous: [PhotoCapture], changedNames: Set<String>, expectedRoot: FolderScanRootIdentity? = nil
    ) throws -> [PhotoCapture] {
        try Task.checkCancellation()
        guard root.isFileURL, changedNames.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("/")
            && !$0.utf8.contains(0) }) else { throw directoryReadError(EINVAL, at: root) }

        let descriptor = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw directoryReadError(errno, at: root) }
        guard let entries = fdopendir(descriptor) else {
            let code = errno
            close(descriptor)
            throw directoryReadError(code, at: root)
        }
        defer { closedir(entries) }

        var initial = stat()
        guard fstat(descriptor, &initial) == 0 else { throw directoryReadError(errno, at: root) }
        guard let identity = FolderScanRootIdentity(initial), expectedRoot == nil || identity == expectedRoot else {
            throw directoryReadError(ESTALE, at: root)
        }
        var path = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard fcntl(descriptor, F_GETPATH, &path) == 0 else { throw directoryReadError(errno, at: root) }
        let directory = path.withUnsafeBufferPointer {
            URL(fileURLWithFileSystemRepresentation: $0.baseAddress!, isDirectory: true, relativeTo: nil)
        }
        guard previous.first.map({ $0.directory.path == directory.path }) ?? true,
              previous.last.map({ $0.directory.path == directory.path }) ?? true,
              let caseSensitive = try root.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
                .volumeSupportsCaseSensitiveNames else { throw directoryReadError(ESTALE, at: root) }

        let stems = Set(changedNames.compactMap { name -> String? in
            guard !name.hasPrefix(".") else { return nil }
            let leaf = name as NSString
            guard PhotoFile.Kind.from(extension: leaf.pathExtension) != nil else { return nil }
            return identifierComponent(MediaFileKind.captureStem(leaf), caseSensitive: caseSensitive)
        })
        let members = try readCaptureMembers(entries, in: directory, stems: stems, caseSensitive: caseSensitive,
                                             requiringStableSnapshot: true)
        let prefix = flatCapturePrefix(directory.path, caseSensitive: caseSensitive)
        var refreshed: [PhotoCapture] = []
        var copied = 0
        var changed = false

        for stem in stems.sorted(by: filenameStemPrecedes) {
            try Task.checkCancellation()
            let start = firstCaptureIndex(atOrAfter: stem, in: previous, from: copied, caseSensitive: caseSensitive)
            var end = start
            while end < previous.count,
                  identifierComponent(previous[end].storageStem, caseSensitive: caseSensitive) == stem {
                end += 1
            }
            let files = members[stem, default: []].sorted { $0.url.lastPathComponent < $1.url.lastPathComponent }
            let replacement = groupFiles(key: prefix + stem, files: files)
            guard !replacement.elementsEqual(previous[start..<end]) else { continue }
            if !changed { refreshed.reserveCapacity(previous.count) }
            changed = true
            refreshed.append(contentsOf: previous[copied..<start])
            refreshed.append(contentsOf: replacement)
            copied = end
        }

        try Task.checkCancellation()
        guard FolderScanRootIdentity.unchanged(root, since: initial) == identity else {
            throw directoryReadError(ESTALE, at: root)
        }
        guard changed else { return previous }
        refreshed.append(contentsOf: previous[copied...])
        return refreshed
    }

    private static func firstCaptureIndex(
        atOrAfter stem: String, in captures: [PhotoCapture], from start: Int, caseSensitive: Bool
    ) -> Int {
        var low = start
        var high = captures.count
        while low < high {
            let middle = low + (high - low) / 2
            let candidate = identifierComponent(captures[middle].storageStem, caseSensitive: caseSensitive)
            if filenameStemPrecedes(candidate, stem) { low = middle + 1 }
            else { high = middle }
        }
        return low
    }

    /// Rechecks capture grouping without resolving metadata or scanning unrelated members.
    /// The caller checks XMP content and identity at the reviewed sidecar URL separately.
    public static func changedCaptureGroups(_ captures: [PhotoCapture]) throws -> Set<String> {
        var changed: Set<String> = []
        try forEachMatchingCapture(captures) { index, current in
            if current == nil { changed.insert(captures[index].id) }
        }
        return changed
    }

    enum CaptureComparison: Equatable {
        case reviewed, carryingFiles, history
        case selected(Set<ExportFileType>)
    }

    /// Read each directory once. Only forward file operations can refresh adjustment files.
    private static func forEachMatchingCapture(
        _ captures: [PhotoCapture], comparing comparison: CaptureComparison = .reviewed, _ visit: (Int, PhotoCapture?) throws -> Void
    ) throws {
        try Task.checkCancellation()
        for (directory, targets) in Dictionary(grouping: captures.indices, by: { captures[$0].directory }) {
            try Task.checkCancellation()
            let caseSensitive = caseSensitiveNames(at: directory)
            let byStem = Dictionary(grouping: targets) {
                identifierComponent(captures[$0].storageStem, caseSensitive: caseSensitive)
            }
            let members = try readCaptureMembers(in: directory, stems: Set(byStem.keys), caseSensitive: caseSensitive)
            for (stem, reviewed) in byStem {
                try Task.checkCancellation()
                let files = members[stem, default: []]
                for index in reviewed {
                    try visit(index, matchingCapture(captures[index], members: files, comparing: comparison))
                }
            }
        }
        try Task.checkCancellation()
    }

    /// File commands carry current sidecars. An existing member must still be present.
    public static func currentCompanions(
        of selection: [PhotoCapture], fileTypes: Set<ExportFileType>? = nil
    ) throws -> [PhotoCapture] {
        var result = selection
        let comparison = fileTypes.map { CaptureComparison.selected($0.filter { $0.mediaKind.role != .sidecar }) } ?? .carryingFiles
        try forEachMatchingCapture(selection, comparing: comparison) { index, current in
            let original = selection[index]
            guard let current else { throw FileOperationError.changed(original.primary.url) }
            for previous in original.files where previous.role == .sidecar {
                if fileTypes?.contains(ExportFileType(previous)) == false { continue }
                guard current.files.contains(where: { $0.kind == previous.kind && $0.url == previous.url }) else {
                    throw FileOperationError.changed(previous.url)
                }
            }
            if fileTypes?.contains(.xmp) != false, !current.sidecarIsCurrent() {
                throw FileOperationError.changed(current.sidecar)
            }
            result[index] = current
        }
        return result
    }

    /// Plain delivery needs ownership and revisions only for the chosen files.
    /// A metadata operation also needs the original grouping and sidecar path.
    public static func firstChangedReviewedCapture(
        _ captures: [PhotoCapture], fileTypes: Set<ExportFileType>? = nil
    ) throws -> PhotoCapture? {
        let comparison = fileTypes.map(CaptureComparison.selected) ?? .reviewed
        var first = captures.endIndex
        try forEachMatchingCapture(captures, comparing: comparison) { index, current in
            guard index < first else { return }
            if current == nil || (fileTypes == nil && !captures[index].sidecarIsCurrent()) { first = index }
        }
        return first == captures.endIndex ? nil : captures[first]
    }

    static func firstChangedHistoryCapture(_ captures: [PhotoCapture]) throws -> PhotoCapture? {
        var changed: PhotoCapture?
        try forEachMatchingCapture(captures, comparing: .history) { index, current in
            if changed == nil, current?.sidecar != captures[index].sidecar { changed = captures[index] }
        }
        return changed
    }

    /// Checks one capture at publication time without enumerating its parent.
    /// The writer checks XMP content and identity at the reviewed sidecar URL separately.
    public static func captureGroupHasChanged(_ capture: PhotoCapture) throws -> Bool {
        try captureGroupHasChanged(capture, comparing: .reviewed)
    }

    static func captureGroupHasChanged(_ capture: PhotoCapture, comparing comparison: CaptureComparison) throws -> Bool {
        try Task.checkCancellation()
        guard !capture.hasAmbiguousCompanions else { return true }
        let members = try nearbyCaptureFiles(stem: capture.storageStem, in: capture.directory)
        return matchingCapture(capture, members: members, comparing: comparison)?.sidecar != capture.sidecar
    }

    /// Resolves a dropped regular photo to the group the review grid would move together.
    public static func currentCapture(containing photo: URL) throws -> PhotoCapture? {
        // Keep the caller’s spelling, including the path returned by a scan.
        // Re-resolving it here can change both the review key and the write URL.
        let directory = photo.deletingLastPathComponent()
        let url = photo
        let stem = MediaFileKind.captureStem(url.lastPathComponent as NSString)
        let files = try nearbyCaptureFiles(stem: stem, in: directory).sorted { $0.url.lastPathComponent < $1.url.lastPathComponent }
        let id = captureID(for: url, caseSensitive: caseSensitiveNames(at: directory))
        return groupFiles(key: id, files: files).first { !$0.hasAmbiguousCompanions && $0.files.contains { $0.url == url } }
    }

    private static func nearbyCaptureFiles(stem: String, in directory: URL) throws -> [PhotoFile] {
        let descriptor = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { throw directoryReadError(errno, at: directory) }
        defer { close(descriptor) }

        let sensitivity = fpathconf(descriptor, _PC_CASE_SENSITIVE)
        let caseSensitive = sensitivity == -1 ? caseSensitiveNames(at: directory) : sensitivity != 0
        let parentPath = directory.path
        var members: [PhotoFile] = []
        try PhotoFile.Kind.forEachCompanion(of: stem, caseSensitive: caseSensitive) { candidate, kind in
            try Task.checkCancellation()
            guard let state = try regularCaptureMember(candidate, directory: directory, descriptor: descriptor),
                  let leaf = try recordedCaptureMemberName(candidate, directory: directory, descriptor: descriptor)
            else { return false }
            let url = captureMemberURL(parentPath: parentPath, leaf: leaf)
            members.append(PhotoFile(url: url, kind: kind, fileState: state))
            return true
        }
        try Task.checkCancellation()
        return members
    }

    private static func matchingCapture(_ capture: PhotoCapture, members: [PhotoFile], comparing comparison: CaptureComparison) -> PhotoCapture? {
        let files = members.sorted { $0.url.lastPathComponent < $1.url.lastPathComponent }
        return groupFiles(key: capture.id, files: files).first { capture.matchesMembers(of: $0, comparing: comparison) }
    }

    private static func readCaptureMembers(in directory: URL, stems: Set<String>, caseSensitive: Bool)
        throws -> [String: [PhotoFile]] {
        guard let entries = opendir(directory.path) else { throw directoryReadError(errno, at: directory) }
        defer { closedir(entries) }
        return try readCaptureMembers(entries, in: directory, stems: stems, caseSensitive: caseSensitive)
    }

    private static func readCaptureMembers(
        _ entries: UnsafeMutablePointer<DIR>, in directory: URL, stems: Set<String>, caseSensitive: Bool,
        requiringStableSnapshot: Bool = false
    ) throws -> [String: [PhotoFile]] {
        guard !stems.isEmpty else { return [:] }
        let descriptor = dirfd(entries)
        let parentPath = directory.path
        let asciiHints = Set(stems.compactMap(asciiStemHint))
        var members: [String: [PhotoFile]] = [:]
        members.reserveCapacity(stems.count)
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let entry = readdir(entries) else {
                if errno != 0 { throw directoryReadError(errno, at: directory) }
                return members
            }
            let length = Int(entry.pointee.d_namlen)
            let leaf = withUnsafeBytes(of: entry.pointee.d_name) { raw -> String? in
                let bytes = UnsafeRawBufferPointer(rebasing: raw.prefix(length))
                guard mayMatchCaptureStem(bytes, hints: asciiHints, caseSensitive: caseSensitive) else { return nil }
                return String(bytes: bytes, encoding: .utf8)
            }
            guard let leaf, !leaf.hasPrefix(".") else { continue }
            let name = leaf as NSString
            guard let kind = PhotoFile.Kind.from(extension: name.pathExtension) else { continue }
            let stem = identifierComponent(MediaFileKind.captureStem(name), caseSensitive: caseSensitive)
            guard stems.contains(stem),
                  let state = try regularCaptureMember(leaf, directory: directory, descriptor: descriptor) else { continue }
            let recordedName: String?
            do {
                recordedName = try recordedCaptureMemberName(leaf, directory: directory, descriptor: descriptor)
            } catch let error as NSError where !requiringStableSnapshot && error.domain == NSPOSIXErrorDomain
                && [Int(EINVAL), Int(ENOTSUP), Int(ENOSYS)].contains(error.code) {
                // Keep the directory entry available to the batch check on volumes without name attributes.
                recordedName = leaf
            }
            guard let recordedName else {
                if requiringStableSnapshot { throw directoryReadError(ESTALE, at: directory) }
                continue
            }
            let url = captureMemberURL(parentPath: parentPath, leaf: recordedName)
            guard !requiringStableSnapshot || state.st_nlink == 1 else { throw directoryReadError(ESTALE, at: url) }
            members[stem, default: []].append(PhotoFile(url: url, kind: kind, fileState: state))
        }
    }

    // The last eight ASCII bytes only rule out unrelated names. Possible
    // matches and all non-ASCII names still go through full stem matching.
    private static func asciiStemHint(_ stem: String) -> UInt64? {
        var suffix: UInt64 = 0
        for byte in stem.utf8 {
            guard byte < 128 else { return nil }
            suffix = (suffix << 8) | UInt64(byte)
        }
        return suffix
    }

    private static func mayMatchCaptureStem(
        _ bytes: UnsafeRawBufferPointer, hints: Set<UInt64>, caseSensitive: Bool
    ) -> Bool {
        var suffix: UInt64 = 0
        var stemSuffix: UInt64?
        var previousSuffix: UInt64?
        for byte in bytes {
            guard byte < 128 else { return true }
            if byte == 46 { previousSuffix = stemSuffix; stemSuffix = suffix }
            let folded = !caseSensitive && byte >= 65 && byte <= 90 ? byte + 32 : byte
            suffix = (suffix << 8) | UInt64(folded)
        }
        return stemSuffix.map(hints.contains) == true || previousSuffix.map(hints.contains) == true
    }

    private static func captureMemberURL(parentPath: String, leaf: String) -> URL {
        // Keep the recorded spelling in both path components. Appending a leaf with Foundation can decompose it.
        let path = parentPath + (parentPath.hasSuffix("/") ? "" : "/") + leaf
        return path.utf8CString.withUnsafeBufferPointer {
            URL(fileURLWithFileSystemRepresentation: $0.baseAddress!, isDirectory: false, relativeTo: nil)
        }
    }

    private static func regularCaptureMember(_ leaf: String, directory: URL, descriptor: Int32) throws -> stat? {
        var state = stat()
        if fstatat(descriptor, leaf, &state, AT_SYMLINK_NOFOLLOW) != 0 {
            let code = errno
            if code == ENOENT || code == ENAMETOOLONG { return nil }
            throw directoryReadError(code, at: directory.appendingPathComponent(leaf))
        }
        guard state.st_mode & S_IFMT == S_IFREG, state.st_flags & UInt32(UF_HIDDEN) == 0 else { return nil }
        return state
    }

    static func recordedCaptureMemberName(_ candidate: String, directory: URL, descriptor: Int32) throws -> String? {
        // The spelling returned by a lookup can differ from the actual directory entry.
        // Sidecars with a different leaf must still be distinguished from the reviewed path.
        var attributes = attrlist()
        attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attributes.commonattr = UInt32(ATTR_CMN_NAME)
        var bytes = [UInt8](repeating: 0, count: Int(MAXPATHLEN) + 16)
        let status = bytes.withUnsafeMutableBytes { buffer in
            getattrlistat(descriptor, candidate, &attributes, buffer.baseAddress, buffer.count, UInt(FSOPT_NOFOLLOW))
        }
        if status != 0 {
            let code = errno
            if code == ENOENT { return nil }
            throw directoryReadError(code, at: directory.appendingPathComponent(candidate))
        }

        let name = bytes.withUnsafeBytes { buffer -> String? in
            let length = Int(buffer.loadUnaligned(as: UInt32.self))
            let referenceOffset = MemoryLayout<UInt32>.size
            let header = referenceOffset + MemoryLayout<attrreference_t>.size
            guard length >= header, length <= buffer.count else { return nil }
            let reference = buffer.loadUnaligned(fromByteOffset: referenceOffset, as: attrreference_t.self)
            let start = referenceOffset + Int(reference.attr_dataoffset)
            let nameLength = Int(reference.attr_length)
            guard start >= header, start < length, nameLength > 1, nameLength <= length - start,
                  buffer[start + nameLength - 1] == 0 else { return nil }
            return String(bytes: buffer[start..<(start + nameLength - 1)], encoding: .utf8)
        }
        guard let name else { throw directoryReadError(EIO, at: directory.appendingPathComponent(candidate)) }
        return name
    }

    private static func directoryReadError(_ code: Int32, at url: URL) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: url.path])
    }

    private struct RecursiveCaptureKey: Hashable {
        let path: String
        let stem: String
    }

    private static func scanRecursively(
        _ requestedRoot: URL, caseSensitive: Bool, manager: FileManager, reviewOrder: Bool, progressive: Bool,
        publish: (FolderScan) -> Void
    ) throws {
        typealias Member = (url: URL, kind: PhotoFile.Kind)
        var groups: [RecursiveCaptureKey: [Member]] = [:]
        var walkError: (any Error)?
        // The caller authorized this root. Resolve that explicit entry once, then keep child links out of the walk.
        let root = reviewOrder ? requestedRoot.resolvingSymlinksInPath() : requestedRoot
        let caseSensitive = reviewOrder ? caseSensitiveNames(at: root) : caseSensitive
        // A flat directory revision does not describe descendants. Record each visited
        // directory here to validate the traversal, and omit a flat refresh token.
        let rootState = reviewOrder ? try readScanDirectory(root) : nil
        var directories: [(URL, FolderDirectoryRevision)] = []
        if let rootState { directories.append((root, FolderDirectoryRevision(rootState))) }

        func appendImageOrCompanion(_ url: URL) {
            guard let kind = PhotoFile.Kind.from(extension: url.pathExtension) else { return }
            let path = captureID(for: url, caseSensitive: caseSensitive)
            let stem = reviewOrder ? (path as NSString).lastPathComponent : ""
            groups[RecursiveCaptureKey(path: path, stem: stem), default: []].append((url, kind))
        }

        if let walker = manager.enumerator(
            at: root, includingPropertiesForKeys: reviewOrder ? [.isDirectoryKey, .isSymbolicLinkKey] : [.isSymbolicLinkKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants],
            errorHandler: { _, error in
                walkError = error
                return false
            }
        ) {
            while let item = walker.nextObject() {
                try Task.checkCancellation()
                guard let url = item as? URL else { continue }
                if let rootState {
                    let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                    if values.isSymbolicLink == true {
                        walker.skipDescendants()
                        continue
                    }
                    if values.isDirectory == true {
                        if try excludesReviewSubdirectory(url.lastPathComponent) ||
                            url.resourceValues(forKeys: [.isPackageKey]).isPackage == true {
                            walker.skipDescendants()
                        } else {
                            let state = try readScanDirectory(url)
                            if state.st_dev == rootState.st_dev {
                                directories.append((url, FolderDirectoryRevision(state)))
                            } else {
                                walker.skipDescendants()
                            }
                        }
                        continue
                    }
                } else if url.lastPathComponent == "CaptureOne" {
                    walker.skipDescendants()
                }
                appendImageOrCompanion(url)
            }
        } else {
            // A recursive review cannot use a partial flat fallback after a traversal error.
            if reviewOrder { throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: root.path]) }
            let urls = try manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            for url in urls {
                try Task.checkCancellation()
                appendImageOrCompanion(url)
            }
        }
        if let walkError { throw walkError }

        func validateDirectories() throws {
            if reviewOrder, requestedRoot.resolvingSymlinksInPath().path != root.path {
                throw directoryReadError(ESTALE, at: requestedRoot)
            }
            for (directory, revision) in directories {
                try Task.checkCancellation()
                guard try FolderDirectoryRevision(readScanDirectory(directory)) == revision else {
                    throw directoryReadError(ESTALE, at: directory)
                }
            }
        }

        func ordered(_ lhs: RecursiveCaptureKey, _ rhs: RecursiveCaptureKey) -> Bool {
            if reviewOrder, lhs.stem != rhs.stem { return filenameStemPrecedes(lhs.stem, rhs.stem) }
            return filenameStemPrecedes(lhs.path, rhs.path)
        }

        try publishCaptureGroups(
            &groups, progressive: progressive, ordered: ordered, isImage: { $0.kind.isImage },
            rootIdentity: rootState.flatMap(FolderScanRootIdentity.init), validate: validateDirectories, publish: publish
        ) { key, members in
            let files = try members.sorted { $0.url.path < $1.url.path }.compactMap { member in
                guard let rootState else { return PhotoFile(url: member.url, kind: member.kind) }
                var state = stat()
                guard lstat(member.url.path, &state) == 0 else { throw directoryReadError(errno, at: member.url) }
                guard state.st_dev == rootState.st_dev, state.st_mode & S_IFMT == S_IFREG,
                      state.st_flags & UInt32(UF_HIDDEN) == 0 else { return nil }
                return PhotoFile(url: member.url, kind: member.kind, fileState: state)
            }
            return groupFiles(key: key.path, files: files)
        }
    }

    private static func readScanDirectory(_ url: URL) throws -> stat {
        var state = stat()
        guard lstat(url.path, &state) == 0 else { throw directoryReadError(errno, at: url) }
        guard state.st_mode & S_IFMT == S_IFDIR else { throw directoryReadError(ENOTDIR, at: url) }
        return state
    }

    static func excludesReviewSubdirectory(_ name: String) -> Bool {
        guard !name.hasPrefix("."), name.lowercased() != "captureone" else { return true }
        switch (name as NSString).pathExtension.lowercased() {
        case "app", "bundle", "framework", "cocatalog", "cosession", "photoslibrary", "photolibrary",
             "aplibrary", "lrdata", "lrlibrary": return true
        default: return false
        }
    }

    private static func publishFlatScan(
        _ urls: [URL],
        caseSensitive: Bool,
        progressive: Bool,
        publish: (FolderScan) -> Void
    ) throws {
        guard let first = urls.first else {
            publish(FolderScan(captures: [], isComplete: true))
            return
        }
        let directory = first.deletingLastPathComponent()
        let prefix = flatCapturePrefix(directory.path, caseSensitive: caseSensitive)
        var pairs: [String: [(url: URL, name: String, kind: PhotoFile.Kind)]] = [:]
        pairs.reserveCapacity(urls.count)
        for url in urls {
            try Task.checkCancellation()
            let name = url.lastPathComponent
            let leaf = name as NSString
            guard let kind = PhotoFile.Kind.from(extension: leaf.pathExtension) else { continue }
            let stem = identifierComponent(MediaFileKind.captureStem(leaf), caseSensitive: caseSensitive)
            pairs[stem, default: []].append((url, name, kind))
        }

        let ordered: (String, String) -> Bool
        if pairs.count > 256 && haveUniformNumberedStems(pairs.keys) {
            ordered = { lhs, rhs in lhs < rhs }
        } else {
            ordered = filenameStemPrecedes
        }
        try publishCaptureGroups(
            &pairs, progressive: progressive, ordered: ordered, isImage: { $0.kind.isImage }, publish: publish
        ) { stem, members in
            // Skip sorting a single file, but apply the same storage rules as a full scan.
            if members.count == 1, let member = members.first {
                guard member.kind.isImage, let file = PhotoFile(url: member.url, kind: member.kind) else { return [] }
                return [makeCapture(id: prefix + stem, primary: file, files: [file], directory: directory)]
            }
            let files = members.sorted { $0.name < $1.name }.compactMap { PhotoFile(url: $0.url, kind: $0.kind) }
            return groupFiles(key: prefix + stem, files: files)
        }
    }

    /// With a shared ASCII prefix and equal-width digits, byte order is also numeric order.
    private static func haveUniformNumberedStems(_ stems: some Collection<String>) -> Bool {
        guard let first = stems.first else { return false }
        func isDigit(_ byte: UInt8) -> Bool { (48...57).contains(byte) }
        let numberWidth = first.utf8.reversed().prefix(while: isDigit).count
        guard (1...12).contains(numberWidth) else { return false }
        let prefix = first.utf8.dropLast(numberWidth)
        guard prefix.allSatisfy({ (32...126).contains($0) }) else { return false }
        let byteWidth = first.utf8.count
        return stems.allSatisfy { stem in
            let bytes = stem.utf8
            return bytes.count == byteWidth && bytes.starts(with: prefix)
                && bytes.suffix(numberWidth).allSatisfy(isDigit)
        }
    }

    private static func publishCaptureGroups<Key: Hashable, Member>(
        _ groups: inout [Key: [Member]], progressive: Bool, ordered: (Key, Key) -> Bool, isImage: @escaping (Member) -> Bool,
        rootIdentity: FolderScanRootIdentity? = nil, validate: () throws -> Void = {}, publish: (FolderScan) -> Void,
        assemble: (Key, [Member]) throws -> [PhotoCapture]
    ) throws {
        try validate()
        var captures: [PhotoCapture] = []
        captures.reserveCapacity(groups.count)
        var nextPublication = 64

        func appendGroup(_ key: Key, _ members: [Member]) throws {
            try Task.checkCancellation()
            captures.append(contentsOf: try assemble(key, members))
            if progressive, captures.count >= nextPublication {
                try validate()
                publish(FolderScan(captures: captures, isComplete: false))
                nextPublication *= 4
            }
        }

        // Group every entry before selecting the first stems. A widely separated
        // RAW, JPEG, or XMP can still belong to the same first visible capture.
        if progressive, groups.count > 256 {
            let leading = try earliestStems(
                groups.lazy.filter { $0.value.contains(where: isImage) }.map(\.key),
                limit: nextPublication, ordered: ordered
            )
            for key in leading {
                if let members = groups.removeValue(forKey: key) {
                    try appendGroup(key, members)
                }
            }
        }

        // Invalid image entries such as symlinks can leave fewer than 64 captures
        // in the first stems. Continue the same ordering and publication thresholds.
        for key in groups.keys.sorted(by: ordered) {
            if let members = groups[key] {
                try appendGroup(key, members)
            }
        }
        try validate()
        publish(FolderScan(captures: captures, isComplete: true, rootIdentity: rootIdentity))
    }

    /// Selects the first natural-order stems with a bounded max heap.
    private static func earliestStems<Stems: Sequence>(
        _ stems: Stems, limit: Int, ordered: (Stems.Element, Stems.Element) -> Bool
    ) throws -> [Stems.Element] {
        var heap: [Stems.Element] = []
        heap.reserveCapacity(limit)

        for stem in stems {
            try Task.checkCancellation()
            if heap.count < limit {
                heap.append(stem)
                var child = heap.count - 1
                while child > 0 {
                    let parent = (child - 1) / 2
                    guard ordered(heap[parent], heap[child]) else { break }
                    heap.swapAt(parent, child)
                    child = parent
                }
            } else if ordered(stem, heap[0]) {
                heap[0] = stem
                var parent = 0
                while parent * 2 + 1 < heap.count {
                    let left = parent * 2 + 1
                    let right = left + 1
                    let child = right < heap.count && ordered(heap[left], heap[right]) ? right : left
                    guard ordered(heap[parent], heap[child]) else { break }
                    heap.swapAt(parent, child)
                    parent = child
                }
            }
        }
        return heap.sorted(by: ordered)
    }

    public static func filenameStemPrecedes(_ lhs: String, _ rhs: String) -> Bool {
        let order = lhs.localizedStandardCompare(rhs)
        return order == .orderedSame ? lhs < rhs : order == .orderedAscending
    }

    private static func flatCapturePrefix(_ directoryPath: String, caseSensitive: Bool) -> String {
        identifierComponent(directoryPath, caseSensitive: caseSensitive) + (directoryPath.hasSuffix("/") ? "" : "/")
    }

    public static func caseSensitiveNames(at url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames) ?? true
    }

    public static func canonicalPath(for url: URL) -> String {
        let standardized = url.standardizedFileURL
        var current = standardized
        var tail: [String] = []
        while true {
            if let resolved = realpath(current.path, nil) {
                defer { free(resolved) }
                var result = URL(fileURLWithPath: String(cString: resolved), isDirectory: standardized.hasDirectoryPath)
                for component in tail.reversed() {
                    result.appendPathComponent(component, isDirectory: false)
                }
                return result.path
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            tail.append(current.lastPathComponent)
            current = parent
        }
        return standardized.resolvingSymlinksInPath().path
    }

    private static func existingAncestor(for url: URL) -> URL {
        var candidate = url.standardizedFileURL
        while !FileManager.default.fileExists(atPath: candidate.path) {
            let parent = candidate.deletingLastPathComponent()
            if parent.path == candidate.path { break }
            candidate = parent
        }
        return candidate
    }

    public static func captureID(_ id: String, isWithin folder: URL, caseSensitive: Bool? = nil) -> Bool {
        let rawPath = PhotoCapture.filenamePath(for: id) ?? id
        let target = URL(fileURLWithPath: rawPath, isDirectory: false)
        return path(target, isWithin: folder, allowsEqual: false, caseSensitive: caseSensitive)
    }

    public static func fileURL(_ file: URL, isWithin folder: URL, allowsEqual: Bool = false, caseSensitive: Bool? = nil) -> Bool {
        path(file, isWithin: folder, allowsEqual: allowsEqual, caseSensitive: caseSensitive)
    }

    private static func path(
        _ targetURL: URL, isWithin folder: URL, allowsEqual: Bool, caseSensitive: Bool?
    ) -> Bool {
        let sensitive = caseSensitive ?? caseSensitiveNames(at: existingAncestor(for: folder))
        // Explicit exact comparisons preserve spelling on a case-insensitive volume.
        // Folded reservation keys still have to resolve aliased directories.
        let folderPath = caseSensitive == true ? folder.standardizedFileURL.path : canonicalPath(for: folder)
        let candidatePath = caseSensitive == true ? targetURL.standardizedFileURL.path : canonicalPath(for: targetURL)
        let normalizedCandidate = identifierComponent(candidatePath, caseSensitive: sensitive)
        if allowsEqual, normalizedCandidate == identifierComponent(folderPath, caseSensitive: sensitive) {
            return true
        }
        return normalizedCandidate.hasPrefix(flatCapturePrefix(folderPath, caseSensitive: sensitive))
    }

    public static func captureID(for file: URL, caseSensitive: Bool) -> String {
        identifierComponent(MediaFileKind.captureStem(file.path as NSString), caseSensitive: caseSensitive)
    }

    public static func identifierComponent(_ value: String, caseSensitive: Bool) -> String {
        if value.utf8.allSatisfy({ $0 < 128 }) {
            return caseSensitive ? value : value.lowercased()
        }
        let composed = value.precomposedStringWithCanonicalMapping
        return caseSensitive ? composed : composed.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
    }

    /// Match an explicit transfer member across parent aliases, preserving the
    /// exact leaf even when a new file or a symbolic link occupies that name.
    public static func resolvedMemberURL(_ url: URL) -> URL {
        url.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(url.lastPathComponent, isDirectory: false)
    }

    public static func reviewDirectory(for directory: URL) -> URL {
        // Folder enumeration uses the on-disk path, including aliases such as /private/tmp.
        let fd = directory.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC) } ?? -1
        }
        guard fd >= 0 else { return directory }
        defer { Darwin.close(fd) }
        return (try? JobDirectory.descriptorURL(fd, directory: directory)) ?? directory
    }

    public enum FileChanges: Sendable {
        case transfer(ReviewFileHistoryReceipt, ReviewHistoryDirection)
        case locations([FileLocationReceipt])
        case copies([FileJobItem])
    }

    /// Touching a sidecar is enough to protect the photo during Undo.
    /// Its local mark changes ownership only when its last image leaves.
    public struct PhotoRelocations: Sendable {
        public fileprivate(set) var moves = [String: PhotoCapture]()
        public fileprivate(set) var targets = Set<String>()
        public fileprivate(set) var appeared = [String: PhotoCapture]()
        public fileprivate(set) var disappeared = [String: [URL]]()
    }

    /// Project verified changes onto the scanner's groups. Reconstruct prior
    /// ownership from the receipts, even when neither folder has an open tab.
    public static func relocatedPhotos(
        _ changes: FileChanges, previousIDs: [PhotoFile: String]
    ) throws -> PhotoRelocations {
        var removed = [PhotoFile]()
        var added = Set<URL>()
        var retained = Set<URL>()
        var transfers = [URL: (url: URL, verified: PhotoFile?)]()
        func include(_ locations: [FileLocationReceipt]) {
            for location in locations {
                if let file = location.removedPhotoFile { removed.append(file) }
                else if location.trash == nil { added.insert(location.original) }
                guard let source = location.movedFrom else { continue }
                if location.trash == nil { transfers[source] = (location.original, nil) }
                else { transfers[location.original] = (source, nil) }
            }
        }
        switch changes {
        case .transfer(let receipt, let direction):
            let groups = receipt.relocatedCaptureGroups
            for member in receipt.members {
                let (from, to) = direction == .undo ? (member.moved, member.original) : (member.original, member.moved)
                // An existing destination or a repaired group keeps its marks.
                // Its actual photo still participates in Undo admission.
                guard groups.contains(member.group) else {
                    retained.insert(from.url)
                    retained.insert(to.url)
                    continue
                }
                removed.append(from)
                added.insert(to.url)
                transfers[from.url] = (to.url, to)
            }
        case .locations(let locations):
            include(locations)
        case .copies(let items):
            if items.contains(where: { $0.sourceRetirement != nil || $0.restoredByLocation }) {
                include(try FileOperations.copyLocations(for: items))
            } else {
                for item in items where item.canUndoCopy { added.insert(item.destination) }
            }
        }
        var paths = [URL: URL]()
        var keys = [URL: String]()
        var current = [String: [PhotoFile]]()
        let names = added.union(removed.map(\.url)).union(retained)
        for (folder, entries) in Dictionary(grouping: names, by: { $0.deletingLastPathComponent() }) {
            let directory = reviewDirectory(for: folder)
            let sensitive = caseSensitiveNames(at: directory)
            var stems = Set<String>()
            for entry in entries {
                let url = directory.appendingPathComponent(entry.lastPathComponent, isDirectory: false)
                paths[entry] = url
                keys[entry] = captureID(for: url, caseSensitive: sensitive)
                stems.insert(identifierComponent(MediaFileKind.captureStem(entry.lastPathComponent as NSString), caseSensitive: sensitive))
            }
            let prefix = flatCapturePrefix(directory.path, caseSensitive: sensitive)
            for (stem, files) in try readCaptureMembers(in: directory, stems: stems, caseSensitive: sensitive) {
                current[prefix + stem] = files
            }
        }
        let arrivals = Set(added.compactMap { paths[$0] })
        let touched = arrivals.union(retained.compactMap { paths[$0] })
        var previous = current.mapValues { $0.filter { !arrivals.contains($0.url) } }
        var destinations = [URL: (url: URL, verified: PhotoFile?)]()
        for file in removed {
            guard let source = paths[file.url], let key = keys[file.url] else { continue }
            previous[key, default: []].append(file.usingPath(source))
            if let to = transfers[file.url], added.contains(to.url), let destination = paths[to.url] {
                destinations[source] = (destination, to.verified?.usingPath(destination))
            }
        }
        // When Finder splits a pair or Undo rejoins it, the image that stayed
        // owns the marks. Use the same rule on both sides of the operation.
        func survivor(_ primary: PhotoFile, in files: [PhotoFile], excluding changed: Set<URL>) -> URL? {
            if !changed.contains(primary.url) { return primary.url }
            return files.first { $0.kind.isImage && !changed.contains($0.url) }?.url
        }
        var result = PhotoRelocations()
        var photos = [URL: PhotoCapture]()
        for (key, files) in current {
            for photo in groupFiles(key: key, files: files) {
                let owner = survivor(photo.primary, in: photo.files, excluding: arrivals)
                if owner == nil { result.appeared[photo.id] = photo }
                photos[owner ?? photo.primary.url] = photo
                if photo.files.contains(where: { touched.contains($0.url) }) { result.targets.insert(photo.id) }
            }
        }
        let departures = Set(removed.compactMap { paths[$0.url] })
        for (key, files) in previous {
            for group in identifiedGroups(key: key, files: files) {
                let url = group.primary.url
                // A new sibling can arrive after publication, before anyone
                // opens the folder. The prior key belongs to this exact revision.
                let id = previousIDs[group.primary] ?? group.id
                if group.group.images.contains(where: { departures.contains($0.url) }) ||
                    group.group.companions.contains(where: { departures.contains($0.url) }) {
                    result.targets.insert(id)
                }
                let owner = survivor(group.primary, in: group.group.images, excluding: departures)
                if owner == nil { result.disappeared[id] = group.group.images.map(\.url) }
                guard let target = owner ?? destinations[url]?.url,
                      let photo = photos[target], id != photo.id || (owner == nil && target != url) else { continue }
                if let verified = destinations[url]?.verified, !photo.primary.matchesAfterMove(verified) {
                    throw FileOperationError.changed(verified.url)
                }
                result.moves[id] = photo
            }
        }
        return result
    }

    private static func identifiedGroups(key: String, files: [PhotoFile])
        -> [(id: String, primary: PhotoFile, separate: Bool, group: CaptureGroup<PhotoFile>)] {
        let groups = CaptureGroup.photos(in: files)
        return groups.compactMap { group in
            guard let primary = group.images.primaryImage else { return nil }
            let separate = groups.count > 1 && primary.role == .developedImage
            return (separate || group.ambiguous ? PhotoCapture.fileID(primary.url) : key, primary, separate, group)
        }
    }

    static func groupFiles(key: String, files: [PhotoFile]) -> [PhotoCapture] {
        identifiedGroups(key: key, files: files).map { id, primary, separate, group in
            makeCapture(id: id, primary: primary, files: group.images + group.companions,
                        directory: primary.url.deletingLastPathComponent(), ambiguous: group.ambiguous, separate: separate)
        }
    }

    private static func makeCapture(
        id: String, primary: PhotoFile, files: [PhotoFile], directory: URL, ambiguous: Bool = false, separate: Bool = false
    ) -> PhotoCapture {
        let reason = MetadataWritePolicy.sidecarReason(kind: primary.kind, suffix: primary.url.pathExtension,
                                                       bytes: Int64(primary.bytes)) {
            XMPStore.tiffNeedsSidecar(primary.url)
        }
        let owned = reason == .contentCredentials ? files.filter {
            $0.kind != .xmp || MediaFileKind.isDevelopedImageSidecar($0.name as NSString)
        } : files
        return PhotoCapture(id: id, files: owned, directory: directory,
                            storageStem: (primary.name as NSString).deletingPathExtension,
                            hasAmbiguousCompanions: ambiguous, isIndependentImage: separate, imageSidecarReason: reason)
    }

    public static func captureDate(for capture: PhotoCapture) -> Date? {
        captureDate(for: capture, fallback: capture.primary.modified) { includesOffset in
            captureDateFormatter(timeZone: .current, includesOffset: includesOffset)
        }
    }

    /// Uses the original EXIF clock as an editorial Date Created value without filling in missing time information.
    public static func captureDateCreatedText(for image: URL) -> String? {
        captureDateCreatedText(for: image, version: .current)
    }

    static func captureDateCreatedText(for image: URL, version: ImageMetadataReaderVersion) -> String? {
        // ImageIO can synthesize EXIF from editorial XMP or omit a recorded RAW offset.
        guard let capture = TIFFCaptureMetadata.read(from: image, version: version) else { return nil }
        return CaptureClock(capture.original, subseconds: capture.subseconds, offset: capture.offset)?.editorialText
    }

    public static func captureDates(for captures: [PhotoCapture], usesFileCreationFallback: Bool = false) -> [String: Date] {
        let read = captureDateReader(timeZone: .current, usesFileCreationFallback: usesFileCreationFallback)
        var dates = Dictionary<String, Date>(minimumCapacity: captures.count)
        for capture in captures {
            if Task.isCancelled { break }
            dates[capture.id] = read(capture)
        }
        return dates
    }

    public static func captureDatesConcurrently(
        for captures: [PhotoCapture], usesFileCreationFallback: Bool = false
    ) async -> [String: Date] {
        let workers = min(4, ProcessInfo.processInfo.activeProcessorCount, max(1, captures.count / 12))
        guard workers > 1 else { return captureDates(for: captures, usesFileCreationFallback: usesFileCreationFallback) }
        let timeZone = TimeZone.current
        let batchSize = (captures.count + workers - 1) / workers
        return await withTaskGroup(of: (Int, [Date?]).self) { group in
            let starts = Array(stride(from: 0, to: captures.count, by: batchSize))
            for (index, start) in starts.enumerated() {
                let batch = captures[start..<min(start + batchSize, captures.count)]
                group.addTask {
                    let read = captureDateReader(timeZone: timeZone, usesFileCreationFallback: usesFileCreationFallback)
                    var values: [Date?] = []
                    values.reserveCapacity(batch.count)
                    for capture in batch {
                        if Task.isCancelled { break }
                        values.append(read(capture))
                    }
                    return (index, values)
                }
            }
            var batches = Array(repeating: [Date?](), count: starts.count)
            for await (index, values) in group { batches[index] = values }
            guard !Task.isCancelled else { return [:] }

            var dates = Dictionary<String, Date>(minimumCapacity: captures.count)
            // Apply values in input order, including when several entries share an ID.
            for (start, values) in zip(starts, batches) {
                for (capture, date) in zip(captures[start...], values) { dates[capture.id] = date }
            }
            return dates
        }
    }

    private static func captureDateReader(
        timeZone: TimeZone, usesFileCreationFallback: Bool
    ) -> (PhotoCapture) -> Date? {
        let local = captureDateFormatter(timeZone: timeZone, includesOffset: false)
        let offset = captureDateFormatter(timeZone: timeZone, includesOffset: true)
        return { capture in
            let file = capture.primary
            let fallback = (usesFileCreationFallback ? file.created : nil) ?? file.modified
            return captureDate(for: capture, fallback: fallback) { $0 ? offset : local }
        }
    }

    private static func captureDate(for capture: PhotoCapture, fallback: Date?, formatter: (Bool) -> DateFormatter) -> Date? {
        let image = capture.primary
        let metadata = TIFFCaptureMetadata.readWithProvenance(from: image.url)
        let clock: CaptureClock?
        if let physical = metadata.clock {
            clock = CaptureClock(physical.original, subseconds: physical.subseconds, offset: physical.offset)
        } else {
            // For known layouts, ImageIO could substitute an editorial date for missing EXIF.
            let options = [kCGImageSourceShouldCache: false] as CFDictionary
            guard !metadata.hasPhysicalReader, !Task.isCancelled,
                  let source = CGImageSourceCreateWithURL(image.url as CFURL, options),
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), options)
                      as? [CFString: Any],
                  let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any],
                  let original = exif[kCGImagePropertyExifDateTimeOriginal] as? String else { return fallback }
            clock = CaptureClock(original, subseconds: exif[kCGImagePropertyExifSubsecTimeOriginal] as? String,
                                 offset: exif[kCGImagePropertyExifOffsetTimeOriginal] as? String)
        }
        return captureDate(clock: clock, fallback: fallback, formatter: formatter)
    }

    private static func cameraClock(_ facts: RemoteCameraFacts) -> CaptureClock? {
        guard let clock = facts.clock else { return nil }
        return CaptureClock(clock.original, subseconds: clock.subseconds, offset: clock.offset)
    }

    public static func originalCaptureText(for facts: RemoteCameraFacts) -> String? {
        cameraClock(facts)?.editorialText
    }

    public static func captureDates(for captures: [PhotoCapture], camera: [String: RemoteCameraFacts]) -> [String: Date] {
        let timeZone = TimeZone.current
        let local = captureDateFormatter(timeZone: timeZone, includesOffset: false)
        let offset = captureDateFormatter(timeZone: timeZone, includesOffset: true)
        var dates = [String: Date]()
        for capture in captures {
            guard !Task.isCancelled else { return [:] }
            guard let facts = camera[capture.id] else { continue }
            let file = capture.primary
            dates[capture.id] = captureDate(clock: cameraClock(facts), fallback: file.created ?? file.modified) {
                $0 ? offset : local
            }
        }
        return dates
    }

    private static func captureDate(clock: CaptureClock?, fallback: Date?, formatter: (Bool) -> DateFormatter) -> Date? {
        guard let clock,
              let date = formatter(clock.offset != nil).date(from: clock.original + (clock.offset ?? ""))
        else { return fallback }
        // DateFormatter's fractional-second formats use millisecond precision.
        let fraction = clock.subseconds.flatMap { Double("0.\($0)") } ?? 0
        return date.addingTimeInterval(fraction)
    }

    struct CaptureClock {
        let original: String
        let subseconds: String?
        let offset: String?

        init?(_ original: String, subseconds: String?, offset: String?) {
            guard let parts = original.wholeMatch(of: /([0-9]{4}):([0-9]{2}):([0-9]{2}) ([0-9]{2}):([0-9]{2}):([0-9]{2})/),
                  IPTCLegacyDate.validDate(year: parts.1, month: parts.2, day: parts.3),
                  IPTCLegacyDate.validClock(hour: parts.4, minute: parts.5, second: parts.6) else { return nil }

            self.original = original
            self.subseconds = subseconds.flatMap { $0.wholeMatch(of: /[0-9]+/) == nil ? nil : $0 }
            self.offset = offset.flatMap {
                $0.wholeMatch(of: /[+-](?:(?:0[0-9]|1[0-3]):[0-5][0-9]|14:00)/) == nil ? nil : $0
            }
        }

        var editorialText: String {
            let day = original.prefix(10).replacingOccurrences(of: ":", with: "-")
            let fraction = subseconds.map { ".\($0)" } ?? ""
            return "\(day)T\(original.suffix(8))\(fraction)\(offset ?? "")"
        }
    }

    private static func captureDateFormatter(timeZone: TimeZone, includesOffset: Bool) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = includesOffset ? "yyyy:MM:dd HH:mm:ssXXXXX" : "yyyy:MM:dd HH:mm:ss"
        return formatter
    }

    public static func isLocalAPFS(_ url: URL) -> Bool {
        var info = statfs()
        let result = url.withUnsafeFileSystemRepresentation { path in
            path.map { statfs($0, &info) } ?? -1
        }
        guard result == 0, info.f_flags & UInt32(MNT_LOCAL) != 0,
              info.f_flags & UInt32(MNT_RDONLY) == 0 else { return false }
        return withUnsafeBytes(of: &info.f_fstypename) { name in
            String(decoding: name.prefix { $0 != 0 }, as: UTF8.self) == "apfs"
        }
    }
}

extension PhotoFile {
    fileprivate init(remote: RemoteFile, in directory: URL) {
        url = directory.appendingPathComponent(remote.name)
        kind = remote.kind
        bytes = remote.bytes
        modified = remote.modified
        remoteCreationDate = remote.created
        revision = remote.revision
    }
}

extension PhotoCapture {
    /// Display identity only. A remote capture never enters a local file command.
    public static func remote(_ row: RemotePhoto, id: String, directory: URL) -> PhotoCapture {
        let source = directory.appendingPathComponent(id, isDirectory: true)
        return PhotoCapture(id: id, files: row.files.map { PhotoFile(remote: $0, in: source) }, directory: directory,
                     storageStem: (row.name as NSString).deletingPathExtension, hasAmbiguousCompanions: row.ambiguous)
    }
}
