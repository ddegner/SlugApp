import Foundation

extension Array {
    mutating func moveSidebarItems<ID: Hashable>(_ ids: [ID], before target: ID?, by key: KeyPath<Element, ID>) -> Bool {
        let moving = Set(ids)
        let elements = filter { moving.contains($0[keyPath: key]) }
        guard !elements.isEmpty, target.map({ !moving.contains($0) }) ?? true else { return false }
        var reordered = filter { !moving.contains($0[keyPath: key]) }
        if let target {
            guard let index = reordered.firstIndex(where: { $0[keyPath: key] == target }) else { return false }
            reordered.insert(contentsOf: elements, at: index)
        } else {
            reordered.append(contentsOf: elements)
        }
        guard reordered.map({ $0[keyPath: key] }) != map({ $0[keyPath: key] }) else { return false }
        self = reordered
        return true
    }
}

extension Workspace {
    func cancelSidebarFolderOpen() {
        sidebarFolderTask?.cancel()
        sidebarFolderTask = nil
    }

    func openSidebarFolder(_ reference: FolderReference, within root: FolderReference? = nil) {
        openSidebarFolder(reference, isAvailable: { [weak self] in
            guard let root else { return true }
            return self?.browseFolders.contains(where: { $0.path == root.path }) == true
        }, resolve: { [access] in
            if let root { return try await access.openBrowseFolder(reference, within: root) }
            return try await access.open(reference)
        })
    }

    func openSidebarChild(_ reference: FolderReference, of tab: ReviewTab) {
        let parent = tab.lease
        guard reference.url.standardizedFileURL.deletingLastPathComponent().path == parent.url.path else { return }
        openSidebarFolder(reference, isAvailable: { [weak self, weak tab] in
            guard let self, let tab, tab.lease === parent else { return false }
            return tabs.contains(where: { $0 === tab }) && listsSidebarChildren(in: tab)
        }, resolve: {
            try await FolderAccess.openDescendant(reference, within: parent)
        })
    }

    func openContactSheetShelfFolder(_ reference: FolderReference, from tab: ReviewTab) {
        let lease = tab.lease
        let isCurrent: @MainActor () -> Bool = { [weak self, weak tab] in
            self?.activeTab === tab && tab?.lease === lease && tab?.canReviewPhotos == true
        }
        let url = reference.url.standardizedFileURL
        if url.path != lease.url.path, url.deletingLastPathComponent().path == lease.url.path {
            openSidebarFolder(reference, isAvailable: isCurrent, resolve: {
                try await FolderAccess.openDescendant(reference, within: lease)
            })
        } else if url.path != lease.url.path, url.path == lease.url.deletingLastPathComponent().path {
            openSidebarFolder(reference, isAvailable: isCurrent, resolve: { [access] in
                if let authorized = try? access.authorization(for: url) {
                    return FolderLease(url, parent: authorized)
                }
                return try await access.open(reference)
            }, onFailure: { [weak self] in
                self?.pickFolders("Open the parent folder", prompt: "Open Folder",
                                  startingAt: url, allowingNewFolders: false) { [weak self] urls in
                    guard isCurrent(), let self, let selected = urls.first,
                          selected.standardizedFileURL.path == url.path,
                          let selectedLease = FolderLease.droppedFolder(selected) else { return }
                    access.remember(selectedLease, asRecent: true)
                    addTab(selectedLease, restoringPosition: false)
                }
            })
        }
    }

    private func openSidebarFolder(
        _ reference: FolderReference,
        isAvailable: @escaping @MainActor () -> Bool,
        resolve: @escaping @MainActor () async throws -> FolderLease,
        onFailure: (@MainActor () -> Void)? = nil
    ) {
        guard !hasReviewModal, !isQuitting, isAvailable() else { return }
        let path = reference.url.standardizedFileURL.path
        if let existing = tabs.first(where: { $0.lease.url.path == path }) {
            activate(existing)
            return
        }
        cancelSidebarFolderOpen()
        sidebarFolderTask = Task { [weak self, access] in
            defer { if !Task.isCancelled { self?.sidebarFolderTask = nil } }
            do {
                let lease = try await resolve()
                guard !Task.isCancelled, let self, !hasReviewModal, !isQuitting, isAvailable() else { return }
                folderReconnectProblems[reference.path] = nil
                access.remember(lease, asRecent: true)
                addTab(lease, restoringPosition: false)
            } catch {
                guard !Task.isCancelled, let self, isAvailable() else { return }
                if let onFailure { onFailure() }
                else { folderReconnectProblems[reference.path] = FolderAccessError.reconnect(reference.name).localizedDescription }
            }
        }
    }

