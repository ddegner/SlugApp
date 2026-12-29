import CryptoKit
import FrameReviewCore
import Foundation

/// Keep remote visits within one shortcut. Remember only identities needed
/// to restore the review, and resolve them against a fresh worker listing.
@MainActor
struct ServerFolderHistory {
    typealias Path = [String]
    private(set) var back: [Path] = []
    private(set) var forward: [Path] = []

    /// The session file contains no host path or credentials. An alias for
    /// the same authenticated folder shares its order and review settings.
    static func key(peer: String, root: String, path: Path) -> String {
        let address = "\(peer.utf8.count):\(peer)\(root.utf8.count):\(root)" + ServerFolder.pathText(path)
        return "slug:" + SHA256.hash(data: Data(address.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    struct Visit {
        let settings: SavedReviewSession
        let keysByPhotoID: [String: String]

        func keysFollowingVerifiedEdits(_ result: RemoteResult?) -> [String: String] {
            guard let result else { return keysByPhotoID }
            var keys = keysByPhotoID
            for (old, photo) in result.photos where result.targets?[old]?.state == .saved && photo.id != old {
                if let key = keys.removeValue(forKey: old) { keys[photo.id] = key }
            }
            return keys
        }

        static func restore(_ saved: SavedReviewSession) -> Self {
            // Give the view fresh, private keys. Only an exact primary ID
            // from the newly verified listing can claim a remembered key.
            var keys = [String: String]()
            let settings = saved.relocated(to: saved.folderPath, move: nil) { id in
                if let existing = keys[id] { return existing }
                let key = UUID().uuidString
                keys[id] = key
                return key
            }
            return Self(settings: settings, keysByPhotoID: keys)
        }
    }

    private var visits = [Path: Visit]()
    private var recent = [Path]()

    mutating func move(from path: Path, to destination: Path, direction: FolderHistoryMove,
                       tab: ReviewTab, rows: [String: RemotePhoto], retiring: Bool = false) -> Visit? {
        guard tab.completedOnce, path != destination else { return nil }
        let settings = tab.reviewSettings
        if retiring {
            // Back can arrive before the outgoing queue has cleared its
            // marks. Restore by issued photo ID with fresh display keys.
            let saved = settings.relocated(to: settings.folderPath, move: nil) { rows[$0]?.id }
            visits[path] = Visit.restore(saved)
        } else {
            var keys = settings.selectedIDs ?? []
            if let focus = settings.position?.captureID { keys.insert(focus) }
            if let reference = settings.referenceID { keys.insert(reference) }
            let pairs = keys.compactMap { key in rows[key].map { ($0.id, key) } }
            visits[path] = Visit(settings: settings, keysByPhotoID: Dictionary(uniqueKeysWithValues: pairs))
        }
        recent.removeAll { $0 == path }
        recent.append(path)
        if recent.count > FolderBrowserState.inactiveContextLimit { visits[recent.removeFirst()] = nil }
        switch direction {
        case .back:
            _ = back.popLast()
            forward.append(path)
        case .forward:
            _ = forward.popLast()
            back.append(path)
        case .visit:
            back.append(path)
            forward.removeAll()
        case .restore:
            back.removeAll()
            forward.removeAll()
        }
        if back.count > FolderBrowserState.historyLimit { back.removeFirst() }
        return visits[destination]
    }
}

extension RemoteFolderEffect {
    func following(_ path: [String]) -> [String]? {
        guard let source, path.starts(with: source) else { return path }
        return destination.map { $0 + path.dropFirst(source.count) }
    }
}

extension ServerFolderHistory {
    mutating func follow(_ effect: RemoteFolderEffect) {
        guard let source = effect.source else { return }
        back = back.compactMap(effect.following)
        forward = forward.compactMap(effect.following)
        recent = recent.compactMap(effect.following)
        let affected = visits.filter { $0.key.starts(with: source) }
        for (path, visit) in affected {
            visits[path] = nil
            if let next = effect.following(path) { visits[next] = visit }
        }
    }
}

extension RemoteResult {
    func confirmedFolder(under base: [String]) throws -> RemoteFolderEffect? {
        guard copy?.kind.isFolder == true, complete, uncertain == nil, !saved.isEmpty else { return nil }
        guard let folder, folder.source != nil || folder.destination != nil,
              folder.opened.starts(with: base), folder.opened.count <= 64, folder.opened.allSatisfy(SlugWire.isLeaf),
              [folder.source, folder.destination].compactMap({ $0 }).allSatisfy({ path in
                  path.starts(with: base) && path.count > base.count && path.count <= 64 && path.allSatisfy(SlugWire.isLeaf)
              }) else { throw RemoteError("Check the folder change from its original server shortcut.") }
        return folder
    }
}
