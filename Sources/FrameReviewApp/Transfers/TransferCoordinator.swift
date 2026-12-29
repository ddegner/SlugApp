import AppKit
import FrameReviewCore
import Observation

/// Retain the original source lease and accept only exact, verified metadata replacements.
@MainActor @Observable
final class PhotoFileSelection {
    private(set) var captures: [PhotoCapture]
    private(set) var lease: FolderLease
    @ObservationIgnored private var positions: [String: Int]

    let duplicateInPlace: Bool

    init(_ captures: [PhotoCapture], lease: FolderLease, duplicateInPlace: Bool = false) {
        self.duplicateInPlace = duplicateInPlace
        self.captures = captures
        self.lease = lease
        positions = Dictionary(captures.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    var captureIDs: Dictionary<String, Int>.Keys { positions.keys }

    fileprivate func position(of photo: PhotoCapture) -> Int? {
        guard let index = positions[photo.id], captures[index].primary == photo.primary else { return nil }
        return index
    }

    func contains(_ photo: PhotoCapture) -> Bool { position(of: photo) != nil }

    /// Follow a verified server folder move only when every issued member
    /// survived the move. Preserve the original order and review keys.
    func followServerFolder(to destination: FolderLease, matching: (PhotoCapture) -> PhotoCapture?) {
        let moved = captures.compactMap(matching)
        guard moved.map(\.id) == captures.map(\.id) else { return }
        captures = moved
        lease = destination
    }

    /// Only the worker's verified source-to-photo mapping can replace paths.
    /// Apply it in one pass so a swap never consumes an already moved target.
    func followRename(_ moves: [String: PhotoCapture], from source: PhotoFileSelection) {
        let updated = captures.map { photo in
            source.contains(photo) ? moves[photo.id] ?? photo : photo
        }
        guard updated != captures else { return }
        let next = Dictionary(updated.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
        guard next.count == updated.count else { return }
        positions = next
        captures = updated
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

/// Readers keep using the scanned URLs until the worker verifies their moves.
/// An interrupted rename can publish only part of one group.
@MainActor
final class RenamePresentation {
    let selection: PhotoFileSelection
    private let recipe: RenameRecipe
    private let published: [Int: [String: String]]?

    init(_ selection: PhotoFileSelection, recipe: RenameRecipe, published: [Int: [String: String]]? = nil) {
        self.selection = selection
        self.recipe = recipe
        self.published = published
    }

    func confirmed(by job: FileJob) -> RenamePresentation? {
        if job.isComplete { return self }
        var names = [Int: [String: String]]()
        for item in job.items where item.outcome == .verified {
            names[item.group, default: [:]][item.source.lastPathComponent] = item.destination.lastPathComponent
        }
        return names.isEmpty ? nil : RenamePresentation(selection, recipe: recipe, published: names)
    }

    func filename(for capture: PhotoCapture, member: URL) -> String? {
        guard let index = selection.position(of: capture) else { return nil }
        if let published { return published[index]?[member.lastPathComponent] }
        return try? recipe.filename(groupOffset: index, extension: member.captureFileExtension, original: capture.storageStem)
    }
}

@MainActor @Observable
final class TransferCoordinator {
    @ObservationIgnored var ingestVolumes = IngestVolumeDiscovery()
    @ObservationIgnored weak var pendingClipboard: PhotoFileSelection?
    @ObservationIgnored weak var pendingDrop: PhotoFileSelection?
    struct FileRequest {
        let trash: PhotoFileSelection?
        var status: JobStatus
        let task: Task<Void, Never>
    }
    var fileJobs: [FileRequest] = []
    var pendingTrash: [PhotoFileSelection] { fileJobs.compactMap(\.trash) }

    /// Reserve the slot synchronously. The worker, status, and Stop target
    /// belong to this request until its final receipt has been recorded.
    func enqueueFileJob(_ status: JobStatus, trash: PhotoFileSelection? = nil,
                        perform: @escaping @MainActor () async -> Void) {
        let previous = fileJobs.last?.task
        let task = Task {
            await previous?.value
            await perform()
            fileJobs.removeFirst()
        }
        fileJobs.append(.init(trash: trash, status: status, task: task))
    }
    var renames: [RenamePresentation] = []
    var inlinePreparations: [FileRequest] = []

    func presentRename(_ selection: PhotoFileSelection, recipe: RenameRecipe) {
        renames.append(RenamePresentation(selection, recipe: recipe))
    }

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
    var unresolvedIngestOutputs: Set<String> = []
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
    var presentedRenameDraft: RenameDraft? {
        guard let draft = renameDraft else { return nil }
        if transferWorkflow.renames.contains(where: { draft.selection === $0.selection }) { return nil }
        return draft
    }

    func displayFilename(for capture: PhotoCapture, member: URL? = nil) -> String {
        let file = member ?? capture.primary.url
        if let stem = serverReview?.commands.reversed().lazy.compactMap({ $0.stopping ? nil : $0.names[capture.id] }).first {
            return stem + "." + file.captureFileExtension
        }
        for rename in transferWorkflow.renames.reversed() {
            if let name = rename.filename(for: capture, member: file) { return name }
        }
        return file.lastPathComponent
    }

    func displayStem(for capture: PhotoCapture) -> String {
        (displayFilename(for: capture) as NSString).deletingPathExtension
    }
}