    func openRecentFolder(_ reference: FolderReference) {
        if contactSheetWindow?.isVisible != true { showGrid() }
        if folderReconnectProblems[reference.path] != nil ||
            tabs.contains(where: { $0.lease.url.path == reference.path && isSidebarFolderUnavailable($0) }) {
            reconnectSidebarFolder(at: reference.path)
        } else {
            openSidebarFolder(reference)
        }
    }

    func chooseSidebarFavorite() {
        guard !hasReviewModal, !isQuitting else { return }
        pickFolders("Add to Favorites", prompt: "Add", multiple: true, allowingNewFolders: false) { [weak self] urls in
            guard let self else { return }
            for lease in urls.compactMap(FolderLease.droppedFolder) {
                access.remember(lease, asRecent: false)
                access.setFavorite(true, at: lease.url)
            }
            syncReferences()
        }
    }

    func chooseBrowseFolders() {
        guard !hasReviewModal, !isQuitting else { return }
        pickFolders("Add Browse Folder", prompt: "Add", multiple: true, allowingNewFolders: false) { [weak self] urls in
            guard let self else { return }
            for lease in urls.compactMap(FolderLease.droppedFolder) { access.addBrowseFolder(lease) }
            syncReferences()
        }
    }

    func removeBrowseFolder(_ reference: FolderReference) {
        access.removeBrowseFolder(reference)
        syncReferences()
    }

    func setBrowseFolderFavorite(_ favorite: Bool, _ folder: FolderReference, within root: FolderReference) {
        guard !hasReviewModal, !isQuitting else { return }
        if !favorite {
            setFolderFavorite(false, at: folder.url)
            return
        }
        Task { [weak self, access] in
            do {
                let lease = try await access.openBrowseFolder(folder, within: root)
                guard let self, !isQuitting, browseFolders.contains(where: { $0.path == root.path }) else { return }
                access.remember(lease, asRecent: false)
                setFolderFavorite(true, at: lease.url)
            } catch {
                guard let self, !isQuitting else { return }
                notice = error.localizedDescription
            }
        }
    }

    func browseFolderChildren(_ folder: FolderReference, within root: FolderReference) async throws -> [FolderReference] {
        let lease = try await access.openBrowseFolder(folder, within: root)
        let children = try await Task.detached(priority: .userInitiated) {
            try FolderAccess.browseChildren(of: lease)
        }.value
        try Task.checkCancellation()
        return children
    }

    func browseFolderUpdates(
        _ folder: FolderReference, within root: FolderReference
    ) -> AsyncThrowingStream<[FolderReference], any Error> {
        sidebarFolderUpdates(name: folder.name) { [access] in try await access.openBrowseFolder(folder, within: root) }
    }

    func openFolderChildrenUpdates(_ lease: FolderLease) -> AsyncThrowingStream<[FolderReference], any Error> {
        sidebarFolderUpdates(name: lease.url.lastPathComponent) { lease }
    }

