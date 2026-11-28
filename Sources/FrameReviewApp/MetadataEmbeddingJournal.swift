import Foundation
import FrameReviewCore

struct PendingMetadataEmbedding: Codable, Sendable {
    let id: UUID
    let folder: URL
    let captureID: String
    var previousSidecarVersion: XMPVersion?
    var expectedImages: [PhotoFile]
    var remaining: [CaptureMetadataProjection]
    var uncertain: Set<URL> = []
    var supersededReceipts: Set<UUID>?
}

actor MetadataEmbeddingJournal {
    private let folder: URL

    init(folder: URL) { self.folder = folder }

    func records(in directory: URL) throws -> [PendingMetadataEmbedding] {
        let manager = FileManager.default
        let files: [URL]
        do {
            files = try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
        let path = directory.standardizedFileURL.path
        return try files.filter { $0.pathExtension == "json" }.map {
            try JSONDecoder().decode(PendingMetadataEmbedding.self, from: Data(contentsOf: $0))
        }.filter { $0.folder.standardizedFileURL.path == path }
    }

    nonisolated func save(_ record: PendingMetadataEmbedding) throws {
        let path = path(for: record.id)
        if record.remaining.isEmpty {
            try discard(record.id)
        } else {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try JSONEncoder().encode(record).write(to: path, options: .atomic)
        }
    }

    nonisolated func discard(_ id: UUID) throws {
        do {
            try FileManager.default.removeItem(at: path(for: id))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return
        }
    }

    private nonisolated func path(for id: UUID) -> URL {
        folder.appending(path: id.uuidString).appendingPathExtension("json")
    }
}
