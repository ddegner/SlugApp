import Darwin
import Foundation
import FrameReviewCore

struct InstalledExportPlugin: Identifiable, Sendable {
    let descriptor: ExportPluginDescriptor
    let executable: URL
    var id: String { descriptor.identifier }
    var identity: ExportPluginIdentity {
        ExportPluginIdentity(executable: executable, package: packageVersion,
                             declaration: descriptorVersion, script: executableVersion)
    }

    fileprivate let packageVersion: ExportPluginFileVersion
    fileprivate let descriptorVersion: ExportPluginFileVersion
    fileprivate let executableVersion: ExportPluginFileVersion
}

struct ExportPluginIdentity: Codable, Equatable, Sendable {
    fileprivate let executable: URL
    fileprivate let package: ExportPluginFileVersion
    fileprivate let declaration: ExportPluginFileVersion
    fileprivate let script: ExportPluginFileVersion
}

struct ExportPluginDiscovery: Sendable {
    let plugins: [InstalledExportPlugin]
    let issues: [String]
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
                guard let plugin = try readPlugin(in: child) else {
                    throw RunnerError.invalidPackage(name, "extension.json is missing.")
                }
                plugins.append(plugin)
            } catch let error as RunnerError {
                issues.append(error.localizedDescription)
            } catch {
                issues.append(RunnerError.invalidPackage(name, error.localizedDescription).localizedDescription)
            }
        }
        let packagesByID = Dictionary(grouping: plugins, by: \.id)
        for id in packagesByID.keys.sorted() {
            guard let packages = packagesByID[id], packages.count > 1 else { continue }
            let names = packages.map { $0.executable.deletingLastPathComponent().lastPathComponent }
            issues.append(RunnerError.duplicateIdentifier(id, names).localizedDescription)
        }
        return ExportPluginDiscovery(plugins: plugins.filter { packagesByID[$0.id]?.count == 1 }, issues: issues)
    }

    /// Waits for the helper to exit. The caller separately reads and validates its receipt.
    @concurrent static func launch(
        _ plugin: InstalledExportPlugin, manifestURL: URL, resultURL: URL,
        verifyStage: @Sendable () throws -> Void = {}
    ) async throws {
        let task: NSUserUnixTask
        do {
            task = try approvedTask(plugin, manifestURL: manifestURL, resultURL: resultURL)
            try verifyStage()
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

    private static func approvedTask(_ plugin: InstalledExportPlugin, manifestURL: URL, resultURL: URL) throws -> NSUserUnixTask {
        try Task.checkCancellation()
        guard manifestURL.isFileURL, resultURL.isFileURL, manifestURL.path.hasPrefix("/"), resultURL.path.hasPrefix("/"),
              manifestURL.lastPathComponent == "manifest.json", resultURL.lastPathComponent == "result.json",
              manifestURL.deletingLastPathComponent() == resultURL.deletingLastPathComponent() else {
            throw RunnerError.invalidJobPaths
        }
        let package = plugin.executable.deletingLastPathComponent()
        let directory = package.deletingLastPathComponent()
        guard let rootState = try state(at: directory), rootState.st_mode & S_IFMT == S_IFDIR,
              let current = try readPlugin(in: package), current.descriptor == plugin.descriptor,
              current.packageVersion == plugin.packageVersion, current.descriptorVersion == plugin.descriptorVersion,
              current.executableVersion == plugin.executableVersion else {
            throw RunnerError.changedPackage(package.lastPathComponent)
        }
        return try NSUserUnixTask(url: current.executable)
    }

    private static func readPlugin(in package: URL) throws -> InstalledExportPlugin? {
        let name = package.lastPathComponent
        let directory = open(package.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw RunnerError.invalidPackage(name, "Could not open the installed folder.") }
        defer { close(directory) }
        do {
            var opened = stat()
            guard fstat(directory, &opened) == 0 else { throw POSIXError(.EIO) }
            let packageVersion = ExportPluginFileVersion(opened)
            guard let descriptorState = try state(named: "extension.json", in: directory) else { return nil }
            guard descriptorState.st_mode & S_IFMT == S_IFREG else {
                throw RunnerError.invalidPackage(name, "extension.json must be a regular file.")
            }
            let descriptorVersion = ExportPluginFileVersion(descriptorState)
            let script = package.appending(path: "export", directoryHint: .notDirectory)
            guard let scriptState = try state(named: "export", in: directory), scriptState.st_mode & S_IFMT == S_IFREG,
                  scriptState.st_mode & (S_IXUSR | S_IXGRP | S_IXOTH) != 0,
                  faccessat(directory, "export", X_OK, AT_EACCESS | AT_SYMLINK_NOFOLLOW) == 0 else {
                throw RunnerError.invalidPackage(name, "export must be an executable regular file.")
            }
            let executableVersion = ExportPluginFileVersion(scriptState)
            let descriptor = try readDescriptor(in: directory, expected: descriptorVersion)
            guard try state(at: package).map(ExportPluginFileVersion.init) == packageVersion,
                  try state(named: "extension.json", in: directory).map(ExportPluginFileVersion.init) == descriptorVersion,
                  try state(named: "export", in: directory).map(ExportPluginFileVersion.init) == executableVersion else {
                throw RunnerError.changedPackage(name)
            }
            return InstalledExportPlugin(descriptor: descriptor, executable: script, packageVersion: packageVersion,
                                         descriptorVersion: descriptorVersion, executableVersion: executableVersion)
        } catch let error as RunnerError {
            throw error
        } catch {
            throw RunnerError.invalidPackage(name, error.localizedDescription)
        }
    }

    private static func readDescriptor(in directory: Int32, expected: ExportPluginFileVersion) throws -> ExportPluginDescriptor {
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
        let descriptor = try JSONDecoder().decode(ExportPluginDescriptor.self, from: data)
        try descriptor.validate()
        return descriptor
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
