import Foundation
import FrameReviewCore

struct PendingMetadataEmbedding: Codable, Sendable {
    struct EditorialDraft: Codable, Sendable {
        let source: PhotoFile
        let writtenValue: XMPMetadata
    }

    let id: UUID
    let folder: URL
    let captureID: String
    var previousSidecarVersion: XMPVersion?
    var expectedImages: [PhotoFile]
    var remaining: [CaptureMetadataProjection]
    var uncertain: Set<URL> = []
    var supersededReceipts: Set<UUID>?
    var imageOnly: Bool?
    var intendedImageVersions: [URL: XMPVersion]?
    var editorialDraft: EditorialDraft?
    var lastFailure: String?
}

actor MetadataEmbeddingJournal {
    struct Inspection: Sendable {
        struct Problem: Sendable {
            let file: URL
            let message: String
        }

        let records: [PendingMetadataEmbedding]
        let problems: [Problem]
    }

    private let folder: URL

    init(folder: URL) { self.folder = folder }

    func records(in directory: URL) throws -> [PendingMetadataEmbedding] {
        try inspect(in: directory).records
    }

    func record(_ id: UUID, in directory: URL) throws -> PendingMetadataEmbedding? {
        guard let value = try read(path(for: id)) else { return nil }
        guard value.id == id, value.folder.standardizedFileURL.path == directory.standardizedFileURL.path else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return value
    }

    func inspect(in directory: URL) throws -> Inspection {
        let manager = FileManager.default
        let files: [URL]
        do {
            files = try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        } catch let error as CocoaError where Self.missing(error) {
            return Inspection(records: [], problems: [])
        }
        let path = directory.standardizedFileURL.path
        var records: [PendingMetadataEmbedding] = []
        var problems: [Inspection.Problem] = []
        for file in files where file.pathExtension == "json" {
            do {
                guard let value = try read(file) else { continue }
                guard value.id.uuidString == file.deletingPathExtension().lastPathComponent else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                if value.folder.standardizedFileURL.path == path { records.append(value) }
            } catch {
                problems.append(Inspection.Problem(file: file, message: error.localizedDescription))
            }
        }
        return Inspection(records: records, problems: problems)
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

    private func read(_ file: URL) throws -> PendingMetadataEmbedding? {
        do {
            return try JSONDecoder().decode(PendingMetadataEmbedding.self, from: Data(contentsOf: file))
        } catch let error as CocoaError where Self.missing(error) {
            // A worker can retire a receipt while an inspection is reading the directory listing.
            return nil
        }
    }

    private nonisolated static func missing(_ error: CocoaError) -> Bool {
        error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile
    }
}
