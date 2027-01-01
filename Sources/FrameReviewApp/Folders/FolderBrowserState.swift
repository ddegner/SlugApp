import Foundation
import FrameReviewCore
import Observation

enum FolderBrowserOrigin: Hashable, Sendable {
    case folders(rootID: UUID, path: String)
    case favorite(rootPath: String, path: String)
    case external, history, restoration
}

struct FolderBrowserLocation: Codable, Equatable, Sendable {
    var reference: FolderReference
    var authorization: FolderReference?

    init(reference: FolderReference, authorization: FolderReference? = nil) {
        self.reference = reference.standardized
        self.authorization = authorization?.standardized
    }
}

enum FolderHistoryMove: Sendable {
    case visit, back, forward, restore
}

/// Only the current request can commit a visit or move keyboard focus.
/// A server row is transient and never enters local history or bookmark storage.
struct FolderOpenRequest {
    enum Destination: Equatable {
        case local(FolderBrowserLocation)
        case server(ServerFolderRow)
    }

    let id = UUID()
    var destination: Destination
    let window: ReviewWindow?
}

/// Owns folder navigation and transient review state. Only the last location is persisted here.
@MainActor @Observable
final class FolderBrowserState {
    static let lastLocationKey = "reviewFolderBrowserLastLocation"
    static let historyLimit = 100
    static let inactiveContextLimit = 16

    private(set) var current: FolderBrowserLocation?
    var preferredSelection: FolderBrowserOrigin?
    private(set) var backHistory: [FolderBrowserLocation] = []
    private(set) var forwardHistory: [FolderBrowserLocation] = []
    private(set) var request: FolderOpenRequest? {
        didSet {
            guard request?.id != oldValue?.id else { return }
            for reply in waitingReplies { reply.resume() }
            waitingReplies.removeAll()
        }
    }
    @ObservationIgnored private var waitingReplies: [CheckedContinuation<Void, Never>] = []
    var requestID: UUID? { request?.id }
    var error: String?
    private(set) var lastLocation: FolderBrowserLocation?
    private(set) var persistenceProblem: String?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var permitsPersistence = true
    @ObservationIgnored private var restorationPending = true
    @ObservationIgnored private var snapshots: [String: FolderReviewSnapshot] = [:]
    @ObservationIgnored private var suspended: Set<UUID> = []
    @ObservationIgnored private var lastUse: [UUID: UInt64] = [:]
    @ObservationIgnored private var usageCounter: UInt64 = 0

