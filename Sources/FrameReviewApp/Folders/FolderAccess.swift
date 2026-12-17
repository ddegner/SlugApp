import Darwin
import Foundation
import Observation
import UniformTypeIdentifiers
import os

final class DroppedFileURL: NSObject, NSItemProviderReading {
    static let readableTypeIdentifiersForItemProvider = [UTType.fileURL.identifier]
    let url: URL

    private init(_ url: URL) { self.url = url }

    static func object(withItemProviderData data: Data, typeIdentifier: String) throws -> Self {
        guard let url = URL(dataRepresentation: data, relativeTo: nil), url.isFileURL else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return Self(url)
    }
}

struct FolderReference: Codable, Identifiable, Equatable, Sendable {
    let path: String
    let bookmark: Data?

    var id: String { path }
    var name: String { URL(filePath: path).lastPathComponent }
    var url: URL { URL(filePath: path, directoryHint: .isDirectory) }
}

struct IngestDirectorySnapshot: Codable, Equatable, Sendable {
    let url: URL
    let device: Int32
    let inode: UInt64
    let createdSeconds: Int
    let createdNanoseconds: Int

    init?(_ folder: URL) {
        guard folder.isFileURL, let path = realpath(folder.path, nil) else { return nil }
        defer { free(path) }
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
        url = URL(fileURLWithFileSystemRepresentation: path, isDirectory: true, relativeTo: nil)
        device = info.st_dev
        inode = info.st_ino
        createdSeconds = info.st_birthtimespec.tv_sec
        createdNanoseconds = info.st_birthtimespec.tv_nsec
    }

    var volumeUUID: String? { try? url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString }
}

final class FolderLease: @unchecked Sendable {
    let url: URL
    private let internalVolume = OSAllocatedUnfairLock(initialState: false)
    private let originalURL: URL
    private let access: Bool
    private let parent: FolderLease?

    init(_ url: URL, parent: FolderLease? = nil) {
        originalURL = url
        self.url = url.standardizedFileURL
        access = url.startAccessingSecurityScopedResource()
        self.parent = parent
        Task.detached(priority: .utility) { [internalVolume] in
            let values = try? url.resourceValues(forKeys: [.volumeIsInternalKey, .volumeIsLocalKey])
            let isInternal = values?.volumeIsInternal == true && values?.volumeIsLocal == true
            internalVolume.withLock { $0 = isInternal }
        }
    }

    static func droppedFolder(_ url: URL) -> FolderLease? {
        guard url.isFileURL else { return nil }
        let lease = FolderLease(url)
        guard let values = try? lease.url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey]),
              values.isDirectory == true, values.isPackage != true else { return nil }
        return lease
    }

    static func reusing(_ lease: FolderLease?, for folder: URL) -> FolderLease {
        if let lease, lease.url.resolvingSymlinksInPath().path == folder.resolvingSymlinksInPath().path { return lease }
        return FolderLease(folder, parent: lease)
    }

    var hasSecurityScope: Bool { access }

    var isOnInternalVolume: Bool { internalVolume.withLock { $0 } }

    var currentVolumeUUID: String? {
        let fresh = URL(filePath: url.path, directoryHint: .isDirectory)
        guard let uuid = try? fresh.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString,
              !uuid.isEmpty else { return nil }
        return uuid.uppercased()
    }

    func bookmarkData(readOnly: Bool = false) throws -> Data {
        let options: URL.BookmarkCreationOptions = readOnly
            ? [.withSecurityScope, .securityScopeAllowOnlyReadAccess] : .withSecurityScope
        return try originalURL.bookmarkData(options: options)
    }

    deinit {
        if access { originalURL.stopAccessingSecurityScopedResource() }
    }
}

struct BrowseFolderObservation: Sendable {
    enum Change: Sendable {
        case listingChanged
        case directoryUnavailable
    }

    let changes: AsyncStream<Change>
    private let watcher: any DispatchSourceFileSystemObject

