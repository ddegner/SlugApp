import Foundation
import FrameReviewCore
import Observation

/// Restoring an XMP can also restore a failed companion write. A subsequent
/// repair has its own receipt on the image that it actually changed.
struct MetadataIssueChange {
    let file: URL
    let before: MetadataWriteIssue?
    let after: MetadataWriteIssue?

    var byteCost: Int {
        [before, after].compactMap { $0 }.reduce(384) {
            $0 + $1.message.utf8.count + $1.fields.count * 128
        }
    }

    func restoring(_ direction: ReviewHistoryDirection, over current: MetadataWriteIssue?) -> MetadataWriteIssue? {
        let source = direction == .undo ? after : before
        let destination = direction == .undo ? before : after
        if current == source { return destination }
        // Unrelated failures can occur without creating a new history step.
        // Keep their fields and any uncertainty, even on the same image.
        guard var merged = current ?? destination, !merged.publicationUncertain else { return current }
        for (field, job) in source?.sidecarEdits ?? [:] where merged.sidecarEdits[field] == job {
            merged.fields.remove(field)
            merged.sidecarEdits[field] = nil
        }
        if let destination {
            for field in destination.fields where !merged.fields.contains(field) {
                merged.fields.insert(field)
                merged.sidecarEdits[field] = destination.sidecarEdits[field]
            }
            merged.needsSavedEmbedding = merged.needsSavedEmbedding || destination.needsSavedEmbedding
        }
        return merged.fields.isEmpty && !merged.needsSavedEmbedding ? nil : merged
    }
}

@MainActor @Observable
final class ReviewMarksEntry {
    let captureID: String
    fileprivate(set) var localMark: LocalMark?
    /// A nil flag still allows a pick saved by an older version of Slug: to appear.
    fileprivate(set) var portableTag: Bool?
    /// A readable file without a tag counts as untagged unless there is a local pick.
    fileprivate var tagVersion: String?
    /// nil is unread; zero is a verified unrated value.
    fileprivate(set) var rating: Int?
    fileprivate(set) var savedLabel: KnownLabel?
    fileprivate(set) var isLoading = false
    fileprivate(set) var isPending = false
    fileprivate(set) var error: String?
    fileprivate(set) var conflict: MetadataConflictSnapshot?
    // A reread can clear the inspector message. Only a verified write settles failed fields.
    var failedWrites: [URL: MetadataWriteIssue] = [:]
    var failedFields: Set<MetadataTemplateField> {
        failedWrites.values.reduce(into: []) { $0.formUnion($1.fields) }
    }
    init(captureID: String) { self.captureID = captureID }

    // A completed save must never erase a later correction to the same field.
    fileprivate var pendingRating: (id: UUID, value: Int)?
    fileprivate var pendingLabel: (id: UUID, value: KnownLabel)?
    fileprivate var pendingTag: (id: UUID, value: Bool)?
    var hasQueuedMark: Bool { pendingRating != nil || pendingLabel != nil || pendingTag != nil }
    func hasNewerPendingRating(than command: UUID?) -> Bool { pendingRating != nil && pendingRating?.id != command }
    func hasNewerPendingLabel(than command: UUID?) -> Bool { pendingLabel != nil && pendingLabel?.id != command }
    func hasNewerPendingTag(than command: UUID?) -> Bool { pendingTag != nil && pendingTag?.id != command }
    var queuedRating: Int? { pendingRating?.value }
    var displayedRating: Int? { queuedRating ?? rating }
    var reviewLabel: KnownLabel? { pendingLabel?.value ?? savedLabel }
    var displayedLabel: String { reviewLabel?.portable ?? localMark?.label.portableValue ?? "" }
    var displayedColor: LocalLabel { LocalLabel.matchingPortableLabel(displayedLabel) ?? .none }
    private var savedTag: Bool? { portableTag ?? localMark?.picked }
    fileprivate var knownTag: Bool? { pendingTag?.value ?? savedTag }
    var isTagged: Bool { savedTag ?? false }
    var displayedTag: Bool { knownTag ?? false }

    var displayMark: LocalMark? {
        guard let tag = knownTag, tag || localMark != nil else { return nil }
        var mark = localMark ?? LocalMark()
        mark.picked = tag
        return mark
    }
}

