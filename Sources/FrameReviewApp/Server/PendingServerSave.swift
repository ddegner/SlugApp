import Foundation
import FrameReviewCore

/// The only persisted client-side operation is a question about a job already
/// submitted. This file has no executable command and survives media eviction.
struct PendingServerSave: Codable {
    struct Target: Codable {
        let id: String
        let revision: String
        let name: String
        init(_ row: RemotePhoto) {
            id = row.id
            revision = row.revision
            name = row.relativeName
        }
    }

    let peer: String
    let root: String
    let path: [String]
    let job: UUID
    let action: ServerReview.History
    let targets: [Target]
    let caption: String?
    let previous: UUID?
    // Older clients stored only the caption. Keep the submitted field values
    // for copying if verification fails, never a command to run on reconnect.
    var changes: InspectorEdits? = nil
    var includesSubfolders: Bool? = nil
    var folderJob: Bool? = nil

    static func read(at file: URL) throws -> Self? {
        do { return try JSONDecoder().decode(Self.self, from: Data(contentsOf: file)) }
        catch CocoaError.fileReadNoSuchFile { return nil }
    }

    func store(at file: URL) throws {
        let data = try JSONEncoder().encode(self)
        let temporary = file.deletingLastPathComponent().appendingPathComponent(".slug-" + job.uuidString)
        try data.write(to: temporary, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let handle = try FileHandle(forWritingTo: temporary)
        try handle.synchronize()
        try handle.close()
        // A second instance cannot replace a question that has not been settled.
        try FileManager.default.moveItem(at: temporary, to: file)
    }

    func clear(at file: URL) throws {
        guard try Self.read(at: file)?.job == job else { return }
        try FileManager.default.removeItem(at: file)
    }
}
