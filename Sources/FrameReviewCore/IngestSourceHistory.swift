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
        let contentSHA256: String?
        let fingerprint: Data? // Receipts written before full-file hashing.

        var hasPartialFingerprint: Bool {
            contentSHA256 == nil && fingerprint != nil && version.byteCount > 3 * 64 * 1024
        }

        var completeDigest: String? {
            if let contentSHA256 { return contentSHA256 }
            guard !hasPartialFingerprint else { return nil }
            return fingerprint?.map { String(format: "%02x", $0) }.joined()
        }
    }

    let volumeUUID: String
    let sourceRoot: URL
    let trustedLocalVersion: Bool
    let members: [Member]

    var sourceKey: String {
        let data = Data(([volumeUUID] + members.map(\.relativePath)).joined(separator: "\u{0}").utf8)
        return Data(SHA256.hash(data: data)).base64EncodedString()
    }

    /// Earlier scans placed the HIF in a separate group and kept the shared
    /// sidecars with the RAW. Reconstruct those keys from the current files.
    var formerHIFGroups: (raw: Self, hif: Self)? {
        guard members.count >= 2, let hif = members.first(where: { $0.url.pathExtension.lowercased() == "hif" }) else {
            return nil
        }
        let remaining = members.filter { $0.url != hif.url }
        let images = remaining.filter { MediaFileKind.from(extension: $0.url.pathExtension)?.isImage == true }
        guard images.count == 1, MediaFileKind.from(extension: images[0].url.pathExtension) == .raw,
              images[0].url.deletingPathExtension().path.caseInsensitiveCompare(hif.url.deletingPathExtension().path) == .orderedSame
        else { return nil }
        func group(_ files: [Member]) -> Self {
            Self(volumeUUID: volumeUUID, sourceRoot: sourceRoot, trustedLocalVersion: trustedLocalVersion, members: files)
        }
        return (group(remaining), group([hif]))
    }

    /// A skipped card original needs a fresh content check when deciding whether to copy it.
    public func revalidate(verifyContents: Bool = false) throws {
        let currentRoot = URL(fileURLWithPath: sourceRoot.path, isDirectory: true).resolvingSymlinksInPath()
        guard currentRoot.path == sourceRoot.path, Self.volume(for: currentRoot)?.uuid == volumeUUID else {
            throw FileOperationError.changed(sourceRoot)
        }
        for member in members {
            try Task.checkCancellation()
            // The same volume can get a new device number when the card is reinserted.
            let current = try IngestSourceFileVersion.read(member.url)
            let remounted = current.device != member.version.device
            if remounted {
                guard current.hasSamePersistentVersion(as: member.version),
                      try SourceContext(sourceRoot)?.device == current.device else { throw FileOperationError.changed(member.url) }
            } else if current != member.version { throw FileOperationError.changed(member.url) }
            if (verifyContents || remounted), !trustedLocalVersion {
                guard let expected = member.completeDigest,
                      try FileOperations.ingestSourceDigest(member.url, version: current) == expected else {
                    throw FileOperationError.changed(member.url)
                }
            }
        }
    }

    static func capture(_ descriptor: IngestSourceCapture, hashLocalFiles: Bool = false) throws -> Self? {
        guard let context = try SourceContext(descriptor.sourceRoot) else { return nil }
        return try capture(descriptor, context: context, hashLocalFiles: hashLocalFiles)
    }

    static func capture(
        _ descriptor: IngestSourceCapture, context: SourceContext, hashLocalFiles: Bool = false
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
            let digest = !context.trustedLocal || hashLocalFiles
                ? try FileOperations.ingestSourceDigest(file, version: version) : nil
            members.append(Member(url: file, relativePath: parts.dropFirst(volumeParts.count).joined(separator: "/"),
                                  version: version, contentSHA256: digest, fingerprint: nil))
        }
        members.sort { $0.relativePath < $1.relativePath }
        guard Set(members.map(\.relativePath)).count == members.count else { return nil }
        return Self(volumeUUID: context.uuid, sourceRoot: context.root,
                    trustedLocalVersion: context.trustedLocal && !hashLocalFiles, members: members)
    }

    func matches(_ earlier: Self, legacyDigest: (Member) -> String? = { _ in nil }) -> Bool {
        guard volumeUUID == earlier.volumeUUID, members.count == earlier.members.count else { return false }
        return zip(members, earlier.members).allSatisfy { current, previous in
            guard current.relativePath == previous.relativePath, current.version.byteCount == previous.version.byteCount else {
                return false
            }
            if trustedLocalVersion, earlier.trustedLocalVersion {
                return current.version.hasSamePersistentVersion(as: previous.version)
            }
            guard current.version.hasSameModification(as: previous.version),
                  let digest = current.completeDigest else { return false }
            return digest == (previous.completeDigest ?? legacyDigest(previous))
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
}