@MainActor @Observable
final class ReviewMarksStore {
    @ObservationIgnored private var entries: [String: ReviewMarksEntry] = [:]
    @ObservationIgnored private var reads: [String: Set<UUID>] = [:]
    @ObservationIgnored var writesReleased: ((Set<String>) -> Void)?

    private var localRevision: UInt64 = 0
    private var tagRevision: UInt64 = 0
    private var ratingRevision: UInt64 = 0
    private var labelRevision: UInt64 = 0
    private var errorRevision: UInt64 = 0
    private(set) var pendingIDs: Set<String> = []
    private var queuedRevision: UInt64 = 0

    // The Contact Sheet reads individual entries as tiles appear. Observing these
    // counters avoids copying all three dictionaries on every selection change.
    struct TileRevision: Equatable {
        let marks, tags, ratings, labels, queued: UInt64
    }

    var tileRevision: TileRevision {
        TileRevision(marks: localRevision, tags: tagRevision, ratings: ratingRevision, labels: labelRevision, queued: queuedRevision)
    }

    func hasTags(in photos: [PhotoCapture]) -> Bool {
        _ = (localRevision, tagRevision, queuedRevision)
        return photos.contains { entries[$0.id]?.displayedTag == true }
    }

    func knownTagCount(in photos: [PhotoCapture], version: (PhotoCapture) -> String) -> Int? {
        _ = (localRevision, tagRevision, queuedRevision)
        var count = 0
        for photo in photos {
            guard let entry = entries[photo.id] else { return nil }
            if entry.pendingTag == nil {
                guard let read = entry.tagVersion, read == version(photo) else { return nil }
            }
            if entry.displayedTag { count += 1 }
        }
        return count
    }

    var unresolvedFiles: [String: [URL: MetadataWriteIssue]] {
        entries.compactMapValues { $0.failedWrites.isEmpty ? nil : $0.failedWrites }
    }

    func hasFailedWrite(for id: String) -> Bool { entries[id]?.failedWrites.isEmpty == false }

    var onFailedWritesChanged: ((String, [URL: MetadataWriteIssue]) -> Void)?

    func setFailedWrites(_ writes: [URL: MetadataWriteIssue], for id: String) {
        let existing = entries[id]
        if existing == nil && writes.isEmpty { return }
        let entry = entry(for: id)
        let hadFailures = !entry.failedWrites.isEmpty
        if entry.failedWrites != writes {
            entry.failedWrites = writes
        }
        if hadFailures && writes.isEmpty { removeError(for: id) }
    }

    func recordWrite(_ patch: XMPPatch, for id: String, files: [(url: URL, outcome: OperationOutcome)],
                     message: String? = nil) {
        recordWrite(fields: patch.writtenTemplateFields, for: id, files: files, message: message)
    }

    /// Only the fields verified in a given file can resolve its previous failures.
    /// A partial save can clear a sidecar issue and add an image issue in one result.
    func recordWrite(fields: Set<MetadataTemplateField>, for id: String, files: [(url: URL, outcome: OperationOutcome)],
                     message: String? = nil, sidecarJob: UUID? = nil, embeddedSavedMetadata: Bool = false) {
        guard !files.isEmpty else { return }
        let entry = entry(for: id)
        let hadFailures = !entry.failedWrites.isEmpty
        for (file, outcome) in files {
            let sidecar = PhotoFile.Kind.from(extension: file.pathExtension) == .xmp
            switch outcome {
            case .verified:
                guard var issue = entry.failedWrites[file] else { continue }
                if sidecar { issue.publicationUncertain = false }
                issue.fields.subtract(fields)
                for field in fields { issue.sidecarEdits[field] = nil }
                if embeddedSavedMetadata { issue.needsSavedEmbedding = false }
                entry.failedWrites[file] = issue.fields.isEmpty && !issue.needsSavedEmbedding ? nil : issue
            case .failed, .uncertain, .unattempted:
                var issue = entry.failedWrites[file] ?? MetadataWriteIssue(message: "", publicationUncertain: false)
                if !issue.publicationUncertain {
                    // Check Result has its own warning. Keep the earlier reason for
                    // fields that may still be unresolved after the sidecar is verified.
                    if !sidecar || outcome != .uncertain || issue.message.isEmpty {
                        issue.message = outcome == .unattempted && sidecarJob != nil
                            ? "Embedding was not attempted." : (message ?? entry.error ?? "Couldn’t save metadata.")
                    }
                    issue.publicationUncertain = outcome == .uncertain
                }
                issue.fields.formUnion(fields)
                // The fields for a failed Embed Saved Metadata can be unknown.
                if embeddedSavedMetadata && fields.isEmpty { issue.needsSavedEmbedding = true }
                for field in fields { issue.sidecarEdits[field] = sidecarJob }
                entry.failedWrites[file] = issue
            }
        }
        if hadFailures && entry.failedWrites.isEmpty { removeError(for: id) }
        onFailedWritesChanged?(id, entry.failedWrites)
    }

