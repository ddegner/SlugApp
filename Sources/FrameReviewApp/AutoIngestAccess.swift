import Darwin
import Foundation

struct AutoIngestPause: Codable, Equatable {
    let attemptID: UUID
    var jobID: UUID?
    var reason: String?
}

struct AutoIngestRule: Codable, Equatable, Identifiable {
    var id = UUID()
    var enabled = true
    var pause: AutoIngestPause?
    var hasCheckedPriorTransfers: Bool?
    let cardName: String
    let presetName: String
    var options: IngestOptions
    let source: AutoIngestFolderGrant
    let primary: AutoIngestFolderGrant
    let backup: AutoIngestFolderGrant?
    fileprivate let sourceRelativePath: [String]

    var sourceVolumeUUID: String { source.volumeUUID }

    init(
        cardName: String, presetName: String, options: IngestOptions,
        source: AutoIngestFolderGrant, primary: AutoIngestFolderGrant, backup: AutoIngestFolderGrant?,
        sourceRelativePath: [String]
    ) {
        self.cardName = cardName
        self.presetName = presetName
        self.options = options
        self.source = source
        self.primary = primary
        self.backup = backup
        self.sourceRelativePath = sourceRelativePath
    }
}

struct AutoIngestFolderGrant: Codable, Equatable {
    let path: String
    fileprivate let bookmark: Data
    fileprivate let identity: AutoIngestDirectoryIdentity

    var name: String { URL(filePath: path).lastPathComponent }
    var volumeUUID: String { identity.volumeUUID }

    init(lease: FolderLease, bookmark: Data) throws {
        path = lease.url.path
        self.bookmark = bookmark
        identity = try AutoIngestDirectoryIdentity(lease.url)
    }

    func verify(_ lease: FolderLease) throws {
        guard try AutoIngestDirectoryIdentity(lease.url) == identity else {
            throw AutoIngestAccessError.changedFolder(name)
        }
    }

    @MainActor func open() throws -> FolderLease {
        do {
            return try FolderAccess.openAutoIngestBookmark(bookmark)
        } catch {
            throw AutoIngestFolderOpenError(path: path, reason: error.localizedDescription)
        }
    }
}

struct AutoIngestFolderOpenError: LocalizedError {
    let path: String
    let reason: String

    var errorDescription: String? {
        let name = URL(filePath: path).lastPathComponent
        return "Couldn’t open the approved folder “\(name)”. \(reason)"
    }
}

struct AutoIngestMount: Equatable, Sendable {
    let url: URL
    let volumeUUID: String

    static func read(_ url: URL) -> Self? {
        guard let canonical = canonicalDirectory(url), let mount = containing(canonical), mount.url.path == canonical.path else {
            return nil
        }
        return mount
    }

    static func containing(_ url: URL) -> Self? {
        let keys: Set<URLResourceKey> = [
            .volumeURLKey, .volumeUUIDStringKey, .volumeIsInternalKey, .volumeIsLocalKey,
            .volumeIsRemovableKey, .volumeIsEjectableKey
        ]
        let fresh = URL(filePath: url.path, directoryHint: .isDirectory)
        guard let values = try? fresh.resourceValues(forKeys: keys),
              values.volumeIsLocal == true,
              values.volumeIsRemovable == true || (values.volumeIsEjectable == true && values.volumeIsInternal != true),
              let root = values.volume.flatMap(canonicalDirectory),
              let uuid = normalizedAutoIngestUUID(values.volumeUUIDString) else { return nil }
        return Self(url: root, volumeUUID: uuid)
    }

    fileprivate func relativeDirectory(_ directory: URL) -> [String]? {
        guard let resolved = canonicalDirectory(directory), resolved.pathComponents.starts(with: url.pathComponents) else {
            return nil
        }
        return Array(resolved.pathComponents.dropFirst(url.pathComponents.count))
    }
}

struct AutoIngestLeases {
    let source: FolderLease
    let primary: FolderLease
    let backup: FolderLease?

    func revalidate(for rule: AutoIngestRule, on mount: AutoIngestMount) throws {
        guard AutoIngestMount.read(mount.url) == mount,
              mount.volumeUUID == rule.sourceVolumeUUID,
              mount.relativeDirectory(source.url) == rule.sourceRelativePath else {
            throw AutoIngestAccessError.changedCard
        }
        try rule.source.verify(source)
        try rule.primary.verify(primary)
        try requireAutoIngestAPFSDestination(primary.url)
        if let expected = rule.backup {
            guard let backup else { throw AutoIngestAccessError.changedFolder(expected.name) }
            try expected.verify(backup)
            try requireAutoIngestAPFSDestination(backup.url)
        }
    }
}

