import AppKit
import Darwin
import Foundation
import FrameReviewCore
import Observation
import OSLog

@MainActor @Observable
final class ReviewTab: Identifiable {
    let folderDrawer = ContactSheetFolderDrawer()
    nonisolated static let allRatings = ReviewProjection.allRatings
    nonisolated static let allColors = ReviewProjection.allColors

    let id = UUID()
    private(set) var lease: FolderLease
    private(set) var canWrite: Bool
    private(set) var includesSubfolders: Bool
    private(set) var scannedCaptures: [PhotoCapture] = []
    private(set) var collidingFilenameStems: Set<String> = []
    private(set) var pendingTrashIDs: Set<String> = []
    var captures: [PhotoCapture] {
        let hidden = pendingTrashIDs
        return hidden.isEmpty ? scannedCaptures : scannedCaptures.filter { !hidden.contains($0.id) }
    }
    private(set) var arrivals: [String] = []
    var visibleArrivals: [String] { arrivals.filter { position[$0] != nil && isCandidateID($0, in: mode) } }

    func revealArrivals(_ ids: [String]) {
        guard let id = ids.last, position[id] != nil, focus == id else { return }
        let acknowledged = Set(ids)
        arrivals.removeAll { acknowledged.contains($0) }
        contactSheetReveal = ContactSheetRevealRequest(captureID: id)
    }
    var visible: [PhotoCapture] = []
    private(set) var plannedIngestSlots: [IngestGridSlot] = []
    private(set) var ingestGridGeneration = 0
    @ObservationIgnored var isProvisionalIngestTab = false
    @ObservationIgnored private var retiredIngestSlotIDs: Set<String> = []
    @ObservationIgnored private(set) var ingestGridFinalRefresh: UUID?

    var showsPlannedIngestSlots: Bool {
        !plannedIngestSlots.isEmpty && allowsIngestGridSlots
    }

    var allowsIngestGridSlots: Bool {
        canReviewPhotos && !includesSubfolders && sort == .filename &&
            scope == .all && enabledRatings == Self.allRatings && enabledColors == Self.allColors &&
            !showsFilenameFind && filenameQuery.isEmpty
    }

    func setIngestGridSlots(_ slots: [IngestGridSlot]) {
        // Slots are scoped to this flat directory. Only a verified image with the
        // planned filename retires its slot, even if the scanner changes its ID.
        let published = slots.isEmpty ? [] : Set(scannedCaptures.lazy.flatMap(\.files)
            .filter { $0.kind.isImage }.map(\.url.lastPathComponent))
        let pending = slots.filter { slot in
            if published.contains(slot.filename) { retiredIngestSlotIDs.insert(slot.id) }
            return !retiredIngestSlotIDs.contains(slot.id)
        }
        guard plannedIngestSlots != pending else { return }
        plannedIngestSlots = pending
        ingestGridGeneration &+= 1
    }

    func clearIngestGridSlots() {
        setIngestGridSlots([])
        retiredIngestSlotIDs.removeAll()
        ingestGridFinalRefresh = nil
    }

    func finishIngestGridAfterRefresh() {
        ingestGridFinalRefresh = UUID()
    }

    func completeIngestGridRefresh(_ refresh: UUID?) {
        guard let refresh, ingestGridFinalRefresh == refresh else { return }
        clearIngestGridSlots()
    }

    /// Inspector mode and Deselect only need to know when the size category changes.
    enum SelectionSize { case empty, single, multiple }
    private(set) var selectionSize: SelectionSize = .empty
    var selection: Set<String> = [] {
        didSet {
            activeRange = nil
            updateSelectionSize()
        }
    }

    private func updateSelectionSize() {
        let size: SelectionSize = switch selection.count {
        case 0: .empty
        case 1: .single
        default: .multiple
        }
        if size != selectionSize { selectionSize = size }
    }

    // Keep a newly filtered frame in place until the next navigation or filter change.
    @ObservationIgnored private var heldFrame: (id: String, excluded: Bool)?

    func holdFocusedFrame() {
        if let focus, heldFrame?.id != focus { heldFrame = (focus, false) }
    }

    private func releaseHeldFrame() {
        guard let held = heldFrame else { return }
        heldFrame = nil
        guard held.excluded, let index = position.removeValue(forKey: held.id) else { return }
        visible.remove(at: index)
        for offset in index..<visible.count { position[visible[offset].id] = offset }
        layoutGeneration += 1
        removeFromSelection([held.id])
    }

    /// Space may leave the range anchor on an unselected photo. A removal
    /// clears that anchor too, without disturbing picks in another view.
    func removeFromSelection(_ removed: Set<String>, clearingAnchorIn surface: ReviewMode? = nil) {
        if !selection.isDisjoint(with: removed) { selection.subtract(removed) }
        guard let anchor else { return }
        if removed.contains(anchor) || surface.map({ hasAnchor(in: $0) }) == true { self.anchor = nil }
    }