    init?(folder: URL) {
        let descriptor = Darwin.open(folder.path, O_EVTONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        let (stream, continuation) = AsyncStream<Change>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let invalidation: DispatchSource.FileSystemEvent = [.delete, .rename, .revoke]
        let watcher = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor,
            eventMask: invalidation.union(.write), queue: .global(qos: .utility))
        watcher.setEventHandler { [weak watcher] in
            guard let watcher else { return }
            if !watcher.data.intersection(invalidation).isEmpty {
                continuation.yield(.directoryUnavailable)
                continuation.finish()
            } else {
                continuation.yield(.listingChanged)
            }
        }
        watcher.setCancelHandler {
            _ = Darwin.close(descriptor)
            continuation.finish()
        }
        self.changes = stream
        self.watcher = watcher
        watcher.resume()
    }

    func cancel() { watcher.cancel() }
}

@MainActor @Observable
final class FolderAccess {
    private enum ListKey: String, CaseIterable {
        case authorizedFolders, reviewFolders, favoriteFolders, browseFolders
    }

    private let defaults: UserDefaults
    private let initialFavorites: [FolderReference]

    func needsInitialAccess(_ reference: FolderReference) -> Bool {
        reference.bookmark == nil && initialFavorites.contains(reference)
    }

    // Views observe these lists independently. Authorization and edits always read the latest saved grants.
    private(set) var recent: [FolderReference] = []
    private(set) var favorites: [FolderReference] = []
    private(set) var browseFolders: [FolderReference] = []

    // The sandbox's Documents directory belongs to the app. Store only the user's
    // paths here. Opening a shortcut is what asks for access to the actual folder.
    static let starterFavorites: [FolderReference] = {
        guard let home = getpwuid(getuid())?.pointee.pw_dir else { return [] }
        let root = URL(filePath: String(cString: home), directoryHint: .isDirectory)
        return ["Desktop", "Documents"].map {
            FolderReference(path: root.appending(path: $0, directoryHint: .isDirectory).path, bookmark: nil)
        }
    }()

    init(defaults: UserDefaults = .standard, initialFavorites: [FolderReference] = []) {
        self.defaults = defaults
        self.initialFavorites = initialFavorites
        initializeFavorites(initialFavorites)
        recent = load(.reviewFolders)
        favorites = load(.favoriteFolders)
        browseFolders = load(.browseFolders)
    }

    private func initializeFavorites(_ initial: [FolderReference]) {
        let migrationKey = "reviewBrowseFoldersMigratedToFavorites"
        guard !defaults.bool(forKey: migrationKey) else { return }
        // Leave unreadable data intact and retry after it is recovered.
        guard let favorites = decoded(.favoriteFolders), let browse = decoded(.browseFolders) else { return }
        let isNew = ListKey.allCases.allSatisfy { defaults.object(forKey: $0.rawValue) == nil }
        let merged = Self.normalized(isNew ? initial : favorites + browse)
        if merged != favorites { save(merged, key: .favoriteFolders) }
        // Keep the legacy store as a backup. The marker prevents removed Favorites from returning.
        defaults.set(true, forKey: migrationKey)
    }

    func authorize(_ url: URL, asRecent: Bool = false) -> FolderLease {
        let lease = FolderLease(url)
        remember(lease, asRecent: asRecent)
        return lease
    }

    func remember(_ lease: FolderLease, asRecent: Bool, recordedPath: String? = nil) {
        let path = recordedPath ?? lease.url.path
        let renewed = try? lease.bookmarkData()
        // A destination opened through its parent's scope may be unable to renew its own bookmark.
        let previousRecent = renewed == nil ? load(.reviewFolders).first { $0.path == path }?.bookmark : nil
        let savedBookmark = renewed ?? load(.authorizedFolders).first { $0.path == path }?.bookmark
            ?? previousRecent ?? load(.favoriteFolders).first { $0.path == path }?.bookmark
            ?? load(.browseFolders).first { $0.path == path }?.bookmark
        let reference = FolderReference(path: path, bookmark: savedBookmark)
        upsert(reference, in: .authorizedFolders, limit: 100)
        if renewed != nil {
            replaceSavedReference(at: path, with: reference, in: .browseFolders)
            replaceSavedReference(at: path, with: reference, in: .favoriteFolders)
        }
        if asRecent {
            let recentReference = FolderReference(path: path, bookmark: renewed ?? previousRecent ?? savedBookmark)
            upsert(recentReference, in: .reviewFolders, limit: 16)
        }
    }

