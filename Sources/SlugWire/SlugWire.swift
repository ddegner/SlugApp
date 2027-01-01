import Foundation
import FrameReviewMetadata
import CSlugBuild

/// Long edges in ascending order. Commands continue to carry the integer.
public enum ServerPreviewSize: Int, CaseIterable, Sendable {
    case smallThumbnail = 384, largeThumbnail = 512
    case smallFit = 1280, largeFit = 2048

    public var isThumbnail: Bool {
        switch self {
        case .smallThumbnail, .largeThumbnail: true
        case .smallFit, .largeFit: false
        }
    }
}

/// Versioned, length-prefixed records over an authenticated, ordered byte stream.
/// Clients can refer only to rows issued by the current worker.
public enum SlugWire {
    public static let version = String(cString: slug_release_version())
    public static let build = Int(slug_release_build())

    /// Pairing and update advice accept the same canonical major.minor.patch.
    package static func versionNumbers(_ text: String) -> [Int]? {
        let numbers = text.split(separator: ".").compactMap { Int($0) }
        guard numbers.count == 3, numbers.allSatisfy({ $0 >= 0 }),
              numbers.map(String.init).joined(separator: ".") == text else { return nil }
        return numbers
    }

    /// Every patch of a release speaks the same commands and can recover its receipts.
    public static func checkVersion(app: String, server: String) throws {
        guard let client = versionNumbers(app)?.prefix(2), let worker = versionNumbers(server)?.prefix(2) else {
            throw RemoteError("Invalid Slug version. Check the versions of Slug and Slug Server.")
        }
        guard client != worker else { return }
        let updateMac = client.lexicographicallyPrecedes(worker)
        let action = updateMac ? "Update Slug on this Mac" : "Update Slug Server on the archive computer"
        let required = (updateMac ? worker : client).map(String.init).joined(separator: ".")
        throw RemoteError("Slug \(app) and Slug Server \(server) are incompatible. \(action) to \(required).x.")
    }
    #if os(Linux)
    public static let renderer = "fit-srgb-9-linux"
    #else
    public static let renderer = "fit-srgb-9-mac"
    #endif
    public static let maxEditCount = 2_000
    public static let thumbnailLimit = 16
    public static let fieldBatch = 32
    public static let factsBatch = 12
    public static let historyBatch = 256
    public static let markBatch = 128
    public static let chunk = 1024 * 1024
    public static let maximumPreviewSourceBytes = 512 << 20
    public static let maxFrame = 32 * 1024 * 1024

    public static func send<T: Encodable>(_ value: T, to stream: FileHandle) throws {
        try send(value) { try stream.write(contentsOf: $0) }
    }

    package static func send<T: Encodable>(_ value: T, write: (Data) throws -> Void) throws {
        let data = try JSONEncoder().encode(value)
        guard data.count <= maxFrame else { throw RemoteError("Record exceeds the transfer limit.") }
        var length = UInt32(data.count).bigEndian
        try write(withUnsafeBytes(of: &length) { Data($0) })
        try write(data)
    }

    public static func read<T: Decodable>(_ type: T.Type, from stream: FileHandle) throws -> T {
        func exactly(_ size: Int) throws -> Data {
            var data = Data()
            while data.count < size {
                guard let bytes = try stream.read(upToCount: size - data.count), !bytes.isEmpty else {
                    throw RemoteError("Slug Server disconnected.")
                }
                data.append(bytes)
            }
            return data
        }
        return try read(type, exactly: exactly)
    }

    package static func read<T: Decodable>(_ type: T.Type, exactly: (Int) throws -> Data) throws -> T {
        let length = try exactly(4).reduce(0) { $0 * 256 + Int($1) }
        guard (1...maxFrame).contains(length) else { throw RemoteError("Invalid Slug Server response.") }
        return try JSONDecoder().decode(type, from: exactly(length))
    }

    public static func isLeaf(_ value: String) -> Bool {
        !value.isEmpty && !value.hasPrefix(".") && value.utf8.count <= 255 &&
        !value.contains("/") && !value.utf8.contains(0)
    }
}

public struct RemoteError: LocalizedError, CustomStringConvertible, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
    public var description: String { message }
}

public typealias RemoteCameraFacts = FrameReviewMetadata.CameraHeader

