import AppKit
import FrameReviewCore
import Observation

extension ReviewHistoryDirection {
    var name: String { self == .undo ? "Undo" : "Redo" }
    var completed: String { self == .undo ? "Undid" : "Redid" }
}

struct ReviewTagChange {
    var capture: PhotoCapture
    let before: Bool
    let after: Bool
}

struct ReviewLocalLabelChange {
    let id: String
    let before: LocalLabel
    let after: LocalLabel
}

struct ReviewArrangementChange {
    let folder: String
    let before: ReviewArrangement?
    let after: ReviewArrangement
}

enum ReviewHistoryEffect {
    case metadata(files: [MetadataFileChange], labels: [ReviewLocalLabelChange])
    case tags([ReviewTagChange])
    case arrangement(ReviewArrangementChange)
    case files(ReviewFileHistory)
    case folders([ReviewFolderHistory])

    @MainActor var byteCount: Int {
        switch self {
        case .metadata(let files, let labels): files.reduce(labels.count * 256) { $0 + $1.byteCount }
        case .tags(let changes): changes.reduce(0) { $0 + 256 + $1.capture.primary.url.path.utf8.count }
        case .arrangement(let change): (change.before?.historyByteCount ?? 0) + change.after.historyByteCount
        case .files(let change): change.byteCount
        case .folders(let changes): changes.count * 1_024
        }
    }
}

@MainActor @Observable
final class ReviewHistoryAction {
    let id = UUID()
    var name: String
    var sequence: UInt64 = 0
    let leases: [FolderLease]
    let targets: Set<String>
    @ObservationIgnored let recorder: MetadataChangeRecorder
    var effect: ReviewHistoryEffect?
    private(set) var settled = false
    @ObservationIgnored private var waiters: [CheckedContinuation<Bool, Never>] = []
    @ObservationIgnored var writeFailed = false
    @ObservationIgnored var failedSavingMarks = false
    @ObservationIgnored var previousLabels: [String: LocalLabel] = [:]
    @ObservationIgnored var metadataCaptures: [PhotoCapture] = []
    @ObservationIgnored var replayedFolders = Set<Int>()
    @ObservationIgnored var completedReplay: [MetadataFileChange.State] = []

    init(name: String, leases: [FolderLease], targets: Set<String>, recorder: MetadataChangeRecorder) {
        self.name = name
        self.leases = leases
        self.targets = targets
        self.recorder = recorder
    }

    var byteCount: Int {
        guard let effect else { return 0 }
        return effect.byteCount + captureByteCount
    }

    var captureByteCount: Int {
        metadataCaptures.reduce(0) { $0 + 384 + $1.files.count * 384 }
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

    private var retainedActions: [ReviewHistoryAction] {
        var actions = applied + reversed.map(\.action)
        if let replaying, !actions.contains(where: { $0 === replaying }) { actions.append(replaying) }
        return actions
    }

    func next(_ direction: ReviewHistoryDirection) -> ReviewHistoryAction? {
        switch direction {
        case .undo: applied.last
        case .redo: applied.contains(where: { !$0.settled }) ? nil : reversed.last?.action
        }
    }

    func begin(_ action: ReviewHistoryAction) {
        generation &+= 1
        action.sequence = generation
        applied.append(action)
    }

    func finish(_ action: ReviewHistoryAction, with effect: ReviewHistoryEffect?) {
        guard !action.settled else { return }
        if let effect, effect.byteCount + action.captureByteCount <= MetadataChangeRecorder.byteLimit {
            // An older disk job may finish after Undo has already run on a later edit.
            latestCommittedSequence = max(latestCommittedSequence, action.sequence)
            reversed.removeAll { $0.issuedThrough < action.sequence }
            action.finish(effect)
            trim()
        } else {
            applied.removeAll { $0 === action }
            action.finish(nil)
        }
    }

    func complete(_ action: ReviewHistoryAction, direction: ReviewHistoryDirection, started: UInt64) {
        switch direction {
        case .undo:
            applied.removeAll { $0 === action }
            if latestCommittedSequence <= started {
                reversed.append(Reversal(action: action, issuedThrough: started))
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
        action.completedReplay.removeAll()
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
        if case .files(let files) = action.effect {
            files.rebind(expected, to: actual)
        } else if case .tags(var tags) = action.effect {
            var changed = false
            for index in tags.indices where tags[index].capture.files.contains(expected) {
                tags[index].capture = tags[index].capture.replacingFile(expected, with: actual)
                changed = true
            }
            if changed { action.effect = .tags(tags) }
        }
    }

    private func trim() {
        var totalBytes = retainedActions.reduce(0) { $0 + $1.byteCount }
        while totalBytes > MetadataChangeRecorder.byteLimit,
              let index = applied.firstIndex(where: { $0.settled && $0 !== replaying }) {
            totalBytes -= applied.remove(at: index).byteCount
        }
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