    func open(_ reference: FolderReference) async throws -> FolderLease {
        let url = reference.url
        // Descendants and relocated history entries may carry only a path. Reuse an exact
        // saved grant before asking an ancestor for access; removing a sidebar root keeps grants.
        let path = url.standardizedFileURL.path
        let known = reference.bookmark == nil
            ? ListKey.allCases.lazy.flatMap { self.load($0) }.first { $0.path == path && $0.bookmark != nil }
            : nil
        let reference = known ?? reference
        let resolved = try await Task.detached(priority: .userInitiated) { () throws -> (FolderLease?, Data?) in
            if let bookmark = reference.bookmark {
                let (lease, stale) = try Self.resolveBookmark(bookmark)
                guard lease.url.resolvingSymlinksInPath().path == url.resolvingSymlinksInPath().path else {
                    throw FolderAccessError.reconnect(reference.name)
                }
                try Self.requireReadableDirectory(lease.url)
                let renewal = stale ? try? lease.bookmarkData() : nil
                return (lease.url.path == url.path ? lease : FolderLease(url, parent: lease), renewal)
            }
            return ((try? Self.requireReadableDirectory(url)).map { FolderLease(url) }, nil)
        }.value
        try Task.checkCancellation()
        if let lease = resolved.0 {
            refreshSavedBookmark(reference, at: reference.path, bookmark: resolved.1)
            return lease
        }
        let parent = try authorization(for: url.deletingLastPathComponent())
        try Self.requireReadableDirectory(url)
        return FolderLease(url, parent: parent)
    }

    func openBrowseFolder(_ folder: FolderReference, within root: FolderReference) async throws -> FolderLease {
        let lease = try await open(root)
        guard folder.path != root.path else { return lease }
        return try await Self.openDescendant(folder, within: lease)
    }

    /// Browser navigation may follow the original bookmarked directory after a Finder move.
    /// Ordinary authorization remains path-strict: a bookmark from another folder is never a grant.
    func openBrowserFolder(_ reference: FolderReference) async throws -> FolderLease {
        do { return try await open(reference) }
        catch {
            guard let bookmark = reference.bookmark else { throw error }
            let known = load(.authorizedFolders).first { $0.path == reference.path }
            let lease = try await Task.detached(priority: .userInitiated) {
                let (lease, _) = try Self.resolveBookmark(bookmark)
                let originalMatches = Self.originalBookmarkMatches(bookmark, reference: reference)
                // History can retain the pre-move bookmark. A renewed grant must prove the same
                // resolved directory and have been created at the history entry's current path.
                let renewedMatches: Bool
                if let renewed = known?.bookmark,
                   Self.originalBookmarkMatches(renewed, reference: reference) {
                    renewedMatches = (try? Self.resolveBookmark(renewed).lease.url) == lease.url
                } else { renewedMatches = false }
                guard originalMatches || renewedMatches else { throw FolderAccessError.reconnect(reference.name) }
                try Self.requireReadableDirectory(lease.url)
                return lease
            }.value
            try Task.checkCancellation()
            return lease
        }
    }

    nonisolated static func reconnectSelection(_ selected: URL, matches reference: FolderReference) -> Bool {
        let selected = selected.standardizedFileURL
        if selected.path == reference.url.standardizedFileURL.path { return true }
        guard let bookmark = reference.bookmark,
              originalBookmarkMatches(bookmark, reference: reference),
              let resolved = try? resolveBookmark(bookmark).lease else { return false }
        return selected.resolvingSymlinksInPath() == resolved.url.resolvingSymlinksInPath()
    }