    func recordRejectedEdit(_ patch: XMPPatch, for capture: PhotoCapture, policy: MetadataWritePolicy, reason: String) {
        setError(reason, for: capture.id)
        recordWrite(patch, for: capture.id, files: policy.destinationURLs(for: capture).map { ($0, .unattempted) }, message: reason)
    }

    func entry(for id: String) -> ReviewMarksEntry {
        if let entry = entries[id] { return entry }
        let entry = ReviewMarksEntry(captureID: id)
        entries[id] = entry
        return entry
    }

    func setLocalMark(_ value: LocalMark?, for id: String) {
        let entry = entry(for: id)
        if entry.localMark != value { entry.localMark = value; localRevision &+= 1 }
    }

    func updateLocalMark(for id: String, _ edit: (inout LocalMark) -> Void) {
        guard var mark = entry(for: id).localMark else { return }
        edit(&mark)
        setLocalMark(mark, for: id)
    }

    func showQueuedMark(_ value: ReviewMarkValue, command: UUID, for id: String) {
        let entry = entry(for: id)
        switch value {
        case .rating(let number): entry.pendingRating = (command, number)
        case .label(let label): entry.pendingLabel = (command, label.reviewLabel)
        case .tag(let tag): entry.pendingTag = (command, tag)
        }
        queuedRevision &+= 1
    }

    func finishQueuedMark(_ command: UUID, for id: String) -> Bool {
        let entry = entry(for: id)
        let changed: Bool
        if entry.pendingRating?.id == command {
            changed = entry.displayedRating != entry.rating
            entry.pendingRating = nil
        } else if entry.pendingLabel?.id == command {
            changed = entry.reviewLabel != entry.savedLabel
            entry.pendingLabel = nil
        } else if entry.pendingTag?.id == command {
            changed = entry.displayedTag != entry.isTagged
            entry.pendingTag = nil
        } else { return false }
        queuedRevision &+= 1
        return changed
    }

    func setRating(_ value: Int?, for id: String) {
        let entry = entry(for: id)
        if entry.rating != value { entry.rating = value; ratingRevision &+= 1 }
    }

    @discardableResult
    func setLabel(_ label: KnownLabel?, for id: String) -> Bool {
        let entry = entry(for: id)
        guard entry.savedLabel != label else { return false }
        entry.savedLabel = label
        labelRevision &+= 1
        return true
    }

    @discardableResult
    func setPortableTag(_ value: Bool?, for id: String, version: String? = nil) -> Bool {
        let entry = entry(for: id)
        entry.tagVersion = version
        guard entry.portableTag != value else { return false }
        let wasTagged = entry.isTagged
        entry.portableTag = value
        let changed = wasTagged != entry.isTagged
        if changed { tagRevision &+= 1 }
        return changed
    }

    func invalidateTagRead(for id: String) {
        entries[id]?.tagVersion = nil
    }

    func advanceTagRead(for id: String, from previous: String, to current: String) {
        guard let entry = entries[id], entry.tagVersion == previous else { return }
        entry.tagVersion = current
    }

    func setError(_ value: String?, for id: String) {
        guard entries[id]?.error != value else { return }
        entry(for: id).error = value
        if value == nil { entries[id]?.conflict = nil }
        errorRevision &+= 1
    }

    func setConflict(_ value: MetadataConflictSnapshot?, for id: String) {
        guard entries[id]?.conflict != value else { return }
        entry(for: id).conflict = value
        errorRevision &+= 1
    }

    func conflict(for id: String) -> MetadataConflictSnapshot? { entries[id]?.conflict }

    func setLoading(_ value: Bool, for id: String) {
        let entry = entry(for: id)
        if entry.isLoading != value { entry.isLoading = value }
    }

    func beginRead(_ ids: some Sequence<String>) -> UUID {
        let token = UUID()
        for id in ids {
            reads[id, default: []].insert(token)
            setLoading(true, for: id)
        }
        return token
    }

