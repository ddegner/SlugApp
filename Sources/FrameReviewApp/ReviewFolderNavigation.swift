import Foundation

extension Workspace {
    func cancelSidebarFolderOpen() {
        sidebarFolderTask?.cancel()
        sidebarFolderTask = nil
    }

    func openSidebarFolder(_ reference: FolderReference) {
        guard !hasReviewModal, !isQuitting else { return }
        if let existing = tabs.first(where: { $0.lease.url.path == reference.path }) {
            activate(existing)
            return
        }
        cancelSidebarFolderOpen()
        sidebarFolderTask = Task { [weak self, access] in
            defer { if !Task.isCancelled { self?.sidebarFolderTask = nil } }
            do {
                let lease = try await access.open(reference)
                guard !Task.isCancelled, let self, !hasReviewModal, !isQuitting else { return }
                folderReconnectProblems[reference.path] = nil
                addTab(lease)
            } catch {
                guard !Task.isCancelled, let self else { return }
                folderReconnectProblems[reference.path] = FolderAccessError.reconnect(reference.name).localizedDescription
            }
        }
    }

    func isSidebarFolderUnavailable(_ tab: ReviewTab) -> Bool {
        !tab.canReviewPhotos || folderReconnectProblems[tab.lease.url.path] != nil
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
        access.remember(grant, asRecent: true, recordedPath: path)
        folderReconnectProblems[path] = nil
        addTab(lease, reauthorizing: true)
        refreshHistory()
    }
}
