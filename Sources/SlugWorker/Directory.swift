import Foundation
import SlugWire
import FrameReviewMetadata
import CSlugPlatform
#if os(Linux)
import Glibc
#else
import Darwin
#endif

func digest(_ data: Data) throws -> String {
    var value = [UInt8](repeating: 0, count: 32)
    guard data.withUnsafeBytes({ slug_digest($0.baseAddress, $0.count, &value) }) == 1 else {
        throw RemoteError("Verification unavailable.")
    }
    return Data(value).base64EncodedString()
}

func check(_ result: Int32) throws {
    if result < 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}

extension ServerVolume {
    func fileRevision(_ state: stat) -> String {
        #if os(Linux)
        let m = state.st_mtim, c = state.st_ctim
        #else
        let m = state.st_mtimespec, c = state.st_ctimespec
        #endif
        return "\(identity(state)):\(state.st_size):\(m.tv_sec):\(m.tv_nsec):\(c.tv_sec):\(c.tv_nsec)"
    }

    fileprivate func file(_ name: String, _ state: stat) -> RemoteFile? {
        guard state.st_dev == device, state.st_mode & S_IFMT == S_IFREG, state.st_nlink == 1, state.st_size >= 0,
              let kind = MediaFileKind.from(extension: (name as NSString).pathExtension) else { return nil }
        #if os(Linux)
        let m = state.st_mtim
        let created: Date? = nil
        #else
        let m = state.st_mtimespec
        let birth = state.st_birthtimespec
        let created = birth.tv_sec > 0 ? Date(timeIntervalSince1970: Double(birth.tv_sec) + 1e-9 * Double(birth.tv_nsec)) : nil
        #endif
        let revision = fileRevision(state)
        return RemoteFile(name: name, kind: kind, revision: revision, bytes: Int64(state.st_size),
                          modified: Date(timeIntervalSince1970: Double(m.tv_sec) + 1e-9 * Double(m.tv_nsec)), created: created)
    }
}

/// A read batch retains only the pinned directory handle. Each image and
/// sidecar is opened separately, with its own cursor and revision check.
protocol DirectoryReading {
    var volume: ServerVolume { get }
    var handle: FileHandle { get }
}

struct PhotoReader: DirectoryReading, Sendable {
    let handle: FileHandle
    let volume: ServerVolume

    init(_ owner: Directory) {
        handle = owner.handle
        volume = owner.volume
    }
}

/// Resolve every component from the pinned directory, including on a cache hit.
/// A missing mount or a link must not silently switch archives.
final class Directory: DirectoryReading {
    let root: URL
    let rootID: String
    let volume: ServerVolume
    let path: [String]
    let handle: FileHandle
    let dirID: String
    let ancestors: [String]
    let relativeFolder: [String]
    let index: Index

    static func identifier(_ root: URL) throws -> String {
        try ServerVolume.identifier(root.path)
    }

    init(root: URL, expected: String, path: [String], relativeFolder: [String] = [], index: Index? = nil) throws {
        guard path.count <= 64 && path.allSatisfy(SlugWire.isLeaf) else { throw RemoteError("Invalid folder.") }
        self.root = root
        rootID = expected
        self.path = path
        let flags = O_DIRECTORY | O_NOFOLLOW | O_RDONLY | O_CLOEXEC
        let initial = open(root.path, flags)
        try check(initial)
        var current = FileHandle(fileDescriptor: initial, closeOnDealloc: true)
        var state = stat()
        try check(fstat(initial, &state))
        volume = try ServerVolume(fd: initial, state: state)
        guard volume.identity(state) == expected else { throw RemoteError("The configured archive is unavailable.") }
        let device = state.st_dev
        var parents = [String]()
        for name in path {
            parents.append(volume.identity(state))
            let next = openat(current.fileDescriptor, name, flags)
            try check(next)
            current = FileHandle(fileDescriptor: next, closeOnDealloc: true)
            try check(fstat(next, &state))
            guard state.st_dev == device else { throw RemoteError("Nested volumes are unavailable.") }
        }
        handle = current
        dirID = volume.identity(state)
        ancestors = parents
        self.relativeFolder = relativeFolder
        if let index, index.identity != dirID { throw XMPStoreError.sourceChanged }
        self.index = index ?? Index(identity: dirID)
    }

