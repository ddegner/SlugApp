import CSlugBuild
import Foundation
#if os(Linux)
import Glibc
#else
import Darwin
#endif

/// Resolve the volume from the open descriptor inside each host or container.
/// A device number is meaningful only for checking live mount boundaries.
package struct ServerVolume: Sendable {
    private let prefix: String
    package let device: dev_t

    package init(fd: Int32, state: stat) throws {
        var bytes = [UInt8](repeating: 0, count: 16)
        var tree: UInt64 = 0
        guard slug_volume_id(fd, &bytes, &tree) == 0, bytes.contains(where: { $0 != 0 }) else {
            throw RemoteError("Cannot read the photo volume UUID. Check the mount and use APFS, Btrfs or ext4 with filesystem UUID support.")
        }
        let uuid = bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
        prefix = uuid.uuidString + (tree == 0 ? "" : ".\(tree)")
        device = state.st_dev
    }

    package func identity(_ state: stat) -> String { "\(prefix):\(state.st_ino)" }

    package static func identifier(_ path: String) throws -> String {
        let fd = open(path, O_DIRECTORY | O_NOFOLLOW | O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw RemoteError("Cannot open the photo folder at \(path).") }
        defer { close(fd) }
        var state = stat()
        guard fstat(fd, &state) == 0 else { throw RemoteError("Cannot identify the photo folder.") }
        return try ServerVolume(fd: fd, state: state).identity(state)
    }
}
