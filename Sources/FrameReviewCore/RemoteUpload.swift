import Foundation
import CryptoKit
import Darwin
import SlugWire

/// A bounded reader shared by destinations that need to send local files
/// to Slug Server. Hold no more than one source descriptor at a time.
public actor RemoteUpload {
    private struct Source: Sendable {
        let url: URL
        let version: FileVersion
        let description: RemoteUploadFile

        init(_ url: URL, matching member: PhotoFile?) throws {
            guard url.isFileURL, SlugWire.isLeaf(url.lastPathComponent) else {
                throw RemoteError("Choose files with visible names.")
            }
            let version = try FileVersion.read(url, matching: member)
            self.url = url
            self.version = version
            let (base, overflow) = Int64(version.modified.seconds).multipliedReportingOverflow(by: 1_000_000_000)
            let (time, truncated) = base.addingReportingOverflow(Int64(version.modified.nanoseconds))
            guard !overflow, !truncated else { throw RemoteError("Check the date of \(url.lastPathComponent).") }
            description = RemoteUploadFile(name: url.lastPathComponent, bytes: version.byteCount, modifiedNanoseconds: time)
        }

        func confirm(_ input: FileHandle) throws {
            var state = stat()
            guard fstat(input.fileDescriptor, &state) == 0, try FileVersion(state: state, url: url) == version else {
                throw RemoteError("\(description.name) changed during the upload.")
            }
        }
    }

    public nonisolated let groups: [[RemoteUploadFile]]
    private let sources: [[Source]]
    private var input: FileHandle?
    private var position: Int64 = 0
    private var index = 0
    private var member = 0

    private init(_ sources: [[Source]]) {
        self.sources = sources
        groups = sources.map { $0.map(\.description) }
    }

    @concurrent public static func prepare(_ input: PhotoDropPlan.Input, staged: [URL]) async throws -> RemoteUpload {
        let groups = try PhotoDropPlan.uploadGroups(input, staged: staged)
        guard (1...SlugWire.maxEditCount).contains(groups.count) else { throw RemoteError("Drop up to 2,000 photos or files at a time.") }
        return RemoteUpload(try groups.map { group in
            try Task.checkCancellation()
            return try group.files.map { url in
                let reviewed = group.reviewedCapture?.files.first { $0.url == url }
                return try Source(url, matching: reviewed)
            }
        })
    }

    /// Nil means the caller can request publication. No data is retried
    /// automatically after an acknowledgment goes missing.
    public func next(_ progress: RemoteCopyProgress) throws -> RemoteCommand? {
        try Task.checkCancellation()
        guard progress.total == sources.count, progress.completed == index, sources.indices.contains(index) else {
            throw RemoteError("Unexpected upload progress.")
        }
        let group = sources[index]
        guard member < group.count else {
            for source in group where try FileVersion.read(source.url) != source.version {
                throw RemoteError("\(source.description.name) changed during the upload.")
            }
            index += 1
            member = 0
            return nil
        }
        let source = group[member]
        if input == nil {
            let fd = open(source.url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else { throw RemoteError("Cannot read \(source.description.name).") }
            input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        }
        guard let handle = input else { throw RemoteError("Cannot read the selected file.") }
        try source.confirm(handle)
        let count = Int(min(Int64(SlugWire.chunk), source.version.byteCount - position))
        let data = count == 0 ? Data() : try handle.read(upToCount: count)
        guard let data, data.count == count else { throw RemoteError("Could not read all of \(source.description.name).") }
        let command = RemoteCommand.uploadChunk(progress: progress, member: member, offset: position,
                                                 data: data, checksum: Data(SHA256.hash(data: data)).base64EncodedString())
        position += Int64(count)
        if position == source.version.byteCount {
            try source.confirm(handle)
            try handle.close()
            input = nil
            position = 0
            member += 1
        }
        return command
    }
}
