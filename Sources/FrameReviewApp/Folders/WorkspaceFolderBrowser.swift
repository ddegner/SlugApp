import AppKit
import Foundation
import FrameReviewCore

private struct BrowserFolderMove {
    let relocation: FolderRelocation
    let lease: FolderLease
    var draftFiles: [String: PhotoCapture] = [:]

    init(source: URL, lease: FolderLease) {
        self.lease = lease
        let canonicalSource = (IngestDirectorySnapshot(source.deletingLastPathComponent())?.url ?? source.deletingLastPathComponent())
            .appending(path: source.lastPathComponent)
        relocation = FolderRelocation(from: source, to: lease.url, canonicalSource: canonicalSource)
    }

    func contains(_ url: URL) -> Bool {
        relocation.folderPath(url.path) != nil
    }

    func matches(_ draft: MetadataDraft) -> Bool {
        guard let photo = draftFiles[draft.source.url.path] else { return false }
        let reviewed = draft.capture.relocated(to: photo.directory, id: draft.capture.id)
        return reviewed.followingGrouping(of: photo).matchesEditTarget(photo)
    }

    func relocatedURL(_ url: URL) -> URL {
        guard let path = relocation.folderPath(url.path) else { return url }
        return URL(filePath: path, directoryHint: url.hasDirectoryPath ? .isDirectory : .notDirectory)
    }

    func relocated(_ reference: FolderReference) -> FolderReference {
        let url = relocatedURL(reference.url)
        guard url.path != reference.path else { return reference }
        return FolderReference(path: url.path, bookmark: try? FolderLease(url, parent: lease).bookmarkData())
    }

    func relocated(_ origin: FolderBrowserOrigin) -> FolderBrowserOrigin {
        func path(_ value: String) -> String { relocatedURL(URL(filePath: value)).path }
        switch origin {
        case .folders(let id, let value): return .folders(rootID: id, path: path(value))
        case .favorite(let root, let value): return .favorite(rootPath: path(root), path: path(value))
        case .external, .history, .restoration: return origin
        }
    }
}

extension Workspace {
    func folderReference(for lease: FolderLease) -> FolderReference {
        let known = recents.first { $0.path == lease.url.path }
            ?? favorites.first { $0.path == lease.url.path }
            ?? sidebarRoots.root(containing: lease.url)?.reference
        if let known, known.path == lease.url.path, known.bookmark != nil { return known }
        return FolderReference(path: lease.url.path, bookmark: try? lease.bookmarkData())
    }

    func browserLocation(for reference: FolderReference) -> FolderBrowserLocation {
        let root = sidebarRoots.root(containing: reference.url)?.reference
            ?? browser.current?.authorization.flatMap { grant in
                reference.url.pathComponents.starts(with: grant.url.pathComponents) ? grant : nil
            }
        return FolderBrowserLocation(reference: reference, authorization: root)
    }

    func recordExternalFolderVisit(_ reference: FolderReference) {
        let location = browserLocation(for: reference)
        browser.commit(location, origin: .external)
        revealCurrentBrowserFolder()
        trimFolderBrowserContexts()
    }

    func openSidebarRoot(_ root: SidebarFolderRoot, selectionPath: String? = nil, from window: ReviewWindow = .contactSheet) {
        guard sidebarRoots.root(id: root.id) != nil else { return }
        let target = FolderReference(path: selectionPath ?? root.path, bookmark: selectionPath == nil ? root.reference.bookmark : nil)
        guard target.url.standardizedFileURL.pathComponents.starts(with: root.url.standardizedFileURL.pathComponents) else { return }
        requestFolderNavigation(
            FolderBrowserLocation(reference: target, authorization: root.reference),
            origin: .folders(rootID: root.id, path: target.url.standardizedFileURL.path),
            sidebarWindow: window,
            available: { [weak self] in self?.sidebarRoots.root(id: root.id)?.path == root.path }
        )
    }

