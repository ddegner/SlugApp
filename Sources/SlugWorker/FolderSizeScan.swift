import Foundation
import SlugWire
#if os(Linux)
import Glibc
#else
import Darwin
#endif

/// Walk one bounded slice at a time. Opening Get Info never replaces the
/// listing, Folder Watch position or issued photo IDs used by review.
final class FolderSizeScan {
    private final class Level {
        let directory: Directory
        #if os(Linux)
        let stream: OpaquePointer
        #else
        let stream: UnsafeMutablePointer<DIR>
        #endif

        init(_ directory: Directory) throws {
            let fd = openat(directory.fd, ".", O_DIRECTORY | O_RDONLY | O_CLOEXEC)
            guard fd >= 0 else { throw RemoteError("Couldn’t read this folder.") }
            guard let stream = fdopendir(fd) else {
                close(fd)
                throw RemoteError("Couldn’t read this folder.")
            }
            self.directory = directory
            self.stream = stream
        }

        deinit { closedir(stream) }
    }

    let path: [String]
    private(set) var next: UUID?
    private var stack: [Level]
    private let device: dev_t
    private let created: Date?
    private let modified: Date
    private var bytes: Int64 = 0
    private var files = 0
    private var folders = 0

    init(root: URL, expected: String, path: [String]) throws {
        let start = try Directory(root: root, expected: expected, path: path)
        var state = stat()
        guard fstat(start.fd, &state) == 0 else { throw RemoteError("Couldn’t inspect this folder.") }
        self.path = path
        device = state.st_dev
        #if os(Linux)
        let m = state.st_mtim
        created = nil
        #else
        let m = state.st_mtimespec
        let b = state.st_birthtimespec
        created = b.tv_sec > 0 ? Date(timeIntervalSince1970: Double(b.tv_sec) + Double(b.tv_nsec) * 1e-9) : nil
        #endif
        modified = Date(timeIntervalSince1970: Double(m.tv_sec) + Double(m.tv_nsec) * 1e-9)
        stack = [try Level(start)]
    }

    func read() throws -> RemoteFolderInfo {
        try stack.last?.directory.confirm()
        let deadline = ContinuousClock.now + .milliseconds(25)
        for index in 0..<512 {
            if index > 0 && ContinuousClock.now >= deadline { break }
            guard let level = stack.last else { break }
            errno = 0
            guard let entry = readdir(level.stream) else {
                guard errno == 0 else { throw RemoteError("Couldn’t finish calculating the folder size.") }
                stack.removeLast()
                try stack.last?.directory.confirm()
                continue
            }
            guard let name = withUnsafeBytes(of: &entry.pointee.d_name, { bytes in
                String(validatingCString: bytes.baseAddress!.assumingMemoryBound(to: CChar.self))
            }), SlugWire.isLeaf(name) else { continue }

            let parent = level.directory
            var state = stat()
            guard fstatat(parent.fd, name, &state, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw RemoteError("Couldn’t inspect every file. Reopen Get Info to try again.")
            }
            guard state.st_dev == device else { continue }
            if state.st_mode & S_IFMT == S_IFDIR {
                let child = try Directory(root: parent.root, expected: parent.rootID, path: parent.path + [name])
                guard child.dirID == parent.volume.identity(state) else { throw RemoteError("The folder changed.") }
                stack.append(try Level(child))
                folders += 1
            } else if state.st_mode & S_IFMT == S_IFREG, state.st_nlink == 1 {
                let size = Int64(state.st_size)
                guard size >= 0, size <= Int64.max - bytes else { throw RemoteError("Folder size unavailable.") }
                bytes += size
                files += 1
            }
        }
        next = stack.isEmpty ? nil : UUID()
        return RemoteFolderInfo(created: created, modified: modified, bytes: bytes, files: files, folders: folders, next: next)
    }
}