    var focus: String? {
        didSet {
            if oldValue != focus {
                releaseHeldFrame()
                navigationGeneration &+= 1
                navigationTraceID = ReviewTrace.interaction == 0 ? ReviewTrace.nextID() : ReviewTrace.interaction
                ReviewTrace.record("navigation_committed", id: navigationTraceID,
                                   capture: focused?.filename ?? "", generation: navigationGeneration)
                previewTargetChanged?()
            }
        }
    }
    @ObservationIgnored private(set) var navigationGeneration: UInt64 = 0
    @ObservationIgnored private(set) var navigationTraceID: UInt64 = 0
    @ObservationIgnored var previewTargetChanged: (() -> Void)?
    var contactSheetReveal: ContactSheetRevealRequest?
    @ObservationIgnored var contactSheetViewportY: CGFloat?
    var anchor: String?
    private struct SelectionRange {
        let base: Set<String>
        let surface: ReviewMode
        var endpoint: String?
    }
    @ObservationIgnored private var activeRange: SelectionRange?
    var reference: String?
    var scope: ReviewScope = .all { didSet { if oldValue != scope { heldFrame = nil } } }
    var sort: ReviewSort = .filename
    var customSortSlot: Int?
    var reverse = false
    var enabledRatings = ReviewTab.allRatings { didSet { if oldValue != enabledRatings { heldFrame = nil } } }
    var enabledColors = ReviewTab.allColors { didSet { if oldValue != enabledColors { heldFrame = nil } } }
    var showsFilenameFind = false
    var filenameQuery = "" { didSet { if oldValue != filenameQuery { heldFrame = nil } } }
    private var filenameFindCounts = ReviewProjection.FindCounts()
    var mode: ReviewMode = .grid {
        didSet {
            if oldValue == .survey, mode != .survey {
                survey.endSession()
                // Opening a single photo from the sheet also preserves picks outside its filter.
                if mode != .preview { selection = visibleSelectionIDs }
            }
        }
    }
    let survey = SurveyState()
    var previewMode: ReviewMode { mode == .grid ? .preview : mode }
    var previewFocused: PhotoCapture? { focused(in: previewMode) }
    func focused(in surface: ReviewMode) -> PhotoCapture? { surface == .survey ? survey.focused : focused }
    func thumbnailFocus(in surface: ReviewMode) -> String? {
        guard canReviewPhotos else { return nil }
        switch surface {
        case .grid: return focused?.id
        case .survey where mode == .survey && !survey.isInspecting: return survey.focused?.id
        default: return nil
        }
    }
    var previewFrames: [PhotoCapture] { results(in: previewMode) }
    var previewPosition: [String: Int] { positions(in: previewMode) }
    var previewFocus: String? { mode == .survey ? survey.focus : focus }

    /// Both windows share IDs. Each command uses the results in its own window.
    func positions(in surface: ReviewMode) -> [String: Int] {
        if surface == .survey { return mode == .survey ? survey.position : [:] }
        _ = layoutGeneration // The sheet rebuilds its unobserved index with the layout.
        return position
    }

    func hasAnchor(in surface: ReviewMode) -> Bool {
        anchor.map { positions(in: surface)[$0] != nil } == true
    }

    func selectedIDs(in surface: ReviewMode) -> Set<String> {
        let positions = positions(in: surface)
        return selection.filter { positions[$0] != nil }
    }

    func results(in surface: ReviewMode) -> [PhotoCapture] {
        if surface == .survey { return mode == .survey ? survey.frames : [] }
        return visible
    }

    private func hasCaptionShortlist(from id: String, in surface: ReviewMode) -> Bool {
        guard selection.count > 1, selection.contains(id) else { return false }
        let positions = positions(in: surface)
        return selection.contains { $0 != id && positions[$0] != nil }
    }

    func hasSelection(in surface: ReviewMode) -> Bool {
        guard canReviewPhotos, !selection.isEmpty else { return false }
        let positions = positions(in: surface)
        return selection.contains { positions[$0] != nil }
    }

    /// Thumbnail views can act on a selection. Single-photo views inspect one candidate.
    func usesThumbnailSelection(in surface: ReviewMode) -> Bool {
        switch surface {
        case .grid: true
        case .survey: !survey.isInspecting
        case .preview, .compare: false
        }
    }

    /// A selection is local to the originating view. Only a single-photo
    /// editor can autosave. A group keeps its membership across sort changes.
    enum EditingTarget: Equatable {
        case none
        case single(PhotoCapture)
        case group(Set<String>)

        var photo: PhotoCapture? {
            if case .single(let photo) = self { return photo }
            return nil
        }
    }

    func editingTarget(in surface: ReviewMode) -> EditingTarget {
        editingTarget(in: surface, selection: selection, focus: focused(in: surface))
    }

    /// Use the same rule before a selection change as Details uses afterwards.
    func editingTarget(in surface: ReviewMode, selection: Set<String>, focus: PhotoCapture?) -> EditingTarget {
        guard canReviewPhotos, surface != .survey || mode == .survey else { return .none }
        if usesThumbnailSelection(in: surface), !selection.isEmpty {
            let positions = positions(in: surface)
            let ids = selection.filter { positions[$0] != nil }
            if ids.count > 1 { return .group(ids) }
            if let id = ids.first, let index = positions[id] {
                return .single(results(in: surface)[index])
            }
        }
        guard let photo = focus, isCandidate(photo, in: surface) else { return .none }
        return .single(photo)
    }

    func browsingLeavesEdit(in surface: ReviewMode, movingTo id: String) -> Bool {
        guard focused(in: surface)?.id != id else { return false }
        // Navigating away also drops a selected photo being held past a filter change.
        if let heldFrame, heldFrame.excluded, selection.contains(heldFrame.id) { return true }
        return !usesThumbnailSelection(in: surface) || !hasSelection(in: surface)
    }

    /// Commands freeze the photos in display order when accepted.
    func editingTargets(in surface: ReviewMode) -> [PhotoCapture] {
        switch editingTarget(in: surface) {
        case .none: []
        case .single(let photo): [photo]
        case .group: selectedCaptures(in: surface)
        }
    }

    func chooseSurvey(_ id: String, modifiers: NSEvent.ModifierFlags = []) {
        choose(id, in: .survey, gesture: .init(modifiers: modifiers))
    }

    func refreshSurvey(marks: [String: LocalMark], ratings: [String: Int],
                       labels: [String: KnownLabel]) {
        guard mode == .survey else { return }
        let order = unfilteredOrder(marks: marks, ratings: ratings, labels: labels)
        survey.replace(order, marks: marks)
    }

    var comparisonIsVertical = false
    var previewLayout: ReviewPreviewLayout {
        if mode == .survey { return .survey }
        guard mode == .compare else { return .single }
        return comparisonIsVertical ? .vertical : .horizontal
    }
    @ObservationIgnored var pendingFinderPhotos: [URL] = []
    private var pendingReviewPosition: ReviewPosition?
    @ObservationIgnored private var restoringImages: [String: ReviewImageReference] = [:]
    var isLoading = true
    var scanError: String?
    private(set) var isDriveDisconnected = false
    var metadataLoading = false
    var arrangementLoading = false
    var layoutGeneration = 0
    @ObservationIgnored private(set) var captureGeneration = 0
    @ObservationIgnored var arrangementTask: Task<Void, Never>?