    func openSidebarFavorite(_ reference: FolderReference, within root: FolderReference? = nil,
                             from window: ReviewWindow = .contactSheet) {
        let root = root ?? reference
        guard favorites.contains(where: { $0.path == root.path }),
              reference.url.standardizedFileURL.pathComponents.starts(with: root.url.standardizedFileURL.pathComponents) else { return }
        if reference == root, access.needsInitialAccess(reference) {
            requestSidebarFavoriteAccess(reference, from: window)
            return
        }
        requestFolderNavigation(
            FolderBrowserLocation(reference: reference, authorization: root),
            origin: .favorite(rootPath: root.path, path: reference.url.standardizedFileURL.path),
            addRoot: root, sidebarWindow: window,
            available: { [weak self] in self?.favorites.contains { $0.path == root.path } == true }
        )
    }

    func openFolderInFinder(_ reference: FolderReference, within root: FolderReference) {
        guard !hasReviewModal, !isQuitting else { return }
        Task { [weak self, access] in
            do {
                let lease = try await access.openBrowseFolder(reference, within: root)
                defer { withExtendedLifetime(lease) {} }
                guard let self, !hasReviewModal, !isQuitting else { return }
                let workspace = NSWorkspace.shared
                guard let finder = workspace.urlForApplication(withBundleIdentifier: "com.apple.finder") else {
                    notice = "Couldn’t find Finder to open “\(reference.name)”."
                    return
                }
                _ = try await workspace.open([lease.url], withApplicationAt: finder, configuration: .init())
            } catch {
                guard let self, !isQuitting else { return }
                notice = "Couldn’t open “\(reference.name)” in Finder. \(error.localizedDescription)"
            }
        }
    }

    func navigateFolderBack() {
        guard let target = browser.backDestination else { return }
        requestFolderNavigation(target, origin: .history, history: .back)
    }

    func navigateFolderForward() {
        guard let target = browser.forwardDestination else { return }
        requestFolderNavigation(target, origin: .history, history: .forward)
    }

    func navigateFolderAncestor(_ url: URL, from window: ReviewWindow) {
        let reference = FolderReference(path: url.standardizedFileURL.path, bookmark: nil)
        let grant = browser.current?.authorization.flatMap {
            reference.url.pathComponents.starts(with: $0.url.pathComponents) ? $0 : nil
        }
        requestFolderNavigation(FolderBrowserLocation(reference: reference, authorization: grant), origin: .external,
                                onFailure: { [weak self] in
            self?.pickFolders("Open the parent folder", prompt: "Open Folder", startingAt: url,
                              allowingNewFolders: false) { [weak self] urls in
                guard let self, let selected = urls.first,
                      selected.standardizedFileURL.path == reference.path,
                      let lease = FolderLease.droppedFolder(selected) else { return }
                addTab(lease, reference: access.remember(lease, asRecent: true))
            }
        })
    }

    func removeSidebarRoot(_ id: UUID) {
        sidebarRoots.remove(id)
    }

    func moveSidebarRoots(_ ids: [UUID], before target: UUID?) {
        sidebarRoots.move(ids, before: target)
    }

    func reconnectSidebarRoot(_ root: SidebarFolderRoot) {
        guard !hasReviewModal, !isQuitting else { return }
        pickFolders("Reconnect “\(root.name)”", prompt: "Reconnect", startingAt: root.url,
                    allowingNewFolders: false) { [weak self] urls in
            guard let self, let selected = urls.first, let lease = FolderLease.droppedFolder(selected),
                  FolderAccess.reconnectSelection(selected, matches: root.reference) else { return }
            if selected.standardizedFileURL.path != root.path {
                reconnectMovedBrowserFolder(root.reference)
                return
            }
            let renewed = access.remember(lease, asRecent: false)
            sidebarRoots.replaceReference(id: root.id, reference: renewed)
            folderReconnectProblems[root.path] = nil
            browseFolderRevision += 1
            if let current = browser.current, current.reference.url.pathComponents.starts(with: root.url.pathComponents) {
                requestFolderNavigation(FolderBrowserLocation(reference: current.reference, authorization: renewed),
                                        origin: browser.preferredSelection ?? .external, forceAuthorization: true)
            }
        }
    }