    func confirm() throws {
        let current = try Directory(root: root, expected: rootID, path: path)
        guard current.dirID == dirID else { throw XMPStoreError.sourceChanged }
    }

    struct Membership: Equatable {
        let seconds, nanos, change, changeNanos: Int
    }
    /// Keep the checks for an issued folder without keeping a descriptor
    /// open for every directory on a recursive Contact Sheet.
    final class Index {
        let identity: String
        fileprivate var listed: [String: RemotePhoto] = [:]
        fileprivate(set) var childIDs: [String: String] = [:]
        fileprivate var membership: Membership?
        // Validation can refresh membership during a save. Only a listing
        // delivered to the browser advances the separate observation cursor.
        fileprivate var observed: Membership?
        fileprivate var observedNames = [String]()
        fileprivate var nextCheck = 0
        var count: Int { observedNames.count }

        init(identity: String) { self.identity = identity }

        func adopt(_ refreshed: Index) {
            listed = refreshed.listed
            childIDs = refreshed.childIDs
            membership = refreshed.membership
            observed = refreshed.observed
            observedNames = refreshed.observedNames
            nextCheck = 0
        }
    }
    private(set) var listingCount = 0
    static let revisionBatch = 256

    func stamp() throws -> Membership {
        var st = stat()
        try check(fstat(fd, &st))
        #if os(Linux)
        let m = st.st_mtim, c = st.st_ctim
        #else
        let m = st.st_mtimespec, c = st.st_ctimespec
        #endif
        return Membership(seconds: Int(m.tv_sec), nanos: Int(m.tv_nsec), change: Int(c.tv_sec), changeNanos: Int(c.tv_nsec))
    }

    func observe(_ folder: RemoteFolder) {
        index.observed = index.membership
        index.observedNames = folder.photos.map(\.name)
        index.nextCheck = 0
    }

    /// Directory timestamps catch arrivals, removals and renames. For editors
    /// that overwrite a file in place, check the focused group and rotate
    /// through the open folder. Never open image data or visit a child folder.
    func hasChanges(priority: [RemotePhoto], limit: Int = Directory.revisionBatch) throws -> Bool {
        guard try stamp() == index.observed else { return true }
        func changed(_ photo: RemotePhoto) -> Bool {
            photo.files.contains { (try? info($0.name)) != $0 }
        }
        if priority.contains(where: changed) { return true }
        for _ in 0..<min(limit, index.observedNames.count) {
            let name = index.observedNames[index.nextCheck]
            index.nextCheck = (index.nextCheck + 1) % index.observedNames.count
            guard let photo = index.listed[name] else { return true }
            if !priority.contains(where: { $0.id == photo.id }), changed(photo) { return true }
        }
        return false
    }

    func updatedListing(priority: [RemotePhoto]) throws -> RemoteFolder? {
        guard try hasChanges(priority: priority) else { return nil }
        // A burst can change the listing while readdir is walking it. Keep the
        // previous rows until the next heartbeat can read a consistent listing.
        index.observed = nil
        do {
            let folder = try listing()
            observe(folder)
            return folder
        } catch XMPStoreError.sourceChanged {
            try confirm()
            return nil
        } catch let error as POSIXError where error.code == .ENOENT {
            try confirm()
            return nil
        }
    }

    private func row(_ group: CaptureGroup<RemoteFile>) throws -> RemotePhoto? {
        let images = group.images.sorted { $0.kind == .raw && $1.kind != .raw }
        guard let primary = images.first else { return nil }
        let id = try digest(Data((dirID + "/" + primary.name + "/" + primary.revision).utf8))
        return RemotePhoto(id: id, files: images + group.companions, ambiguous: group.ambiguous, relativeFolder: relativeFolder)
    }

