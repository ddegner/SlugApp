import CryptoKit
import Darwin
import Foundation

/// The original files in a capture, before applying any name or metadata rules.
public struct IngestSourceCapture: Sendable {
    public let id: String
    public let sourceRoot: URL
    public let members: [URL]

    public init(id: String, sourceRoot: URL, members: [URL]) {
        self.id = id
        self.sourceRoot = sourceRoot
        self.members = members
    }
}

public enum IngestSourceHistoryMatch: Equatable, Sendable {
    case new
    case completed
    case incomplete(jobID: UUID)
}

public struct IngestSourceHistoryEntry: Sendable {
    public let receipt: IngestSourceCaptureReceipt?
    public let match: IngestSourceHistoryMatch
    public var incompleteJobs: Set<UUID> = []
}

struct IngestSourceRoute: Codable, Sendable {
    let primary: URL
    let backup: URL?

    func overlaps(primary: URL?, backup: URL?) -> Bool {
        let existing = [self.primary, self.backup].compactMap { $0 }
        return [primary, backup].compactMap { $0 }.contains { selected in
            existing.contains { Self.pathsOverlap($0, selected) }
        }
    }

    static func pathsOverlap(_ first: URL, _ second: URL) -> Bool {
        let lhs = first.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let rhs = second.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        return lhs.starts(with: rhs) || rhs.starts(with: lhs)
    }
}

struct IngestSourceFileVersion: Codable, Equatable, Sendable {
    let device: Int32
    let inode: UInt64
    let byteCount: Int64
    let createdSeconds: Int
    let createdNanoseconds: Int
    let modifiedSeconds: Int
    let modifiedNanoseconds: Int
    let changedSeconds: Int
    let changedNanoseconds: Int

    init?(_ state: stat) {
        guard state.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { return nil }
        device = state.st_dev
        inode = state.st_ino
        byteCount = state.st_size
        createdSeconds = state.st_birthtimespec.tv_sec
        createdNanoseconds = state.st_birthtimespec.tv_nsec
        modifiedSeconds = state.st_mtimespec.tv_sec
        modifiedNanoseconds = state.st_mtimespec.tv_nsec
        changedSeconds = state.st_ctimespec.tv_sec
        changedNanoseconds = state.st_ctimespec.tv_nsec
    }

    static func read(_ url: URL) throws -> Self {
        var state = stat()
        guard lstat(url.path, &state) == 0, let version = Self(state) else {
            throw FileOperationError.changed(url)
        }
        return version
    }

    func hasSamePersistentVersion(as other: Self) -> Bool {
        byteCount == other.byteCount && inode == other.inode && inode != 0
            && createdSeconds == other.createdSeconds && createdNanoseconds == other.createdNanoseconds
            && (createdSeconds != 0 || createdNanoseconds != 0)
            && hasSameModification(as: other)
            && changedSeconds == other.changedSeconds && changedNanoseconds == other.changedNanoseconds
    }

    func hasSameModification(as other: Self) -> Bool {
        modifiedSeconds == other.modifiedSeconds && modifiedNanoseconds == other.modifiedNanoseconds
    }
}

/// Source identity observed before planning. The capture becomes skippable once its job verifies every output.
public struct IngestSourceCaptureReceipt: Codable, Sendable {
    struct SourceContext {
        let root: URL
        let volumeRoot: URL
        let uuid: String
        let device: Int32
        let trustedLocal: Bool

        init?(_ requested: URL) throws {
            let root = requested.standardizedFileURL.resolvingSymlinksInPath()
            guard let volume = IngestSourceCaptureReceipt.volume(for: root) else { return nil }
            var rootInfo = stat()
            guard stat(root.path, &rootInfo) == 0, rootInfo.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else {
                throw FileOperationError.changed(root)
            }
            self.root = root
            volumeRoot = volume.root
            uuid = volume.uuid
            device = rootInfo.st_dev
            trustedLocal = volume.trustedLocal
        }
    }

    struct Member: Codable, Sendable {
        let url: URL
        let relativePath: String
        let version: IngestSourceFileVersion
        let fingerprint: Data?
    }

    let volumeUUID: String
    let sourceRoot: URL
    let trustedLocalVersion: Bool
    let members: [Member]

    var sourceKey: String {
        let data = Data(([volumeUUID] + members.map(\.relativePath)).joined(separator: "\u{0}").utf8)
        return Data(SHA256.hash(data: data)).base64EncodedString()
    }

    /// Checks the versions observed for this plan without rereading file contents.
    public func revalidate() throws {
        let currentRoot = URL(fileURLWithPath: sourceRoot.path, isDirectory: true).resolvingSymlinksInPath()
        guard currentRoot.path == sourceRoot.path, Self.volume(for: currentRoot)?.uuid == volumeUUID else {
            throw FileOperationError.changed(sourceRoot)
        }
        for member in members {
            try Task.checkCancellation()
            guard try IngestSourceFileVersion.read(member.url) == member.version else {
                throw FileOperationError.changed(member.url)
            }
        }
    }

