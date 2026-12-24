import CryptoKit
import Darwin
import Dispatch
import Foundation
import FrameReviewMetadata
import os

struct FileTimestamp: Codable, Equatable {
    let seconds: Int
    let nanoseconds: Int

    init(_ time: timespec) {
        seconds = time.tv_sec
        nanoseconds = time.tv_nsec
    }

    var raw: timespec { timespec(tv_sec: seconds, tv_nsec: nanoseconds) }
}

struct FileIdentity: Codable, Equatable {
    let inode: UInt64
    let created: FileTimestamp

    init(_ state: stat) {
        inode = state.st_ino
        created = FileTimestamp(state.st_birthtimespec)
    }
}

struct FileVersion: Codable, Equatable {
    let identity: FileIdentity
    let byteCount: Int64
    let modified: FileTimestamp
    let changed: FileTimestamp

    init(state: stat, url: URL) throws {
        guard state.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
            throw FileOperationError.unavailable(url, "The selection is not a regular file.")
        }
        identity = FileIdentity(state)
        byteCount = state.st_size
        modified = FileTimestamp(state.st_mtimespec)
        changed = FileTimestamp(state.st_ctimespec)
    }

    static func read(_ url: URL) throws -> FileVersion {
        try read(url, matching: nil)
    }

    static func read(_ url: URL, matching reviewed: PhotoFile?) throws -> FileVersion {
        var state = stat()
        guard lstat(url.path, &state) == 0 else {
            if reviewed != nil, errno == ENOENT || errno == ENOTDIR {
                throw FileOperationError.changedRenameSelection(url)
            }
            throw ioError(url)
        }
        // Bind the frozen review identity and the worker's persisted version to the same filesystem observation.
        if let reviewed {
            guard state.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
                  PhotoFile(url: url, kind: reviewed.kind, fileState: state).revision == reviewed.revision else {
                throw FileOperationError.changedRenameSelection(url)
            }
        }
        return try FileVersion(state: state, url: url)
    }

    static func readIfPresent(_ url: URL) throws -> FileVersion? {
        var state = stat()
        if lstat(url.path, &state) == 0 { return try FileVersion(state: state, url: url) }
        let code = errno
        if code == ENOENT { return nil }
        throw ioError(url, code)
    }

    func matchesAfterRename(_ original: FileVersion) -> Bool {
        identity == original.identity && byteCount == original.byteCount && modified == original.modified
    }

    // Only a copy can substitute different bytes for this file. Reuse its
    // verified checksum when ctime is the sole difference in the receipt.
    func checkHistoryDigest(_ digest: String?, at url: URL) throws {
        guard let digest else { return }
        let file = try ReadFile(url: url)
        guard file.version == self, try file.consume(overlapHashing: true) == digest else {
            throw FileOperationError.changed(url)
        }
    }
}

final class JobDirectory {
    func historyVersion(of expected: PhotoFile, digest: String?, priorStatusChanged: Bool = false) throws -> FileVersion {
        let url = expected.url
        guard let current = try version(url.lastPathComponent) else { throw FileOperationError.changed(url) }
        let file = PhotoFile(url: url, kind: expected.kind, version: current, device: device)
        guard file.matchesAfterMove(expected) else { throw FileOperationError.changed(url) }
        if priorStatusChanged || file != expected { try current.checkHistoryDigest(digest, at: url) }
        return current
    }

    let url: URL
    let descriptor: Int32
    let identity: FileIdentity
    let device: Int32
    let volumeUUID: String?
    let caseSensitive: Bool
    let canPublish: Bool

    static let maximumCompanionSuffixUnits = PhotoFile.Kind.extensions.map { $0.utf16.count }.max() ?? 0

