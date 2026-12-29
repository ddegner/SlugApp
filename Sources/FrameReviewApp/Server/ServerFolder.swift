import Foundation
import FrameReviewCore
import Observation

/// A shortcut is relative to one authenticated Slug root. It grants no file access.
struct ServerFolder: Codable, Hashable, Identifiable {
    let id: UUID
    let profileID: UUID?
    let peer: String
    let host: String
    let root: String?
    var path: [String]
    var name: String
    var parked: UUID?

    // The original pairing can appear before the first shortcut file is saved.
    var disclosureKey: String { root == nil ? peer : id.uuidString }
    var sidebarRoot: ServerFolderRow { ServerFolderRow(folder: self, path: path) }

    init(profile: SlugProfile, root: String?, path: [String], name: String = "") {
        id = UUID()
        profileID = profile.profileID
        peer = profile.namespace
        host = profile.displayName
        self.root = root
        self.path = path
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.name = label.isEmpty ? path.last ?? host : label
    }

    static let displayRoot = URL(string: "slug://server/Photos")!

    /// Sharing, sorting and the Add Server Folder field all use the same
    /// root. Neither shortcut names nor the tab's display URL belong here.
    static func pathText(_ components: [String]) -> String {
        "/" + components.joined(separator: "/")
    }

    @MainActor static func copyPathAction(_ components: [String],
                                          copy: @escaping @MainActor (String) -> Void = { ReviewPasteboard.copy($0) }) -> ReviewCommandAction {
        let value = pathText(components)
        return ReviewCommandAction(isEnabled: true) { copy(value) }
    }

    static func components(_ text: String) throws -> [String] {
        let parts = text.split(separator: "/").map(String.init)
        guard parts.count <= 64, parts.allSatisfy(SlugWire.isLeaf) else {
            throw RemoteError("Choose a folder inside the server’s shared folder.")
        }
        return parts
    }

    func accepts(peer: String, root: String) -> Bool {
        self.peer == peer && (self.root == nil || self.root == root)
    }
}

struct ServerFolderRow: Hashable, Identifiable {
    let folder: ServerFolder
    let path: [String]

    var id: [String] { path }
    var name: String { isRoot ? folder.name : path.last ?? folder.name }
    var isRoot: Bool { path == folder.path }
    var parent: Self? { path.count > folder.path.count ? Self(folder: folder, path: Array(path.dropLast())) : nil }
    func child(_ name: String) -> Self { Self(folder: folder, path: path + [name]) }
}

@MainActor @Observable
final class ServerFolders {
    private let url: URL
    private let defaults: UserDefaults
    private static let disclosureKey = "reviewServerFolderDisclosure"
    private var expanded: [String: Set<[String]>] {
        didSet { defaults.set(expanded.mapValues { Array($0) }, forKey: Self.disclosureKey) }
    }
    private(set) var items = [ServerFolder]()
    private(set) var problem: String?

    init(url: URL, defaults: UserDefaults, initial: SlugProfile?) {
        self.url = url
        self.defaults = defaults
        let paths = defaults.dictionary(forKey: Self.disclosureKey) as? [String: [[String]]] ?? [:]
        expanded = paths.mapValues { Set($0) }
        do {
            let saved = try JSONDecoder().decode([ServerFolder].self, from: Data(contentsOf: url))
            guard Set(saved.map(\.id)).count == saved.count,
                  saved.allSatisfy({ $0.path.count <= 64 && $0.path.allSatisfy(SlugWire.isLeaf) }) else {
                throw RemoteError("Invalid remote folder list.")
            }
            items = saved
        } catch CocoaError.fileReadNoSuchFile {
            if let initial { items = [ServerFolder(profile: initial, root: nil, path: [])] }
        } catch {
            problem = "Could not read saved server folders. \(error.localizedDescription)"
        }
    }

    private func store(_ folders: [ServerFolder]) throws {
        if let problem { throw RemoteError(problem) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(folders).write(to: url, options: .atomic)
        items = folders
    }

    @discardableResult
    func add(_ folder: ServerFolder) throws -> ServerFolder {
        guard folder.root != nil, folder.path.count <= 64, folder.path.allSatisfy(SlugWire.isLeaf) else {
            throw RemoteError("Check the server folder before adding it.")
        }
        if let existing = items.first(where: {
            $0.profileID == folder.profileID && $0.peer == folder.peer && $0.path == folder.path
                && ($0.root == nil || $0.root == folder.root)
        }) { return existing }
        try store(items + [folder])
        return folder
    }

    func remove(_ folder: ServerFolder) throws {
        try store(items.filter { $0.id != folder.id })
        expanded[folder.disclosureKey] = nil
    }

    func removeShortcuts(for account: SlugProfile) throws {
        let matching = items.filter { $0.profileID == account.profileID && $0.peer == account.namespace }
        guard !matching.isEmpty else { return }
        try store(items.filter { !matching.contains($0) })
        for item in matching { expanded[item.disclosureKey] = nil }
    }

    func isExpanded(_ row: ServerFolderRow) -> Bool {
        expanded[row.folder.disclosureKey]?.contains(row.path) == true
    }

    func setExpanded(_ value: Bool, for row: ServerFolderRow) {
        let key = row.folder.disclosureKey
        var paths = expanded[key] ?? []
        if value { paths.insert(row.path) } else { paths.remove(row.path) }
        if expanded[key] != paths { expanded[key] = paths }
    }

    func reveal(_ row: ServerFolderRow) {
        // Open a shortcut on its first visit. Respect a later explicit collapse.
        let key = row.folder.disclosureKey
        var paths = expanded[key] ?? [row.folder.path]
        guard row.path.starts(with: row.folder.path) else { return }
        for depth in row.folder.path.count..<row.path.count { paths.insert(Array(row.path.prefix(depth))) }
        if expanded[key] != paths { expanded[key] = paths }
    }
}

extension ServerFolders {
    /// Keep custom labels and separate accounts intact. A shortcut into
    /// Trash stays disabled until this particular batch is put back.
    func follow(_ effect: RemoteFolderEffect, job: UUID, peer: String, root: String) throws {
        var revised = items
        for index in revised.indices where revised[index].accepts(peer: peer, root: root) {
            let prior = revised[index]
            if let parked = prior.parked {
                if parked == effect.restoredBatch { revised[index].parked = nil }
                if let source = effect.source, let next = effect.destination, prior.path.starts(with: source) {
                    revised[index].path = next + prior.path.dropFirst(source.count)
                }
                continue
            }
            guard let source = effect.source, prior.path.starts(with: source) else { continue }
            if let path = effect.following(prior.path) {
                revised[index].path = path
                if prior.name == prior.path.last, let leaf = path.last { revised[index].name = leaf }
            } else {
                revised[index].parked = job
            }
        }
        if items != revised { try store(revised) }
        if let source = effect.source {
            for folder in revised where folder.accepts(peer: peer, root: root) && folder.parked == nil {
                let key = folder.disclosureKey
                guard let paths = expanded[key], paths.contains(where: { $0.starts(with: source) }) else { continue }
                expanded[key] = Set(paths.compactMap(effect.following).filter { $0.starts(with: folder.path) })
            }
        }
    }
}
