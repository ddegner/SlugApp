import AppKit
import FrameReviewCore
import Observation

@MainActor @Observable
final class TransferCoordinator {
    var pendingInlineRename: PhotoCapture?
    var draft: TransferDraft? {
        didSet {
            if oldValue !== draft { oldValue?.cancelIngestScans(); oldValue?.cancelPreview() }
            draftChanged?(oldValue, draft)
        }
    }
    var reservations: [UUID: TransferReservation]? {
        didSet { if oldValue == nil, reservations != nil { reservationsLoaded?() } }
    }
    var isRunning = false
    var stopRequested = false
    var liveProgress: LiveTransferProgress?
    var runningItems: [UUID: FileJobItem] = [:]
    var currentJob: FileJob? { didSet { currentJobSummary = currentJob?.summary } }
    private(set) var currentJobSummary: FileJobSummary?
    @ObservationIgnored var task: Task<Void, Never>?
    @ObservationIgnored var commitTask: Task<Void, Never>?
    @ObservationIgnored var ingestGrid: IngestGridSession?
    @ObservationIgnored weak var window: NSWindow?
    @ObservationIgnored var draftChanged: ((TransferDraft?, TransferDraft?) -> Void)?
    @ObservationIgnored var reservationsLoaded: (() -> Void)?
}
