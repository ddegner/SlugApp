import AppKit
import FrameReviewCore
import Observation

@MainActor @Observable
final class TransferCoordinator {
    var pendingInlineRename: PhotoCapture?
    var draft: TransferDraft? {
        didSet {
            guard oldValue !== draft else { return }
            oldValue?.cancelPendingWork()
            window = nil
            if let draft { presentDraft?(draft) }
        }
    }
    var reservations: [UUID: TransferReservation]? {
        didSet { if oldValue == nil, reservations != nil { reservationsLoaded?() } }
    }
    // A handoff freezes its reviewed captures while a job is admitted to the journal.
    private(set) var admittedCaptureIDs: Set<String> = []

    func admit(_ captures: [PhotoCapture]) { admittedCaptureIDs = Set(captures.map(\.id)) }
    func releaseAdmission() { admittedCaptureIDs.removeAll() }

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
    @ObservationIgnored var presentDraft: ((TransferDraft) -> Void)?
    @ObservationIgnored var reservationsLoaded: (() -> Void)?
}

extension Workspace {
    var ingestDraft: IngestDraft? { dialog as? IngestDraft }
    var copyDraft: CopyDraft? { dialog as? CopyDraft }
    var renameDraft: RenameDraft? { dialog as? RenameDraft }
}
