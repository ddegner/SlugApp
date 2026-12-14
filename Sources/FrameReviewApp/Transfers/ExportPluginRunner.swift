import CryptoKit
import Darwin
import Foundation
import FrameReviewCore

struct InstalledExportPlugin: Identifiable, Sendable {
    let descriptor: ExportPluginDescriptor
    let executable: URL
    var id: String { descriptor.identifier }
    var identity: ExportPluginIdentity {
        ExportPluginIdentity(executable: executable, package: packageVersion,
                             declaration: descriptorVersion, script: executableVersion, packageMembers: packageMembers)
    }

    fileprivate let packageVersion: ExportPluginFileVersion
    fileprivate let descriptorVersion: ExportPluginFileVersion
    fileprivate let executableVersion: ExportPluginFileVersion
    fileprivate let packageMembers: Data?
}

struct ExportPluginIdentity: Codable, Equatable, Sendable {
    fileprivate let executable: URL
    fileprivate let package: ExportPluginFileVersion
    fileprivate let declaration: ExportPluginFileVersion
    fileprivate let script: ExportPluginFileVersion
    fileprivate let packageMembers: Data?

    var hasRetryProof: Bool { packageMembers != nil }

    static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.executable == rhs.executable, lhs.declaration == rhs.declaration,
              lhs.script == rhs.script, lhs.packageMembers == rhs.packageMembers else { return false }
        // The member proof includes the package directory identity and ignores Finder metadata.
        return lhs.hasRetryProof || lhs.package == rhs.package
    }
}

struct ExportPluginDiscovery: Sendable {
    let plugins: [InstalledExportPlugin]
    let issues: [String]
    var native: [ExportNativePackage] = []
}