    func requestSidebarFavoriteAccess(_ reference: FolderReference, from window: ReviewWindow? = nil,
                                      onExpand: (@MainActor () -> Void)? = nil) {
        guard favorites.contains(where: { $0.path == reference.path }), !hasReviewModal, !isQuitting else { return }
        let initial = access.needsInitialAccess(reference)
        // A saved grant for an enclosing folder can already cover the shortcut.
        // Try it only on a deliberate click or key press, never while drawing the sidebar.
        if initial, let lease = try? access.restoredDestination(at: reference.path), lease.url.path == reference.path {
            let saved = access.remember(lease, asRecent: false)
            if saved.bookmark != nil {
                if let onExpand { onExpand() }
                else { openSidebarFavorite(saved, from: window ?? .contactSheet) }
                return
            }
        }
        let title = initial ? "Allow Access to “\(reference.name)”" : "Reconnect “\(reference.name)”"
        let prompt = initial ? "Allow Access" : "Reconnect"
        let intent = onExpand == nil ? "open" : "expand"
        let message = initial
            ? "To \(intent) “\(reference.name)”, click Allow Access without selecting anything. Select a different folder to open only that folder."
            : "Choose the original “\(reference.name)” folder to restore access."
        pickFolders(title, prompt: prompt, startingAt: reference.url,
                    allowingNewFolders: false, message: message) { [weak self] urls in
            guard let selected = urls.first else { return }
            self?.completeSidebarFavoriteAccess(selected, for: reference, from: window, onExpand: onExpand)
        }
    }

    func completeSidebarFavoriteAccess(_ selected: URL, for reference: FolderReference, from window: ReviewWindow? = nil,
                                       onExpand: (@MainActor () -> Void)? = nil) {
        guard !isQuitting, !hasReviewModal, favorites.contains(where: { $0.path == reference.path }) else { return }
        guard let lease = FolderLease.droppedFolder(selected) else {
            notice = "Couldn’t open “\(selected.lastPathComponent)”. Choose an available folder."
            return
        }
        if lease.url.path != reference.path {
            if access.needsInitialAccess(reference) {
                // A first-time choice grants the selected folder only. It cannot expand or replace its parent.
                openReviewFolders([lease], profile: nil, presentGrid: window != .preview)
            } else if FolderAccess.reconnectSelection(selected, matches: reference) {
                reconnectMovedBrowserFolder(reference, favorite: true, sidebarWindow: window)
            } else {
                notice = "Choose the original folder at \(reference.path) to reconnect “\(reference.name)”."
            }
            return
        }
        let renewed = access.remember(lease, asRecent: false)
        folderReconnectProblems[reference.path] = nil
        browseFolderRevision += 1
        if let onExpand {
            guard !access.needsInitialAccess(renewed) else {
                notice = "Couldn’t save access to “\(reference.name)”. Open the folder again to retry."
                return
            }
            onExpand()
            return
        }
        requestFolderNavigation(FolderBrowserLocation(reference: renewed, authorization: renewed),
                                origin: .favorite(rootPath: renewed.path, path: renewed.path),
                                addRoot: renewed, forceAuthorization: true, sidebarWindow: window, resolve: { lease })
    }

    func reconnectCurrentBrowserFolder() {
        guard let current = browser.current ?? browser.lastLocation, !hasReviewModal, !isQuitting else { return }
        let target = current.reference
        pickFolders("Reconnect “\(target.name)”", prompt: "Reconnect", startingAt: target.url,
                    allowingNewFolders: false) { [weak self] urls in
            guard let self, let selected = urls.first, let lease = FolderLease.droppedFolder(selected),
                  FolderAccess.reconnectSelection(selected, matches: target) else { return }
            if selected.standardizedFileURL.path != target.path {
                requestFolderNavigation(current, origin: browser.preferredSelection ?? .external,
                                        forceAuthorization: true)
                return
            }
            let renewed = access.remember(lease, asRecent: true)
            if let root = sidebarRoots.roots.first(where: { $0.path == target.path }) {
                sidebarRoots.replaceReference(id: root.id, reference: renewed)
            }
            requestFolderNavigation(FolderBrowserLocation(reference: renewed),
                                    origin: browser.preferredSelection ?? .external, forceAuthorization: true)
        }
    }

