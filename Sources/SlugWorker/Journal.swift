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
        var tail = 0
        if a.count != b.count {
            let end = min(a.count, b.count)
            while end - tail >= 4096,
                  a[(a.count-tail-4096)..<(a.count-tail)] == b[(b.count-tail-4096)..<(b.count-tail)] {
                tail += 4096
            }
        }
        suffix = tail
        var saved = [Region](), total = 0
        for start in stride(from: 0, to: a.count - tail, by: 4096) {
            let end = min(start + 4096, a.count - tail)
            if end <= b.count && a[start..<end] == b[start..<end] { continue }
            total += end - start
            guard total <= 16 << 20 else { throw RemoteError("The reversible metadata change is too large.") }
            saved.append(Region(offset: start, original: a.subdata(in: start..<end)))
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
                guard part.offset >= 0, part.offset <= bytes.count - part.original.count else {
                    throw XMPStoreError.invalidPacket
                }
                bytes.replaceSubrange(part.offset..<(part.offset + part.original.count), with: part.original)
            }
            guard try digest(bytes) == beforeDigest else { throw XMPStoreError.sourceChanged }
            result = bytes
        }
        return Directory.Change(name: name, file: file, before: data, after: result)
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
}

final class Journal {
    let url: URL
    let handle: FileHandle
    private(set) var writable = false

    // A verified Undo can change ctime, or replace an image inode while
    // restoring its original bytes. Track only these proven transitions.
    private var restored = [String: String]()

    func restored(_ original: String, to current: String) {
        if original != current { restored[original] = current }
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
        tryWriteAccess(directory: directory)
    }

    /// The original, pinned receipts directory remains the only authority.
    /// Never infer ownership from a clock or remove another session's lock.
    @discardableResult
    func tryWriteAccess(directory: Directory) -> Bool {
        if !writable {
            writable = slug_supported_volume(directory.fd) == 1 && slug_lock(handle.fileDescriptor) == 0
        }
        return writable
    }

    func lookup(_ id: UUID) throws -> Receipt? {
        let flags = O_RDONLY | O_NOFOLLOW | O_CLOEXEC
        var fd = openat(handle.fileDescriptor, id.uuidString + ".json", flags)
        if fd < 0 && errno == ENOENT { fd = openat(handle.fileDescriptor, id.uuidString + ".trash", flags) }
        if fd < 0 && errno == ENOENT { return nil }
        guard fd >= 0 else { throw RemoteError("The receipt cannot be read.") }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let receipt = try JSONDecoder().decode(Receipt.self, from: input.readToEnd() ?? Data())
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
    }
}