    func endRead(_ ids: some Sequence<String>, token: UUID) {
        for id in ids {
            reads[id]?.remove(token)
            if reads[id]?.isEmpty == true { reads.removeValue(forKey: id) }
            setLoading(reads[id] != nil, for: id)
        }
    }

    func followQueuedEdits(_ moves: [String: PhotoCapture]) {
        let pending = moves.keys.compactMap { id in entries[id].flatMap { $0.isPending ? $0 : nil } }
        let values = pending.map { entry in
            defer {
                entry.pendingRating = nil
                entry.pendingTag = nil
                entry.pendingLabel = nil
                setPending(false, for: entry.captureID)
            }
            return (entry.captureID, entry.pendingRating, entry.pendingTag, entry.pendingLabel)
        }
        for (id, rating, tag, label) in values {
            guard let photo = moves[id] else { continue }
            let next = entry(for: photo.id)
            next.pendingRating = rating
            next.pendingTag = tag
            next.pendingLabel = label
            setPending(true, for: photo.id)
        }
        if !pending.isEmpty { queuedRevision &+= 1 }
    }

    func setPending(_ value: Bool, for id: String) {
        let entry = entry(for: id)
        guard entry.isPending != value else { return }
        entry.isPending = value
        if value { pendingIDs.insert(id) } else { pendingIDs.remove(id) }
    }

    func error(for id: String) -> String? { entries[id]?.error }

    func isWriting(_ id: String) -> Bool { entries[id]?.isPending == true }

    @discardableResult func beginWrite(_ id: String) -> Bool {
        guard !isWriting(id) else { return false }
        setPending(true, for: id)
        return true
    }

    func endWrite(_ id: String) { endWrites([id]) }

    func beginWrites(_ ids: some Sequence<String>) { for id in ids { beginWrite(id) } }
    func endWrites(_ ids: some Sequence<String>) {
        var released: Set<String> = []
        for id in ids where isWriting(id) { setPending(false, for: id); released.insert(id) }
        if !released.isEmpty { writesReleased?(released) }
    }

    var localSnapshot: [String: LocalMark] { _ = localRevision; return entries.compactMapValues(\.localMark) }
    struct SortMarks: Sendable {
        let local: LocalMark?
        let rating: Int?
        let label: String?
        let tagged: Bool?

        var color: LocalLabel? {
            guard label != nil || local != nil else { return nil }
            return LocalLabel.effectiveClass(portable: label, local: local?.label ?? .none)
        }
    }

    var sortSnapshot: [String: SortMarks] {
        entries.mapValues { entry in
            SortMarks(local: entry.localMark, rating: entry.displayedRating, label: entry.reviewLabel?.portable,
                      tagged: entry.knownTag)
        }
    }

    var displaySnapshot: [String: LocalMark] {
        _ = (localRevision, tagRevision, queuedRevision)
        return entries.compactMapValues(\.displayMark)
    }
    var ratingSnapshot: [String: Int] { _ = (ratingRevision, queuedRevision); return entries.compactMapValues(\.displayedRating) }
    var labelSnapshot: [String: KnownLabel] { _ = (labelRevision, queuedRevision); return entries.compactMapValues(\.reviewLabel) }
    var tagSnapshot: [String: Bool] { entries.compactMapValues(\.portableTag) }
    var errorSnapshot: [String: String] { _ = errorRevision; return entries.compactMapValues(\.error) }

    func replaceLocalMarks(_ values: [String: LocalMark]) {
        for id in Set(entries.keys).union(values.keys) { setLocalMark(values[id], for: id) }
    }

    func mergeRatings(_ values: [String: Int]) {
        for (id, value) in values { setRating(value, for: id) }
    }

    @discardableResult func removeLocalMark(for id: String) -> LocalMark? {
        let previous = entry(for: id).localMark
        setLocalMark(nil, for: id)
        return previous
    }

    func removePortableMarks(for id: String) -> (rating: Int?, label: KnownLabel?, tag: Bool?) {
        guard let entry = entries[id] else { return (nil, nil, nil) }
        let previous = (entry.rating, entry.savedLabel, entry.portableTag)
        setRating(nil, for: id)
        setLabel(nil, for: id)
        setPortableTag(nil, for: id)
        return previous
    }

    @discardableResult func removeError(for id: String) -> String? {
        let previous = entries[id]?.error
        setError(nil, for: id)
        return previous
    }
}