public struct RemoteFile: Codable, Sendable, Equatable {
    public let name: String
    public let kind: MediaFileKind
    public let revision: String
    public let bytes: Int64
    public let modified: Date
    public let created: Date?
    public var suffix: String { (name as NSString).pathExtension.lowercased() }
    package init(name: String, kind: MediaFileKind, revision: String, bytes: Int64, modified: Date, created: Date? = nil) {
        self.name = name
        self.kind = kind
        self.revision = revision
        self.bytes = bytes
        self.modified = modified
        self.created = created
    }
}

extension RemoteFile: CaptureMember {}

public struct RemotePhoto: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let files: [RemoteFile]
    public let ambiguous: Bool
    /// Relative to the open sheet. Stored only for descendants, never accepted as a file operand.
    private let subfolder: [String]?
    public var relativeFolder: [String] { subfolder ?? [] }
    public var relativeName: String { (relativeFolder + [name]).joined(separator: "/") }
    public var revision: String { files.map(\.revision).joined(separator: "/") }
    public var name: String { files.first?.name ?? "" }
    package init(id: String, files: [RemoteFile], ambiguous: Bool, relativeFolder: [String] = []) {
        subfolder = relativeFolder.isEmpty ? nil : relativeFolder
        self.id = id
        self.files = files
        self.ambiguous = ambiguous
    }
}

public struct RemoteFolder: Codable, Sendable {
    public let path: [String]
    public let children: [String]
    public let photos: [RemotePhoto]
    public let revision: String
    private let recursive: Bool?
    public var includesSubfolders: Bool { recursive == true }
    package init(path: [String], children: [String], photos: [RemotePhoto], revision: String, includesSubfolders: Bool = false) {
        recursive = includesSubfolders ? true : nil
        self.path = path
        self.children = children
        self.photos = photos
        self.revision = revision
    }
}

public struct RemoteHello: Codable, Sendable {
    public let version: String
    public let build: Int
    public let root: String
    public let name: String
    public let writable: Bool
    public let renderer: String

    package init(root: String, name: String, writable: Bool, version: String = SlugWire.version, build: Int = SlugWire.build) {
        self.version = version
        self.build = build
        self.root = root
        self.name = name
        self.writable = writable
        renderer = SlugWire.renderer
    }
}

public struct RemoteFields: Codable, Sendable {
    public var values: XMPMetadata
    /// nil means the worker did not supply a complete ordered byline.
    public var creators: [String]?
    /// The displayed mark may be a legacy numeric class. Never write it back as a literal label.
    public var fallbackLabel: String?
    public var unreadable: Set<XMPReviewMarks.Field>?
    public var portableLabel: String? { values.label ?? fallbackLabel }
    public var tagged: Bool?
    public var hasCrop: Bool?
    public var problem: String?
    public init(values: XMPMetadata = .init(), tagged: Bool? = nil, problem: String? = nil) {
        self.values = values
        self.tagged = tagged
        self.problem = problem
    }
}

/// A settled job can contain a failure and targets that were never attempted.
public struct RemoteTarget: Codable, Sendable {
    public enum State: String, Codable, Sendable { case unattempted, unchanged, saved, failed, partial, uncertain }
    public let name: String
    public var state: State
    /// Only verified image replacements can advance a saved review order.
    /// Older receipts omit this mapping.
    public var replacedImages: [String: String]?
    package init(_ name: String) { self.name = name; state = .unattempted }
}

public struct RemoteResult: Codable, Sendable {
    public let job: UUID
    public var photos: [String: RemotePhoto] = [:]
    public var saved: [String] = []
    public var failures: [String] = []
    // Optional so existing v1 receipts and earlier hosts remain readable.
    public var targets: [String: RemoteTarget]?
    public var uncertain: String?
    public var copy: RemoteCopySummary?
    public var folder: RemoteFolderEffect?
    public var stopped: Bool?
    public var complete = false
    package init(job: UUID) { self.job = job }
}

/// The primary ID alone cannot detect a replaced JPEG or sidecar between
/// previewing an import and approving it.
public struct RemotePhotoVersion: Codable, Equatable, Sendable {
    public let id: String
    public let revision: String

    public init(_ row: RemotePhoto) {
        id = row.id
        revision = row.revision
    }
}

public struct RemoteJPEGImport: Codable, Equatable, Sendable {
    public let mode: PairedJPEGMetadataImportMode
    public let policy: MetadataWritePolicy
    public let order: [String]

    public init(mode: PairedJPEGMetadataImportMode, policy: MetadataWritePolicy, order: [String]) {
        self.mode = mode
        self.policy = policy
        self.order = order
    }
}

