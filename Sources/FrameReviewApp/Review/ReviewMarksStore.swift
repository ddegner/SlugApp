import Foundation
import FrameReviewCore
import Observation

@MainActor @Observable
final class ReviewMarksEntry {
    let captureID: String
    fileprivate(set) var localMark: LocalMark?
    /// A nil flag still allows a pick saved by an older version of Slug: to appear.
    fileprivate(set) var portableTag: Bool?
    fileprivate(set) var pendingTag: Bool?
    /// nil is unread; zero is a verified unrated value.
    fileprivate(set) var rating: Int?
    /// An empty string is a verified clear; nil permits a legacy local-label fallback.
    fileprivate(set) var portableLabel: String?
    fileprivate(set) var isLoading = false
    fileprivate(set) var isPending = false
    fileprivate(set) var error: String?
    // A refresh can clear the visible error while a delivery is waiting for the file.
    @ObservationIgnored fileprivate(set) var lastFailureRevision: UInt64 = 0

    init(captureID: String) { self.captureID = captureID }

    // Presentation only. Neither a later toggle nor a file write reads these
    // provisional values as though they had already been verified.
    fileprivate(set) var queuedRating: Int?
    fileprivate(set) var queuedLabel: String?
    fileprivate(set) var queuedTag: Bool?
    var displayedRating: Int? { queuedRating ?? rating }
    var displayedLabel: String? { queuedLabel ?? portableLabel }
    var displayedTag: Bool { queuedTag ?? isTagged }

    var isTagged: Bool { pendingTag ?? portableTag ?? localMark?.picked ?? false }

    var displayMark: LocalMark? { mark(showing: queuedTag ?? pendingTag ?? portableTag) }

    // A speculative toggle can paint the badge immediately. Filtering and
    // auto-advance must move together once the actual source tag is known.
    fileprivate var filterMark: LocalMark? { mark(showing: pendingTag ?? portableTag) }

    private func mark(showing value: Bool?) -> LocalMark? {
        guard let tag = value else { return localMark }
        guard tag || localMark != nil else { return nil }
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
    private(set) var errorRevision: UInt64 = 0
    private var pendingRevision: UInt64 = 0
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
        _ = (localRevision, tagRevision)
        return photos.contains { entries[$0.id]?.isTagged == true }
    }