    var backDestination: FolderBrowserLocation? { backHistory.last }
    var forwardDestination: FolderBrowserLocation? { forwardHistory.last }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        guard let stored = defaults.object(forKey: Self.lastLocationKey) else { return }
        do {
            guard let data = stored as? Data else { throw CocoaError(.fileReadCorruptFile) }
            let saved = try JSONDecoder().decode(FolderBrowserLocation.self, from: data)
            guard saved.reference.path.hasPrefix("/"), saved.authorization.map({ $0.path.hasPrefix("/") }) ?? true else {
                throw CocoaError(.fileReadCorruptFile)
            }
            lastLocation = FolderBrowserLocation(reference: saved.reference, authorization: saved.authorization)
        } catch {
            permitsPersistence = false
            persistenceProblem = "The last folder could not be restored. The original preferences were preserved."
        }
    }

    func takeRestorationLocation(reopen: Bool) -> FolderBrowserLocation? {
        guard restorationPending else { return nil }
        restorationPending = false
        // Drop the in-memory reconnect target for a skipped folder. Keep the bookmark on disk.
        if !reopen { lastLocation = nil }
        return lastLocation
    }

    @discardableResult
    func beginRequest(_ destination: FolderOpenRequest.Destination, from window: ReviewWindow? = nil) -> UUID {
        restorationPending = false
        let next = FolderOpenRequest(destination: destination, window: window)
        request = next
        if case .local = destination { error = nil }
        return next.id
    }

    func isCurrentRequest(_ id: UUID?) -> Bool { requestID == id }

    /// A cancelled filesystem authorization can take time to return. Wake
    /// waiting listings as soon as the photographer chooses a new destination.
    func waitForLocalNavigation() async {
        while case .local = request?.destination, !Task.isCancelled {
            await withCheckedContinuation { waitingReplies.append($0) }
        }
    }

    func endRequest(_ id: UUID) {
        guard requestID == id else { return }
        cancelRequest()
    }

    func cancelRequest() {
        request = nil
    }

    func commit(_ location: FolderBrowserLocation, origin: FolderBrowserOrigin, history: FolderHistoryMove = .visit) {
        let location = FolderBrowserLocation(reference: location.reference, authorization: location.authorization)
        switch history {
        case .visit:
            if let current, current.reference.path != location.reference.path {
                backHistory.append(current)
                forwardHistory.removeAll()
            }
        case .back:
            guard backDestination?.reference.path == location.reference.path else { return }
            backHistory.removeLast()
            if let current, current.reference.path != location.reference.path { forwardHistory.append(current) }
        case .forward:
            guard forwardDestination?.reference.path == location.reference.path else { return }
            forwardHistory.removeLast()
            if let current, current.reference.path != location.reference.path { backHistory.append(current) }
        case .restore:
            clearHistory()
        }
        restorationPending = false
        current = location
        preferredSelection = origin
        error = nil
        lastLocation = location
        trimHistory()
        persistLastLocation()
    }

    func clearHistory() {
        backHistory.removeAll()
        forwardHistory.removeAll()
    }

    func clear() {
        cancelRequest()
        clearHistory()
        current = nil
        preferredSelection = nil
        lastLocation = nil
        error = nil
        persistLastLocation()
    }

    func forgetFolders(matching includes: (URL) -> Bool) {
        backHistory.removeAll { includes($0.reference.url) }
        forwardHistory.removeAll { includes($0.reference.url) }
        snapshots = snapshots.filter { !includes(URL(filePath: $0.key)) }
        if let current, includes(current.reference.url) {
            self.current = nil
            preferredSelection = nil
            error = nil
        }
        if let lastLocation, includes(lastLocation.reference.url) {
            self.lastLocation = nil
            error = nil
            persistLastLocation()
        }
    }

    func relocate(_ move: FolderRelocation, remapID: (String) -> String? = { $0 }) {
        current = current.map { Self.relocated($0, by: move) }
        lastLocation = lastLocation.map { Self.relocated($0, by: move) }
        backHistory = backHistory.map { Self.relocated($0, by: move) }
        forwardHistory = forwardHistory.map { Self.relocated($0, by: move) }
        if case .local(let location) = request?.destination {
            request?.destination = .local(Self.relocated(location, by: move))
        }
        if let preferredSelection {
            switch preferredSelection {
            case .folders(let rootID, let path):
                self.preferredSelection = .folders(rootID: rootID, path: move.folderPath(path) ?? path)
            case .favorite(let rootPath, let path):
                self.preferredSelection = .favorite(rootPath: move.folderPath(rootPath) ?? rootPath,
                                                    path: move.folderPath(path) ?? path)
            case .external, .history, .restoration:
                break
            }
        }
        remapReviews(move: move) { _, id in remapID(id) }
        persistLastLocation()
    }

    func remapReviews(move: FolderRelocation? = nil, verified: [String: PhotoCapture] = [:],
                      captureID: (String, String) -> String?) {
        var relocated: [String: FolderReviewSnapshot] = [:]
        for (path, var snapshot) in snapshots {
            let next = move?.folderPath(path) ?? path
            func remapID(_ id: String) -> String? { captureID(next, id) }
            snapshot.session = snapshot.session.relocated(to: next, verified: verified, move: move, remapID: remapID)
            snapshot.selection = Set(snapshot.selection.compactMap(remapID))
            snapshot.reference = snapshot.reference.flatMap(remapID)
            snapshot.anchor = snapshot.anchor.flatMap(remapID)
            relocated[next] = snapshot
        }
        snapshots = relocated
    }

    private func trimHistory() {
        let count = backHistory.count + forwardHistory.count + (current == nil ? 0 : 1)
        let overflow = max(0, count - Self.historyLimit)
        let removeBack = min(overflow, backHistory.count)
        if removeBack > 0 { backHistory.removeFirst(removeBack) }
        let removeForward = overflow - removeBack
        if removeForward > 0 { forwardHistory.removeFirst(removeForward) }
    }

    private func persistLastLocation() {
        guard permitsPersistence else { return }
        do {
            if let lastLocation {
                defaults.set(try JSONEncoder().encode(lastLocation), forKey: Self.lastLocationKey)
            } else {
                defaults.removeObject(forKey: Self.lastLocationKey)
            }
        } catch {
            persistenceProblem = "The last folder could not be saved. \(error.localizedDescription)"
        }
    }

    private static func relocated(_ location: FolderBrowserLocation, by move: FolderRelocation) -> FolderBrowserLocation {
        let reference = FolderReference(path: move.folderPath(location.reference.path) ?? location.reference.path,
                                        bookmark: location.reference.bookmark)
        var authorization = location.authorization.map {
            FolderReference(path: move.folderPath($0.path) ?? $0.path, bookmark: $0.bookmark)
        }
        if let grant = authorization,
           !reference.url.pathComponents.starts(with: grant.url.pathComponents) { authorization = nil }
        return FolderBrowserLocation(reference: reference, authorization: authorization)
    }
}

