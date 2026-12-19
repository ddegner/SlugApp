import Darwin
import Foundation

public struct IngestDirectorySnapshot: Codable, Equatable, Sendable {
    public let url: URL
    public let device: Int32
    public let inode: UInt64
    public let createdSeconds: Int
    public let createdNanoseconds: Int

    public init?(_ folder: URL) {
        guard folder.isFileURL, let path = realpath(folder.path, nil) else { return nil }
        defer { free(path) }
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
        url = URL(fileURLWithFileSystemRepresentation: path, isDirectory: true, relativeTo: nil)
        device = info.st_dev
        inode = info.st_ino
        createdSeconds = info.st_birthtimespec.tv_sec
        createdNanoseconds = info.st_birthtimespec.tv_nsec
    }

    public var volumeUUID: String? { try? url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString }
}
