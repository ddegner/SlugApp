import Foundation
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
        self.reference = Self.normalized(reference)
        self.authorization = authorization.map(Self.normalized)
    }

    private static func normalized(_ reference: FolderReference) -> FolderReference {
        FolderReference(path: reference.url.standardizedFileURL.path, bookmark: reference.bookmark)
    }
}

enum FolderHistoryMove: Sendable {
    case visit, back, forward, restore
}

/// Browser history is separate from both the sidebar catalog and cached review contexts.
@MainActor @Observable
final class FolderBrowserState {
    static let lastLocationKey = "reviewFolderBrowserLastLocation"
    static let historyLimit = 100

    private(set) var current: FolderBrowserLocation?
    var preferredSelection: FolderBrowserOrigin?
    private(set) var backHistory: [FolderBrowserLocation] = []
    private(set) var forwardHistory: [FolderBrowserLocation] = []
    private(set) var requestID: UUID?
    private(set) var pendingLocation: FolderBrowserLocation?
    var error: String?
    private(set) var lastLocation: FolderBrowserLocation?
    private(set) var persistenceProblem: String?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var permitsPersistence = true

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

    @discardableResult
    func beginRequest(_ location: FolderBrowserLocation) -> UUID {
        let id = UUID()
        requestID = id
        pendingLocation = location
        error = nil
        return id
    }

    func isCurrentRequest(_ id: UUID) -> Bool { requestID == id }

    func endRequest(_ id: UUID) {
        guard requestID == id else { return }
        requestID = nil
        pendingLocation = nil
    }

    func cancelRequest() {
        requestID = nil
        pendingLocation = nil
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

    func relocate(from source: URL, to destination: URL) {
        current = current.map { Self.relocated($0, from: source, to: destination) }
        lastLocation = lastLocation.map { Self.relocated($0, from: source, to: destination) }
        backHistory = backHistory.map { Self.relocated($0, from: source, to: destination) }
        forwardHistory = forwardHistory.map { Self.relocated($0, from: source, to: destination) }
        pendingLocation = pendingLocation.map { Self.relocated($0, from: source, to: destination) }
        if let preferredSelection {
            switch preferredSelection {
            case .folders(let rootID, let path):
                self.preferredSelection = .folders(rootID: rootID, path: Self.relocated(path, from: source, to: destination) ?? path)
            case .favorite(let rootPath, let path):
                self.preferredSelection = .favorite(rootPath: Self.relocated(rootPath, from: source, to: destination) ?? rootPath,
                                                    path: Self.relocated(path, from: source, to: destination) ?? path)
            case .external, .history, .restoration:
                break
            }
        }
        persistLastLocation()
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

    private static func relocated(_ location: FolderBrowserLocation, from source: URL, to destination: URL) -> FolderBrowserLocation {
        let reference = FolderReference(path: relocated(location.reference.path, from: source, to: destination) ?? location.reference.path,
                                        bookmark: location.reference.bookmark)
        var authorization = location.authorization.map {
            FolderReference(path: relocated($0.path, from: source, to: destination) ?? $0.path, bookmark: $0.bookmark)
        }
        if let grant = authorization,
           !reference.url.pathComponents.starts(with: grant.url.pathComponents) { authorization = nil }
        return FolderBrowserLocation(reference: reference, authorization: authorization)
    }

    private static func relocated(_ path: String, from source: URL, to destination: URL) -> String? {
        let components = URL(filePath: path, directoryHint: .isDirectory).standardizedFileURL.pathComponents
        let old = source.standardizedFileURL.pathComponents
        guard components.starts(with: old) else { return nil }
        return components.dropFirst(old.count).reduce(destination.standardizedFileURL) { $0.appending(path: $1, directoryHint: .isDirectory) }.path
    }
}