    /// Retire just the pending read. A verified save can update the current
    /// arrangement without discarding its order or the photographer's place.
    func cancelArrangementLoad() {
        arrangementTask?.cancel()
        arrangementTask = nil
        requestedArrangementGeneration = nil
        arrangementLoading = false
    }

    @ObservationIgnored var arrangementFolder: String?
    @ObservationIgnored var arrangementGeneration: Int?
    @ObservationIgnored var requestedArrangementGeneration: Int?
    @ObservationIgnored var arrangement: ReviewArrangement?
    @ObservationIgnored var arrangementCaptures: [ReviewArrangement.Capture] = []
    @ObservationIgnored var arrangementIDs: [String] = []
    @ObservationIgnored var arrangementReplacements: [PhotoFile: PhotoFile] = [:]
    @ObservationIgnored var customSortTask: Task<Void, Never>?
    @ObservationIgnored var customSortPreset: ReviewCustomSortPreset?
    @ObservationIgnored var customSortRequest: CustomSortRequest?
    @ObservationIgnored var customSortResult: CustomSortResult?
    var customSortPending = false
    @ObservationIgnored var byID: [String: PhotoCapture] = [:]
    @ObservationIgnored private var capturePosition: [String: Int] = [:]
    @ObservationIgnored var position: [String: Int] = [:]
    @ObservationIgnored var scanTask: Task<Void, Never>?
    @ObservationIgnored private(set) var folderScopeGeneration = 0
    @ObservationIgnored var publishedFolderScopeGeneration = 0
    @ObservationIgnored private(set) var pendingFolderRefresh: FolderEvents.Change?
    @ObservationIgnored private(set) var pendingImmediateRefresh = false

    func queueFolderRefresh(_ change: FolderEvents.Change = .fullScan, immediately: Bool = false) {
        pendingFolderRefresh = pendingFolderRefresh?.including(change) ?? change
        if immediately { pendingImmediateRefresh = true }
    }

    func clearPendingFolderRefresh() {
        pendingFolderRefresh = nil
        pendingImmediateRefresh = false
    }
    @ObservationIgnored var withheldIngestImages: Set<String> = []
    @ObservationIgnored var scanRootIdentity: FolderScanRootIdentity?
    @ObservationIgnored var scanDirectoryRevision: FolderDirectoryRevision?
    @ObservationIgnored var debounce: Task<Void, Never>?
    @ObservationIgnored var fileChangeHolds = 0
    var isRenaming: Bool { fileChangeHolds > 0 }
    /// A tab may be suspended across several completed commands. Resolve the
    /// next one against the last publication, even before a new scan arrives.
    @ObservationIgnored private var verifiedPhotos: [String: PhotoCapture]?
    var reviewPhotos: [String: PhotoCapture] { verifiedPhotos ?? byID }
    var hasVerifiedChanges: Bool { verifiedPhotos != nil }
    @ObservationIgnored var dateTask: Task<Void, Never>?
    @ObservationIgnored var allRatingsTask: Task<Void, Never>?
    @ObservationIgnored var needsReviewMarkRefresh = false
    @ObservationIgnored var watcher: Task<Void, Never>? {
        didSet { oldValue?.cancel() }
    }
    @ObservationIgnored var folderOpenProfile: FolderOpenProfile?
    @ObservationIgnored var dates: [String: Date] = [:]
    @ObservationIgnored var datedRevisions: [String: String] = [:]
    @ObservationIgnored var completedOnce = false
    @ObservationIgnored private(set) var resolvedFolder: URL
    var resolvedFolderPath: [String] { resolvedFolder.pathComponents }
    @ObservationIgnored private var authorizedVolumeUUID: String?
    @ObservationIgnored private var disconnectedLease: FolderLease?
    @ObservationIgnored private var searchableFilenames: [FilenameFindNames]?
    @ObservationIgnored private var exactSearchableFilenames: Set<String>?
    @ObservationIgnored private var hasIndexedFrameNumbers = false

