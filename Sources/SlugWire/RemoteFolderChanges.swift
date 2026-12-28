import Foundation

extension RemoteFolder {
    package func validate(at expected: [String], recursive: Bool = false) throws {
        let roots = Set(children)
        guard path == expected, includesSubfolders == recursive, children.allSatisfy(SlugWire.isLeaf),
              roots.count == children.count, Set(photos.map(\.id)).count == photos.count,
              photos.allSatisfy({ row in
                  if let first = row.relativeFolder.first {
                      guard recursive, roots.contains(first), path.count + row.relativeFolder.count <= 64,
                            row.relativeFolder.allSatisfy(SlugWire.isLeaf) else { return false }
                  }
                  return !row.id.isEmpty && row.files.first?.kind.isImage == true &&
                      row.files.allSatisfy { SlugWire.isLeaf($0.name) && $0.bytes >= 0 }
              }) else { throw RemoteError("Invalid folder listing.") }
    }
}

/// The worker already has the issued rows. Send changed rows at their new
/// positions so the Mac can retain the server's ordering without re-sorting.
public struct RemoteFolderChanges: Codable, Sendable {
    public struct Entry: Codable, Sendable {
        public let index: Int
        public let photo: RemotePhoto
    }

    public let path: [String]
    public let removed: [String]
    public let updates: [Entry]
    public let children: [String]?
    private let count: Int
    private let revision: String
    private let recursive: Bool?

    /// Compare the current rows with a refreshed listing after a folder operation
    /// or when polling the worker for changes.
    public init?(from issued: [String: RemotePhoto], children previous: [String], to folder: RemoteFolder) {
        let ids = Set(folder.photos.map(\.id))
        removed = issued.keys.filter { !ids.contains($0) }
        updates = folder.photos.enumerated().compactMap { index, photo in
            photo == issued[photo.id] ? nil : Entry(index: index, photo: photo)
        }
        children = previous == folder.children ? nil : folder.children
        guard !removed.isEmpty || !updates.isEmpty || children != nil else { return nil }
        path = folder.path
        count = folder.photos.count
        revision = folder.revision
        recursive = folder.includesSubfolders ? true : nil
    }

    public func applying(to current: [RemotePhoto], children previous: [String], at expected: [String],
                         includesSubfolders: Bool = false) throws -> RemoteFolder {
        let error = RemoteError("Invalid server folder update.")
        let deleted = Set(removed)
        let changed = Set(updates.map(\.photo.id))
        guard path == expected, deleted.count == removed.count, changed.count == updates.count,
              deleted.isDisjoint(with: changed), deleted.isSubset(of: current.map(\.id)) else { throw error }
        var retained = current.lazy.filter { !deleted.contains($0.id) && !changed.contains($0.id) }.makeIterator()
        guard count >= updates.count, count <= current.count + updates.count else { throw error }
        var photos = [RemotePhoto]()
        photos.reserveCapacity(count)
        var cursor = 0
        for index in 0..<count {
            if cursor < updates.count, updates[cursor].index == index {
                photos.append(updates[cursor].photo)
                cursor += 1
            } else {
                guard let next = retained.next() else { throw error }
                photos.append(next)
            }
        }
        guard cursor == updates.count, retained.next() == nil else { throw error }
        let folder = RemoteFolder(path: path, children: children ?? previous, photos: photos, revision: revision,
                                  includesSubfolders: recursive == true)
        try folder.validate(at: expected, recursive: includesSubfolders)
        return folder
    }
}

extension RemoteFolder {
    /// Keep one complete set of issued IDs. A partial page is never a sheet.
    public static func tree(at path: [String], request: @Sendable (RemoteCommand) async throws -> RemoteReply) async throws -> Self {
        var photos = [RemotePhoto]()
        var revision: String?
        var children = [String]()
        var cursor: UUID?
        repeat {
            try Task.checkCancellation()
            guard case let .treePage(page, next) = try await request(.listTree(path: path, next: cursor)),
                  page.path == path, page.includesSubfolders, !page.revision.isEmpty,
                  revision == nil || (revision == page.revision && page.children.isEmpty),
                  next == nil || next != cursor else { throw RemoteError("Incomplete subfolder listing.") }
            if revision == nil { children = page.children }
            revision = page.revision
            photos.append(contentsOf: page.photos)
            cursor = next
        } while cursor != nil
        let folder = RemoteFolder(path: path, children: children, photos: photos, revision: revision ?? "", includesSubfolders: true)
        try folder.validate(at: path, recursive: true)
        return folder
    }
}