    func capture(from files: [RemoteFile]) throws -> RemotePhoto {
        let groups = CaptureGroup.photos(in: files.sorted { $0.name < $1.name })
        guard groups.count == 1, let value = try row(groups[0]), !value.ambiguous,
              value.files.count == files.count else { throw XMPStoreError.sourceChanged }
        return value
    }

    func noteRename(_ old: RemotePhoto, to new: RemotePhoto) throws {
        index.listed.removeValue(forKey: old.name)
        index.listed[new.name] = new
        index.membership = try stamp()
    }

    func noteRemoval(_ photo: RemotePhoto, from before: Membership, to after: Membership) {
        guard index.membership == before, index.listed[photo.name] == photo else { return }
        index.listed.removeValue(forKey: photo.name)
        index.membership = after
    }

    func validate(_ photo: RemotePhoto) throws {
        if try stamp() != index.membership { _ = try listing() }
        guard !photo.ambiguous, index.listed[photo.name] == photo else { throw XMPStoreError.sourceChanged }
        for item in photo.files {
            guard try info(item.name) == item else { throw XMPStoreError.sourceChanged }
        }
    }

    /// A checked duplicate cannot change any other photo's ownership.
    /// Reuse the original membership for the remaining source validations,
    /// but leave the independent observer behind until the browser catches up.
    func didDuplicate(from before: Membership, to after: Membership) {
        if index.membership == before { index.membership = after }
    }

    /// Advance identity only from our own verified publication, never a filename match on failure.
    func published(_ edit: Change, in photo: RemotePhoto) throws -> RemotePhoto {
        var files = photo.files.filter { $0.name != edit.name }
        if edit.after != nil {
            guard let file = try info(edit.name) else { throw XMPStoreError.sourceChanged }
            files.append(file)
        }
        let groups = CaptureGroup.photos(in: files.sorted { $0.name < $1.name })
        guard groups.count == 1, let updated = try row(groups[0]), !updated.ambiguous,
              updated.name == photo.name else { throw XMPStoreError.sourceChanged }
        index.listed[updated.name] = updated
        index.membership = try stamp()
        return updated
    }

    static func precedes(_ lhs: RemotePhoto, _ rhs: RemotePhoto) -> Bool {
        let order = lhs.name.localizedStandardCompare(rhs.name)
        return order == .orderedSame ? lhs.name < rhs.name : order == .orderedAscending
    }

    func forEachEntry(_ visit: (String, stat) throws -> Void) throws {
        try Self.entries(in: fd, includingHidden: false, visit)
    }

