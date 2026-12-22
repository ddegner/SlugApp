import AppKit
import FrameReviewCore
import Observation

extension ReviewHistoryDirection {
    var name: String { self == .undo ? "Undo" : "Redo" }
    var completed: String { self == .undo ? "Undid" : "Redid" }
}

struct ReviewLocalLabelChange {
    static let byteCost = 256
    let id: String
    let before: LocalLabel
    let after: LocalLabel
}

struct SurveyRowChange {
    weak var grouping: SurveyGrouping?
    let before: [[String]]?
    let after: [[String]]?

    @MainActor init(_ grouping: SurveyGrouping, rows: [[String]]?) {
        self.grouping = grouping
        before = grouping.rows
        after = rows
    }

    @MainActor func apply(_ direction: ReviewHistoryDirection) {
        grouping?.rows = direction == .undo ? before : after
    }

    var overhead: Int {
        [before, after].compactMap { $0 }.reduce(0) { total, rows in
            total + rows.reduce(0) { $0 + 32 + $1.count * 32 }
        }
    }
}

struct ReviewArrangementChange {
    let folder: String
    let before: ReviewArrangement?
    let after: ReviewArrangement
    var surveySort: ReviewSort?
    var surveyReverse = false
    var surveyCustomSlot: Int?
    var surveyRows: SurveyRowChange?
}

enum ReviewHistoryEffect {
    case metadata(files: [MetadataFileChange], labels: [ReviewLocalLabelChange])
    case arrangement(ReviewArrangementChange)
    case surveyRows(SurveyRowChange)
    case files(ReviewFileHistory)
    case copies(UUID)
    case locations([FileLocationReceipt])
    case folders([FolderJob.Receipt])

    @MainActor var overhead: Int {
        switch self {
        case .metadata(_, let labels): labels.count * ReviewLocalLabelChange.byteCost
        case .arrangement(let change):
            (change.before?.historyByteCount ?? 0) + change.after.historyByteCount + (change.surveyRows?.overhead ?? 0)
        case .surveyRows(let change): change.overhead
        case .files(let change): change.byteCount
        case .copies: 128
        case .locations(let receipts): receipts.count * 512
        case .folders(let changes): changes.reduce(0) { $0 + $1.byteCount }
        }
    }

    var metadataBytes: Int {
        guard case .metadata(let files, _) = self else { return 0 }
        return files.reduce(0) { $0 + $1.byteCount }
    }
}

@MainActor @Observable
final class ReviewHistoryAction {
    let id: UUID
    var name: String
    var sequence: UInt64 = 0
    private(set) var leases: [FolderLease]
    var targets: Set<String>
    @ObservationIgnored let recorder: MetadataChangeRecorder
    var effect: ReviewHistoryEffect?
    private(set) var settled = false
    @ObservationIgnored private var waiters: [CheckedContinuation<Bool, Never>] = []
    @ObservationIgnored var writeFailed = false
    @ObservationIgnored var locationMarks: [String: (before: LocalMark?, after: LocalMark?)] = [:]
    @ObservationIgnored var restoredFiles: [URL: FileLocationReceipt.Restoration] = [:]
    @ObservationIgnored var previousLabels: [String: LocalLabel] = [:]
    @ObservationIgnored var metadataCaptures: [PhotoCapture] = []
    @ObservationIgnored var overhead: MetadataHistoryBudget.Reservation?

    init(name: String, leases: [FolderLease], targets: Set<String>, recorder: MetadataChangeRecorder, id: UUID = UUID()) {
        self.id = id
        self.name = name
        self.leases = leases
        self.targets = targets
        self.recorder = recorder
    }

    var captureByteCount: Int {
        metadataCaptures.reduce(locationMarks.count * 256) { $0 + 384 + $1.files.count * 384 }
    }

    /// Provider URLs arrive after acceptance but before the worker gets its targets.
    func retainDropSources(_ sources: [FolderLease]) {
        guard !settled, targets.isEmpty else { return }
        leases.append(contentsOf: sources)
    }

    func finish(_ effect: ReviewHistoryEffect?) {
        guard !settled else { return }
        self.effect = effect
        settled = true
        for waiter in waiters { waiter.resume(returning: effect != nil) }
        waiters.removeAll()
    }

    func result() async -> Bool {
        if settled { return effect != nil }
        return await withCheckedContinuation { waiters.append($0) }
    }

    func discard() {
        finish(nil)
        effect = nil
        overhead = nil
    }
}

/// A single issue-ordered history shared by the two review windows and all folders in the workspace.
@MainActor @Observable
final class ReviewUndoHistory {
    private struct Reversal {
        let action: ReviewHistoryAction
        let issuedThrough: UInt64
    }