    private func sidebarFolderUpdates(
        name: String, resolve: @escaping @MainActor () async throws -> FolderLease
    ) -> AsyncThrowingStream<[FolderReference], any Error> {
        let (stream, continuation) = AsyncThrowingStream<[FolderReference], any Error>
            .makeStream(bufferingPolicy: .bufferingNewest(1))
        let task = Task {
            do {
                let lease = try await resolve()
                let observation = await Task.detached(priority: .utility) { BrowseFolderObservation(folder: lease.url) }.value
                defer { observation?.cancel() }
                try await withTaskCancellationHandler {
                    try Task.checkCancellation()
                    var previous: [FolderReference]?
                    func publishChildren() async throws {
                        let children = try await Task.detached(priority: .utility) {
                            try FolderAccess.browseChildren(of: lease)
                        }.value
                        try Task.checkCancellation()
                        if previous != children { continuation.yield(children) }
                        previous = children
                    }
                    try await publishChildren()
                    if let observation {
                        for await change in observation.changes {
                            if case .directoryUnavailable = change { throw FolderAccessError.reconnect(name) }
                            try await Task.sleep(for: .milliseconds(150))
                            try await publishChildren()
                        }
                    }
                } onCancel: {
                    observation?.cancel()
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }

    func moveOpenFolders(_ ids: [UUID], before target: UUID?) {
        _ = tabs.moveSidebarItems(ids, before: target, by: \.id)
    }

    func moveFavorites(_ paths: [String], before target: String?) {
        access.moveFavorites(paths, before: target)
        syncReferences()
    }

    func moveBrowseFolders(_ paths: [String], before target: String?) {
        access.moveBrowseFolders(paths, before: target)
        syncReferences()
    }

    func isSidebarFolderUnavailable(_ tab: ReviewTab) -> Bool {
        !tab.canReviewPhotos || folderReconnectProblems[tab.lease.url.path] != nil
    }

    func listsSidebarChildren(in tab: ReviewTab) -> Bool {
        !tab.includesSubfolders && !isSidebarFolderUnavailable(tab)
    }

    func setFolderFavorite(_ favorite: Bool, at url: URL) {
        access.setFavorite(favorite, at: url)
        syncReferences()
    }

    func folderIncludesSubfolders(at url: URL) -> Bool {
        url.isFileURL && saved.foldersIncludingSubfolders?.contains(url.standardizedFileURL.path) == true
    }

    func setFolderIncludesSubfolders(_ including: Bool, at url: URL) {
        guard url.isFileURL, !hasReviewModal, !isQuitting, folderIncludesSubfolders(at: url) != including else { return }
        let path = url.standardizedFileURL.path
        if activeTab?.lease.url.path == path,
           deferSelectionMetadataDeparture(resume: { [weak self] in self?.setFolderIncludesSubfolders(including, at: url) }) { return }
        var enabled = saved.foldersIncludingSubfolders ?? []
        if including { enabled.insert(path) }
        else { enabled.remove(path) }
        saved.foldersIncludingSubfolders = enabled.isEmpty ? nil : enabled
        saveWorkspace()
        if let tab = tabs.first(where: { $0.lease.url.path == path }) {
            reloadFolderScanScope(including: including, in: tab)
        }
    }

    func reconnectSidebarFolder(at path: String) {
        guard !hasReviewModal, !isQuitting else { return }
        cancelSidebarFolderOpen()
        let folder = URL(filePath: path, directoryHint: .isDirectory)
        pickFolders("Reconnect “\(folder.lastPathComponent)”", prompt: "Reconnect", startingAt: folder,
                    allowingNewFolders: false) { [weak self] urls in
            if let chosen = urls.first { self?.completeSidebarFolderReconnect(chosen, at: path) }
        }
    }

    func reconnectBrowseFolder(_ root: FolderReference) {
        guard !hasReviewModal, !isQuitting else { return }
        pickFolders("Reconnect “\(root.name)”", prompt: "Reconnect", startingAt: root.url,
                    allowingNewFolders: false) { [weak self] urls in
            if let chosen = urls.first { self?.completeBrowseFolderReconnect(chosen, for: root) }
        }
    }

    func completeBrowseFolderReconnect(_ chosen: URL, for root: FolderReference) {
        guard !isQuitting, !hasReviewModal, browseFolders.contains(where: { $0.path == root.path }) else { return }
        guard let lease = FolderLease.droppedFolder(chosen),
              lease.url.resolvingSymlinksInPath().path == root.url.resolvingSymlinksInPath().path else {
            notice = "Choose the original folder at \(root.path)."
            return
        }
        access.reconnectBrowseFolder(root, lease: lease)
        let components = root.url.pathComponents
        folderReconnectProblems = folderReconnectProblems.filter { path, _ in
            !URL(filePath: path, directoryHint: .isDirectory).pathComponents.starts(with: components)
        }
        syncReferences()
        browseFolderRevision += 1
    }

    func completeSidebarFolderReconnect(_ chosen: URL, at path: String) {
        guard !isQuitting, !hasReviewModal else { return }
        let folder = URL(filePath: path, directoryHint: .isDirectory)
        guard let grant = FolderLease.droppedFolder(chosen),
              grant.url.resolvingSymlinksInPath().path == folder.resolvingSymlinksInPath().path else {
            folderReconnectProblems[path] = "Choose the original folder at \(path)."
            return
        }
        let lease = grant.url == folder ? grant : FolderLease(folder, parent: grant)
        access.remember(grant, asRecent: true, recordedPath: path)
        folderReconnectProblems[path] = nil
        addTab(lease, reauthorizing: true)
        refreshHistory()
    }
}
