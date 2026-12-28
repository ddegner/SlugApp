import Foundation

/// Browsing the destination never changes the IDs issued to the review.
public struct RemoteCopyParent: Codable, Sendable, Equatable {
    public let path: [String]
    public let children: [String]
    public let token: UUID

    package init(path: [String], children: [String]) {
        self.path = path
        self.children = children
        token = UUID()
    }
}

public struct RemoteCopyPlan: Codable, Sendable {
    public struct Item: Codable, Sendable {
        public let photo: RemotePhotoVersion
        public let names: [String]

        public init(_ row: RemotePhoto, names: [String]) {
            photo = RemotePhotoVersion(row)
            self.names = names
        }
    }

    public let parent: UUID
    public let subfolder: String?
    public let keepSubfolders: Bool
    public let items: [Item]

    public init(parent: RemoteCopyParent, subfolder: String?, keepSubfolders: Bool, items: [Item]) {
        self.parent = parent.token
        self.subfolder = subfolder
        self.keepSubfolders = keepSubfolders
        self.items = items
    }
}

/// The Mac keeps source URLs and sandbox grants private. The server only
/// accepts ordinary leaf names and resolves the destination from its listing.
public struct RemoteUploadFile: Codable, Sendable, Equatable {
    public let name: String
    public let bytes: Int64
    public let modifiedNanoseconds: Int64

    public init(name: String, bytes: Int64, modifiedNanoseconds: Int64) {
        self.name = name
        self.bytes = bytes
        self.modifiedNanoseconds = modifiedNanoseconds
    }
}

public struct RemoteCopyProgress: Codable, Equatable, Sendable {
    public let job: UUID
    public let total: Int
    public package(set) var completed = 0

    package init(job: UUID, total: Int) {
        self.job = job
        self.total = total
    }
}

public enum RemoteFileJobKind: String, Codable, Sendable {
    case copy, duplicate, rename, trash, restore, upload
    case folderRename, folderDuplicate, folderMove, folderTrash, folderRestore

    public var isFolder: Bool {
        switch self {
        case .folderRename, .folderDuplicate, .folderMove, .folderTrash, .folderRestore: true
        default: false
        }
    }

    public var usesTrash: Bool { self == .trash || self == .restore }
}

public struct RemoteCopySummary: Codable, Sendable {
    public let destination: [String]
    public let removed: Bool
    // Earlier copy receipts predate Duplicate Photos.
    private let purpose: RemoteFileJobKind?
    public var kind: RemoteFileJobKind { purpose ?? .copy }

    package init(destination: [String], removed: Bool, kind: RemoteFileJobKind = .copy) {
        purpose = kind == .copy ? nil : kind
        self.destination = destination
        self.removed = removed
    }
}

/// A recipe produces a stem on the Mac. Only the worker chooses the folder,
/// original extensions and companion files for the issued photograph.
public struct RemoteRename: Codable, Sendable {
    public let photo: RemotePhotoVersion
    public let stem: String

    public init(_ row: RemotePhoto, stem: String) {
        photo = RemotePhotoVersion(row)
        self.stem = stem
    }
}

/// A restore references a private receipt. No file or recovery path comes
/// from the requesting Mac.
public struct RemoteTrashBatch: Codable, Sendable, Identifiable {
    public let id: UUID
    public let date: Date
    public let count: Int
    public let files: Int
    public let examples: [String]
    public let problem: String?
    private let directory: Bool?
    public var isFolder: Bool { directory == true }

    package init(id: UUID, date: Date, count: Int, files: Int, examples: [String], problem: String?, isFolder: Bool = false) {
        directory = isFolder ? true : nil
        self.id = id
        self.date = date
        self.count = count
        self.files = files
        self.examples = examples
        self.problem = problem
    }
}

/// The worker resolves the source against its issued folders. A move takes
/// the token from the same destination browser as Copy on Server.
public enum RemoteFolderOperation: Codable, Sendable {
    case duplicate
    case rename(String)
    case move(parent: UUID)
    case trash

    public var kind: RemoteFileJobKind {
        switch self {
        case .duplicate: .folderDuplicate
        case .rename: .folderRename
        case .move: .folderMove
        case .trash: .folderTrash
        }
    }
}

/// Only visible archive-relative paths travel back to the Mac. A new
/// duplicate and a restored folder have no previous visible location.
public struct RemoteFolderEffect: Codable, Sendable {
    public let source: [String]?
    public let destination: [String]?
    public let opened: [String]
    public let files: Int
    public let subfolders: Int
    public let restoredBatch: UUID?

    package init(source: [String]?, destination: [String]?, opened: [String], files: Int, subfolders: Int,
                 restoredBatch: UUID?) {
        self.source = source
        self.destination = destination
        self.opened = opened
        self.files = files
        self.subfolders = subfolders
        self.restoredBatch = restoredBatch
    }
}