    private var applied: [ReviewHistoryAction] = []
    private var reversed: [Reversal] = []
    var replaying: ReviewHistoryAction?
    private(set) var generation: UInt64 = 0
    private var latestCommittedSequence: UInt64 = 0
    let budget: MetadataHistoryBudget

    init(byteLimit: Int = MetadataChangeRecorder.byteLimit) {
        budget = MetadataHistoryBudget(limit: byteLimit)
    }

    private var retainedActions: [ReviewHistoryAction] {
        var actions = applied + reversed.map(\.action)
        if let replaying, !actions.contains(where: { $0 === replaying }) { actions.append(replaying) }
        return actions
    }

    func next(_ direction: ReviewHistoryDirection) -> ReviewHistoryAction? {
        func active(_ action: ReviewHistoryAction) -> Bool {
            if case .surveyRows(let change) = action.effect { return change.grouping != nil }
            return true
        }
        return switch direction {
        case .undo: applied.last(where: { active($0) })
        case .redo: applied.contains(where: { !$0.settled }) ? nil : reversed.last(where: { active($0.action) })?.action
        }
    }

    func begin(_ action: ReviewHistoryAction) {
        generation &+= 1
        action.sequence = generation
        applied.append(action)
    }

    func reserveMetadataScope(for action: ReviewHistoryAction) {
        let bytes = action.captureByteCount + action.metadataCaptures.count * ReviewLocalLabelChange.byteCost
        guard (action.overhead?.count ?? 0) < bytes else { return }
        action.overhead = nil
        action.overhead = action.recorder.reserveScope(bytes: bytes) { evictOldestSettled() }
    }

    func finish(_ action: ReviewHistoryAction, with effect: ReviewHistoryEffect?, historyBoundary: Bool = false) {
        guard !action.settled else { return }
        guard effect != nil || historyBoundary else {
            applied.removeAll { $0 === action }
            action.discard()
            return
        }
        // An older disk job may finish after Undo has already run on a later edit.
        latestCommittedSequence = max(latestCommittedSequence, action.sequence)
        let obsoleteRedo = reversed.filter { $0.issuedThrough < action.sequence }
        reversed.removeAll { $0.issuedThrough < action.sequence }
        for item in obsoleteRedo where item.action !== replaying { item.action.discard() }

        if let effect {
            let overhead = effect.overhead + action.captureByteCount
            if overhead + effect.metadataBytes <= budget.limit {
                if let held = action.overhead, held.count >= overhead {
                    action.finish(effect)
                    return
                }
                action.overhead = nil
                if let reservation = reserve(overhead) {
                    action.overhead = reservation
                    action.finish(effect)
                    return
                }
            }
        }
        let bytesBeforeInvalidation = budget.retainedBytes
        invalidate(action, olderOnly: true, effect: effect)
        if action.recorder.capacityExceeded, budget.retainedBytes == bytesBeforeInvalidation {
            // A full budget must make room for later saves even if this save touched unrelated photos.
            _ = evictOldestSettled()
        }
    }

    func complete(_ action: ReviewHistoryAction, direction: ReviewHistoryDirection, started: UInt64) {
        switch direction {
        case .undo:
            applied.removeAll { $0 === action }
            if action.effect != nil && latestCommittedSequence <= started {
                reversed.append(Reversal(action: action, issuedThrough: started))
            } else {
                action.discard()
            }
        case .redo:
            reversed.removeAll { $0.action === action }
            // New actions admitted while disk work was in flight stay on top.
            if let index = applied.firstIndex(where: { $0.sequence > action.sequence }) {
                applied.insert(action, at: index)
            } else {
                applied.append(action)
            }
        }
    }

    func discardFailedReplay(_ action: ReviewHistoryAction) {
        invalidate(action, olderOnly: false, effect: action.effect)
    }

    private func invalidate(_ action: ReviewHistoryAction, olderOnly: Bool, effect: ReviewHistoryEffect?) {
        func folders(_ entry: ReviewHistoryAction, effect: ReviewHistoryEffect?) -> [URL] {
            if case .folders(let changes) = effect { return changes.flatMap(\.affectedFolders) }
            if entry.targets.isEmpty {
                return entry.leases.map(\.url)
            }
            return []
        }
        let roots = folders(action, effect: effect)
        func shouldDiscard(_ other: ReviewHistoryAction) -> Bool {
            if other === action { return true }
            if olderOnly, other.sequence > action.sequence { return false }
            if !other.targets.isDisjoint(with: action.targets) { return true }
            let otherRoots = folders(other, effect: other.effect)
            return roots.contains { root in
                other.targets.contains { PhotoLibrary.captureID($0, isWithin: root) }
                    || otherRoots.contains {
                        PhotoLibrary.fileURL($0, isWithin: root, allowsEqual: true)
                            || PhotoLibrary.fileURL(root, isWithin: $0, allowsEqual: true)
                    }
            } || otherRoots.contains { root in
                action.targets.contains { PhotoLibrary.captureID($0, isWithin: root) }
            }
        }
        let discarded = retainedActions.filter(shouldDiscard)
        let discardedIDs = Set(discarded.map(\.id))
        applied.removeAll { discardedIDs.contains($0.id) }
        reversed.removeAll { discardedIDs.contains($0.action.id) }
        for entry in discarded where entry !== replaying || entry === action { entry.discard() }
    }

