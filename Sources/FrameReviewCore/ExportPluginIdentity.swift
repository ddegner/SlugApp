import Darwin
import Foundation

public struct ExportPluginIdentity: Codable, Equatable, Sendable {
    private let executable: URL
    private let package: ExportPluginFileVersion
    private let declaration: ExportPluginFileVersion
    private let script: ExportPluginFileVersion
    // Retain opaque member proofs in legacy job records. New handoffs never replay a package.
    private let packageMembers: Data?

    init(executable: URL, package: ExportPluginFileVersion, declaration: ExportPluginFileVersion,
         script: ExportPluginFileVersion) {
        self.executable = executable
        self.package = package
        self.declaration = declaration
        self.script = script
        self.packageMembers = nil
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.executable == rhs.executable && lhs.declaration == rhs.declaration && lhs.script == rhs.script
            && lhs.package.device == rhs.package.device && lhs.package.inode == rhs.package.inode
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