    static func entries(in fd: Int32, includingHidden: Bool, _ visit: (String, stat) throws -> Void) throws {
        var names = Set<String>()
        try forEachName(in: fd, requireValidName: includingHidden) { name in
            if name == "." || name == ".." || (!includingHidden && !SlugWire.isLeaf(name)) { return }
            guard names.insert(name).inserted else { throw RemoteError("Ambiguous Unicode filenames.") }
            var info = stat()
            try check(fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW))
            try visit(name, info)
        }
    }

    /// Reopen "." for an independent offset. A duplicate or move must see
    /// even hidden entries. A listing may skip names it cannot represent.
    static func forEachName(in fd: Int32, requireValidName: Bool, _ visit: (String) throws -> Void) throws {
        let streamFD = openat(fd, ".", O_DIRECTORY | O_RDONLY | O_CLOEXEC)
        try check(streamFD)
        guard let stream = fdopendir(streamFD) else { close(streamFD); throw RemoteError("Cannot open folder.") }
        defer { closedir(stream) }
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                if errno != 0 { try check(-1) }
                break
            }
            guard let name = withUnsafeBytes(of: &entry.pointee.d_name, { bytes in
                String(validatingCString: bytes.baseAddress!.assumingMemoryBound(to: CChar.self))
            }) else {
                if requireValidName { throw RemoteError("The folder contains a filename Slug cannot read.") }
                continue
            }
            try visit(name)
        }
    }

    /// The sidebar and destination picker need immediate folders only.
    func childFolders() throws -> [String] {
        var current = stat()
        try check(fstat(fd, &current))
        var children = [String: String]()
        try forEachEntry { name, entry in
            if entry.st_mode & S_IFMT == S_IFDIR && entry.st_dev == current.st_dev {
                children[name] = volume.identity(entry)
            }
        }
        try confirm()
        index.childIDs = children
        return children.keys.sorted()
    }

    func listing(recursive: Bool = false) throws -> RemoteFolder {
        listingCount += 1
        let started = try stamp()
        var directoryState = stat()
        try check(fstat(fd, &directoryState))
        var childIDs = [String: String]()
        var children = [String](), groups = [String: [RemoteFile]](), blocked = Set<String>()
        try forEachEntry { name, info in
            if info.st_mode & S_IFMT == S_IFDIR {
                if !recursive || info.st_dev == directoryState.st_dev { children.append(name) }
                if info.st_dev == directoryState.st_dev { childIDs[name] = volume.identity(info) }
            } else if MediaFileKind.from(extension: (name as NSString).pathExtension) != nil {
                let key = MediaFileKind.captureStem(name as NSString).lowercased()
                if let member = volume.file(name, info) { groups[key, default: []].append(member) }
                else { blocked.insert(key) }
            }
        }
        var photos = [RemotePhoto]()
        for (stem, files) in groups where !blocked.contains(stem) {
            let ordered = files.sorted { $0.name < $1.name }
            for group in CaptureGroup.photos(in: ordered) {
                if let photo = try row(group) { photos.append(photo) }
            }
        }
        photos.sort(by: Self.precedes)
        children.sort()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let fingerprint = try digest(encoder.encode(photos) + encoder.encode(children) + Data(dirID.utf8))
        try confirm()
        guard try stamp() == started else { throw XMPStoreError.sourceChanged }
        index.listed = Dictionary(uniqueKeysWithValues: photos.map { ($0.name, $0) })
        index.membership = started
        index.childIDs = childIDs
        return RemoteFolder(path: path, children: children, photos: photos, revision: fingerprint)
    }

}

extension DirectoryReading {
    func info(_ name: String, parked: UUID? = nil, in fd: Int32) throws -> RemoteFile? {
        guard SlugWire.isLeaf(name) else { throw RemoteError("Invalid file name.") }
        var st = stat()
        if fstatat(fd, Directory.copyName(name, parked: parked), &st, AT_SYMLINK_NOFOLLOW) < 0 {
            if errno == ENOENT { return nil }
            try check(-1)
        }
        guard let item = volume.file(name, st) else { throw RemoteError("Not a private regular photo file.") }
        return item
    }

    var fd: Int32 { handle.fileDescriptor }

    func info(_ name: String, parked: UUID? = nil) throws -> RemoteFile? {
        try info(name, parked: parked, in: fd)
    }

    func hasManifest(_ name: String) throws -> Bool {
        for candidate in MetadataWritePolicy.manifestNames(for: name) {
            var state = stat()
            if fstatat(fd, candidate, &state, AT_SYMLINK_NOFOLLOW) == 0 { return true }
            if errno != ENOENT && errno != ENAMETOOLONG { try check(-1) }
        }
        return false
    }

    func openFile(_ item: RemoteFile) throws -> FileHandle {
        guard SlugWire.isLeaf(item.name) else { throw RemoteError("Invalid file.") }
        let n = openat(fd, item.name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        try check(n)
        let result = FileHandle(fileDescriptor: n, closeOnDealloc: true)
        var st = stat()
        try check(fstat(n, &st))
        guard volume.file(item.name, st)?.revision == item.revision else { throw XMPStoreError.sourceChanged }
        return result
    }

    func contents(_ item: RemoteFile, limit: Int) throws -> Data {
        guard item.bytes <= limit else { throw XMPStoreError.tooLarge }
        let input = try openFile(item)
        let bytes = try input.read(upToCount: Int(item.bytes) + 1) ?? Data()
        guard bytes.count == item.bytes, try info(item.name)?.revision == item.revision else {
            throw XMPStoreError.sourceChanged
        }
        return bytes
    }

}

extension Directory {
    func requireWriteAccess(_ item: RemoteFile) throws {
        let source = try openFile(item)
        guard slug_can_replace(source.fileDescriptor) == 1 else {
            throw RemoteError("No write access to \(item.name).")
        }
    }