    func rebind(_ expected: MetadataFileChange.State, to actual: MetadataFileChange.State, at url: URL) {
        for action in retainedActions {
            if case .metadata(var files, let labels) = action.effect {
                var changed = false
                for index in files.indices where files[index].url == url {
                    let before = files[index].before
                    let after = files[index].after
                    files[index].rebind(expected, to: actual)
                    changed = changed || before != files[index].before || after != files[index].after
                }
                if changed { action.effect = .metadata(files: files, labels: labels) }
            }
            if let old = expected.file, let new = actual.file {
                rebindCaptureFiles(action, from: old, to: new)
            }
        }
    }

    func hasMetadataReceipt(for photo: PhotoFile) -> Bool {
        retainedActions.contains { action in
            guard case .metadata(let files, _) = action.effect else { return false }
            return files.contains { $0.before.file == photo || $0.after.file == photo }
        }
    }

    func rebindMovedFile(_ expected: PhotoFile, to actual: PhotoFile, state: MetadataFileChange.State?) {
        for action in retainedActions {
            if let state, case .metadata(var files, let labels) = action.effect {
                for index in files.indices where files[index].url == expected.url {
                    if files[index].before.file == expected { files[index].rebind(files[index].before, to: state) }
                    if files[index].after.file == expected { files[index].rebind(files[index].after, to: state) }
                }
                action.effect = .metadata(files: files, labels: labels)
            }
            rebindCaptureFiles(action, from: expected, to: actual)
        }
    }

    private func rebindCaptureFiles(_ action: ReviewHistoryAction, from expected: PhotoFile, to actual: PhotoFile) {
        for index in action.metadataCaptures.indices where action.metadataCaptures[index].files.contains(expected) {
            action.metadataCaptures[index] = action.metadataCaptures[index].replacingFile(expected, with: actual)
        }
        switch action.effect {
        case .files(let files): files.rebind(expected, to: actual)
        case .copies, .locations:
            // Large copies retain a journal ID. Keep only the revisions Slug:
            // itself restored between publication and a later Undo or Redo.
            let url = expected.url
            guard action !== replaying, url == actual.url,
                  action.targets.contains(CopyDestinations.captureID(for: url))
                    || action.targets.contains(PhotoLibrary.captureID(for: url, caseSensitive: true)) else { return }
            let first = action.restoredFiles[url].flatMap { $0.after == expected ? $0.before : nil }
            action.restoredFiles[url] = (first ?? expected, actual)
        default: break
        }
    }

    private func reserve(_ overhead: Int) -> MetadataHistoryBudget.Reservation? {
        while true {
            if let reservation = budget.reserve(overhead) { return reservation }
            guard evictOldestSettled() else { return nil }
        }
    }

    private func evictOldestSettled() -> Bool {
        if let index = applied.firstIndex(where: { $0.settled && $0 !== replaying }) {
            applied.remove(at: index).discard()
        } else if let redo = reversed.first, redo.action !== replaying {
            // Remove the furthest Redo so the remaining sequence stays executable.
            reversed.removeFirst().action.discard()
        } else {
            return false
        }
        return true
    }
}

@MainActor @Observable
final class ReviewStatusMessage {
    private(set) var text: String?
    @ObservationIgnored private var currentID: UUID?
    @ObservationIgnored private var expiration: Task<Void, Never>?

    @discardableResult
    func post(_ text: String, duration: Duration? = nil) -> UUID {
        expiration?.cancel()
        let id = UUID()
        currentID = id
        self.text = text
        let readingTime = Duration.milliseconds(max(3_000, text.count * 55))
        expiration = Task { [weak self] in
            do { try await Task.sleep(for: duration ?? readingTime) } catch { return }
            self?.dismiss(id)
        }
        return id
    }

    func dismiss(_ id: UUID?) {
        guard let id, currentID == id else { return }
        currentID = nil
        expiration?.cancel()
        expiration = nil
        text = nil
    }
}
