import Foundation
import FrameReviewMetadata
import SlugWire

/// One explicit recursive visit. The open directory and its immediate children
/// still drive navigation. A photo ID, never a path supplied by a file command,
/// selects the directory used for its files.
final class DirectoryTree {
    typealias Path = [String]
    let root: Directory
    private let revision = UUID().uuidString
    private var indices = [Path: Directory.Index]()
    private var order = [Path]()
    private var childrenByFolder = [Path: [String]]()
    private var remaining: [Path] = [[]]
    private var buffer = ArraySlice<RemotePhoto>()
    private var nextCheck = 0
    private var localChanges = Set<Path>()
    private(set) var next: UUID?
    private(set) var children = [String]()
    private var issued = [String: RemotePhoto]()

    init(root: Directory) { self.root = root }

    private func open(_ relative: Path) throws -> Directory {
        if relative.isEmpty { return root }
        return try Directory(root: root.root, expected: root.rootID, path: root.path + relative,
                             relativeFolder: relative, index: indices[relative])
    }

    func owner(of photo: RemotePhoto) throws -> Directory {
        guard indices[photo.relativeFolder] != nil else { throw XMPStoreError.sourceChanged }
        return try open(photo.relativeFolder)
    }

    /// Work in directory-sized steps. Empty folders cost time too, so return
    /// a continuation even when this page has no photos yet.
    func page() throws -> RemoteFolder {
        let first = order.isEmpty
        let deadline = ContinuousClock.now + .milliseconds(35)
        var page = [RemotePhoto]()
        repeat {
            if buffer.isEmpty {
                guard let relative = remaining.popLast() else { break }
                let directory = try open(relative)
                let folder = try directory.listing(recursive: true)
                directory.observe(folder)
                indices[relative] = directory.index
                childrenByFolder[relative] = folder.children
                order.append(relative)
                if first && relative.isEmpty { children = folder.children }
                for name in folder.children.reversed() { remaining.append(relative + [name]) }
                buffer = folder.photos[...]
            }
            let rows = buffer.prefix(512 - page.count)
            for row in rows {
                guard issued.updateValue(row, forKey: row.id) == nil else {
                    throw RemoteError("Duplicate photo in the server listing.")
                }
            }
            page.append(contentsOf: rows)
            buffer = buffer.dropFirst(rows.count)
        } while page.count < 512 && ContinuousClock.now < deadline
        next = remaining.isEmpty && buffer.isEmpty ? nil : UUID()
        return RemoteFolder(path: root.path, children: first ? children : [], photos: page, revision: revision,
                            includesSubfolders: true)
    }

    func takePhotos() -> [String: RemotePhoto] {
        defer { issued = [:] }
        return issued
    }

    /// Check the focused directories first. Share the normal 256-photo budget
    /// across the tree and cap the number of empty folders per heartbeat.
    func notePublication(in path: Path) {
        guard path.starts(with: root.path) else { return }
        var relative = Array(path.dropFirst(root.path.count))
        while !relative.isEmpty && indices[relative] == nil { relative.removeLast() }
        localChanges.insert(relative)
    }

    func changedFolder(priority: [RemotePhoto]) throws -> Path? {
        if let pending = localChanges.first { return pending }
        for (path, rows) in Dictionary(grouping: priority, by: \.relativeFolder) {
            if (try? open(path).hasChanges(priority: rows, limit: 0)) != false { return path }
        }
        var budget = Directory.revisionBatch
        for _ in 0..<min(order.count, 32) {
            let path = order[nextCheck]
            nextCheck = (nextCheck + 1) % order.count
            guard let index = indices[path] else { throw XMPStoreError.sourceChanged }
            let count = min(budget, index.count)
            if (try? open(path).hasChanges(priority: [], limit: count)) != false { return path }
            budget -= count
            if budget == 0 { break }
        }
        return nil
    }

    /// Recheck one directory and enumerate new branches only. Preserve the
    /// issued order of unchanged photos so the client can apply a small delta.
    func refresh(_ changed: Path, issued: [String: RemotePhoto]) throws -> RemoteFolder {
        let updated = try refresh(localChanges.union([changed]), issued: issued, checkingMoves: true)
        localChanges.removeAll()
        return updated
    }

    private func refresh(_ changed: Set<Path>, issued: [String: RemotePhoto], checkingMoves: Bool) throws -> RemoteFolder {
        var affected = Set<Path>()
        var replaced = Set<Path>()
        for path in changed {
            var parent = path
            while !parent.isEmpty, (try? open(parent)) == nil { parent.removeLast() }
            affected.insert(parent)
            if parent != path { replaced.insert(Array(path.prefix(parent.count + 1))) }
        }
        let existing = Dictionary(grouping: issued.values, by: \.relativeFolder)
        var photos = [RemotePhoto]()
        var paths = [Path]()
        var pending: [Path] = [[]]
        var replacements = [Path: (Directory.Index, [String])]()
        while let relative = pending.popLast() {
            paths.append(relative)
            let names: [String]
            if affected.contains(relative) || indices[relative] == nil ||
                replaced.contains(where: { relative.starts(with: $0) }) {
                let directory = try Directory(root: root.root, expected: root.rootID, path: root.path + relative,
                                              relativeFolder: relative)
                if relative.isEmpty, directory.dirID != root.dirID { throw XMPStoreError.sourceChanged }
                let folder = try directory.listing(recursive: true)
                directory.observe(folder)
                replacements[relative] = (directory.index, folder.children)
                names = folder.children
                photos += folder.photos
            } else {
                names = childrenByFolder[relative] ?? []
                if let rows = existing[relative] { photos += rows.sorted(by: Directory.precedes) }
            }
            for name in names.reversed() { pending.append(relative + [name]) }
        }
        // The focused branch can receive a moved directory before the watch
        // reaches its old parent. Reconcile both sides in one update.
        var seen = Set<String>()
        var sources = Set<Path>()
        for photo in photos where !seen.insert(photo.id).inserted {
            guard checkingMoves, let old = issued[photo.id] else { throw XMPStoreError.sourceChanged }
            sources.insert(old.relativeFolder)
        }
        if !sources.isEmpty {
            return try refresh(changed.union(sources), issued: issued, checkingMoves: false)
        }
        let surviving = Set(paths)
        for path in order where !surviving.contains(path) {
            indices[path] = nil
            childrenByFolder[path] = nil
        }
        for (path, replacement) in replacements {
            indices[path] = replacement.0
            childrenByFolder[path] = replacement.1
        }
        if let replacement = replacements[[]] {
            root.index.adopt(replacement.0)
            indices[[]] = root.index
            children = replacement.1
        }
        order = paths
        nextCheck %= order.count
        return RemoteFolder(path: root.path, children: children, photos: photos,
                            revision: UUID().uuidString, includesSubfolders: true)
    }
}