extension FolderAccess {
    func makeAutoIngestRule(card: FolderLease, preset: IngestPreset) throws -> AutoIngestRule {
        guard let mount = AutoIngestMount.containing(card.url),
              let relativePath = mount.relativeDirectory(card.url) else { throw AutoIngestAccessError.ineligibleCard }
        guard let primaryPath = preset.options.primaryPath else { throw AutoIngestAccessError.missingPrimary }

        let primaryAccess = try autoIngestDestination(at: primaryPath)
        let backupAccess = try preset.options.backupPath.map { try autoIngestDestination(at: $0) }
        try requireAutoIngestAPFSDestination(primaryAccess.lease.url)
        if let backupAccess { try requireAutoIngestAPFSDestination(backupAccess.lease.url) }

        let source = try AutoIngestFolderGrant(lease: card, bookmark: card.bookmarkData(readOnly: true))
        try source.verify(Self.openAutoIngestBookmark(source.bookmark))
        let primary = try AutoIngestFolderGrant(lease: primaryAccess.lease, bookmark: primaryAccess.bookmark)
        let backup = try backupAccess.map { try AutoIngestFolderGrant(lease: $0.lease, bookmark: $0.bookmark) }
        if backup?.volumeUUID == primary.volumeUUID { throw AutoIngestAccessError.sameDestinationVolume }
        try checkAutoIngestSourceOverlap(card.url, primaryAccess.lease.url)
        if let backupAccess { try checkAutoIngestSourceOverlap(card.url, backupAccess.lease.url) }

        let cardName = (try? mount.url.resourceValues(forKeys: [.volumeNameKey]).volumeName) ?? mount.url.lastPathComponent
        return AutoIngestRule(cardName: cardName, presetName: preset.name, options: preset.options, source: source, primary: primary,
                              backup: backup, sourceRelativePath: relativePath)
    }

    func openAutoIngestRule(_ rule: AutoIngestRule, on mount: AutoIngestMount) throws -> AutoIngestLeases {
        guard mount.volumeUUID == rule.sourceVolumeUUID, AutoIngestMount.read(mount.url) == mount else {
            throw AutoIngestAccessError.changedCard
        }
        let leases = try AutoIngestLeases(
            source: rule.source.open(),
            primary: rule.primary.open(),
            backup: rule.backup?.open()
        )
        try leases.revalidate(for: rule, on: mount)
        return leases
    }
}

private struct AutoIngestDirectoryIdentity: Codable, Equatable {
    let volumeUUID: String
    let inode: UInt64
    let createdSeconds: Int
    let createdNanoseconds: Int

    init(_ folder: URL) throws {
        guard let directory = IngestDirectorySnapshot(folder), let uuid = normalizedAutoIngestUUID(directory.volumeUUID) else {
            throw AutoIngestAccessError.changedFolder(folder.lastPathComponent)
        }
        volumeUUID = uuid
        inode = directory.inode
        createdSeconds = directory.createdSeconds
        createdNanoseconds = directory.createdNanoseconds
    }
}

private enum AutoIngestAccessError: LocalizedError {
    case ineligibleCard, changedCard, missingPrimary, sameDestinationVolume
    case changedFolder(String), destinationMustBeAPFS(String), destinationWithinCard(String)

    var errorDescription: String? {
        switch self {
        case .ineligibleCard: "Choose a folder on a mounted removable card with a persistent volume ID."
        case .changedCard: "The enrolled card or its source folder changed. Enroll the card again."
        case .missingPrimary: "Choose an Ingest preset with a primary destination."
        case .sameDestinationVolume: "Choose a backup on a different APFS volume."
        case .changedFolder(let name): "The approved folder “\(name)” is unavailable or changed."
        case .destinationMustBeAPFS(let name): "Choose a writable local APFS destination for “\(name)”."
        case .destinationWithinCard(let name): "“\(name)” is inside the card’s source folder. Choose a different destination."
        }
    }
}

private func normalizedAutoIngestUUID(_ raw: String?) -> String? {
    guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
    return value.uppercased()
}

private func canonicalDirectory(_ url: URL) -> URL? {
    IngestDirectorySnapshot(url)?.url
}

private func requireAutoIngestAPFSDestination(_ url: URL) throws {
    var volume = statfs()
    guard statfs(url.path, &volume) == 0,
          volume.f_flags & UInt32(MNT_LOCAL) != 0, volume.f_flags & UInt32(MNT_RDONLY) == 0,
          withUnsafeBytes(of: volume.f_fstypename, { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }) == "apfs" else {
        throw AutoIngestAccessError.destinationMustBeAPFS(url.lastPathComponent)
    }
}

private func checkAutoIngestSourceOverlap(_ source: URL, _ destination: URL) throws {
    guard let from = canonicalDirectory(source), let to = canonicalDirectory(destination) else {
        throw AutoIngestAccessError.changedFolder(destination.lastPathComponent)
    }
    guard !to.pathComponents.starts(with: from.pathComponents) else {
        throw AutoIngestAccessError.destinationWithinCard(destination.lastPathComponent)
    }
}