    private nonisolated static func originalBookmarkMatches(_ bookmark: Data, reference: FolderReference) -> Bool {
        guard let path = URL.resourceValues(forKeys: [.pathKey], fromBookmarkData: bookmark)?.path else { return false }
        // Bookmark paths use the on-disk spelling (/private/tmp); UI references may use /tmp.
        // Resolve the still-existing parents while retaining the original directory's leaf.
        func originalPath(_ url: URL) -> String {
            url.deletingLastPathComponent().resolvingSymlinksInPath().appending(path: url.lastPathComponent).path
        }
        return originalPath(URL(filePath: path)) == originalPath(reference.url)
    }

    nonisolated static func openDescendant(_ folder: FolderReference, within lease: FolderLease) async throws -> FolderLease {
        let worker = Task.detached(priority: .userInitiated) {
            let url = folder.url
            let requestedRoot = lease.url.pathComponents
            let resolvedRoot = lease.url.resolvingSymlinksInPath().pathComponents
            let requested = url.standardizedFileURL.pathComponents
            guard requested.count > requestedRoot.count, requested.starts(with: requestedRoot),
                  url.resolvingSymlinksInPath().pathComponents.starts(with: resolvedRoot),
                  try Self.isBrowsableDirectory(url) else {
                throw FolderAccessError.reconnect(folder.name)
            }
            try Self.requireReadableDirectory(url)
            return FolderLease(url, parent: lease)
        }
        let child = try await worker.value
        try Task.checkCancellation()
        return child
    }

    nonisolated static func browseChildren(of lease: FolderLease) throws -> [FolderReference] {
        let urls = try FileManager.default.contentsOfDirectory(at: lease.url,
            includingPropertiesForKeys: Array(browseResourceKeys), options: [.skipsHiddenFiles])
        return urls.compactMap { url in
            guard (try? isBrowsableDirectory(url)) == true else { return nil }
            return FolderReference(path: url.standardizedFileURL.path, bookmark: nil)
        }.sorted {
            let comparison = $0.name.localizedStandardCompare($1.name)
            return comparison == .orderedSame ? $0.path < $1.path : comparison == .orderedAscending
        }
    }

    private nonisolated static let browseResourceKeys: Set<URLResourceKey> = [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey]

    private nonisolated static func isBrowsableDirectory(_ url: URL) throws -> Bool {
        let values = try url.resourceValues(forKeys: browseResourceKeys)
        return values.isDirectory == true && values.isPackage != true && values.isSymbolicLink != true
    }

    func authorization(for url: URL) throws -> FolderLease {
        if let lease = authorizations(for: [url]).first { return lease }
        throw FolderAccessError.reconnect(url.deletingLastPathComponent().lastPathComponent)
    }

    func authorizations(for folders: Set<URL>, retaining existing: [FolderLease] = []) -> [FolderLease] {
        guard !folders.isEmpty else { return existing }
        func covers(_ path: String, under root: String) -> Bool {
            path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
        }
        let authorizations = load(.authorizedFolders)
        let remembered = Set(authorizations.map(\.path))
        let candidates = (authorizations + load(.browseFolders).filter { !remembered.contains($0.path) })
            .sorted { $0.path.count > $1.path.count }.map { reference in
            (reference, URL(filePath: reference.path, directoryHint: .isDirectory).resolvingSymlinksInPath().path)
        }
        var leases = existing
        var opened = Set<String>()
        var unavailable = Set<String>()
        for folder in folders {
            let path = folder.resolvingSymlinksInPath().standardizedFileURL.path
            for (reference, root) in candidates where covers(path, under: root) {
                if opened.contains(reference.path) { break }
                guard !unavailable.contains(reference.path) else { continue }
                guard let lease = try? openExactAuthorization(reference) else {
                    unavailable.insert(reference.path)
                    continue
                }
                leases.append(lease)
                opened.insert(reference.path)
                break
            }
        }
        return leases
    }

