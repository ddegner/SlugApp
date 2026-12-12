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

    var receiptIDs: Set<UUID> { (supersededReceipts ?? []).union([id]) }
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

    // Serialize recovery edits with inspection. A cancellation after publication must
    // still checkpoint the result before the writer releases the capture.
    func checkpoint(_ record: PendingMetadataEmbedding) throws { try save(record) }

    func retire(_ ids: Set<UUID>) throws {
        for id in ids { try discard(id) }
    }

    /// A verified manual embed can cover several independent sidecar edits. Keep
    /// image-only receipts and any other projections until they have their own proof.
    func retireVerifiedProjections(
        for capture: PhotoCapture, from original: PhotoFile, to updated: PhotoFile,
        in folder: URL, at version: XMPVersion, requiresReceipt: Bool
    ) throws -> (canResolve: Bool, retired: [UUID]) {
        let images = capture.files.filter { $0.kind.isImage }
        var matched = false
        var retained = false
        var retired: [UUID] = []
        for var receipt in try records(in: folder) where receipt.captureID == capture.id {
            guard let target = receipt.remaining.first(where: { $0.image.url == original.url }) else { continue }
            matched = true
            guard receipt.imageOnly != true,
                  target.sidecarVersion == version || (receipt.uncertain.isEmpty && receipt.expectedImages == images) else {
                retained = true
                continue
            }
            receipt.remaining.removeAll { $0.image.url == original.url }
            receipt.uncertain.remove(original.url)
            if let index = receipt.expectedImages.firstIndex(of: original) {
                receipt.expectedImages[index] = updated
            }
            try save(receipt)
            if receipt.remaining.isEmpty { retired.append(receipt.id) }
        }
        return (!retained && (matched || !requiresReceipt), retired)
    }

    /// The sidecar and image writers call this synchronously before exchanging files.
    nonisolated func save(_ record: PendingMetadataEmbedding) throws {
        let path = path(for: record.id)
        if record.remaining.isEmpty {
            try discard(record.id)
        } else {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try JSONEncoder().encode(record).write(to: path, options: .atomic)
        }
    }

    private nonisolated func discard(_ id: UUID) throws {
        do {
            try FileManager.default.removeItem(at: path(for: id))
        } catch let error as CocoaError where Self.missing(error) {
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
