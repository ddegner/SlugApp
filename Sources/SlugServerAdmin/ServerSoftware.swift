import Foundation
import SlugWire
#if os(Linux)
import Glibc
#else
import CryptoKit
import Darwin
#endif

package struct ServerCheck {
    let share: ServerShare
    package let version: String
    package let build: Int
    package let writable: Bool
}

extension ServerShare {
    #if os(Linux)
    static let launcher = "launch-linux.sh"
    #else
    static let launcher = "launch-macos.sh"
    #endif

    static func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    static func makePrivateFolder(_ path: String) throws {
        guard mkdir(path, 0o700) == 0 || errno == EEXIST else {
            throw ShareError("Could not create \(path).")
        }
        _ = try directory(path, privateToOwner: true)
    }

    static func run(_ program: String, _ args: [String], input: Data? = nil) throws -> String {
        let process = Process(), output = Pipe(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = args
        process.standardOutput = output
        process.standardInput = input == nil ? FileHandle.nullDevice : pipe.fileHandleForReading
        try process.run()
        if let input {
            try pipe.fileHandleForWriting.write(contentsOf: input)
            try pipe.fileHandleForWriting.close()
        }
        let result = try output.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        guard process.terminationStatus == 0, let value = String(data: result, encoding: .utf8) else {
            throw ShareError("Could not verify the installation with \(program).")
        }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func digest(_ path: String) throws -> String {
        #if os(Linux)
        let hash = try run("/usr/bin/sha256sum", ["--", path])
        return String(hash.prefix(64))
        #else
        let stream = try file(path)
        var hash = SHA256()
        while let chunk = try stream.read(upToCount: 1024 * 1024), !chunk.isEmpty { hash.update(data: chunk) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
        #endif
    }

    /// The operator supplies a trusted, unpacked release. Verify the actual staged
    /// bytes before switching any launcher or worker and keep rollback copies.
    package func install(from source: String, updating: Bool = false) throws -> ServerCheck {
        let lock = try ServerAccess.directoryLock(installation)
        defer { try? lock.close() }
        let root = try Self.directory(source)
        try Self.separate(photos, root)
        let fm = FileManager.default
        let clients = installation + "/receipts/.clients"
        try Self.makePrivateFolder(clients)
        let idle = try ServerAccess.directoryLock(clients)
        defer { try? idle.close() }
        let existing = Self.exists(installation + "/" + Self.launcher)
        if updating && !existing { throw ShareError("Install the worker before updating it.") }
        let bin = installation + "/bin"
        try Self.makePrivateFolder(bin)
        let staging = installation + "/.stage-" + UUID().uuidString
        try Self.makePrivateFolder(staging)
        var keepBackups = false
        defer { if !keepBackups { try? fm.removeItem(atPath: staging) } }
        let sums = try Self.verifiedManifest(from: root, staging: staging)
        #if os(Linux)
        var inputs = [("slug-server", "bin/slug-server"), (Self.launcher, Self.launcher), ("image-id", "image-id"),
                      ("worker.oci", "")]
        let library = Self.exists(installation + "/library.json")
        if library && ProcessInfo.processInfo.environment["SLUG_LIBRARY_UPDATE"] != installation {
            throw ShareError("Use slug-server library update with the library directory so every drive can be checked.")
        }
        if sums.contains(where: { $0.hasSuffix("  slug-library") }) {
            inputs.append(("slug-library", "bin/slug-library"))
        } else if library {
            throw ShareError("This release does not include the library tool.")
        }
        #else
        let inputs = [("slug-server", "bin/slug-server"), (Self.launcher, Self.launcher), ("slug-server-worker", "slug-server")]
        #endif
        var files = [(String, String)]()
        for (name, destination) in inputs {
            let path = staging + "/" + name
            let input = root + "/" + name
            var info = stat()
            guard lstat(input, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
                throw ShareError("Expected a release file at \(input).")
            }
            try fm.copyItem(atPath: input, toPath: path)
            let hash = try Self.digest(path)
            guard sums.contains(Substring(hash + "  " + name)) else {
                throw ShareError("Checksum mismatch for \(name). Check the release before installing.")
            }
            if destination.isEmpty { continue } // Import the verified image into the account’s local store.
            try fm.setAttributes([.posixPermissions: name == "image-id" ? 0o600 : 0o700], ofItemAtPath: path)
            files.append((path, installation + "/" + destination))
            #if !os(Linux)
            if name == "slug-server-worker" {
                try Self.write(hash, to: staging + "/worker.sha256")
                files.append((staging + "/worker.sha256", installation + "/worker.sha256"))
            }
            #endif
        }
        #if os(Linux)
        try Self.prepareWorkerImage(staging: staging)
        #else
        try Self.verifyDeveloperID(staging + "/slug-server", identifier: "com.degner.slug-server.admin")
        try Self.verifyDeveloperID(staging + "/slug-server-worker", identifier: "com.degner.slug-server")
        #endif
        let changed = try files.filter { next, current in
            guard Self.exists(current) else { return true }
            _ = try Self.file(current)
            return try Self.digest(current) != Self.digest(next)
        }
        if changed.isEmpty { return try check() }
        guard updating || !existing && changed.count == files.count else {
            throw ShareError("Existing installation differs. Verify the release and use update to replace the software.")
        }
        let receipts = installation + "/receipts"
        guard try !fm.contentsOfDirectory(atPath: receipts).contains(where: { $0.hasSuffix(".progress") }) else {
            throw ShareError("Resolve the interrupted save before replacing the worker.")
        }
        let writer = try ServerAccess.directoryLock(receipts)
        defer { try? writer.close() }
        var installed = [(String, String?)]()
        do {
            for (index, pair) in changed.enumerated() {
                let (next, current) = pair
                let backup = staging + "/previous-\(index)"
                let replace = Self.exists(current)
                if replace { try fm.copyItem(atPath: current, toPath: backup) }
                guard rename(next, current) == 0 else { throw ShareError("Could not install \(current).") }
                installed.append((current, replace ? backup : nil))
            }
            // The probe must use the installed launcher, exact root and actual worker.
            try writer.close()
            let result = try check()
            let cli = bin + "/slug-server"
            guard try Self.run(cli, ["--version"]) == "Slug: Server \(result.version)",
                  try Self.run(cli, ["--build"]) == String(result.build) else {
                throw ShareError("The release CLI and worker come from different builds.")
            }
            return result
        } catch {
            for (current, backup) in installed.reversed() {
                let restored = backup.map { rename($0, current) } ?? unlink(current)
                if restored != 0 { keepBackups = true }
            }
            if keepBackups {
                throw ShareError("Installation and rollback failed. Check \(installation) and the saved files in \(staging) before retrying. \(error.localizedDescription)")
            }
            throw error
        }
    }

    static func validateImage(_ pin: String) throws {
        guard pin.hasPrefix("sha256:"), pin.utf8.count == 71,
              pin.dropFirst(7).utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw ShareError("Pin the qualified local Podman image ID in image-id.")
        }
    }

    /// A real local greeting tests the launcher, container mounts and server.
    /// No listing, photo request, SSH authorization or metadata edit is sent.
    package func check() throws -> ServerCheck {
        try checkLauncher()
        let launcher = installation + "/" + Self.launcher
        let worker = Process(), input = Pipe(), output = Pipe()
        worker.executableURL = URL(fileURLWithPath: launcher)
        worker.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": NSHomeDirectory(),
                              "SSH_ORIGINAL_COMMAND": "slug-server"]
        #if os(Linux)
        // Rootless Podman uses the serving user's run directory and systemd session.
        for name in ["XDG_RUNTIME_DIR", "DBUS_SESSION_BUS_ADDRESS"] {
            worker.environment?[name] = ProcessInfo.processInfo.environment[name]
        }
        #endif
        worker.standardInput = input
        worker.standardOutput = output
        worker.standardError = FileHandle.nullDevice
        try worker.run()
        defer {
            try? input.fileHandleForWriting.close()
            worker.waitUntilExit()
        }
        try SlugWire.send(RemoteCommand.hello(version: Self.version), to: input.fileHandleForWriting)
        let reply = try SlugWire.read(RemoteReply.self, from: output.fileHandleForReading)
        if case .failure(let reason) = reply { throw ShareError(reason) }
        guard case .hello(let hello) = reply, hello.root == identity else {
            throw ShareError("The worker did not confirm the approved folder.")
        }
        try SlugWire.checkVersion(app: Self.version, server: hello.version)
        return ServerCheck(share: self, version: hello.version, build: hello.build, writable: hello.writable)
    }
}
