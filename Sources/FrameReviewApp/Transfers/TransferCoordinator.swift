import AppKit
import FrameReviewCore
import Observation

/// Retain the original source lease and accept only exact, verified metadata replacements.
@MainActor
final class PhotoDropSelection {
    private(set) var captures: [PhotoCapture]
    let lease: FolderLease
    private let positions: [String: Int]

    let duplicateInPlace: Bool

    init(_ captures: [PhotoCapture], lease: FolderLease, duplicateInPlace: Bool = false) {
        self.duplicateInPlace = duplicateInPlace
        self.captures = captures
        self.lease = lease
        positions = Dictionary(captures.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    func advance(_ id: String, updating update: (PhotoCapture) -> PhotoCapture) {
        if let index = positions[id] { captures[index] = update(captures[index]) }
    }
}

@MainActor @Observable
final class TransferCoordinator {
    @ObservationIgnored var ingestVolumes = IngestVolumeDiscovery()
    @ObservationIgnored weak var pendingClipboard: PhotoDropSelection?
    @ObservationIgnored weak var pendingDrop: PhotoDropSelection?
    var snapshotRoots: [URL] = []
    var pendingInlineRename: PhotoCapture?
    var draft: TransferDraft? {
        didSet {
            guard oldValue !== draft else { return }
            oldValue?.cancelPendingWork()
            // A newly opened Ingest can use pending mount results. Closing or switching workflows cannot.
            if oldValue != nil || !(draft is IngestDraft) { ingestVolumes.cancel() }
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
