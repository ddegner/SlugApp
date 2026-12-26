import Foundation
import Observation

struct SidebarFolderRoot: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var reference: FolderReference

    init(id: UUID = UUID(), reference: FolderReference) {
        self.id = id
        self.reference = reference
    }

    var path: String { reference.path }
    var url: URL { reference.url }
    var name: String { reference.name }
    var disclosureKey: String { "folder:\(id.uuidString)" }
}

/// Sidebar locations outlive browsing sessions and never own their review state.
@MainActor @Observable
final class SidebarRootStore {
    static let persistenceKey = "reviewSidebarRoots"

    private(set) var roots: [SidebarFolderRoot] = []
    private(set) var persistenceProblem: String?
    private var disclosure: [String: Set<String>] = [:]
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var permitsPersistence = true

    private struct Saved: Codable {
        var roots: [SidebarFolderRoot]
        var disclosure: [String: Set<String>]
    }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        guard let stored = defaults.object(forKey: Self.persistenceKey) else { return }
        do {
            guard let data = stored as? Data else { throw CocoaError(.fileReadCorruptFile) }
            let saved = try JSONDecoder().decode(Saved.self, from: data)
            var ids: Set<UUID> = []
            var paths: Set<String> = []
            roots = saved.roots.compactMap { item in
                guard item.path.hasPrefix("/") else { return nil }
                let reference = item.reference.standardized
                guard ids.insert(item.id).inserted, paths.insert(reference.path).inserted else { return nil }
                return SidebarFolderRoot(id: item.id, reference: reference)
            }
            disclosure = saved.disclosure.mapValues { paths in
                Set(paths.filter { $0.hasPrefix("/") }.map { URL(filePath: $0).standardizedFileURL.path })
            }
        } catch {
            permitsPersistence = false
            persistenceProblem = "Saved folder locations could not be opened. The original preferences were preserved."
        }
    }

    @discardableResult
    func add(_ reference: FolderReference) -> SidebarFolderRoot {
        let reference = reference.standardized
        if let existing = root(containing: reference.url) {
            if existing.path == reference.path, reference.bookmark != nil, existing.reference != reference {
                replaceReference(id: existing.id, reference: reference)
                return root(id: existing.id) ?? existing
            }
            return existing
        }
        let root = SidebarFolderRoot(reference: reference)
        roots.append(root)
        persist()
        return root
    }

    func root(id: UUID) -> SidebarFolderRoot? { roots.first { $0.id == id } }

    func root(containing url: URL) -> SidebarFolderRoot? {
        let requested = url.standardizedFileURL.pathComponents
        return roots.filter { requested.starts(with: $0.url.standardizedFileURL.pathComponents) }
            .max { $0.url.pathComponents.count < $1.url.pathComponents.count }
    }

    func remove(_ id: UUID) {
        guard let index = roots.firstIndex(where: { $0.id == id }) else { return }
        let removed = roots.remove(at: index)
        disclosure[removed.disclosureKey] = nil
        persist()
    }

    func move(_ ids: [UUID], before target: UUID?) {
        guard roots.moveSidebarItems(ids, before: target, by: \.id) else { return }
        persist()
    }

    func replaceReference(id: UUID, reference: FolderReference) {
        guard let index = roots.firstIndex(where: { $0.id == id }) else { return }
        let reference = reference.standardized
        let previous = roots[index].reference
        guard previous != reference else { return }
        roots[index].reference = reference
        if previous.path != reference.path { relocateDisclosure(FolderRelocation(from: previous.url, to: reference.url)) }
        persist()
    }

    func expandedPaths(in key: String) -> Set<String> { disclosure[key] ?? [] }

    func setExpanded(_ expanded: Bool, path: String, in key: String) {
        let path = URL(filePath: path, directoryHint: .isDirectory).standardizedFileURL.path
        var paths = disclosure[key] ?? []
        let changed = expanded ? paths.insert(path).inserted : paths.remove(path) != nil
        guard changed else { return }
        disclosure[key] = paths.isEmpty ? nil : paths
        persist()
    }

    /// Expand ancestors through the target's parent, leaving its own disclosure choice alone.
    func reveal(_ url: URL, in root: SidebarFolderRoot) {
        let requested = url.standardizedFileURL
        let rootURL = root.url.standardizedFileURL
        guard requested.pathComponents.starts(with: rootURL.pathComponents), requested.path != rootURL.path else { return }
        var paths = disclosure[root.disclosureKey] ?? []
        let previous = paths
        var parent = requested.deletingLastPathComponent()
        while parent.pathComponents.count >= rootURL.pathComponents.count {
            paths.insert(parent.path)
            if parent.path == rootURL.path { break }
            parent.deleteLastPathComponent()
        }
        guard paths != previous else { return }
        disclosure[root.disclosureKey] = paths
        persist()
    }

    func relocate(_ move: FolderRelocation) {
        let before = roots
        for index in roots.indices {
            let reference = roots[index].reference
            if let path = move.folderPath(reference.path) {
                roots[index].reference = FolderReference(path: path, bookmark: reference.bookmark)
            }
        }
        let changedDisclosure = relocateDisclosure(move)
        if roots != before || changedDisclosure { persist() }
    }

    @discardableResult
    private func relocateDisclosure(_ move: FolderRelocation) -> Bool {
        var updated: [String: Set<String>] = [:]
        for (key, paths) in disclosure {
            let newKey: String
            if key.hasPrefix("favorite:"), let path = move.folderPath(String(key.dropFirst("favorite:".count))) {
                newKey = "favorite:\(path)"
            } else {
                newKey = key
            }
            updated[newKey, default: []].formUnion(paths.map { move.folderPath($0) ?? $0 })
        }
        guard updated != disclosure else { return false }
        disclosure = updated
        return true
    }

    private func persist() {
        guard permitsPersistence else { return }
        do {
            defaults.set(try JSONEncoder().encode(Saved(roots: roots, disclosure: disclosure)), forKey: Self.persistenceKey)
        } catch {
            persistenceProblem = "Folder locations could not be saved. \(error.localizedDescription)"
        }
    }
}