public enum RemoteMetadataOperation: Codable, Sendable {
    case embed(MetadataEmbeddingFormat)
    case importJPEG(RemoteJPEGImport)
}

/// Progress for one explicit Get Info request. Paths and file data stay on the worker.
public struct RemoteFolderInfo: Codable, Sendable {
    public let created: Date?
    public let modified: Date
    public let bytes: Int64
    public let files: Int
    public let folders: Int
    public let next: UUID?

    package init(created: Date?, modified: Date, bytes: Int64, files: Int, folders: Int, next: UUID?) {
        self.created = created
        self.modified = modified
        self.bytes = bytes
        self.files = files
        self.folders = folders
        self.next = next
    }
}

public enum RemoteCommand: Codable, Sendable {
    case hello(version: String, build: Int = SlugWire.build)
    case ping
    // A second listing on the same stream while the original has accepted work.
    indirect case visit(id: UUID, request: RemoteCommand)
    case releaseVisit(id: UUID?)
    case list(path: [String], known: String?)
    case listTree(path: [String], next: UUID?)
    case folderInfo(path: [String], next: UUID?, stop: Bool = false)
    case folderChildren(path: [String])
    case watch(path: [String], priority: [String], requestWriteAccess: Bool? = nil)
    case camera(ids: [String], preferJPEG: Bool)
    case marks(ids: [String], order: [String])
    case fields(ids: [String], order: [String])
    // Without explicit permission only a finished rendition can answer.
    case previews(ids: [String], size: Int, preferPrimary: Bool? = nil, revisions: [String: String]? = nil,
                  allowEmbedded: Bool? = nil)
    case copyParent(path: [String], retaining: [UUID]? = nil)
    case beginFolder(job: UUID, source: [String], base: [String], operation: RemoteFolderOperation)
    case listTrash
    case beginTrash(job: UUID, targets: [RemotePhotoVersion])
    case restoreTrash(job: UUID, previous: UUID)
    case beginRename(job: UUID, targets: [RemoteRename])
    case beginDuplicate(job: UUID, targets: [RemotePhotoVersion])
    case beginUpload(job: UUID, destination: [String], groups: [[RemoteUploadFile]])
    case uploadChunk(progress: RemoteCopyProgress, member: Int, offset: Int64, data: Data, checksum: String)
    case beginCopy(job: UUID, plan: RemoteCopyPlan)
    case continueCopy(progress: RemoteCopyProgress, stop: Bool)
    case checkExport(targets: [RemotePhotoVersion])
    case download(id: String, name: String, revision: String, offset: Int64)
    case save(job: UUID, ids: [String], policy: MetadataWritePolicy, patch: XMPPatch, order: [String],
              pasteCreators: [String]? = nil, reportProgress: Bool? = nil)
    case templateFacts(targets: [RemotePhotoVersion], order: [String], captureDate: Bool, place: Bool, gps: Bool)
    case beginTemplate(job: UUID, template: RemoteBatchTemplate)
    // Preserve the original wire spelling for the shared metadata cursor.
    case continueTemplate(progress: RemoteMetadataProgress, stop: Bool)
    case reviewJPEG(targets: [RemotePhotoVersion], options: RemoteJPEGImport)
    case writeMetadata(job: UUID, targets: [RemotePhotoVersion], operation: RemoteMetadataOperation, reportProgress: Bool? = nil)
    case undo(job: UUID, previous: UUID, reportProgress: Bool? = nil)
    case resumeHistory(jobs: [UUID])
    case outcome(job: UUID)
}

public enum RemoteReply: Codable, Sendable {
    case hello(RemoteHello)
    case ok
    case folder(RemoteFolder)
    case treePage(RemoteFolder, next: UUID?)
    case folderInfo(RemoteFolderInfo)
    case folderChildren(path: [String], names: [String])
    case trashBatches([RemoteTrashBatch])
    case copyParent(RemoteCopyParent)
    case copyProgress(RemoteCopyProgress)
    case changes(RemoteFolderChanges)
    case writeAccess(changes: RemoteFolderChanges?)
    case unchanged
    case camera([String: RemoteCameraFacts])
    case fields([String: RemoteFields])
    case previews([String: Data])
    case thumbnails([String: CameraThumbnail])
    case chunk(Data, end: Bool)
    case templateFacts([String: RemoteTemplateFacts])
    case templateProgress(RemoteMetadataProgress)
    case jpegReview([String: [PairedJPEGMetadataChange]])
    case result(RemoteResult)
    case failure(String)
}
