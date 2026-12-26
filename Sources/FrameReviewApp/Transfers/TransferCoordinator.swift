import AppKit
import FrameReviewCore
import Observation

/// Retain the original source lease and accept only exact, verified metadata replacements.
@MainActor @Observable
final class PhotoFileSelection {
    private(set) var captures: [PhotoCapture]
    let lease: FolderLease
    @ObservationIgnored private var positions: [String: Int]

    let duplicateInPlace: Bool

    init(_ captures: [PhotoCapture], lease: FolderLease, duplicateInPlace: Bool = false) {
        self.duplicateInPlace = duplicateInPlace
        self.captures = captures
        self.lease = lease
        positions = Dictionary(captures.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    @discardableResult
    func advance(_ id: String, updating update: (PhotoCapture) -> PhotoCapture) -> (PhotoCapture, PhotoCapture)? {
        guard let index = positions[id] else { return nil }
        let previous = captures[index]
        let updated = update(previous)
        guard updated != previous else { return nil }
        if updated.id != id {
            guard positions[updated.id] == nil, previous.primary == updated.primary else { return nil }
            positions[id] = nil
            positions[updated.id] = index
        }
        captures[index] = updated
        return (previous, updated)
    }
}

@MainActor @Observable
final class TransferCoordinator {
    @ObservationIgnored var ingestVolumes = IngestVolumeDiscovery()
    @ObservationIgnored var previewRequests: [UUID: PhotoFileSelection] = [:]
    @ObservationIgnored weak var pendingClipboard: PhotoFileSelection?
    @ObservationIgnored weak var pendingDrop: PhotoFileSelection?
    var pendingTrash: PhotoFileSelection?
    var snapshotRoots: [URL] = []
    var pendingInlineRename: PhotoFileSelection?
    var inlineRenameProgress: JobStatus?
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
    var reservations: [UUID: TransferReservation]?
    // A handoff freezes its reviewed captures while a job is admitted to the journal.
    private(set) var admittedCaptureIDs: Set<String> = []

    func admit(_ captures: [PhotoCapture]) { admittedCaptureIDs = Set(captures.map(\.id)) }
    func releaseAdmission() { admittedCaptureIDs.removeAll() }

    var stopRequested = false
    var liveProgress: TransferProgressUpdate?
    var runningItems: [UUID: FileJobItem] = [:]
    var currentJob: FileJob? { didSet { currentJobSummary = currentJob?.summary } }
    private(set) var currentJobSummary: FileJobSummary?
    var task: Task<Void, Never>?
    var stoppedIngest: JobStatus?
    var commitTask: Task<Void, Never>?
    @ObservationIgnored var ingestGrid: IngestGridSession?
    @ObservationIgnored weak var window: NSWindow?
    @ObservationIgnored var presentDraft: ((TransferDraft) -> Void)?
}

extension Workspace {
    var ingestDraft: IngestDraft? { dialog as? IngestDraft }
    var copyDraft: CopyDraft? { dialog as? CopyDraft }
    var renameDraft: RenameDraft? { dialog as? RenameDraft }
}
