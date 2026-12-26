import Foundation
import FrameReviewCore
import Observation

enum CaptureOneSubmissionStage: Sendable {
    case preflight
    case creatingCatalog
    case importSubmitted
}

/// Owns catalog admission, progress, and durable receipts independently of review selection.
@MainActor @Observable
final class CaptureOneDelivery {
    var request: CaptureOneCatalogRequest?
    var status: JobStatus?
    private(set) var receipts: [UUID: CaptureOneCatalogReceipt]
    @ObservationIgnored let store: CaptureOneCatalogReceiptStore
    @ObservationIgnored let readError: String?
    @ObservationIgnored var task: Task<Void, Never>?
    /// Only the first remaining catalog may be submitted. Slice indices retain the original group positions.
    @ObservationIgnored var queue: ArraySlice<CatalogExportStep>?
    @ObservationIgnored var receiptID: UUID?
    @ObservationIgnored var stage: CaptureOneSubmissionStage = .preflight
    var submitted: Bool { stage == .importSubmitted }

    init(url: URL, initial: Result<[UUID: CaptureOneCatalogReceipt], any Error>? = nil) {
        let store = CaptureOneCatalogReceiptStore(url: url)
        self.store = store
        do {
            receipts = try initial?.get() ?? store.load()
            readError = nil
        } catch {
            receipts = [:]
            readError = error.localizedDescription
        }
    }

    var protectedSources: Set<URL>? { readError == nil ? Set(receipts.values.flatMap(\.originals)) : nil }
    var unverifiedOutcomes: [JobStatus] {
        receipts.values.sorted { $0.startedAt > $1.startedAt }.compactMap { receipt in
            receipt.unverifiedStatus.map { includingGroupTotals($0, total: receipt.groupCount) }
        }
    }

    /// Check Result can confirm the outstanding catalog but cannot send later groups.
    /// The group count survives retirement of the ordered report and predates it.
    func includingGroupTotals(_ status: JobStatus, total: Int?) -> JobStatus {
        guard let total else { return status }
        var counts = DeliveryCounts(total: total)
        for receipt in receipts.values where receipt.jobID == status.id { counts.include(receipt.groupOutcome) }
        var result = status
        if result.phase == .done && counts.accepted != total { result.phase = .failed }
        result.progress = .init(completed: counts.accepted, total: total)
        result.message = [status.message, counts.summary].compactMap { $0 }.joined(separator: "\n")
        return result
    }

    /// An active group has its own handoff admission. Keep the remaining
    /// groups protected through a catalog choice or a previous submission.
    func containsPendingPhoto(_ id: String) -> Bool {
        if let queue { return queue.contains { $0.request.captureIDs.contains(id) } }
        return request?.captureIDs.contains(id) == true
    }

    func dismissRequest() {
        let onDismiss = request?.onDismiss
        request = nil
        onDismiss?()
    }

    func receipt(for id: UUID) -> CaptureOneCatalogReceipt? {
        receipts[id] ?? receipts.values.first { $0.batchID == id && $0.phase != .verified }
    }

    func publishReceipts(_ value: [UUID: CaptureOneCatalogReceipt]) { receipts = value }
}
