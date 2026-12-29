import Foundation
import SlugWire
import FrameReviewMetadata
import CSlugPlatform
#if os(Linux)
import Glibc
#else
import Darwin
#endif

/// Keep only replaced ranges. Never put a second original or a preview in the journal.
struct Reversal: Codable {
    struct Region: Codable {
        let offset: Int
        let original: Data
    }
    let name: String
    let photo: String
    let afterDigest: String?
    let beforeDigest: String?
    let originalRevision: String?
    let length: Int?
    let suffix: Int
    let regions: [Region]

    init(_ change: Directory.Change, photo: String) throws {
        self.photo = photo
        name = change.name
        originalRevision = change.file?.revision
        beforeDigest = try change.before.map(digest)
        afterDigest = try change.after.map(digest)
        length = change.before?.count
        let a = change.before ?? Data(), b = change.after ?? Data()
        var saved = [Region](), total = 0
        suffix = try MetadataDelta.differences(from: a, to: b) { offset, original, _ in
            guard !original.isEmpty else { return }
            total += original.count
            guard total <= 16 << 20 else { throw RemoteError("The reversible metadata change is too large.") }
            saved.append(Region(offset: offset, original: a.subdata(in: original)))
        }
        regions = saved
    }

    func reverse(in directory: Directory) throws -> Directory.Change {
        let file = try directory.info(name)
        let data = try file.map { try directory.contents($0, limit: 512 << 20) }
        guard try data.map(digest) == afterDigest else { throw XMPStoreError.sourceChanged }
        var result: Data?
        if let length {
            guard length <= 512 << 20, length >= suffix, suffix >= 0, suffix <= (data?.count ?? 0) else {
                throw XMPStoreError.invalidLocation
            }
            var bytes = Data((data ?? Data()).prefix(length - suffix))
            bytes.count = length - suffix
            if let data { bytes.append(data.suffix(suffix)) }
            for part in regions {
                try MetadataDelta.replace(in: &bytes, at: part.offset, count: part.original.count, with: part.original)
            }
            guard try digest(bytes) == beforeDigest else { throw XMPStoreError.sourceChanged }
            result = bytes
        }
        return Directory.Change(name: name, file: file, before: data, after: result, restoresRevision: originalRevision)
    }
}

struct Receipt: Codable {
    let rootID: String
    let folderID: String
    let path: [String]
    var result: RemoteResult
    var pending: Reversal?
    var nestedOwners: [String: String]?
    var changes: [Reversal] = []
    var copies: [CopiedGroup]?
    var uploads: [UploadedGroup]?
    var pendingMove: CopiedGroup?
    var folderProof: FolderProof?
    var trashedAt: Date?
    var restorations: [String: String]?

    mutating func restored(_ original: String, to current: String) {
        guard original != current else { return }
        if restorations == nil { restorations = [:] }
        restorations?[original] = current
    }
}

extension Receipt {
    init(job: UUID, in directory: Directory) {
        self.init(rootID: directory.rootID, folderID: directory.dirID, path: directory.path,
                  result: RemoteResult(job: job))
    }

    func belongs(to directory: Directory) -> Bool {
        rootID == directory.rootID && folderID == directory.dirID && path == directory.path
    }
}

final class Journal {
    let url: URL
    let handle: FileHandle
    private(set) var writable = false

    // A verified Undo can change ctime, or replace an image inode while
    // restoring its original bytes. Track only these proven transitions.
    private var restored = [String: String]()

    func remember(_ receipt: Receipt) {
        guard receipt.pending == nil, receipt.result.uncertain == nil,
              let transitions = receipt.restorations else { return }
        restored.merge(transitions) { _, latest in latest }
    }

    func recognizes(_ original: String, as current: String) -> Bool {
        var value = original
        var visited = Set<String>()
        while value != current {
            guard visited.insert(value).inserted, let next = restored[value] else { return false }
            value = next
        }
        return true
    }

    init(url: URL, directory: Directory) throws {
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        let root = directory.root.resolvingSymlinksInPath().standardizedFileURL.path
        guard path != root, !path.hasPrefix(root + "/") else { throw RemoteError("Keep receipts outside the photo folder.") }
        let fd = open(url.path, O_DIRECTORY | O_NOFOLLOW | O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw RemoteError("Private state directory unavailable.") }
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_uid == geteuid(), st.st_mode & 0o077 == 0 else {
            throw RemoteError("Receipts require an owner-only directory.")
        }
        self.url = url
    }

    /// The original, pinned receipts directory remains the only authority.
    /// Never infer ownership from a clock or remove another session's lock.
    @discardableResult
    func tryWriteAccess(directory: Directory) -> Bool {
        if !writable {
            writable = slug_supported_volume(directory.fd) == 1 && ServerAccess.lock(handle)
        }
        return writable
    }

    func lookup(_ id: UUID) throws -> Receipt? {
        let flags = O_RDONLY | O_NOFOLLOW | O_CLOEXEC
        var fd = openat(handle.fileDescriptor, id.uuidString + ".json", flags)
        if fd < 0 && errno == ENOENT { fd = openat(handle.fileDescriptor, id.uuidString + ".trash", flags) }
        var progress = false
        if fd < 0 && errno == ENOENT {
            fd = openat(handle.fileDescriptor, id.uuidString + ".progress", flags)
            progress = fd >= 0
            // A writer may have compacted the log between the two opens.
            if fd < 0 && errno == ENOENT { fd = openat(handle.fileDescriptor, id.uuidString + ".json", flags) }
        }
        if fd < 0 && errno == ENOENT { return nil }
        guard fd >= 0 else { throw RemoteError("The receipt cannot be read.") }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let data = try input.readToEnd() ?? Data()
        let receipt = try progress ? MetadataLog.recover(data) : JSONDecoder().decode(Receipt.self, from: data)
        guard receipt.result.job == id else { throw RemoteError("Invalid save record.") }
        return receipt
    }

    func store(_ receipt: Receipt) throws {
        guard writable else { throw RemoteError("This session is read-only.") }
        let fd = handle.fileDescriptor
        let tmp = ".receipt-" + UUID().uuidString
        let out = openat(fd, tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard out >= 0 else { throw RemoteError("Cannot record a save.") }
        let file = FileHandle(fileDescriptor: out, closeOnDealloc: true)
        defer { unlinkat(fd, tmp, 0) }
        try file.write(contentsOf: JSONEncoder().encode(receipt))
        try file.synchronize()
        try file.close()
        let suffix = receipt.trashedAt == nil ? ".json" : ".trash"
        guard renameat(fd, tmp, fd, receipt.result.job.uuidString + suffix) == 0, fsync(fd) == 0 else {
            throw RemoteError("Could not commit the save record.")
        }
        if receipt.result.complete { remember(receipt) }
    }
}