    private func reconnectMovedBrowserFolder(_ reference: FolderReference, favorite: Bool = false,
                                              sidebarWindow: ReviewWindow? = nil) {
        let current = browser.current.flatMap {
            $0.reference.url.pathComponents.starts(with: reference.url.pathComponents) ? $0 : nil
        }
        let location = current.map { FolderBrowserLocation(reference: $0.reference, authorization: reference) }
            ?? FolderBrowserLocation(reference: reference, authorization: reference)
        let origin: FolderBrowserOrigin = current != nil ? browser.preferredSelection ?? .external
            : favorite ? .favorite(rootPath: reference.path, path: reference.path) : .external
        requestFolderNavigation(location, origin: origin, addRoot: favorite ? reference : nil,
                                forceAuthorization: true, sidebarWindow: sidebarWindow)
    }

    func restoreFolderBrowserIfNeeded() {
        guard let location = browser.takeRestorationLocation(reopen: preferences.reopensLastFolderOnLaunch),
              activeTab == nil else { return }
        requestFolderNavigation(location, origin: .restoration, history: .restore)
    }

    /// Local authorization can be cancelled. A server listing must finish on its
    /// connection before reading the latest request from the same browser.
    func beginFolderNavigation(_ destination: FolderOpenRequest.Destination, from window: ReviewWindow?) -> UUID {
        cancelSidebarFolderOpen()
        return browser.beginRequest(destination, from: window)
    }

    /// Authorization succeeds before either the visible location or the history cursor changes.
    func requestFolderNavigation(
        _ location: FolderBrowserLocation, origin: FolderBrowserOrigin,
        history: FolderHistoryMove = .visit, addRoot: FolderReference? = nil,
        forceAuthorization: Bool = false, sidebarWindow: ReviewWindow? = nil,
        available: @escaping @MainActor () -> Bool = { true },
        resolve: (@MainActor () async throws -> FolderLease)? = nil,
        onFailure: (@MainActor () -> Void)? = nil
    ) {
        guard !hasReviewModal, !isQuitting, available() else { return }
        let resumeNavigation: @MainActor () -> Void = { [weak self] in
            self?.requestFolderNavigation(location, origin: origin, history: history, addRoot: addRoot,
                                          forceAuthorization: forceAuthorization, sidebarWindow: sidebarWindow, available: available,
                                          resolve: resolve, onFailure: onFailure)
        }
        if deferSelectionMetadataDeparture(resume: resumeNavigation) { return }
        let request = beginFolderNavigation(.local(location), from: sidebarWindow)
        let existing = tabs.first { $0.lease.url.path == location.reference.path }
        sidebarFolderTask = Task { [weak self, access] in
            defer {
                if let self, browser.isCurrentRequest(request) {
                    browser.endRequest(request)
                    sidebarFolderTask = nil
                }
            }
            do {
                let lease: FolderLease
                var move: BrowserFolderMove?
                if let resolve { lease = try await resolve() }
                else if let grant = location.authorization {
                    let rootLease = try await access.openBrowserFolder(grant)
                    if rootLease.url.path != grant.path { move = BrowserFolderMove(source: grant.url, lease: rootLease) }
                    let target = move?.relocated(location.reference) ?? location.reference
                    if rootLease.url.path == target.path { lease = rootLease }
                    else { lease = try await FolderAccess.openDescendant(target, within: rootLease) }
                } else if let existing, existing.canReviewPhotos, !forceAuthorization,
                          location.reference.bookmark == nil {
                    lease = existing.lease
                    try await Task.detached(priority: .userInitiated) {
                        try FolderAccess.requireReadableDirectory(lease.url)
                    }.value
                } else {
                    lease = try await access.openBrowserFolder(location.reference)
                    if lease.url.path != location.reference.path {
                        move = BrowserFolderMove(source: location.reference.url, lease: lease)
                    }
                }
                if let self, let pending = move { move = try await prepareBrowserFolderMove(pending) }
                guard !Task.isCancelled, let self, browser.isCurrentRequest(request), available(),
                      !hasReviewModal, !isQuitting else { return }
                commitFolderNavigation(lease, location: location, origin: origin, history: history,
                                       addRoot: addRoot, request: request,
                                       reauthorizing: forceAuthorization || existing?.canReviewPhotos == false,
                                       move: move, resumeNavigation: resumeNavigation)
            } catch {
                guard !Task.isCancelled, let self, browser.isCurrentRequest(request), available() else { return }
                folderReconnectProblems[location.reference.path] = error.localizedDescription
                browser.error = error.localizedDescription
                onFailure?()
            }
        }
    }

