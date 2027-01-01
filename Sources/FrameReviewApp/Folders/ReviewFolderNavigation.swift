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
        windowRouter.contactSheetFocus.folderNavigation?.awaitingPhotos = nil
        sidebarFolderTask?.cancel()
        sidebarFolderTask = nil
        browser.cancelRequest()
    }

    func openContactSheetShelfFolder(_ reference: FolderReference, from tab: ReviewTab) {
        guard activeTab === tab, tab.canReviewPhotos, !tab.isRemote else { return }
        let parent = tab.lease
        let target = reference.url.standardizedFileURL
        if target.deletingLastPathComponent().path == parent.url.path {
            requestFolderNavigation(FolderBrowserLocation(reference: reference, authorization: folderReference(for: parent)),
                                    origin: .external, available: { [weak self, weak tab] in self?.activeTab === tab },
                                    resolve: { try await FolderAccess.openDescendant(reference, within: parent) })
        } else if target.path == parent.url.deletingLastPathComponent().path {
            navigateFolderAncestor(target, from: keyReviewWindow)
        }
    }

    func openRecentFolder(_ reference: FolderReference) {
        if contactSheetWindow?.isVisible != true { showGrid() }
        requestFolderNavigation(FolderBrowserLocation(reference: reference), origin: .external, addRoot: reference)
    }

    func chooseSidebarFavorite() {
        guard !hasReviewModal, !isQuitting else { return }
        pickFolders("Add to Favorites", prompt: "Add", multiple: true, allowingNewFolders: false) { [weak self] urls in
            guard let self else { return }
            for lease in urls.compactMap(FolderLease.droppedFolder) {
                access.remember(lease, asRecent: false)
                access.setFavorite(true, at: lease.url)
            }
        }
    }

    func openFolderChildrenUpdates(_ lease: FolderLease) -> AsyncThrowingStream<[FolderReference], any Error> {
        let (stream, continuation) = AsyncThrowingStream<[FolderReference], any Error>
            .makeStream(bufferingPolicy: .bufferingNewest(1))
        let task = Task {
            do {
                let budget = folderObservationBudget
                let ticket = budget.acquire()
                let observation: BrowseFolderObservation?
                if ticket != nil {
                    observation = await Task.detached(priority: .utility) { BrowseFolderObservation(folder: lease.url) }.value
                } else {
                    observation = nil
                }
                if observation == nil, let ticket { budget.release(ticket) }
                defer {
                    observation?.cancel()
                    if observation != nil, let ticket { budget.release(ticket) }
                }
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
                            if case .directoryUnavailable = change { throw FolderAccessError.reconnect(lease.url.lastPathComponent) }
                            try await Task.sleep(for: .milliseconds(150))
                            try await publishChildren()
                        }
                    } else {
                        // Keep live leaf discovery when the descriptor budget is full. Stagger the
                        // polling interval across paths rather than waking a large sibling set together.
                        let stagger = lease.url.path.utf8.reduce(0) { ($0 * 31 + Int($1)) % 500 }
                        while !Task.isCancelled {
                            try await Task.sleep(for: .milliseconds(1000 + stagger))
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

    func moveFavorites(_ paths: [String], before target: String?) {
        access.moveFavorites(paths, before: target)
    }

    func isSidebarFolderUnavailable(_ tab: ReviewTab) -> Bool {
        !tab.canReviewPhotos || folderReconnectProblems[tab.lease.url.path] != nil
    }

    func setFolderFavorite(_ favorite: Bool, at url: URL) {
        access.setFavorite(favorite, at: url)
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

    func completeSidebarFolderReconnect(_ chosen: URL, at path: String) {
        guard !isQuitting, !hasReviewModal else { return }
        let folder = URL(filePath: path, directoryHint: .isDirectory)
        guard let grant = FolderLease.droppedFolder(chosen),
              grant.url.resolvingSymlinksInPath().path == folder.resolvingSymlinksInPath().path else {
            folderReconnectProblems[path] = "Choose the original folder at \(path)."
            return
        }
        let lease = grant.url == folder ? grant : FolderLease(folder, parent: grant)
        let reference = access.remember(grant, asRecent: true, recordedPath: path)
        folderReconnectProblems[path] = nil
        browseFolderRevision += 1
        addTab(lease, reference: reference, reauthorizing: true)
        refreshHistory()
    }
}