    var title: String { lease.url.lastPathComponent }
    var isRemote: Bool { lease.url.scheme == "slug" }
    var canReviewPhotos: Bool { !isDriveDisconnected && scanError == nil }
    var hasFilenameQuery: Bool { !filenameQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var filenameFindStatus: String? {
        guard hasFilenameQuery else { return nil }
        let count = visible.count
        let photos = "\(count.formatted()) \(count == 1 ? "photo" : "photos")"
        if isLoading || metadataLoading {
            return count == 0 ? "Searching…" : "\(photos) so far"
        }
        var details: [String] = []
        if filenameFindCounts.missing > 0 { details.append("\(filenameFindCounts.missing) not found") }
        if filenameFindCounts.ambiguous > 0 { details.append("\(filenameFindCounts.ambiguous) ambiguous") }
        if filenameFindCounts.filtered > 0 { details.append("\(filenameFindCounts.filtered) filtered out") }
        return details.isEmpty ? "\(photos) found" : ([photos] + details).joined(separator: " · ")
    }
    @ObservationIgnored var serverFolderKey: String?
    var arrangementFolderIdentity: String? {
        isRemote ? serverFolderKey : scanRootIdentity?.physicalKey(volumeUUID: authorizedVolumeUUID)
    }
    var isRestoringReviewPosition: Bool { pendingReviewPosition != nil }
    var hasRatingFilter: Bool { enabledRatings != Self.allRatings }
    var hasColorFilter: Bool { enabledColors != Self.allColors }
    var usesRatings: Bool { hasRatingFilter || sort == .rating }
    var usesColors: Bool { hasColorFilter || sort == .colorClass }

    func isFilterEnabled(_ command: ReviewFilterCommand) -> Bool {
        switch command {
        case .scope(let value): scope == value
        case .rating(let rating): enabledRatings.contains(rating)
        case .label(let label): enabledColors.contains(label)
        case .allRatings: !hasRatingFilter
        case .allColors: !hasColorFilter
        }
    }

    var usesFolderReviewMarks: Bool {
        scope.filtersByTag || mode == .survey || (!enabledRatings.isEmpty && !enabledColors.isEmpty
            && (usesRatings || usesColors))
    }

    var ratingFilterSummary: String {
        if !hasRatingFilter { return ReviewFilterCommand.allRatings.title }
        if enabledRatings.isEmpty { return "No Ratings Shown" }
        return enabledRatings.sorted().map { ReviewFilterCommand.rating($0).title }.joined(separator: ", ")
    }

    var colorFilterSummary: String {
        if !hasColorFilter { return ReviewFilterCommand.allColors.title }
        if enabledColors.isEmpty { return "No Colors Shown" }
        return LocalLabel.allCases.filter(enabledColors.contains).map { ReviewFilterCommand.label($0).title }
            .joined(separator: ", ")
    }

    var filterSummary: String? {
        var filters: [String] = []
        if scope != .all { filters.append(scope.title) }
        if hasRatingFilter { filters.append(ratingFilterSummary) }
        if hasColorFilter { filters.append(colorFilterSummary) }
        let query = filenameQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if !query.isEmpty { filters.append("“\(query)”") }
        return filters.isEmpty ? nil : filters.joined(separator: " · ")
    }

    func includesRating(_ rating: Int?) -> Bool {
        !hasRatingFilter || ReviewProjection.matchesRating(rating, in: enabledRatings)
    }

    func includesColor(_ label: KnownLabel?, local: LocalLabel) -> Bool {
        !hasColorFilter || label?.matches(enabledColors, local: local) == true
    }
    var focused: PhotoCapture? {
        guard canReviewPhotos else { return nil }
        let frames = visible
        return focus.flatMap { id in position[id].map { frames[$0] } }
    }
    var pinned: PhotoCapture? {
        guard canReviewPhotos, let reference else { return nil }
        _ = scannedCaptures // A filtered-out reference still needs to update after a scan.
        return byID[reference]
    }

    func keepsExtensionInTileLabel(for filename: String) -> Bool {
        collidingFilenameStems.contains((filename as NSString).deletingPathExtension.lowercased())
    }

    var visibleSelectionOrFirst: PhotoCapture? {
        visible.first { selection.contains($0.id) } ?? visible.first
    }

    func comparisonFrames(usingCurrentAsReference: Bool = false) -> (reference: PhotoCapture, candidate: PhotoCapture)? {
        guard let current = focused else { return nil }
        let reference = usingCurrentAsReference ? current : pinned ?? current
        if current.id != reference.id { return (reference, current) }
        if selection.count > 1,
           let selected = visible.first(where: { $0.id != reference.id && selection.contains($0.id) }) {
            return (reference, selected)
        }
        guard let index = position[current.id], visible.count > 1 else { return nil }
        return (reference, visible[index + 1 < visible.count ? index + 1 : index - 1])
    }

    init(lease: FolderLease, session: SavedReviewSession? = nil, includesSubfolders: Bool = false) {
        self.lease = lease
        self.includesSubfolders = includesSubfolders
        resolvedFolder = lease.url.isFileURL ? lease.url.resolvingSymlinksInPath() : lease.url
        authorizedVolumeUUID = lease.currentVolumeUUID
        canWrite = lease.url.isFileURL && PhotoLibrary.isLocalAPFS(lease.url)
        if let session {
            scope = session.scope
            sort = session.sort
            customSortSlot = session.customSortSlot
            if sort == .custom, !(1...10).contains(customSortSlot ?? 0) { sort = .filename }
            reverse = session.reverse
            enabledRatings = session.enabledRatings
            enabledColors = session.enabledColors
            filenameQuery = session.query.trimmingCharacters(in: .whitespacesAndNewlines)
            showsFilenameFind = !filenameQuery.isEmpty
            if scope == .selected {
                selection = session.selectedIDs ?? []
                updateSelectionSize()
            }
            reference = session.referenceID
            contactSheetViewportY = session.viewportY.map { CGFloat($0) }
            pendingReviewPosition = session.position
            restoringImages = session.images
        }
    }

    isolated deinit { watcher?.cancel() }

    var reviewSettings: SavedReviewSession {
        let current = focus.flatMap { id in position[id].map { ReviewPosition(captureID: id, index: $0) } }
        return SavedReviewSession(
            folderPath: lease.url.path, scope: scope, sort: sort, reverse: reverse,
            enabledRatings: enabledRatings, enabledColors: enabledColors, query: filenameQuery,
            position: pendingReviewPosition ?? current, selectedIDs: scope == .selected ? selection : nil,
            customSortSlot: customSortSlot, referenceID: reference, viewportY: contactSheetViewportY.map { Double($0) }
        )
    }

    var reviewSession: SavedReviewSession { savedReview(includingBrowserSelection: false) }

    func savedReview(includingBrowserSelection: Bool) -> SavedReviewSession {
        var session = reviewSettings
        let photos = reviewPhotos
        func remember(_ id: String?) {
            guard let id else { return }
            session.images[id] = photos[id].map { ReviewImageReference($0.primary) } ?? restoringImages[id]
        }
        remember(session.position?.captureID)
        remember(reference)
        if includingBrowserSelection { remember(anchor) }
        if includingBrowserSelection || scope == .selected {
            for id in selection { remember(id) }
        }
        return session
    }

    @discardableResult
    func cancelPendingReviewPosition() -> Bool {
        pendingFinderPhotos = []
        guard pendingReviewPosition != nil else { return false }
        pendingReviewPosition = nil
        return true
    }

    func resolveReviewPosition(canFallback: Bool) -> Bool {
        guard let pending = pendingReviewPosition else { return false }
        let next: String?
        if position[pending.captureID] != nil {
            next = pending.captureID
        } else if canFallback {
            next = visible.isEmpty ? nil : visible[min(max(0, pending.index), visible.count - 1)].id
        } else {
            return false
        }
        pendingReviewPosition = nil
        let changed = focus != next
        if changed { focus = next }
        return changed
    }

    /// A new RAW can take a stem just vacated by a TIFF. Translate all the
    /// old IDs together so neither photo can take the other's selection.
    func followPhotos(_ mapped: (String) -> String?) {
        let range = activeRange
        selection = Set(selection.compactMap(mapped))
        activeRange = range.map {
            SelectionRange(base: Set($0.base.compactMap(mapped)), surface: $0.surface, endpoint: $0.endpoint.flatMap(mapped))
        }
        if let pending = pendingReviewPosition {
            pendingReviewPosition = pending.following(mapped)
        } else if let focus, let destination = mapped(focus), destination != focus, let index = position[focus] {
            pendingReviewPosition = ReviewPosition(captureID: destination, index: index)
        }
        let held = heldFrame
        heldFrame = nil
        focus = focus.flatMap(mapped)
        heldFrame = held.flatMap { frame in mapped(frame.id).map { ($0, frame.excluded) } }
        anchor = anchor.flatMap(mapped)
        reference = reference.flatMap(mapped)
        survey.focus = survey.focus.flatMap(mapped)
        arrivals = arrivals.compactMap(mapped)
    }

    func replaceLease(_ lease: FolderLease) {
        precondition(lease.url.path == self.lease.url.path)
        relocateLease(lease)
    }

    func relocateLease(_ lease: FolderLease) {
        self.lease = lease
        resolvedFolder = lease.url.resolvingSymlinksInPath()
        authorizedVolumeUUID = lease.currentVolumeUUID
        canWrite = PhotoLibrary.isLocalAPFS(lease.url)
    }

    func prepareSubfolderScan(including subfolders: Bool) {
        if pendingReviewPosition == nil, let focus, let index = position[focus] {
            pendingReviewPosition = ReviewPosition(captureID: focus, index: index)
        }
        includesSubfolders = subfolders
        folderScopeGeneration &+= 1
        scanDirectoryRevision = nil
        if !isDriveDisconnected { isLoading = true }
    }

    func markDriveDisconnected() {
        disconnectedLease = lease
        isDriveDisconnected = true
    }

    func markDriveConnected() {
        guard isDriveDisconnected else { return }
        disconnectedLease = nil
        isDriveDisconnected = false
    }

    func canScanCurrentLease() -> Bool {
        // An explicit folder selection supplies a new lease. Automatic reconnect reuses the old one.
        guard disconnectedLease === lease else { return true }
        guard let authorizedVolumeUUID else { return false }
        return lease.currentVolumeUUID == authorizedVolumeUUID
    }

    func followVerifiedChanges(_ changes: [String: PhotoCapture]) {
        guard !changes.isEmpty else { return }
        // Vacate all the old keys first. Undo can immediately return one of
        // them to its previous owner without a scan in between.
        if verifiedPhotos == nil { verifiedPhotos = byID }
        for id in changes.keys { verifiedPhotos?[id] = nil }
        for photo in changes.values { verifiedPhotos?[photo.id] = photo }
    }

    func reviewMatches(in incoming: [PhotoCapture], published: [ReviewImageReference: String]) -> PhotoLibrary.ReviewMatches {
        PhotoLibrary.matchReviewPhotos(in: incoming, previous: completedOnce ? reviewPhotos : [:],
                                       saved: restoringImages, published: published)
    }

    func isRestoring(_ id: String, as photo: PhotoCapture) -> Bool {
        !restoringImages.isEmpty && restoringImages[id] == ReviewImageReference(photo.primary)
    }

    /// Earlier accepted edits still need the scanned captures. Withdraw the
    /// targets from both windows, including a pin outside the sheet filter.
    @discardableResult
    func projectTrash(_ selection: PhotoFileSelection, restoring: Bool = false) -> Bool {
        let targets = Set(selection.captures.compactMap { photo in
            byID[photo.id]?.primary == photo.primary ? photo.id : nil
        })
        // A previous move may have completed before its refresh can publish.
        let ids = restoring ? pendingTrashIDs.subtracting(targets) : pendingTrashIDs.union(targets)
        guard ids != pendingTrashIDs else { return false }
        pendingTrashIDs = ids
        searchableFilenames = nil
        exactSearchableFilenames = nil
        hasIndexedFrameNumbers = false
        if let heldFrame, ids.contains(heldFrame.id) { self.heldFrame = nil }
        if let reference, ids.contains(reference) { self.reference = nil }
        removeFromSelection(ids)
        return true
    }

    @discardableResult
    func replaceCaptures(
        _ captures: [PhotoCapture], complete: Bool, marks: [String: LocalMark], ratings: [String: Int],
        labels: [String: KnownLabel] = [:], reviewMarks: [String: LocalMark]? = nil,
        matches: PhotoLibrary.ReviewMatches = .init(), pendingTrash: [PhotoFileSelection] = [],
        changingScope: Bool = false
    ) -> [String: LocalMark]? {
        if let searchableFilenames, !filenameQuery.isEmpty, pendingTrashIDs.isEmpty {
            self.searchableFilenames = FilenameFindNames.retaining(
                searchableFilenames, from: self.captures, in: captures
            )
        } else {
            searchableFilenames = nil
        }
        exactSearchableFilenames = nil
        hasIndexedFrameNumbers = false
        scannedCaptures = captures
        captureGeneration &+= 1
        var capturesByID = [String: PhotoCapture](minimumCapacity: captures.count)
        var positions = [String: Int](minimumCapacity: captures.count)
        var stems = Set<String>(minimumCapacity: captures.count)
        var collisions = Set<String>()
        for (index, capture) in captures.enumerated() {
            let previous = capturesByID.updateValue(capture, forKey: capture.id)
            precondition(previous == nil, "Duplicate capture ID")
            positions[capture.id] = index
            let stem = (capture.filename as NSString).deletingPathExtension.lowercased()
            if !stems.insert(stem).inserted { collisions.insert(stem) }
        }
        collidingFilenameStems = collisions
        let regrouped = matches.moves
        if !matches.replaced.isEmpty { followPhotos { matches.replaced.contains($0) ? nil : $0 } }
        if complete, changingScope {
            arrivals.removeAll { capturesByID[$0] == nil }
        } else if complete, completedOnce {
            // Initial enumeration and revisions to known photos are not arrivals.
            let previous = reviewPhotos
            let surviving = Set(regrouped.values.map(\.id))
            let additions = captures.filter { (previous[$0.id] == nil || regrouped[$0.id] != nil) && !surviving.contains($0.id) }
            if !arrivals.isEmpty || !additions.isEmpty {
                let missing = previous.values.lazy.filter { capturesByID[$0.id] == nil }
                let departed = Set(missing.compactMap(\.primary.physicalIdentity))
                // A server issues a fresh key when a primary is revised. Don't
                // count a change at the same path as a newly arrived photo.
                let revisedNames = isRemote ? Set(missing.map { $0.directory.appendingPathComponent($0.filename) }) : []
                arrivals = arrivals.filter { capturesByID[$0] != nil } + additions.compactMap { capture in
                    if !revisedNames.isEmpty && revisedNames.contains(capture.directory.appendingPathComponent(capture.filename)) { return nil }
                    if let identity = capture.primary.physicalIdentity, departed.contains(identity) { return nil }
                    return capture.id
                }
            }
        }
        byID = capturesByID
        if !pendingTrashIDs.isEmpty { pendingTrashIDs.removeAll() }
        for selection in pendingTrash { projectTrash(selection) }
        if complete {
            restoringImages.removeAll()
            verifiedPhotos = nil
        } else if !restoringImages.isEmpty {
            // Progressive batches contain whole groups. Consume each reference once.
            restoringImages = restoringImages.filter { byID[$0.key] == nil && regrouped[$0.key] == nil }
        }
        if !plannedIngestSlots.isEmpty { setIngestGridSlots(plannedIngestSlots) }
        capturePosition = positions
        if complete {
            selection = selection.filter { byID[$0] != nil }
            if let reference, byID[reference] == nil { self.reference = nil }
        }
        let migratedMarks = complete ? migrateAmbiguousMarks(marks) : nil
        updateVisible(marks: reviewMarks ?? migratedMarks ?? marks, ratings: ratings, labels: labels)
        if complete { completedOnce = true }
        return migratedMarks
    }

    func publishMetadataImage(_ updated: PhotoFile, replacing original: PhotoFile, captureID: String) {
        publishMetadataCapture(captureID) { $0.replacingFile(original, with: updated) }
    }

    func publishMetadataCapture(_ captureID: String, updating update: (PhotoCapture) -> PhotoCapture) {
        guard let previous = byID[captureID], let index = capturePosition[captureID] else { return }
        let revised = update(previous)
        guard revised != previous else { return }
        scannedCaptures[index] = revised
        byID[captureID] = revised
        if let visibleIndex = position[captureID] { visible[visibleIndex] = revised }
        if mode == .survey { survey.update(revised) }
    }

    private func migrateAmbiguousMarks(_ marks: [String: LocalMark]) -> [String: LocalMark]? {
        guard !marks.isEmpty else { return nil }
        var updated = marks
        var changed = false
        for capture in scannedCaptures where capture.usesFilenameID {
            let legacyID = capture.primary.url.path
            guard let legacy = updated[legacyID], legacy.usesStemID == nil else { continue }
            // Legacy filename keys preserved case. An ordinary stem key
            // uses the volume's spelling rule, including the parent path.
            let stemID = PhotoLibrary.identifierComponent(legacyID, caseSensitive: PhotoLibrary.caseSensitiveNames(at: capture.directory))
            if byID[stemID] != nil {
                updated.removeValue(forKey: legacyID)
                if updated[stemID] == nil {
                    updated[stemID] = legacy
                    updated[stemID]?.usesStemID = true
                }
            } else {
                updated.removeValue(forKey: legacyID)
                updated[capture.id] = updated[capture.id] ?? legacy
                updated[capture.id]?.usesStemID = false
            }
            changed = true
        }
        return changed ? updated : nil
    }

    func updateVisible(
        marks: [String: LocalMark], ratings: [String: Int], labels: [String: KnownLabel] = [:],
        afterMark: MarkAdvance? = nil, surfaceMode: ReviewMode? = nil,
        focusFirstVisibleIfNeeded: Bool = false
    ) {
        refreshSurvey(marks: marks, ratings: ratings, labels: labels)
        let requestedMode = surfaceMode ?? mode
        let focusMode: ReviewMode = requestedMode == .survey ? .grid : requestedMode
        let previousIndex = afterMark.flatMap { _ in focus.flatMap { position[$0] } }
        let previousOrder = previousIndex != nil ? visible : []
        let query = makeFilenameFindQuery(filenameQuery)
        if !query.isEmpty {
            if searchableFilenames == nil { searchableFilenames = captures.map(FilenameFindNames.init) }
            if query.usesFrameNumbers, !hasIndexedFrameNumbers, let indices = searchableFilenames?.indices {
                for index in indices { searchableFilenames?[index].indexFrameNumbers() }
                hasIndexedFrameNumbers = true
            }
        }
        let filters = ReviewProjection.Filters(scope: scope, selectedIDs: selection,
                                               ratings: enabledRatings, colors: enabledColors)
        let result = ReviewProjection.calculate(
            captures, filters: filters, marks: marks, ratings: ratings, labels: labels,
            query: query, names: query.isEmpty ? nil : searchableFilenames,
            sort: sort, dates: dates, orderedIDs: orderedReviewIDs, reverse: reverse
        )
        if filenameFindCounts != result.findCounts { filenameFindCounts = result.findCounts }
        var filtered = result.captures
        if let heldFrame, let capture = byID[heldFrame.id] {
            let index = position[heldFrame.id] ?? 0
            let excluded = !filtered.contains { $0.id == heldFrame.id }
            self.heldFrame?.excluded = excluded
            if excluded { filtered.insert(capture, at: min(index, filtered.count)) }
        }
        let resultsReturned = visible.isEmpty && !filtered.isEmpty
        if filtered != visible {
            visible = filtered
            var positions = [String: Int](minimumCapacity: filtered.count)
            for (index, capture) in filtered.enumerated() {
                let previous = positions.updateValue(index, forKey: capture.id)
                precondition(previous == nil, "Duplicate visible capture ID")
            }
            // Drop photos that just left the sheet. A separate pick made on the
            // Light Table outside this filter survives unrelated refreshes.
            func leftSheet(_ id: String) -> Bool { position[id] != nil && positions[id] == nil && byID[id] != nil }
            var removed = selection.filter(leftSheet)
            if let anchor, leftSheet(anchor) { removed.insert(anchor) }
            position = positions
            layoutGeneration += 1
            removeFromSelection(removed)
        }
        if let afterMark, let previousIndex {
            advanceAfterMark(afterMark, from: previousIndex, in: previousOrder, mode: focusMode)
            return
        }
        let focusIsCandidate = focus.flatMap { position[$0] }.map { isCandidate(visible[$0], in: focusMode) } == true
        if !isLoading, !isRestoringReviewPosition, focus != nil || focusMode != .grid || resultsReturned || focusFirstVisibleIfNeeded,
           !focusIsCandidate {
            focus = visible.first { selection.contains($0.id) && isCandidate($0, in: focusMode) }?.id
                ?? visible.first { isCandidate($0, in: focusMode) }?.id
        }
    }

    /// Keep sorting identical to the sheet while ignoring all browsing filters.
    func unfilteredOrder(marks: [String: LocalMark], ratings: [String: Int], labels: [String: KnownLabel]) -> [PhotoCapture] {
        ReviewProjection.calculate(
            captures, filters: .init(scope: .all, selectedIDs: [],
                                     ratings: Self.allRatings, colors: Self.allColors),
            marks: marks, ratings: ratings, labels: labels,
            query: makeFilenameFindQuery(""), names: nil, sort: sort, dates: dates,
            orderedIDs: orderedReviewIDs, reverse: reverse
        ).captures
    }

    private var orderedReviewIDs: [String] {
        if sort == .arrangement { return arrangementIDs }
        if sort == .custom, let result = customSortResult, let preset = customSortPreset,
           preset.slot == customSortSlot, result.preset.hasSameOrdering(as: preset) {
            return result.orderedIDs
        }
        return []
    }

    func makeFilenameFindQuery(_ text: String) -> FilenameFindQuery {
        FilenameFindQuery(text) { name in
            if exactSearchableFilenames == nil {
                if searchableFilenames == nil { searchableFilenames = captures.map(FilenameFindNames.init) }
                exactSearchableFilenames = Set((searchableFilenames ?? []).lazy.flatMap(\.exactNames))
            }
            return exactSearchableFilenames?.contains(name) == true
        }
    }

    private func advanceAfterMark(_ advance: MarkAdvance, from index: Int, in previousOrder: [PhotoCapture], mode: ReviewMode) {
        let previousID = previousOrder[index].id
        let remainsVisible = position[previousID] != nil
        guard advance == .focusedFrame || !remainsVisible else { return }
        let eligible: (PhotoCapture) -> Bool = { self.position[$0.id] != nil && self.isCandidate($0, in: mode) }
        if let next = previousOrder.dropFirst(index + 1).first(where: eligible) {
            focus = next.id
        } else if !remainsVisible {
            if let previous = previousOrder.prefix(index).last(where: eligible) {
                focus = previous.id
            } else { focus = nil }
        }
    }

    func isCandidate(_ capture: PhotoCapture, in mode: ReviewMode) -> Bool {
        isCandidateID(capture.id, in: mode)
    }

    func isCandidateID(_ id: String, in mode: ReviewMode) -> Bool {
        mode != .compare || id != reference
    }

    enum SelectionGesture {
        case replace, toggle, shiftClick, shiftArrow

        init(extending: Bool, toggling: Bool) {
            self = extending ? .shiftClick : (toggling ? .toggle : .replace)
        }

        init(modifiers: NSEvent.ModifierFlags) {
            self.init(extending: modifiers.contains(.shift), toggling: modifiers.contains(.command))
        }
    }

    func choose(_ id: String, in surface: ReviewMode = .grid, extending: Bool, toggling: Bool, focusTarget: Bool = true) {
        choose(id, in: surface, gesture: .init(extending: extending, toggling: toggling), focusTarget: focusTarget)
    }

    func choose(_ id: String, in surface: ReviewMode = .grid, gesture: SelectionGesture, focusTarget: Bool = true) {
        guard positions(in: surface)[id] != nil else { return }
        cancelPendingReviewPosition()
        let choice = selectionChoice(id, in: surface, gesture: gesture)
        selection = choice.ids
        activeRange = choice.range

        // Space and Command-click on the current thumbnail only change its membership.
        if gesture == .toggle, focused(in: surface)?.id == id {
            if surface == .grid, scope == .selected { holdFocusedFrame() }
            return
        }
        anchor = choice.anchor
        if surface == .grid { navigationGeneration &+= 1 }
        guard focusTarget else { return }
        if position[id] != nil { focus = id }
        if surface == .survey || (mode == .survey && selection.contains(id) && survey.position[id] != nil) {
            survey.focus = id
        }
    }

    func selectionAfterChoosing(_ id: String, in surface: ReviewMode = .grid, gesture: SelectionGesture) -> Set<String> {
        selectionChoice(id, in: surface, gesture: gesture).ids
    }

    private func selectionChoice(_ id: String, in mode: ReviewMode, gesture: SelectionGesture)
        -> (ids: Set<String>, anchor: String?, range: SelectionRange?) {
        let position = positions(in: mode)
        guard let index = position[id] else { return (selection, anchor, activeRange) }
        switch gesture {
        case .replace: return ([id], id, nil)
        case .toggle: return (selection.symmetricDifference([id]), id, nil)
        case .shiftClick, .shiftArrow:
            let focus = focused(in: mode)?.id
            // A click can still reach the saved anchor after browsing. An arrow
            // can resize a range only while focus is at its active end.
            let atEndpoint = activeRange?.surface == mode && focus != nil && activeRange?.endpoint == focus
            let origin = gesture == .shiftClick || atEndpoint ? anchor.flatMap { position[$0] } : nil
            let start = origin ?? focus.flatMap { position[$0] } ?? index
            let base = origin == nil ? selection : (activeRange?.base ?? selection)
            let visible = results(in: mode)
            let range = min(index, start)...max(index, start)
            return (base.union(visible[range].lazy.map(\.id)), visible[start].id,
                    SelectionRange(base: base, surface: mode, endpoint: id))
        }
    }

    func navigationTarget(by delta: Int, surfaceMode: ReviewMode, allowsCurrent: Bool = false,
                          from startingID: PhotoCapture.ID? = nil) -> PhotoCapture? {
        if surfaceMode == .survey {
            guard let i = (startingID ?? survey.focus).flatMap({ survey.position[$0] }) else { return nil }
            let target = min(max(0, i + delta), survey.frames.count - 1)
            return allowsCurrent || i != target ? survey.frames[target] : nil
        }
        guard !visible.isEmpty else { return nil }
        let origin = startingID ?? focus
        let index = origin.flatMap { position[$0] }
        var target = index.map { min(max($0 + delta, 0), visible.count - 1) } ?? (delta < 0 ? visible.count - 1 : 0)
        if !isCandidate(visible[target], in: surfaceMode) {
            let next = target + (delta < 0 ? -1 : 1)
            guard visible.indices.contains(next) else { return nil }
            target = next
        }
        let capture = visible[target]
        return allowsCurrent || capture.id != origin ? capture : nil
    }

    func advance(by delta: Int, extend: Bool = false, surfaceMode: ReviewMode? = nil) {
        let mode = surfaceMode ?? self.mode
        guard let target = navigationTarget(by: delta, surfaceMode: mode, allowsCurrent: true) else { return }
        if extend && usesThumbnailSelection(in: mode) {
            choose(target.id, in: mode, gesture: .shiftArrow)
        } else {
            inspect(target.id, in: mode)
        }
    }

    func advanceAfterCaption(
        from id: String, surfaceMode: ReviewMode, direction: Int = 1, canEdit: (PhotoCapture) -> Bool
    ) -> String? {
        guard let next = captionDestination(from: id, surfaceMode: surfaceMode, direction: direction, canEdit: canEdit)
        else { return nil }
        // Save & Next moves the one chosen photo, leaving picks in other
        // views alone. Ordinary browsing and inspection never move selection.
        if usesThumbnailSelection(in: surfaceMode), selectedIDs(in: surfaceMode) == [id] {
            selection.remove(id)
            selection.insert(next.id)
            anchor = next.id
        }
        inspect(next.id, in: surfaceMode)
        return next.id
    }

    /// Freeze the visible order used by Copy, Rename, export, and metadata handoffs.
    func selectedCaptures(in surface: ReviewMode) -> [PhotoCapture] {
        guard canReviewPhotos, !selection.isEmpty, surface != .survey || mode == .survey else { return [] }
        let visible = results(in: surface)
        let position = positions(in: surface)
        let selected = selection
        // Select All can share the projection, even if the selection also includes hidden captures.
        if selected.count >= visible.count, visible.allSatisfy({ selected.contains($0.id) }) { return visible }
        if selected.count > visible.count / 2 { return visible.filter { selected.contains($0.id) } }
        return selected.compactMap { position[$0] }.sorted().map { visible[$0] }
    }

    var visibleSelectionIDs: Set<String> { selectedIDs(in: .grid) }

    func captionDestination(
        from id: String, surfaceMode: ReviewMode, direction: Int = 1, canEdit: (PhotoCapture) -> Bool
    ) -> PhotoCapture? {
        let visible = results(in: surfaceMode)
        let positions = positions(in: surfaceMode)
        guard let index = positions[id] else { return nil }
        let useShortlist = hasCaptionShortlist(from: id, in: surfaceMode)
        func isEligible(_ capture: PhotoCapture) -> Bool {
            isCandidate(capture, in: surfaceMode) && (!useShortlist || selection.contains(capture.id)) && canEdit(capture)
        }
        return direction < 0
            ? visible.prefix(index).last(where: isEligible)
            : visible.dropFirst(index + 1).first(where: isEligible)
    }

    /// Browsing moves the frame under inspection without moving either end of a selection.
    func inspect(_ id: String, in surface: ReviewMode = .preview) {
        guard let capture = byID[id], positions(in: surface)[id] != nil, isCandidate(capture, in: surface) else { return }
        cancelPendingReviewPosition()
        if focused(in: surface)?.id != id { activeRange?.endpoint = nil }
        if surface == .survey { survey.focus = id }
        if position[id] != nil { focus = id }
    }
}

extension FilenameFindNames {
    init(_ capture: PhotoCapture) {
        let file = capture.primary
        self.init(
            primary: file.url.lastPathComponent,
            companion: file.kind == .raw ? capture.raster?.url.lastPathComponent : nil
        )
    }

    static func retaining(_ cached: [Self], from previous: [PhotoCapture], in captures: [PhotoCapture]) -> [Self] {
        var previousOffsets: [String: Int]?
        return captures.enumerated().map { index, capture in
            let prior: Int?
            if index < previous.count, previous[index].id == capture.id {
                prior = index
            } else if let previousOffsets {
                prior = previousOffsets[capture.id]
            } else if index < previous.count {
                // An insertion or removal can shift entries. Appends only use the aligned prefix.
                let offsets = Dictionary(uniqueKeysWithValues: previous.enumerated().map { ($0.element.id, $0.offset) })
                previousOffsets = offsets
                prior = offsets[capture.id]
            } else {
                prior = nil
            }
            guard let prior, sameSources(previous[prior], capture) else { return Self(capture) }
            return cached[prior]
        }
    }

    private static func sameSources(_ previous: PhotoCapture, _ current: PhotoCapture) -> Bool {
        if previous.files == current.files { return true }
        let oldPrimary = previous.primary
        let newPrimary = current.primary
        guard oldPrimary.kind == newPrimary.kind, oldPrimary.url == newPrimary.url else { return false }
        return oldPrimary.kind != .raw || previous.raster?.url == current.raster?.url
    }
}
