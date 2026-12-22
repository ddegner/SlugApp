import Darwin
import Foundation

public struct InstalledExportPlugin: Identifiable, Sendable {
    public let descriptor: ExportPluginDescriptor
    public let executable: URL
    public var id: String { descriptor.identifier }
    public var identity: ExportPluginIdentity {
        ExportPluginIdentity(executable: executable, package: packageVersion,
                             declaration: descriptorVersion, script: executableVersion)
    }

    fileprivate let packageVersion: ExportPluginFileVersion
    fileprivate let descriptorVersion: ExportPluginFileVersion
    fileprivate let executableVersion: ExportPluginFileVersion
}

public struct ExportPluginDiscovery<Native: Identifiable & Sendable>: Sendable where Native.ID == String {
    public let plugins: [InstalledExportPlugin]
    public let issues: [String]
    public let native: [Native]
}

public enum ExportPluginRunner {
    public struct BeforeLaunch: LocalizedError {
        let reason: String
        public var errorDescription: String? { reason }
    }

    public static func scriptsDirectory() throws -> URL {
        guard let directory = FileManager.default.urls(for: .applicationScriptsDirectory, in: .userDomainMask).first else {
            throw RunnerError.scriptsDirectory
        }
        return directory.appending(path: "Frame Review Exporters", directoryHint: .isDirectory)
    }

    /// The app interprets its built-in actions. Both package types participate
    /// in one identity check and executable validation stays with the runner.
    public static func discover<Native>(in directory: URL, decodeNative: @escaping (Data) throws -> Native)
        throws -> ExportPluginDiscovery<Native> {
        guard directory.isFileURL else { throw RunnerError.scriptsDirectory }
        guard let rootState = try state(at: directory) else {
            return ExportPluginDiscovery(plugins: [], issues: [], native: [])
        }
        guard rootState.st_mode & S_IFMT == S_IFDIR else { throw RunnerError.scriptsDirectory }
        let children = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil,
                                                                   options: .skipsHiddenFiles)
        var plugins: [InstalledExportPlugin] = []
        var native: [(Native, String)] = []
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
                if let plugin = try readPlugin(in: child, onNative: { native.append((try decodeNative($0), name)) }) {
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
    @concurrent public static func launch(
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

    @concurrent public static func verifyInstallation(_ plugin: InstalledExportPlugin) async throws {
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

    private static func readPlugin(in package: URL, onNative: ((Data) throws -> Void)? = nil) throws -> InstalledExportPlugin? {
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
                try onNative?(data)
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
