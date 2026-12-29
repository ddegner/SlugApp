import SlugWire
import Foundation
#if os(Linux)
import Glibc
#else
import Darwin
#endif

package struct ShareError: LocalizedError {
    package let errorDescription: String?
    package init(_ message: String) { errorDescription = message }
}

/// Local administration uses the same files as the restricted launchers.
/// SSH key changes belong to ServerPairing and never run over the photo connection.
package struct ServerShare: Sendable {
    package static let version = SlugWire.version
    package static let build = SlugWire.build

    package let installation: String
    package let photos: String
    package let identity: String
    package let canWriteFolder: Bool

    /// Approve one folder. Repeating setup can review an existing installation
    /// but must never repin a replacement volume or overwrite recovery files.
    package static func setup(photos: String, installation: String) throws -> ServerShare {
        let root = try directory(photos)
        let path = try absolutePath(installation)
        let parent = (path as NSString).deletingLastPathComponent
        _ = try directory(parent)
        try separate(root, path)
        let expected = try ServerVolume.identifier(root)
        if mkdir(path, 0o700) == 0 {
            let receipts = path + "/receipts"
            guard mkdir(receipts, 0o700) == 0 else {
                throw ShareError("Could not create the private receipts folder in \(path).")
            }
            try write(root, to: path + "/photo-root")
            try write(expected, to: path + "/photo-id")
        } else if errno != EEXIST {
            throw ShareError("Could not create \(path). Choose a writable parent folder.")
        }
        let share = try status(installation: path)
        guard share.photos == root, share.identity == expected else {
            throw ShareError("This installation already serves another folder. Choose a new installation path.")
        }
        return share
    }

    static func privateFolder(_ installation: String) throws -> String {
        let path = try directory(installation, privateToOwner: true)
        _ = try directory(path + "/receipts", privateToOwner: true)
        return path
    }

    package static func status(installation: String) throws -> ServerShare {
        let path = try privateFolder(installation)
        let root = try directory(readLine(path + "/photo-root"))
        try separate(root, path)
        let expected = try readLine(path + "/photo-id")
        guard try ServerVolume.identifier(root) == expected else {
            if expected.split(separator: ":").first.flatMap({ Int64($0) }) != nil {
                throw ShareError("This share uses an old device number. Keep its installation and receipts intact. Finish recovery with the original worker and set up a new private installation for the verified volume.")
            }
            throw ShareError("The photo folder identity changed. Mount the original volume and check \(root).")
        }
        return ServerShare(installation: path, photos: root, identity: expected,
                           canWriteFolder: access(root, W_OK) == 0)
    }

    package func enable() throws {
        let lock = try ServerAccess.directoryLock(installation)
        defer { try? lock.close() }
        let marker = installation + "/disabled"
        guard Self.exists(marker) else { return }
        guard Self.managed(installation), try Self.readLine(marker) == "disabled",
              try ServerPairing(installation: installation).clients().isEmpty else {
            throw ShareError("Check the disabled share and finish removing access with unshare before enabling it.")
        }
        guard unlink(marker) == 0 else { throw ShareError("Cannot enable this share.") }
    }

    static func managed(_ path: String) -> Bool {
        (try? file(path + "/bin/slug-server", executable: true)) != nil && exists(path + "/" + launcher)
    }

    package var installed: Bool { Self.exists(installation + "/" + Self.launcher) }

    package func recoveryStorage() throws -> (records: Int, bytes: Int64, unfinished: Int) {
        let folder = installation + "/receipts"
        var count = 0, bytes: Int64 = 0, pending = 0
        for name in try FileManager.default.contentsOfDirectory(atPath: folder) {
            let parts = name.split(separator: ".")
            guard parts.count == 2, UUID(uuidString: String(parts[0])) != nil,
                  ["json", "trash", "progress"].contains(parts[1]) else { continue }
            var info = stat()
            guard lstat(folder + "/" + name, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { continue }
            count += 1
            bytes += Int64(info.st_size)
            if parts[1] == "progress" { pending += 1 }
        }
        return (count, bytes, pending)
    }

    /// Inspect local launcher inputs without executing a script, starting a
    /// container, claiming a writer lock or opening any photographs.
    package func checkLauncher() throws {
        _ = try Self.file(installation + "/" + Self.launcher, executable: true)
        #if os(Linux)
        let pin = try Self.readLine(installation + "/image-id")
        try Self.validateImage(pin)
        #else
        _ = try Self.file(installation + "/worker.sha256")
        _ = try Self.file(installation + "/slug-server", executable: true)
        // The launcher checks the actual worker bytes before every execution.
        #endif
    }

    static func separate(_ root: String, _ path: String) throws {
        guard root != "/", path != "/", root != path, !path.hasPrefix(root + "/"), !root.hasPrefix(path + "/") else {
            throw ShareError("Keep photographs and the private installation in separate folders.")
        }
    }

    static func absolutePath(_ value: String) throws -> String {
        guard value.hasPrefix("/"), !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !value.contains(","), !value.contains("\"") else {
            throw ShareError("Use an absolute path without control characters, commas or double quotes.")
        }
        return value == "/" ? value : String(value.dropLast(value.hasSuffix("/") ? 1 : 0))
    }

    static func directory(_ value: String, privateToOwner: Bool = false) throws -> String {
        let path = try absolutePath(value)
        var info = stat()
        guard let resolved = realpath(path, nil) else { throw ShareError("Cannot open the folder at \(path).") }
        defer { free(resolved) }
        guard String(cString: resolved) == path, lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              access(path, R_OK | X_OK) == 0 else {
            throw ShareError("Use the full, readable folder path without links or relative components at \(path).")
        }
        if privateToOwner, info.st_uid != geteuid() || info.st_mode & 0o777 != 0o700 {
            throw ShareError("The serving account must own \(path) with permissions 700.")
        }
        return path
    }

    static func write(_ value: String, to path: String) throws {
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ShareError("Could not create \(path). Existing files were left in place.") }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try output.write(contentsOf: Data((value + "\n").utf8))
        try output.close()
    }

    static func file(_ path: String, executable: Bool = false) throws -> FileHandle {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw ShareError("Missing or unreadable file at \(path).") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_uid == geteuid(),
              info.st_mode & 0o022 == 0, !executable || access(path, X_OK) == 0 else {
            throw ShareError("Check the file type, owner and permissions at \(path).")
        }
        return handle
    }

    static func readLine(_ path: String) throws -> String {
        let input = try file(path)
        guard let data = try input.read(upToCount: Int(PATH_MAX) + 1), data.count <= Int(PATH_MAX),
              data.last == 10, let value = String(data: data.dropLast(), encoding: .utf8),
              !value.isEmpty, !value.contains(where: \.isNewline) else {
            throw ShareError("Expected one complete line in \(path).")
        }
        return value
    }
}