    convenience init(url: URL, writable: Bool, resolvingLinks: Bool = true) throws {
        guard url.isFileURL else { throw FileOperationError.unavailable(url, "Choose a local folder.") }
        let resolved = resolvingLinks ? url.resolvingSymlinksInPath() : url
        let descriptor = open(resolved.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        try self.init(resolvedURL: resolved, descriptor: descriptor, writable: writable)
    }

    private init(resolvedURL resolved: URL, descriptor: Int32, writable: Bool) throws {
        guard descriptor >= 0 else { throw ioError(resolved) }
        do {
            var status = stat()
            guard fstat(descriptor, &status) == 0 else { throw ioError(resolved) }
            var fs = statfs()
            guard fstatfs(descriptor, &fs) == 0 else { throw ioError(resolved) }
            let fileSystem = withUnsafeBytes(of: fs.f_fstypename) { bytes in
                String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
            }
            let values = try resolved.resourceValues(forKeys: [
                .volumeUUIDStringKey, .volumeSupportsExclusiveRenamingKey, .volumeSupportsCaseSensitiveNamesKey,
            ])
            canPublish = fileSystem == "apfs" && fs.f_flags & UInt32(MNT_RDONLY) == 0
                && values.volumeSupportsExclusiveRenaming == true
            if writable && !canPublish { throw FileOperationError.requiresAPFS(resolved) }
            self.url = resolved
            self.descriptor = descriptor
            identity = FileIdentity(status)
            device = status.st_dev
            volumeUUID = values.volumeUUIDString
            caseSensitive = values.volumeSupportsCaseSensitiveNames ?? true
        } catch {
            _ = close(descriptor)
            throw error
        }
    }

    deinit { _ = close(descriptor) }

    func openSubfolderIfPresent(_ name: String, writable: Bool = true) throws -> JobDirectory? {
        try checkPathIdentity()
        let child = url.appendingPathComponent(name, isDirectory: true)
        let descriptor = openat(self.descriptor, name, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        if descriptor < 0, errno == ENOENT { return nil }
        guard descriptor >= 0 else { throw ioError(child) }
        let actualChild: URL
        do {
            let physicalParent = try Self.descriptorURL(self.descriptor, directory: url)
            let physicalChild = try Self.descriptorURL(descriptor, directory: child)
            guard physicalChild.deletingLastPathComponent().path == physicalParent.path else {
                throw FileOperationError.changed(child)
            }
            // Anchor the kernel's actual leaf spelling under the pinned parent's reviewed path.
            actualChild = url.appendingPathComponent(physicalChild.lastPathComponent, isDirectory: true)
        } catch {
            _ = close(descriptor)
            throw error
        }
        let folder = try JobDirectory(resolvedURL: actualChild, descriptor: descriptor, writable: writable)
        guard folder.device == device, let current = try state(name), FileIdentity(current) == folder.identity else {
            throw FileOperationError.changed(child)
        }
        try checkPathIdentity()
        try folder.checkPathIdentity()
        return folder
    }

    static func descriptorURL(_ descriptor: Int32, directory: URL) throws -> URL {
        var path = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard fcntl(descriptor, F_GETPATH, &path) == 0 else { throw ioError(directory) }
        return path.withUnsafeBufferPointer {
            URL(fileURLWithFileSystemRepresentation: $0.baseAddress!, isDirectory: true, relativeTo: nil)
        }
    }

    func createSubfolder(_ name: String) throws -> JobDirectory {
        let destination = url.appendingPathComponent(name, isDirectory: true)
        if try contains(name) { throw FileOperationError.duplicateDestination(destination) }
        let staging = ".frame-review-folder-\(UUID().uuidString)"
        guard mkdirat(descriptor, staging, 0o777) == 0 else { throw ioError(destination) }
        var cleanup: (String, FileIdentity)?
        defer {
            if let (leaf, identity) = cleanup { removeEmptySubfolder(leaf, identity: identity) }
        }
        guard let stagedState = try state(staging), stagedState.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else {
            throw FileOperationError.changed(destination)
        }
        let created = FileIdentity(stagedState)
        cleanup = (staging, created)
        guard let staged = try openSubfolderIfPresent(staging), staged.identity == created else {
            throw FileOperationError.changed(destination)
        }
        try move(staging, to: name, expectedSource: staged.identity)
        cleanup = (name, created)
        guard let opened = try openSubfolderIfPresent(name), opened.identity == created,
              opened.url.path == destination.path else {
            throw FileOperationError.changed(destination)
        }
        try sync()
        try opened.checkPathIdentity()
        cleanup = nil
        return opened
    }

    /// Cleanup can only unlink the single-link file we still hold open.
    func removePrivateFile(_ url: URL, opened file: Int32) throws {
        try checkPathIdentity()
        let name = url.lastPathComponent
        guard let current = try state(name) else { return }
        var opened = stat()
        guard fstat(file, &opened) == 0 else { throw ioError(url) }
        guard current.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              current.st_dev == opened.st_dev, FileIdentity(current) == FileIdentity(opened),
              current.st_nlink == 1, opened.st_nlink == 1 else { throw FileOperationError.changed(url) }
        guard unlinkat(descriptor, name, 0) == 0 else { throw ioError(url) }
        try sync()
    }

    func removeEmptySubfolder(_ name: String, identity: FileIdentity) {
        // Cleanup stays relative to the pinned parent, even if a lookup by its old path would fail.
        guard let current = try? state(name), current.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
              FileIdentity(current) == identity else { return }
        if unlinkat(descriptor, name, AT_REMOVEDIR) == 0 { try? sync() }
    }

    func contains(_ name: String, distinctFrom other: String? = nil) throws -> Bool {
        try state(name, distinctFrom: other) != nil
    }

    func version(_ name: String, distinctFrom other: String? = nil) throws -> FileVersion? {
        guard let state = try state(name, distinctFrom: other) else { return nil }
        return try FileVersion(state: state, url: url.appendingPathComponent(name))
    }

    func regularState(_ name: String) throws -> stat? {
        guard let state = try state(name), state.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { return nil }
        return state
    }

    func forEachLeaf(requiringValidNames: Bool = false, _ visit: (String) throws -> Void) throws {
        // Open an independent cursor without following a possibly changed path to this directory.
        let listing = openat(descriptor, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard listing >= 0 else { throw ioError(url) }
        guard let entries = fdopendir(listing) else {
            let code = errno
            _ = close(listing)
            throw ioError(url, code)
        }
        defer { _ = closedir(entries) }
        while true {
            errno = 0
            guard let entry = readdir(entries) else {
                if errno != 0 { throw ioError(url) }
                break
            }
            let nameLength = Int(entry.pointee.d_namlen)
            let leaf = withUnsafeBytes(of: entry.pointee.d_name) { bytes in
                String(bytes: bytes.prefix(nameLength), encoding: .utf8)
            }
            if let leaf { try visit(leaf) }
            else if requiringValidNames { throw FileOperationError.unavailable(url, "A filename could not be read.") }
        }
    }

    func captureStem(_ leaf: String) -> String? {
        Self.captureStem(leaf, caseSensitive: caseSensitive)
    }

    /// A dedicated XMP follows only its named image. A stem-only XMP or
    /// adjustment may belong to a camera photo beside a developed image.
    func isIndependentNeighbor(_ candidate: String, of leaf: String) throws -> Bool {
        let a = candidate as NSString
        let b = leaf as NSString
        let firstScoped = PhotoFile.Kind.isDevelopedImageSidecar(a)
        let secondScoped = PhotoFile.Kind.isDevelopedImageSidecar(b)
        let first = firstScoped ? a.deletingPathExtension : candidate
        let second = secondScoped ? b.deletingPathExtension : leaf
        if PhotoFile.Kind.areIndependentImages(first, second) { return true }
        let firstKind = PhotoFile.Kind.from(extension: a.pathExtension)
        let secondKind = PhotoFile.Kind.from(extension: b.pathExtension)
        if firstScoped || secondScoped {
            if firstScoped && secondScoped { return !matches(first, second) }
            let otherKind = firstScoped ? secondKind : firstKind
            if otherKind == .xmp || otherKind == .adjustment { return true }
            return otherKind?.isImage == true && !matches(first, second)
        }
        let image: String
        if firstKind == .raster && (secondKind == .xmp || secondKind == .adjustment) { image = first }
        else if secondKind == .raster && (firstKind == .xmp || firstKind == .adjustment) { image = second }
        else { return false }
        guard let stem = captureStem(image) else { return false }
        var found = false
        try forEachOtherCompanion(of: image, stem: stem) { sibling in
            if PhotoFile.Kind.areIndependentImages(image, sibling), try regularState(sibling) != nil { found = true }
        }
        return found
    }

    static func captureStem(_ leaf: String, caseSensitive: Bool) -> String? {
        let name = leaf as NSString
        guard !leaf.hasPrefix("."), PhotoFile.Kind.from(extension: name.pathExtension) != nil else { return nil }
        return PhotoLibrary.identifierComponent(PhotoFile.Kind.captureStem(name), caseSensitive: caseSensitive)
    }

    func forEachOtherCompanion(of leaf: String, stem: String, _ visit: (String) throws -> Void) throws {
        let name = leaf as NSString
        if PhotoFile.Kind.isDevelopedImageSidecar(name) {
            try visit(name.deletingPathExtension)
            return
        }
        if PhotoFile.Kind.from(extension: name.pathExtension) == .raster {
            for ext in PhotoFile.Kind.companionExtensions(caseSensitive: caseSensitive) where ext.lowercased() == "xmp" {
                let sidecar = leaf + "." + ext
                if sidecar.utf8.count <= Int(NAME_MAX) { try visit(sidecar) }
            }
        }
        let basename = name.deletingPathExtension.precomposedStringWithCanonicalMapping
        // A shorter folded alias can fit when appending a suffix would exceed APFS's name limit.
        let stemUnits = max(basename.utf16.count, stem.utf16.count)
        if stemUnits + 1 + Self.maximumCompanionSuffixUnits > Int(NAME_MAX) {
            try forEachLeaf { candidate in
                if captureStem(candidate) == stem, !matches(candidate, leaf) {
                    try visit(candidate)
                }
            }
        } else {
            let ownSuffix = caseSensitive ? name.pathExtension : name.pathExtension.lowercased()
            let prefix = basename + "."
            for suffix in PhotoFile.Kind.companionExtensions(caseSensitive: caseSensitive) {
                let candidate = prefix + suffix
                if suffix == ownSuffix, matches(candidate, leaf) { continue }
                try visit(candidate)
            }
        }
    }

    func matches(_ lhs: String, _ rhs: String) -> Bool {
        normalizedName(lhs) == normalizedName(rhs)
    }

    func normalizedName(_ name: String) -> String {
        PhotoLibrary.identifierComponent(name, caseSensitive: caseSensitive)
    }

    func state(_ name: String, distinctFrom other: String? = nil) throws -> stat? {
        var state = stat()
        if fstatat(descriptor, name, &state, AT_SYMLINK_NOFOLLOW) == 0 {
            // Both spellings resolve on case-insensitive APFS. Only the recorded leaf has been published.
            if let other, !caseSensitive, name != other, matches(name, other) {
                let recorded = try PhotoLibrary.recordedCaptureMemberName(name, directory: url, descriptor: descriptor)
                if recorded == other { return nil }
                guard recorded == name else { throw FileOperationError.changed(url.appendingPathComponent(name)) }
            }
            return state
        }
        let code = errno
        if code == ENOENT { return nil }
        throw ioError(url.appendingPathComponent(name), code)
    }

    func move(_ source: String, to destination: String, expectedSource: FileIdentity? = nil, in target: JobDirectory? = nil) throws {
        try checkPathIdentity()
        try target?.checkPathIdentity()
        try (target ?? self).receive(source, from: descriptor, at: url.appendingPathComponent(source),
                                     as: destination, expected: expectedSource)
    }

    /// macOS may grant access to the returned item without granting access to all of Trash.
    func restore(_ item: URL, as destination: String, expected: FileIdentity) throws {
        try checkPathIdentity()
        guard item.isFileURL else { throw FileOperationError.invalidRecipe }
        try receive(item.path, from: AT_FDCWD, at: item, as: destination, expected: expected)
    }

    private func receive(_ source: String, from directory: Int32, at sourceURL: @autoclosure () -> URL,
                         as destination: String, expected: FileIdentity?) throws {
        if let expected {
            var current = stat()
            guard fstatat(directory, source, &current, AT_SYMLINK_NOFOLLOW) == 0,
                  current.st_dev == device, FileIdentity(current) == expected else { throw FileOperationError.changed(sourceURL()) }
        }
        guard renameatx_np(directory, source, descriptor, destination, UInt32(RENAME_EXCL)) == 0 else {
            let code = errno
            let path = url.appendingPathComponent(destination)
            if code == EEXIST { throw FileOperationError.duplicateDestination(path) }
            throw ioError(path, code)
        }
    }

    func exchange(_ source: String, _ incoming: FileVersion, with destination: String, _ replaced: FileVersion) throws {
        let path = url.appendingPathComponent(destination)
        try checkPathIdentity()
        guard try version(source) == incoming else { throw FileOperationError.unverified(path) }
        guard try version(destination) == replaced else { throw FileOperationError.changed(path) }
        guard renameatx_np(descriptor, source, descriptor, destination, UInt32(RENAME_SWAP)) == 0 else { throw ioError(path) }
        guard try version(source)?.matchesAfterRename(replaced) == true else {
            // Give an unexpected file back its original name while the incoming inode is still ours.
            if try version(destination)?.matchesAfterRename(incoming) == true {
                _ = renameatx_np(descriptor, source, descriptor, destination, UInt32(RENAME_SWAP))
                try? sync()
            }
            throw FileOperationError.changed(path)
        }
    }

    func checkPathIdentity() throws {
        var live = stat()
        guard lstat(url.path, &live) == 0, FileIdentity(live) == identity, live.st_dev == device else {
            throw FileOperationError.changed(url)
        }
    }

    func checkWritableMount() throws {
        var fs = statfs()
        guard fstatfs(descriptor, &fs) == 0 else { throw ioError(url) }
        guard fs.f_flags & UInt32(MNT_RDONLY) == 0 else { throw FileOperationError.requiresAPFS(url) }
    }

    func sync() throws {
        if let code = syncDirectoryDescriptor(descriptor) { throw ioError(url, code) }
    }

    func checkCaptureOne() throws {
        try checkCaptureOneSettings()
        if try containsCaptureOneCatalog() {
            throw FileOperationError.dirtyCaptureOneFolder(url)
        }
    }

    func checkCaptureOneSettings() throws {
        if try contains("CaptureOne") {
            throw FileOperationError.dirtyCaptureOneFolder(url)
        }
    }

    func containsCaptureOneCatalog() throws -> Bool {
        var found = false
        try forEachLeaf { leaf in
            if !found, leaf.lowercased().hasSuffix(".cocatalog") { found = true }
        }
        return found
    }
}

private let transferHexDigits = Array("0123456789abcdef".utf8)

func transferDigestHex(_ digest: SHA256.Digest) -> String {
    var bytes: [UInt8] = []
    bytes.reserveCapacity(SHA256.byteCount * 2)
    for byte in digest {
        bytes.append(transferHexDigits[Int(byte >> 4)])
        bytes.append(transferHexDigits[Int(byte & 0x0F)])
    }
    return String(decoding: bytes, as: UTF8.self)
}

private final class CopyHashWorker: Sendable {
    let hash = OSAllocatedUnfairLock(initialState: SHA256())
    let pending = DispatchGroup()

    func submit(_ bytes: UnsafeMutableRawPointer, count: Int) {
        wait()
        let chunk = Data(bytesNoCopy: bytes, count: count, deallocator: .none)
        DispatchQueue.global(qos: .utility).async(group: pending) { [hash] in
            hash.withLock { $0.update(data: chunk) }
        }
    }

    func wait() { pending.wait() }

    func finish() -> SHA256.Digest {
        wait()
        return hash.withLock { $0.finalize() }
    }
}

final class ReadFile {
    let url: URL
    let descriptor: Int32
    let device: dev_t
    let version: FileVersion

    var metadataFile: CaptureMetadataFile {
        CaptureMetadataFile(length: UInt64(version.byteCount), borrowing: descriptor)
    }

    convenience init(url: URL) throws {
        try self.init(url: url, descriptor: open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK))
    }

    convenience init(folder: JobDirectory, name: String) throws {
        let descriptor = openat(folder.descriptor, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        try self.init(url: folder.url.appendingPathComponent(name), descriptor: descriptor)
    }

    private init(url: URL, descriptor: Int32) throws {
        guard descriptor >= 0 else { throw ioError(url) }
        do {
            var state = stat()
            guard fstat(descriptor, &state) == 0 else { throw ioError(url) }
            self.version = try FileVersion(state: state, url: url)
            self.descriptor = descriptor
            self.device = state.st_dev
            self.url = url
        } catch {
            _ = close(descriptor)
            throw error
        }
    }

    deinit { _ = close(descriptor) }

    func adviseReadAhead() {
        guard version.byteCount > 0 else { return }
        var advisory = radvisory(ra_offset: 0, ra_count: Int32(min(version.byteCount, 16 * 1024 * 1024)))
        _ = fcntl(descriptor, F_RDADVISE, &advisory)
    }

    func consume(
        writers: [(index: Int, writer: CopyWriter)] = [],
        overlapHashing: Bool = false, sonyEdit: SonyARWXMPLayout.Edit? = nil, cancellable: Bool = true
    ) throws -> String {
        let bufferSize = Int(min(1_048_576, max(4_096, version.byteCount)))
        let hashWorker = overlapHashing && version.byteCount >= 8 * 1024 * 1024 ? CopyHashWorker() : nil
        var buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: bufferSize, alignment: MemoryLayout<UInt64>.alignment)
        var spare = hashWorker.map { _ in
            UnsafeMutableRawBufferPointer.allocate(byteCount: bufferSize, alignment: MemoryLayout<UInt64>.alignment)
        }
        defer {
            hashWorker?.wait()
            buffer.deallocate()
            spare?.deallocate()
        }

        var hash = SHA256()
        func emit(_ count: Int) throws {
            let chunk = UnsafeRawBufferPointer(start: buffer.baseAddress, count: count)
            if let hashWorker, let bytes = buffer.baseAddress {
                // The worker borrows one buffer at a time while reads continue into the spare.
                hashWorker.submit(bytes, count: count)
            } else {
                hash.update(bufferPointer: chunk)
            }
            for (index, writer) in writers {
                do throws(FileOperationError) {
                    try writer.write(chunk)
                } catch {
                    throw CopyWriteFailure(index: index, error: error)
                }
            }
            if let nextBuffer = spare {
                spare = buffer
                buffer = nextBuffer
            }
        }

        var total: Int64 = 0
        while true {
            if cancellable { try Task.checkCancellation() }
            let count = read(descriptor, buffer.baseAddress, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                throw ioError(url)
            }
            if count == 0 { break }
            guard Int64(count) <= version.byteCount - total else { throw FileOperationError.changed(url) }
            if let sonyEdit {
                sonyEdit.apply(to: UnsafeMutableRawBufferPointer(rebasing: buffer.prefix(count)), at: Int(total))
            }
            try emit(count)
            total += Int64(count)
        }
        guard total == version.byteCount else { throw FileOperationError.changed(url) }
        if let sonyEdit {
            try sonyEdit.appendedBytes.withUnsafeBytes { packet in
                for offset in stride(from: 0, to: packet.count, by: bufferSize) {
                    if cancellable { try Task.checkCancellation() }
                    let count = min(bufferSize, packet.count - offset)
                    buffer.copyBytes(from: packet[offset..<(offset + count)])
                    try emit(count)
                }
            }
        }

        let digest = hashWorker?.finish() ?? hash.finalize()
        if cancellable { try Task.checkCancellation() }
        var state = stat()
        guard fstat(descriptor, &state) == 0 else { throw ioError(url) }
        guard try FileVersion(state: state, url: url) == version else {
            throw FileOperationError.changed(url)
        }
        return transferDigestHex(digest)
    }
}

struct CopyWriteFailure: Error {
    let index: Int
    let error: any Error
}

final class CopyWriter {
    let folder: JobDirectory
    let identity: FileIdentity
    let url: URL
    let descriptor: Int32

    init(folder: JobDirectory, item: FileJobItem) throws {
        self.folder = folder
        url = folder.url.appendingPathComponent(item.stageName)
        let flags = O_WRONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
        let descriptor = openat(folder.descriptor, item.stageName, flags | O_CREAT | O_EXCL, mode_t(S_IRUSR | S_IWUSR))
        guard descriptor >= 0 else { throw ioError(url) }
        var state = stat()
        guard fstat(descriptor, &state) == 0 else {
            let error = ioError(url)
            _ = close(descriptor)
            throw error
        }
        self.identity = FileIdentity(state)
        self.descriptor = descriptor
    }

    deinit { _ = close(descriptor) }

    func removeUnpublishedStage() throws {
        try folder.removePrivateFile(url, opened: descriptor)
    }

    func write(_ bytes: UnsafeRawBufferPointer) throws(FileOperationError) {
        guard let start = bytes.baseAddress else { return }
        var index = 0
        while index < bytes.count {
            let count = Darwin.write(descriptor, start.advanced(by: index), bytes.count - index)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw ioError(url) }
            index += count
        }
    }

    func sync(modified: FileTimestamp) throws -> FileVersion {
        let timestamps = [modified.raw, modified.raw]
        guard futimens(descriptor, timestamps) == 0, fsync(descriptor) == 0 else { throw ioError(url) }
        var state = stat()
        guard fstat(descriptor, &state) == 0 else { throw ioError(url) }
        return try FileVersion(state: state, url: url)
    }
}

func ioError(_ url: URL, _ code: Int32 = errno) -> FileOperationError {
    .io(url, code)
}
