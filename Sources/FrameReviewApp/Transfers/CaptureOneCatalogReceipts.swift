import FrameReviewCore
import Foundation

struct CaptureOneImportNotSubmitted: LocalizedError {
    let detail: String

    var errorDescription: String? { detail }
}

struct CaptureOneHandoffNotStarted: LocalizedError {
    let detail: String

    var errorDescription: String? { detail }
}

struct CaptureOneCatalogReceipt: Codable, Equatable, Identifiable, Sendable {
    enum Phase: String, Codable, Sendable {
        case awaitingVerification, verified, needsAttention
    }

    let id: UUID
    let catalog: URL
    let originals: [URL]
    let folderBookmark: Data?
    let startedAt: Date
    var phase: Phase = .awaitingVerification
    var detail: String?
    var allowOtherImages: Bool?
    var importNotSubmitted: Bool?
    var batchID: UUID?

    var canRetryImport: Bool {
        guard batchID == nil, phase != .verified else { return false }
        // Older Add attempts could retain this flag after submitting a retry.
        if importNotSubmitted == true { return phase == .needsAttention || allowOtherImages != true }
        // Older versions reported this exact error before configuring or submitting an import.
        return phase == .needsAttention
            && detail == "Capture One created the catalog at a different location. Capture One created \(catalog.path)."
    }

    var logJob: JobLogSnapshot.Job {
        .init(id: id, workflow: .captureOneCatalog, date: startedAt, destination: catalog.lastPathComponent)
    }

    var unverifiedStatus: JobStatus? {
        guard batchID == nil, phase != .verified else { return nil }
        return JobStatus(
            id: id, workflow: .captureOneCatalog,
            phase: phase == .awaitingVerification ? .awaitingVerification : .needsAttention,
            destination: catalog.path,
            message: detail ?? "Check this catalog to verify which originals Capture One added."
        )
    }
}

struct CaptureOneCatalogReceiptStore {
    let url: URL

    func load() throws -> [UUID: CaptureOneCatalogReceipt] {
        do {
            return try JSONDecoder().decode([UUID: CaptureOneCatalogReceipt].self, from: Data(contentsOf: url))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return [:]
        }
    }

    func save(_ receipts: [UUID: CaptureOneCatalogReceipt]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(receipts).write(to: url, options: [.atomic])
    }
}