    private func commitFolderNavigation(
        _ lease: FolderLease, location: FolderBrowserLocation, origin: FolderBrowserOrigin,
        history: FolderHistoryMove, addRoot: FolderReference?, request: UUID, reauthorizing: Bool = false,
        move: BrowserFolderMove? = nil, resumeNavigation: @escaping @MainActor () -> Void
    ) {
        guard browser.isCurrentRequest(request), !hasReviewModal, !isQuitting else { return }
        // Metadata can become dirty while authorization is suspended. A later departure decision
        // must restart the complete navigation transaction, including history and sidebar state.
        if deferSelectionMetadataDeparture(resume: resumeNavigation) { return }
        if let move {
            guard canApplyBrowserFolderMove(move) else {
                browser.error = "Finish pending metadata writes before reconnecting this folder."
                return
            }
            // A cached read can become an edit during the scan. Check the live
            // drafts before dropping any cached values or changing a location.
            let affected = draftStore.draftSnapshot.filter { move.contains($0.value.source.url) }
            let dirty = affected.filter { $0.value.isDirty }
            guard dirty.values.allSatisfy({ move.matches($0) }) else { resumeNavigation(); return }
            for id in affected.keys where dirty[id] == nil { draftStore.removeDraft(for: id) }
            applyBrowserFolderMove(move, drafts: dirty)
        }
        let location = move.map {
            FolderBrowserLocation(reference: $0.relocated(location.reference),
                                  authorization: location.authorization.map($0.relocated))
        } ?? location
        let origin = move?.relocated(origin) ?? origin
        let addRoot = addRoot.map { move?.relocated($0) ?? $0 }
        let renewed = access.remember(lease, asRecent: history == .visit)
        finishMetadataAutosavesLeavingFocus()
        let previewMode = previewWindow?.isVisible == true ? activeTab?.mode : nil
        addTab(lease, reauthorizing: reauthorizing, restoringPosition: true, recordsBrowserVisit: false)
        guard let context = activeTab, context.lease.url.path == lease.url.path,
              browser.isCurrentRequest(request) else { return }
        if let previewMode, previewMode != .grid {
            context.mode = previewMode
            refreshSurvey(in: context)
        }
        if let addRoot { sidebarRoots.add(addRoot.path == renewed.path ? renewed : addRoot) }
        folderReconnectProblems[location.reference.path] = nil
        let resolved = FolderBrowserLocation(reference: renewed, authorization: location.authorization)
        browser.commit(resolved, origin: origin, history: history)
        revealCurrentBrowserFolder()
        trimFolderBrowserContexts()
        finishSidebarOpen(request)
    }

    func finishSidebarOpen(_ request: UUID?) {
        guard let request, browser.isCurrentRequest(request), let role = browser.request?.window,
              let tab = activeTab else { return }
        let coordinator = focusCoordinator(for: role)
        guard let folders = coordinator.folderNavigation, !folders.preserveNewerHighlight(in: self),
              role == .contactSheet else { return }
        folders.awaitingPhotos = tab
        focusOpenedFolderIfReady(tab)
    }

    /// Server listings arrive complete. A local scan can show its first batch
    /// sooner. An empty first scan ends the handoff, even if photos arrive later.
    func focusOpenedFolderIfReady(_ tab: ReviewTab) {
        let coordinator = windowRouter.contactSheetFocus
        guard let folders = coordinator.folderNavigation, folders.awaitingPhotos === tab,
              !tab.visible.isEmpty || !tab.isLoading else { return }
        folders.awaitingPhotos = nil
        guard activeTab === tab, tab.canReviewPhotos, !tab.visible.isEmpty, let window = contactSheetWindow,
              permitsReviewInteraction(in: window), !isQuitting, commandPalette == nil else { return }
        coordinator.returnFromFolders(in: window)
    }

