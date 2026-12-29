import CSlugBuild
import Foundation
#if os(Linux)
import Glibc
#else
import Darwin
#endif

/// OpenSSH authenticates the key. A grant ties the authorized command to
/// this share and lets the host withdraw just that Mac's access mid-session.
package struct ServerAccess {
    private let sessions: FileHandle
    private let grant: FileHandle

    package static func lock(_ handle: FileHandle, exclusive: Bool = true) -> Bool {
        slug_access_lock(handle.fileDescriptor, exclusive ? 1 : 0) == 0
    }

    package static func directoryLock(_ path: String, exclusive: Bool = true) throws -> FileHandle {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_DIRECTORY)
        guard fd >= 0 else { throw RemoteError("Cannot open \(path).") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard lock(handle, exclusive: exclusive) else {
            throw RemoteError("This share is in use. Close the sessions or finish the other operation and try again.")
        }
        return handle
    }

    package init?(receipts: String, client: String?) throws {
        guard let client else { return nil } // Original manual installations have no managed key.
        guard UUID(uuidString: client)?.uuidString == client else { throw RemoteError("Invalid client ID.") }
        sessions = try Self.directoryLock(receipts + "/.clients", exclusive: false)
        let fd = openat(sessions.fileDescriptor, client, O_WRONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw RemoteError("This Mac is no longer paired.") }
        grant = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_nlink == 1, info.st_mode & 0o077 == 0, Self.lock(grant, exclusive: false) else {
            throw RemoteError("Invalid client grant.")
        }
    }

    package func connected() throws {
        // One byte records a verified greeting. The modification time is the last connection.
        try grant.write(contentsOf: Data([1]))
    }

    package var revoked: Bool {
        var info = stat()
        return fstat(grant.fileDescriptor, &info) != 0 || info.st_nlink == 0
    }
}
