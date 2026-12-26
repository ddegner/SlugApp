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

/// The first catalog keeps the order until the parent outcome reaches the Log.
/// A dismissal or failed preflight can end the command without another receipt.
struct CatalogExportPlan: Codable, Equatable, Sendable {
    struct Target: Codable, Equatable, Sendable {
        let id: UUID
        let name: String?
        let selection: String
    }

    struct Decision: Codable, Equatable, Sendable {
        let target: UUID
        let outcome: OperationOutcome
        let stopped: Bool
        let destination: String?
        let message: String
    }

    let targets: [Target]
    var decision: Decision?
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
    var groupCount: Int?
    var openBatch: CatalogExportPlan?

    // Legacy receipts did not have a command-level outcome.
    var jobID: UUID { groupCount == nil ? id : batchID ?? id }

    var groupOutcome: OperationOutcome {
        switch phase {
        case .verified: .verified
        case .awaitingVerification: .uncertain
        case .needsAttention: .failed
        }
    }

    // A localized message never proves that submission did not happen.
    var canRetryImport: Bool { phase == .needsAttention && importNotSubmitted == true }

    var logJob: JobLogSnapshot.Job {
        .init(id: id, workflow: .captureOneCatalog, date: startedAt, destination: catalog.lastPathComponent)
    }

    var unverifiedStatus: JobStatus? {
        guard phase != .verified else { return nil }
        return JobStatus(
            id: jobID, workflow: .captureOneCatalog,
            phase: phase == .awaitingVerification ? .awaitingVerification : .needsAttention,
            destination: catalog.path,
            message: detail ?? "Check this catalog to see which originals Capture One added."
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