    static func capture(_ descriptor: IngestSourceCapture, sampleOnLocalVolume: Bool = false) throws -> Self? {
        guard let context = try SourceContext(descriptor.sourceRoot) else { return nil }
        return try capture(descriptor, context: context, sampleOnLocalVolume: sampleOnLocalVolume)
    }

    static func capture(
        _ descriptor: IngestSourceCapture, context: SourceContext, sampleOnLocalVolume: Bool = false
    ) throws -> Self? {
        guard !descriptor.members.isEmpty else { return nil }
        let rootParts = context.root.pathComponents
        let volumeParts = context.volumeRoot.pathComponents
        var members: [Member] = []
        for requested in descriptor.members {
            try Task.checkCancellation()
            // Do not resolve the leaf. A file replaced with a symlink must fail validation.
            let parent = requested.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
            let file = parent.appendingPathComponent(requested.lastPathComponent, isDirectory: false)
            let parts = file.pathComponents
            guard parts.starts(with: rootParts), parts.starts(with: volumeParts) else { return nil }
            let version = try IngestSourceFileVersion.read(file)
            guard version.device == context.device else { return nil }
            let fingerprint = !context.trustedLocal || sampleOnLocalVolume
                ? try sample(file, version: version) : nil
            members.append(Member(url: file, relativePath: parts.dropFirst(volumeParts.count).joined(separator: "/"),
                                  version: version, fingerprint: fingerprint))
        }
        members.sort { $0.relativePath < $1.relativePath }
        guard Set(members.map(\.relativePath)).count == members.count else { return nil }
        return Self(volumeUUID: context.uuid, sourceRoot: context.root,
                    trustedLocalVersion: context.trustedLocal && !sampleOnLocalVolume, members: members)
    }

    func matches(_ earlier: Self) -> Bool {
        guard volumeUUID == earlier.volumeUUID, members.count == earlier.members.count else { return false }
        return zip(members, earlier.members).allSatisfy { current, previous in
            guard current.relativePath == previous.relativePath, current.version.byteCount == previous.version.byteCount else {
                return false
            }
            if trustedLocalVersion, earlier.trustedLocalVersion {
                return current.version.hasSamePersistentVersion(as: previous.version)
            }
            // Keep mtime in the signature. A bounded sample is insufficient to relax it.
            return current.version.hasSameModification(as: previous.version)
                && current.fingerprint != nil && current.fingerprint == previous.fingerprint
        }
    }

    private static func volume(for source: URL) -> (root: URL, uuid: String, trustedLocal: Bool)? {
        let keys: Set<URLResourceKey> = [.volumeURLKey, .volumeUUIDStringKey, .volumeIsLocalKey,
                                         .volumeIsInternalKey, .volumeIsRemovableKey]
        guard let values = try? source.resourceValues(forKeys: keys), values.volumeIsLocal == true,
              let root = values.volume, let uuid = values.volumeUUIDString, !uuid.isEmpty else { return nil }
        var filesystem = statfs()
        let isAPFS = statfs(source.path, &filesystem) == 0 && withUnsafeBytes(of: &filesystem.f_fstypename) {
            let end = $0.firstIndex(of: 0) ?? $0.endIndex
            return String(decoding: $0[..<end], as: UTF8.self) == "apfs"
        }
        return (root.standardizedFileURL.resolvingSymlinksInPath(), uuid.uppercased(),
                values.volumeIsInternal == true && values.volumeIsRemovable != true && isAPFS)
    }

    private static func sample(_ file: URL, version: IngestSourceFileVersion) throws -> Data {
        let descriptor = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor != -1 else { throw FileOperationError.changed(file) }
        defer { close(descriptor) }
        var current = stat()
        guard fstat(descriptor, &current) == 0, IngestSourceFileVersion(current) == version else {
            throw FileOperationError.changed(file)
        }
        let region = 64 * 1024
        let budget = 3 * region
        let size = version.byteCount
        let offsets: [Int64] = size <= Int64(budget) ? [0] : [0, (size - Int64(region)) / 2, size - Int64(region)]
        let length = size <= Int64(budget) ? Int(size) : region
        var data = Data(count: length)
        var hash = SHA256()
        for offset in offsets where length > 0 {
            try data.withUnsafeMutableBytes { bytes in
                guard let start = bytes.baseAddress else { return }
                var total = 0
                while total < length {
                    try Task.checkCancellation()
                    let count = pread(descriptor, start.advanced(by: total), length - total, offset + Int64(total))
                    if count < 0, errno == EINTR { continue }
                    guard count > 0 else { throw FileOperationError.changed(file) }
                    total += count
                }
            }
            hash.update(data: data)
        }
        guard fstat(descriptor, &current) == 0, IngestSourceFileVersion(current) == version,
              try IngestSourceFileVersion.read(file) == version else { throw FileOperationError.changed(file) }
        return Data(hash.finalize())
    }
}