    private func prepareBrowserFolderMove(_ proposed: BrowserFolderMove) async throws -> BrowserFolderMove {
        var move = proposed
        let drafts = draftStore.draftSnapshot.filter {
            $0.value.isDirty && move.contains($0.value.source.url)
        }
        let directories = Set(drafts.values.map {
            move.relocatedURL($0.source.url.deletingLastPathComponent())
        })
        var photos: [String: PhotoCapture] = [:]
        for directory in directories {
            for try await batch in PhotoLibrary.scan(directory) where batch.isComplete {
                try Task.checkCancellation()
                for capture in batch.captures {
                    photos[capture.primary.url.standardizedFileURL.path] = capture
                }
            }
        }
        for (id, draft) in drafts where draftStore.draft(for: id)?.isDirty == true {
            let path = move.relocatedURL(draft.source.url).standardizedFileURL.path
            move.draftFiles[draft.source.url.path] = photos[path]
            guard move.matches(draft) else { throw XMPStoreError.sourceChanged }
        }
        return move
    }

    private func canApplyBrowserFolderMove(_ move: BrowserFolderMove) -> Bool {
        func affected(_ id: String) -> Bool {
            PhotoLibrary.captureID(id, isWithin: move.relocation.source) || PhotoLibrary.captureID(id, isWithin: move.relocation.canonicalSource)
        }
        return pendingMetadataEdit(matching: affected) == nil && !reservedMetadataPhotoIDs.contains(where: affected)
    }

    private func applyBrowserFolderMove(_ move: BrowserFolderMove, drafts: [String: MetadataDraft]) {
        let caseSensitive = PhotoLibrary.caseSensitiveNames(at: move.lease.url)
        let relocated = drafts.compactMapValues { move.draftFiles[$0.source.url.path] }
        for id in relocated.keys { cancelMetadataAutosave(for: id) }
        relocateReviewFolder(move.relocation, into: move.lease, caseSensitive: caseSensitive, scanned: relocated)
        for (id, draft) in drafts {
            guard let photo = relocated[id] else { continue }
            var moved = draft
            moved.capture = photo
            setMetadataDraft(moved, for: photo.id)
            if photo.id != id { setMetadataDraft(nil, for: id) }
        }
        for root in sidebarRoots.roots where root.url.pathComponents.starts(with: move.lease.url.pathComponents) {
            let lease = FolderLease(root.url, parent: move.lease)
            sidebarRoots.replaceReference(id: root.id, reference: folderReference(for: lease))
        }
        folderReconnectProblems = folderReconnectProblems.filter {
            !URL(filePath: $0.key).pathComponents.starts(with: move.relocation.source.pathComponents)
        }
    }

    func revealCurrentBrowserFolder() {
        guard let current = browser.current,
              let root = sidebarRoots.root(containing: current.reference.url) else { return }
        sidebarRoots.reveal(current.reference.url, in: root)
    }

    func suspendFolderBrowserContext(_ tab: ReviewTab) {
        browser.suspend(tab)
        tab.clearPendingFolderRefresh()
        tab.scanTask?.cancel()
        tab.debounce?.cancel()
        tab.debounce = nil
        tab.dateTask?.cancel()
        tab.dateTask = nil
        tab.watcher = nil
        tab.cancelArrangementLoad()
        cancelAllReviewMarks(in: tab)
        cancelCustomSort(in: tab)
        finishMetadataAutosaves(in: tab)
    }

    func resumeFolderBrowserContext(_ tab: ReviewTab) {
        guard browser.resume(tab) else { return }
        watchFolder(in: tab)
        // Events were suspended while away; refresh through the existing revision-aware scanner.
        if tab.scanTask != nil { tab.queueFolderRefresh(.fullScan, immediately: true) }
        else { scan(tab) }
    }

    func trimFolderBrowserContexts() {
        let inactive = tabs.filter { $0.id != activeID }
        let evictions = browser.contextsToEvict(from: inactive) { tab in
            guard !tab.isRenaming, !tab.isProvisionalIngestTab,
                  pendingMetadataEdit(in: tab.id) == nil else { return false }
            return !tab.scannedCaptures.contains { capture in
                metadataSaves.write(for: capture.id) != nil || marksStore.isWriting(capture.id)
                    || draftStore.draft(for: capture.id)?.isDirty == true
            }
        }
        for tab in evictions {
            releaseFolderBrowserContext(tab)
        }
        browser.trimSnapshots(openTabs: tabs)
    }
}