    /// Keep the previous file until the replacement and directory are durable.
    func publish(_ name: String, replacing old: RemoteFile?, with bytes: Data?,
                 syncBeforeExchange: (FileHandle?) throws -> Void,
                 verify: (Data) throws -> Void) throws {
        try confirm()
        guard slug_supported_volume(fd) != 0, try info(name)?.revision == old?.revision else {
            throw XMPStoreError.sourceChanged
        }
        let input = try old.map(openFile)
        let stage = ".slug-\(UUID().uuidString)"
        if let bytes {
            var named = true
            #if os(Linux)
            if let input, slug_use_host_acl(input.fileDescriptor) != 0 { named = false }
            let out = named ? openat(fd, stage, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                            : slug_open_unnamed(fd)
            #else
            let out = openat(fd, stage, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            #endif
            try check(out)
            let staged = FileHandle(fileDescriptor: out, closeOnDealloc: true)
            do {
                try staged.write(contentsOf: bytes)
                if let input {
                    let status = slug_attributes(out, input.fileDescriptor, old?.kind == .xmp ? 0 : 1)
                    if status == SLUG_ACL_ERROR {
                        throw RemoteError("Slug Server could not preserve the access permissions on \(name). The file is unchanged.")
                    }
                    guard status == 0 else {
                        throw RemoteError("Slug Server could not preserve the file attributes of \(name). The file is unchanged.")
                    }
                }
                #if os(Linux)
                if !named {
                    try check(slug_link_unnamed(fd, out, stage))
                    named = true
                }
                #endif
                try syncBeforeExchange(staged)
                try staged.seek(toOffset: 0)
                guard let readback = try staged.readToEnd(), readback == bytes else { throw XMPStoreError.invalidPacket }
                try verify(readback)
                try staged.close()
                try confirm()
                guard try info(name)?.revision == old?.revision else { throw XMPStoreError.sourceChanged }
                try check(slug_exchange(fd, stage, name, old == nil ? 0 : 1))
            } catch {
                if named { unlinkat(fd, stage, 0) }
                throw error
            }
        } else {
            guard old?.kind == .xmp, let input, slug_can_replace(input.fileDescriptor) == 1 else {
                throw XMPStoreError.invalidLocation
            }
            try syncBeforeExchange(nil)
            try check(slug_exchange(fd, name, stage, 0))
        }
        // After publication, leave a displaced file in place on an ambiguous failure.
        if let input {
            var original = stat(), displaced = stat()
            try check(fstat(input.fileDescriptor, &original))
            try check(fstatat(fd, stage, &displaced, AT_SYMLINK_NOFOLLOW))
            guard original.st_dev == displaced.st_dev, original.st_ino == displaced.st_ino, displaced.st_nlink == 1 else {
                try check(slug_exchange(fd, stage, name, bytes == nil ? 0 : 1))
                throw XMPStoreError.sourceChanged
            }
        }
        if let bytes {
            try check(fsync(fd))
            guard let published = try info(name),
                  try contents(published, limit: bytes.count) == bytes else { throw XMPStoreError.invalidPacket }
        } else if try info(name) != nil { throw XMPStoreError.sourceChanged }
        // Removing a sidecar has no replacement to make durable. The synced
        // intent holds its entire contents for Redo. Commit the checked move
        // and unlink together before verifying this removal in the log.
        if input != nil {
            try check(unlinkat(fd, stage, 0))
            try check(fsync(fd))
        }
    }
}