    func deliveryError(for captures: [PhotoCapture], since revision: UInt64? = nil) -> String? {
        guard errorRevision != 0 else { return nil }
        for capture in captures {
            guard let entry = entries[capture.id] else { continue }
            if !entry.isPending, let error = entry.error { return "\(capture.filename). \(error)" }
            if let revision, entry.lastFailureRevision > revision {
                return "Metadata could not be verified for \(capture.filename). Check the photo and try again."
            }
        }
        return nil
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

    func showQueuedMark(_ value: ReviewMarkValue, on entry: ReviewMarksEntry) {
        switch value {
        case .rating(let number): entry.queuedRating = number
        case .label(let label): entry.queuedLabel = label == .none ? "" : label.title
        case .tag(let tag): entry.queuedTag = tag
        }
        queuedRevision &+= 1
    }

    func clearQueuedMarks(for id: String) {
        let entry = entry(for: id)
        guard entry.queuedRating != nil || entry.queuedLabel != nil || entry.queuedTag != nil else { return }
        entry.queuedRating = nil
        entry.queuedLabel = nil
        entry.queuedTag = nil
        queuedRevision &+= 1
    }

    func setRating(_ value: Int?, for id: String) {
        let entry = entry(for: id)
        if entry.rating != value { entry.rating = value; ratingRevision &+= 1 }
    }

    func setPortableLabel(_ value: String?, for id: String) {
        let entry = entry(for: id)
        if entry.portableLabel != value { entry.portableLabel = value; labelRevision &+= 1 }
    }

    @discardableResult
    func setPortableTag(_ value: Bool?, for id: String) -> Bool {
        let entry = entry(for: id)
        guard entry.portableTag != value else { return false }
        let wasTagged = entry.isTagged
        entry.portableTag = value
        let changed = wasTagged != entry.isTagged
        if changed { tagRevision &+= 1 }
        return changed
    }

    @discardableResult
    func setPendingTag(_ value: Bool?, for id: String) -> Bool {
        let entry = entry(for: id)
        guard entry.pendingTag != value else { return false }
        let wasTagged = entry.isTagged
        entry.pendingTag = value
        let changed = wasTagged != entry.isTagged
        if changed { tagRevision &+= 1 }
        return changed
    }

    func setError(_ value: String?, for id: String) {
        let entry = entry(for: id)
        // A retry can fail with the same text before the inspector refreshes.
        guard value != nil || entry.error != nil else { return }
        errorRevision &+= 1
        if value != nil { entry.lastFailureRevision = errorRevision }
        if entry.error != value { entry.error = value }
    }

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

    func setPending(_ value: Bool, for id: String) {
        let entry = entry(for: id)
        if entry.isPending != value { entry.isPending = value; pendingRevision &+= 1 }
    }

    func isWriting(_ id: String) -> Bool { entries[id]?.isPending == true }

    var pendingIDs: Set<String> {
        _ = pendingRevision
        return Set(entries.compactMap { $0.value.isPending ? $0.key : nil })
    }

    @discardableResult func beginWrite(_ id: String) -> (inserted: Bool, memberAfterInsert: String) {
        let inserted = !entry(for: id).isPending
        if inserted { setPending(true, for: id) }
        return (inserted, id)
    }

    @discardableResult func endWrite(_ id: String) -> String? {
        guard entry(for: id).isPending else { return nil }
        setPending(false, for: id)
        writesReleased?([id])
        return id
    }

    func beginWrites(_ ids: some Sequence<String>) { for id in ids { beginWrite(id) } }
    func endWrites(_ ids: some Sequence<String>) {
        var released: Set<String> = []
        for id in ids where entry(for: id).isPending { setPending(false, for: id); released.insert(id) }
        if !released.isEmpty { writesReleased?(released) }
    }

    var localSnapshot: [String: LocalMark] { _ = localRevision; return entries.compactMapValues(\.localMark) }
    var displaySnapshot: [String: LocalMark] {
        _ = (localRevision, tagRevision)
        return entries.compactMapValues(\.filterMark)
    }
    var ratingSnapshot: [String: Int] { _ = ratingRevision; return entries.compactMapValues(\.rating) }
    var labelSnapshot: [String: String] { _ = labelRevision; return entries.compactMapValues(\.portableLabel) }
    var tagSnapshot: [String: Bool] { entries.compactMapValues(\.portableTag) }
    var errorSnapshot: [String: String] { _ = errorRevision; return entries.compactMapValues(\.error) }

    func replaceLocalMarks(_ values: [String: LocalMark]) {
        for id in Set(entries.keys).union(values.keys) { setLocalMark(values[id], for: id) }
    }

    func replaceLabels(_ values: [String: String]) {
        for id in Set(entries.keys).union(values.keys) { setPortableLabel(values[id], for: id) }
    }

    func mergeRatings(_ values: [String: Int]) {
        for (id, value) in values { setRating(value, for: id) }
    }

    @discardableResult func removeLocalMark(for id: String) -> LocalMark? {
        let previous = entry(for: id).localMark
        setLocalMark(nil, for: id)
        return previous
    }

    @discardableResult func removeRating(for id: String) -> Int? {
        let previous = entry(for: id).rating
        setRating(nil, for: id)
        return previous
    }

    @discardableResult func removeLabel(for id: String) -> String? {
        let previous = entry(for: id).portableLabel
        setPortableLabel(nil, for: id)
        return previous
    }

    @discardableResult func removePortableTag(for id: String) -> Bool? {
        let previous = entry(for: id).portableTag
        setPortableTag(nil, for: id)
        return previous
    }

    @discardableResult func removeError(for id: String) -> String? {
        let previous = entry(for: id).error
        setError(nil, for: id)
        return previous
    }
}