enum ExportPluginRunner {
    struct BeforeLaunch: LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }

    static func scriptsDirectory() throws -> URL {
        guard let directory = FileManager.default.urls(for: .applicationScriptsDirectory, in: .userDomainMask).first else {
            throw RunnerError.scriptsDirectory
        }
        return directory.appending(path: "Frame Review Exporters", directoryHint: .isDirectory)
    }

    static func discover(in directory: URL) throws -> ExportPluginDiscovery {
        guard directory.isFileURL else { throw RunnerError.scriptsDirectory }
        guard let rootState = try state(at: directory) else {
            return ExportPluginDiscovery(plugins: [], issues: [])
        }
        guard rootState.st_mode & S_IFMT == S_IFDIR else { throw RunnerError.scriptsDirectory }
        let children = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil,
                                                                   options: .skipsHiddenFiles)
        var plugins: [InstalledExportPlugin] = []
        var native: [(ExportNativePackage, String)] = []
        var issues: [String] = []
        for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let name = child.lastPathComponent
            do {
                guard let childState = try state(at: child) else { continue }
                let kind = childState.st_mode & S_IFMT
                if kind == S_IFLNK {
                    throw RunnerError.invalidPackage(name, "The installed folder must be a directory rather than a symbolic link.")
                }
                guard kind == S_IFDIR else { continue }
                if let plugin = try readPlugin(in: child, onNative: { native.append(($0, name)) }) {
                    plugins.append(plugin)
                }
            } catch let error as RunnerError {
                issues.append(error.localizedDescription)
            } catch {
                issues.append(RunnerError.invalidPackage(name, error.localizedDescription).localizedDescription)
            }
        }
        let names = plugins.map { ($0.id, $0.executable.deletingLastPathComponent().lastPathComponent) }
            + native.map { ($0.0.id, $0.1) }
        let grouped = Dictionary(grouping: names, by: \.0)
        for id in grouped.keys.sorted() {
            guard let matches = grouped[id], matches.count > 1 else { continue }
            issues.append(RunnerError.duplicateIdentifier(id, matches.map(\.1)).localizedDescription)
        }
        return ExportPluginDiscovery(plugins: plugins.filter { grouped[$0.id]?.count == 1 }, issues: issues,
                                     native: native.map(\.0).filter { grouped[$0.id]?.count == 1 })
    }

    /// Waits for the helper to exit. The caller separately reads and validates its receipt.
    @concurrent static func launch(
        _ plugin: InstalledExportPlugin, manifestURL: URL, resultURL: URL,
        verifyStage: @Sendable () throws -> Void = {}
    ) async throws {
        let task: NSUserUnixTask
        do {
            try verifyStage()
            task = try approvedTask(plugin, manifestURL: manifestURL, resultURL: resultURL)
            try Task.checkCancellation()
        } catch {
            throw BeforeLaunch(reason: error.localizedDescription)
        }
        defer { withExtendedLifetime(task) {} }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            task.execute(withArguments: [manifestURL.path, resultURL.path]) { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            }
        }
    }

    @concurrent static func verifyInstallation(_ plugin: InstalledExportPlugin) async throws {
        _ = try approvedPlugin(plugin)
    }

    private static func approvedTask(_ plugin: InstalledExportPlugin, manifestURL: URL, resultURL: URL) throws -> NSUserUnixTask {
        try Task.checkCancellation()
        guard manifestURL.isFileURL, resultURL.isFileURL, manifestURL.path.hasPrefix("/"), resultURL.path.hasPrefix("/"),
              manifestURL.lastPathComponent == "manifest.json", resultURL.lastPathComponent == "result.json",
              manifestURL.deletingLastPathComponent() == resultURL.deletingLastPathComponent() else {
            throw RunnerError.invalidJobPaths
        }
        return try NSUserUnixTask(url: approvedPlugin(plugin).executable)
    }

    private static func approvedPlugin(_ plugin: InstalledExportPlugin) throws -> InstalledExportPlugin {
        try Task.checkCancellation()
        let package = plugin.executable.deletingLastPathComponent()
        let directory = package.deletingLastPathComponent()
        guard let rootState = try state(at: directory), rootState.st_mode & S_IFMT == S_IFDIR,
              let current = try readPlugin(in: package), current.descriptor == plugin.descriptor,
              current.identity == plugin.identity else {
            throw RunnerError.changedPackage(package.lastPathComponent)
        }
        return current
    }

    private static func readPlugin(in package: URL, onNative: ((ExportNativePackage) -> Void)? = nil) throws -> InstalledExportPlugin? {
        let name = package.lastPathComponent
        let directory = open(package.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw RunnerError.invalidPackage(name, "Could not open the installed folder.") }
        defer { close(directory) }
        do {
            var opened = stat()
            guard fstat(directory, &opened) == 0 else { throw POSIXError(.EIO) }
            let packageVersion = ExportPluginFileVersion(opened)
            guard let descriptorState = try state(named: "extension.json", in: directory) else {
                throw RunnerError.invalidPackage(name, "extension.json is missing.")
            }
            guard descriptorState.st_mode & S_IFMT == S_IFREG else {
                throw RunnerError.invalidPackage(name, "extension.json must be a regular file.")
            }
            let descriptorVersion = ExportPluginFileVersion(descriptorState)
            let data = try readDescriptor(in: directory, expected: descriptorVersion)
            struct Header: Decodable { let type: String? }
            let decoder = JSONDecoder()
            let type = try decoder.decode(Header.self, from: data).type
            if type == "nativeAction" {
                guard try state(named: "export", in: directory) == nil else {
                    throw RunnerError.invalidPackage(name, "Native actions cannot include an export executable.")
                }
                let native = try decoder.decode(ExportNativePackage.self, from: data)
                try native.validate()
                onNative?(native)
                return nil
            }
            guard type == nil || type == "executable" else {
                throw RunnerError.invalidPackage(name, "Unknown plugin type.")
            }
            let script = package.appending(path: "export", directoryHint: .notDirectory)
            guard let scriptState = try state(named: "export", in: directory), scriptState.st_mode & S_IFMT == S_IFREG,
                  scriptState.st_mode & (S_IXUSR | S_IXGRP | S_IXOTH) != 0,
                  faccessat(directory, "export", X_OK, AT_EACCESS | AT_SYMLINK_NOFOLLOW) == 0 else {
                throw RunnerError.invalidPackage(name, "export must be an executable regular file.")
            }
            let executableVersion = ExportPluginFileVersion(scriptState)
            let descriptor = try decoder.decode(ExportPluginDescriptor.self, from: data)
            try descriptor.validate()
            let packageMembers: Data? = if descriptor.supportsRetry == true {
                try? PackageMemberProof.digest(in: directory)
            } else { nil }
            guard try state(at: package).map(ExportPluginFileVersion.init) == packageVersion,
                  try state(named: "extension.json", in: directory).map(ExportPluginFileVersion.init) == descriptorVersion,
                  try state(named: "export", in: directory).map(ExportPluginFileVersion.init) == executableVersion else {
                throw RunnerError.changedPackage(name)
            }
            return InstalledExportPlugin(descriptor: descriptor, executable: script, packageVersion: packageVersion,
                                         descriptorVersion: descriptorVersion, executableVersion: executableVersion,
                                         packageMembers: packageMembers)
        } catch let error as RunnerError {
            throw error
        } catch {
            throw RunnerError.invalidPackage(name, error.localizedDescription)
        }
    }

    private struct PackageMemberProof {
        private var hasher = SHA256()
        private var remainingEntries = 1024

        static func digest(in directory: Int32) throws -> Data {
            var proof = Self()
            try proof.include(directory, depth: 0)
            return Data(proof.hasher.finalize())
        }

        private mutating func include(_ directory: Int32, depth: Int) throws {
            guard depth <= 8 else { throw POSIXError(.EOVERFLOW) }
            var opened = stat()
            guard fstat(directory, &opened) == 0 else { throw currentPOSIXError() }
            include("\(opened.st_dev):\(opened.st_ino):\(opened.st_birthtimespec.tv_sec):\(opened.st_birthtimespec.tv_nsec)")

            for name in try memberNames(in: directory) {
                try Task.checkCancellation()
                guard let member = try state(named: name, in: directory) else { throw POSIXError(.ESTALE) }
                let kind = member.st_mode & S_IFMT
                if name == ".DS_Store" {
                    if kind == S_IFREG {
                        try verifyMember(member, named: name, in: directory)
                        continue
                    }
                    try reserveEntry()
                }
                include("entry")
                include(name)
                switch kind {
                case S_IFREG:
                    include("file")
                    let version = ExportPluginFileVersion(member)
                    include("\(version.device):\(version.inode):\(version.size)")
                    include("\(version.modifiedSeconds):\(version.modifiedNanoseconds)")
                    include("\(version.changedSeconds):\(version.changedNanoseconds)")
                case S_IFDIR:
                    include("directory")
                    let child = openat(directory, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    guard child >= 0 else { throw currentPOSIXError() }
                    defer { close(child) }
                    var confirmed = stat()
                    guard fstat(child, &confirmed) == 0,
                          ExportPluginFileVersion(confirmed) == ExportPluginFileVersion(member) else { throw POSIXError(.ESTALE) }
                    try include(child, depth: depth + 1)
                default:
                    // Arbitrary links or device files cannot be verified as package-owned files.
                    throw POSIXError(.EINVAL)
                }
                try verifyMember(member, named: name, in: directory)
            }
            var confirmed = stat()
            guard fstat(directory, &confirmed) == 0,
                  ExportPluginFileVersion(confirmed) == ExportPluginFileVersion(opened) else { throw POSIXError(.ESTALE) }
            include("end")
        }

        private mutating func memberNames(in directory: Int32) throws -> [String] {
            let listing = openat(directory, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard listing >= 0 else { throw currentPOSIXError() }
            guard let entries = fdopendir(listing) else {
                let error = currentPOSIXError()
                close(listing)
                throw error
            }
            defer { closedir(entries) }
            var names: [String] = []
            while true {
                errno = 0
                guard let entry = readdir(entries) else {
                    if errno != 0 { throw currentPOSIXError() }
                    break
                }
                let length = Int(entry.pointee.d_namlen) + 1
                let name = withUnsafePointer(to: &entry.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: length) { String(validatingCString: $0) }
                }
                guard let name else { throw POSIXError(.EILSEQ) }
                guard name != ".", name != ".." else { continue }
                if name != ".DS_Store" { try reserveEntry() }
                names.append(name)
            }
            return names.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        }

        private mutating func reserveEntry() throws {
            guard remainingEntries > 0 else { throw POSIXError(.EOVERFLOW) }
            remainingEntries -= 1
        }

        private func verifyMember(_ expected: stat, named name: String, in directory: Int32) throws {
            guard let current = try state(named: name, in: directory),
                  current.st_mode & S_IFMT == expected.st_mode & S_IFMT,
                  ExportPluginFileVersion(current) == ExportPluginFileVersion(expected) else { throw POSIXError(.ESTALE) }
        }

        private mutating func include(_ part: String) {
            hasher.update(data: Data(part.utf8))
            hasher.update(data: [UInt8(0)])
        }
    }

    private static func readDescriptor(in directory: Int32, expected: ExportPluginFileVersion) throws -> Data {
        let file = openat(directory, "extension.json", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { throw currentPOSIXError() }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        defer { try? handle.close() }
        var current = stat()
        guard fstat(file, &current) == 0, ExportPluginFileVersion(current) == expected else { throw POSIXError(.ESTALE) }
        let maximum = ExportProtocol.maximumEncodedBytes
        guard current.st_size <= maximum,
              let data = try handle.read(upToCount: maximum + 1), data.count == current.st_size else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return data
    }

    private static func state(at url: URL) throws -> stat? {
        var state = stat()
        if lstat(url.path, &state) == 0 { return state }
        if errno == ENOENT { return nil }
        throw currentPOSIXError()
    }

    private static func state(named name: String, in directory: Int32) throws -> stat? {
        var state = stat()
        if fstatat(directory, name, &state, AT_SYMLINK_NOFOLLOW) == 0 { return state }
        if errno == ENOENT { return nil }
        throw currentPOSIXError()
    }

    private static func currentPOSIXError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private enum RunnerError: LocalizedError {
        case scriptsDirectory
        case invalidPackage(String, String)
        case duplicateIdentifier(String, [String])
        case changedPackage(String)
        case invalidJobPaths

        var errorDescription: String? {
            switch self {
            case .scriptsDirectory: "Could not open the Frame Review Exporters folder."
            case let .invalidPackage(name, reason): "Could not use exporter “\(name)”. \(reason)"
            case let .duplicateIdentifier(id, names):
                "Exporters \(names.map { "“\($0)”" }.joined(separator: ", ")) share the identifier “\(id)”."
            case let .changedPackage(name): "Exporter “\(name)” changed. Reopen Export and select it again."
            case .invalidJobPaths: "The staged manifest and result must be in the same export job folder."
            }
        }
    }
}

fileprivate struct ExportPluginFileVersion: Codable, Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let size: off_t
    let modifiedSeconds: Int
    let modifiedNanoseconds: Int
    let changedSeconds: Int
    let changedNanoseconds: Int

    init(_ state: stat) {
        device = state.st_dev
        inode = state.st_ino
        size = state.st_size
        modifiedSeconds = state.st_mtimespec.tv_sec
        modifiedNanoseconds = state.st_mtimespec.tv_nsec
        changedSeconds = state.st_ctimespec.tv_sec
        changedNanoseconds = state.st_ctimespec.tv_nsec
    }
}