    private func openExactAuthorization(_ reference: FolderReference) throws -> FolderLease {
        let url = URL(filePath: reference.path, directoryHint: .isDirectory)
        guard let bookmark = reference.bookmark else {
            try Self.requireReadableDirectory(url)
            return FolderLease(url)
        }
        let (lease, stale) = try Self.resolveBookmark(bookmark)
        guard lease.url.resolvingSymlinksInPath().path == url.resolvingSymlinksInPath().path else {
            throw FolderAccessError.reconnect(reference.name)
        }
        try Self.requireReadableDirectory(lease.url)
        if stale { refreshSavedBookmark(reference, at: reference.path, bookmark: try? lease.bookmarkData()) }
        return lease
    }

    func restoredDestination(at path: String) throws -> FolderLease {
        let folder = URL(filePath: path, directoryHint: .isDirectory).standardizedFileURL
        let authorized = try authorization(for: folder)
        try Self.requireReadableDirectory(folder)
        return FolderLease.reusing(authorized, for: folder)
    }

    func restoredPinnedDestination(_ reference: FolderReference) throws -> (lease: FolderLease, renewal: Data?) {
        guard let bookmark = reference.bookmark else { throw FolderAccessError.reconnect(reference.name) }
        let (lease, stale) = try Self.resolveBookmark(bookmark)
        let expected = URL(filePath: reference.path, directoryHint: .isDirectory)
        guard lease.hasSecurityScope,
              lease.url.resolvingSymlinksInPath().path == expected.resolvingSymlinksInPath().path else {
            throw FolderAccessError.reconnect(reference.name)
        }
        try Self.requireReadableDirectory(lease.url)
        return (lease, stale ? try? lease.bookmarkData() : nil)
    }

    nonisolated static func requireReadableDirectory(_ folder: URL) throws {
        var isDirectory: ObjCBool = false
        let files = FileManager.default
        guard files.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue,
              files.isReadableFile(atPath: folder.path) else {
            throw FolderAccessError.reconnect(folder.lastPathComponent)
        }
    }

    nonisolated static func openScopedFolderBookmark(_ bookmark: Data) throws -> FolderLease {
        let (lease, _) = try resolveBookmark(bookmark)
        guard lease.hasSecurityScope else { throw FolderAccessError.reconnect(lease.url.lastPathComponent) }
        return lease
    }