extension FolderBrowserState {
    func snapshot(for folder: URL) -> FolderReviewSnapshot? {
        snapshots[folder.standardizedFileURL.path]
    }

    private func remember(_ tab: ReviewTab) {
        guard !tab.isProvisionalIngestTab else { return }
        snapshots[tab.lease.url.path] = FolderReviewSnapshot(tab)
    }

    func touch(_ tab: ReviewTab) {
        usageCounter &+= 1
        lastUse[tab.id] = usageCounter
    }

    func isSuspended(_ tab: ReviewTab) -> Bool {
        suspended.contains(tab.id)
    }

    func suspend(_ tab: ReviewTab) {
        remember(tab)
        suspended.insert(tab.id)
    }

    /// A previously suspended tab needs a fresh scan, even when its folder hasn't changed.
    func resume(_ tab: ReviewTab) -> Bool {
        touch(tab)
        return suspended.remove(tab.id) != nil
    }

    func release(_ tab: ReviewTab) {
        remember(tab)
        suspended.remove(tab.id)
        lastUse[tab.id] = nil
    }

    /// Only clean, inactive tabs count toward the budget.
    func contextsToEvict(from inactive: [ReviewTab], canEvict: (ReviewTab) -> Bool) -> ArraySlice<ReviewTab> {
        guard inactive.count > Self.inactiveContextLimit else { return [] }
        let candidates = inactive.filter(canEvict)
        let excess = candidates.count - Self.inactiveContextLimit
        guard excess > 0 else { return [] }
        return candidates.sorted { lastUse[$0.id, default: 0] < lastUse[$1.id, default: 0] }.prefix(excess)
    }

    func trimSnapshots(openTabs: [ReviewTab]) {
        var retained = Set(openTabs.map { $0.lease.url.path })
        if let current { retained.insert(current.reference.path) }
        retained.formUnion(backHistory.map { $0.reference.path })
        retained.formUnion(forwardHistory.map { $0.reference.path })
        snapshots = snapshots.filter { retained.contains($0.key) }
    }
}

/// A lightweight visit snapshot can outlive an inactive folder's scanning context.
struct FolderReviewSnapshot {
    var session: SavedReviewSession
    var selection: Set<String>
    var reference: String?
    var anchor: String?
    var viewport: CGFloat?
    var mode: ReviewMode
    var comparisonIsVertical: Bool

    @MainActor init(_ tab: ReviewTab) {
        session = tab.savedReview(includingBrowserSelection: true)
        selection = tab.selection
        reference = tab.reference
        anchor = tab.anchor
        viewport = tab.contactSheetViewportY
        mode = tab.mode
        comparisonIsVertical = tab.comparisonIsVertical
    }

    @MainActor func restore(in tab: ReviewTab) {
        tab.selection = selection
        tab.reference = reference
        tab.anchor = anchor
        tab.contactSheetViewportY = viewport
        tab.mode = mode
        tab.comparisonIsVertical = comparisonIsVertical
    }
}

extension SavedReviewSession {
    func relocated(to path: String, verified: [String: PhotoCapture] = [:],
                   move: FolderRelocation?, remapID: (String) -> String?) -> SavedReviewSession {
        var result = SavedReviewSession(
            folderPath: path, scope: scope, sort: sort, reverse: reverse,
            enabledRatings: enabledRatings, enabledColors: enabledColors, query: query,
            position: position?.following(remapID),
            selectedIDs: selectedIDs.map { Set($0.compactMap(remapID)) },
            customSortSlot: customSortSlot, findSelectsMatches: findSelectsMatches,
            referenceID: referenceID.flatMap(remapID), viewportY: viewportY
        )
        for (id, var image) in images {
            guard let next = remapID(id) else { continue }
            if let photo = verified[id] { image = ReviewImageReference(photo.primary) }
            else if let path = move?.imagePath(image.path) { image.path = path }
            result.images[next] = image
        }
        return result
    }
}
