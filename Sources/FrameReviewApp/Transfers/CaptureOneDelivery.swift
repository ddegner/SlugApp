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
        receipts.values.sorted { $0.startedAt > $1.startedAt }.compactMap(\.unverifiedStatus)
    }

    func dismissRequest() {
        request?.afterVerification = nil
        request = nil
    }
    func publishReceipts(_ value: [UUID: CaptureOneCatalogReceipt]) { receipts = value }
}