    private nonisolated static func resolveBookmark(_ bookmark: Data) throws -> (lease: FolderLease, stale: Bool) {
        var stale = false
        let url = try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI],
                          relativeTo: nil, bookmarkDataIsStale: &stale)
        return (FolderLease(url), stale)
    }

    func setFavorite(_ favorite: Bool, at url: URL) {
        let path = url.standardizedFileURL.path
        var items = load(.favoriteFolders)
        guard favorite != items.contains(where: { $0.path == path }) else { return }
        if !favorite {
            items.removeAll { $0.path == path }
            save(items, key: .favoriteFolders)
        } else {
            let records = load(.authorizedFolders)
            let reference = records.first { $0.path == path } ?? FolderReference(path: path, bookmark: nil)
            // Adding a favorite must also retain locations imported from the legacy Browse section.
            save([reference] + items, key: .favoriteFolders)
        }
    }

    func addBrowseFolder(_ lease: FolderLease) {
        remember(lease, asRecent: false)
        var roots = load(.browseFolders)
        guard !roots.contains(where: { $0.path == lease.url.path }) else { return }
        let reference = load(.authorizedFolders).first { $0.path == lease.url.path }
            ?? FolderReference(path: lease.url.path, bookmark: nil)
        roots.append(reference)
        save(roots, key: .browseFolders)
    }

    func removeBrowseFolder(_ reference: FolderReference) {
        save(load(.browseFolders).filter { $0.path != reference.path }, key: .browseFolders)
    }

    func moveFavorites(_ paths: [String], before target: String?) {
        var items = load(.favoriteFolders)
        guard items.moveSidebarItems(paths, before: target, by: \.path) else { return }
        save(items, key: .favoriteFolders)
    }

    func moveBrowseFolders(_ paths: [String], before target: String?) {
        var items = load(.browseFolders)
        guard items.moveSidebarItems(paths, before: target, by: \.path) else { return }
        save(items, key: .browseFolders)
    }

    func reconnectBrowseFolder(_ reference: FolderReference, lease: FolderLease) {
        guard load(.browseFolders).contains(where: { $0.path == reference.path }) else { return }
        remember(lease, asRecent: false, recordedPath: reference.path)
    }

    func refreshSavedBookmark(_ reference: FolderReference, at path: String, bookmark: Data?) {
        guard let bookmark else { return }
        let updated = FolderReference(path: path, bookmark: bookmark)
        upsert(updated, in: .authorizedFolders, limit: 100)
        replaceSavedReference(at: reference.path, with: updated, in: .reviewFolders)
        replaceSavedReference(at: reference.path, with: updated, in: .favoriteFolders)
        replaceSavedReference(at: reference.path, with: updated, in: .browseFolders)
    }

    func relocateReferences(from old: URL, into new: FolderLease) {
        let prefix = old.path + "/"
        for key in ListKey.allCases {
            let entries = load(key)
            var usedPaths = Set<String>()
            let updated = entries.map { reference in
                let suffix = reference.path.hasPrefix(prefix) ? String(reference.path.dropFirst(prefix.count)) : nil
                guard reference.path == old.path || suffix != nil else { return reference }
                let lease = suffix.map { FolderLease(new.url.appendingPathComponent($0, isDirectory: true), parent: new) } ?? new
                return FolderReference(path: lease.url.path, bookmark: (try? lease.bookmarkData()) ?? reference.bookmark)
            }.filter { usedPaths.insert($0.path).inserted }
            if entries != updated { save(updated, key: key) }
        }
    }

    func forgetFolders(matching includes: (URL) -> Bool) {
        for key in ListKey.allCases {
            let entries = load(key)
            let remaining = entries.filter { !includes($0.url) }
            if remaining != entries { save(remaining, key: key) }
        }
    }

    private func replaceSavedReference(at path: String, with item: FolderReference, in key: ListKey) {
        var items = load(key)
        if item.path != path { items.removeAll { $0.path == item.path } }
        guard let index = items.firstIndex(where: { $0.path == path }) else { return }
        items[index] = item
        save(items, key: key)
    }

    private func upsert(_ item: FolderReference, in key: ListKey, limit: Int) {
        let previous = load(key).filter { $0.id != item.id }
        save([item] + Array(previous.prefix(limit - 1)), key: key)
    }

    private func decoded(_ key: ListKey) -> [FolderReference]? {
        guard let data = defaults.data(forKey: key.rawValue) else { return [] }
        return try? JSONDecoder().decode([FolderReference].self, from: data)
    }

    private func load(_ key: ListKey) -> [FolderReference] {
        Self.normalized(decoded(key) ?? [])
    }

    private static func normalized(_ items: [FolderReference]) -> [FolderReference] {
        var normalized: [FolderReference] = []
        var indices: [String: Int] = [:]
        for reference in items {
            let path = reference.url.standardizedFileURL.path
            if let index = indices[path] {
                if normalized[index].bookmark == nil, reference.bookmark != nil {
                    normalized[index] = FolderReference(path: path, bookmark: reference.bookmark)
                }
            } else {
                indices[path] = normalized.count
                normalized.append(FolderReference(path: path, bookmark: reference.bookmark))
            }
        }
        return normalized
    }

    private func save(_ items: [FolderReference], key: ListKey) {
        guard let data = try? JSONEncoder().encode(items) else { return }
        defaults.set(data, forKey: key.rawValue)
        switch key {
        case .authorizedFolders: break
        case .reviewFolders: recent = Self.normalized(items)
        case .favoriteFolders: favorites = Self.normalized(items)
        case .browseFolders: browseFolders = Self.normalized(items)
        }
    }
}

enum FolderAccessError: LocalizedError {
    case reconnect(String)
    var errorDescription: String? {
        switch self {
        case .reconnect(let folder): "Open “\(folder)” again to grant access to the folder."
        }
    }
}
