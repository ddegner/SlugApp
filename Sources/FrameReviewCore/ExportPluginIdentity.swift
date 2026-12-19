import Darwin
import Foundation

public struct ExportPluginIdentity: Codable, Equatable, Sendable {
    private let executable: URL
    private let package: ExportPluginFileVersion
    private let declaration: ExportPluginFileVersion
    private let script: ExportPluginFileVersion
    private let packageMembers: Data?

    init(executable: URL, package: ExportPluginFileVersion, declaration: ExportPluginFileVersion,
                script: ExportPluginFileVersion, packageMembers: Data?) {
        self.executable = executable
        self.package = package
        self.declaration = declaration
        self.script = script
        self.packageMembers = packageMembers
    }

    public var hasRetryProof: Bool { packageMembers != nil }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.executable == rhs.executable, lhs.declaration == rhs.declaration,
              lhs.script == rhs.script, lhs.packageMembers == rhs.packageMembers else { return false }
        // The member proof includes the package directory identity and ignores Finder metadata.
        return lhs.hasRetryProof || lhs.package == rhs.package
    }
}

struct ExportPluginFileVersion: Codable, Equatable, Sendable {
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

// Legacy registration is decoded for inspection only.
struct ExportRetryRegistration: Codable, Sendable {
    let staging: ExportStagingRetryProof
    let plugin: ExportPluginIdentity
    let destination: ExportRetryDestination?
}

struct ExportRetryDestination: Codable, Sendable {
    let snapshot: IngestDirectorySnapshot
    let bookmark: Data
    let volumeUUID: String?
}
