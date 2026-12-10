import AppKit
import Foundation
import FrameReviewCore

private struct BrowserFolderMove {
    let source: URL
    let lease: FolderLease
    let canonicalSource: URL
    var draftFiles: [String: PhotoFile] = [:]

    init(source: URL, lease: FolderLease) {
        self.source = source
        self.lease = lease
        canonicalSource = (IngestDirectorySnapshot(source.deletingLastPathComponent())?.url ?? source.deletingLastPathComponent())
            .appending(path: source.lastPathComponent)
    }

    func contains(_ url: URL) -> Bool {
        url.pathComponents.starts(with: source.pathComponents)
            || url.pathComponents.starts(with: canonicalSource.pathComponents)
    }

    func relocatedURL(_ url: URL) -> URL {
        let requested = url.pathComponents
        let old = requested.starts(with: canonicalSource.pathComponents)
            ? canonicalSource.pathComponents : source.pathComponents
        let components = requested
        guard components.starts(with: old) else { return url }
        return components.dropFirst(old.count).reduce(lease.url) { $0.appending(path: $1) }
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

/// A lightweight visit snapshot can outlive an inactive folder's scanning context.
struct FolderReviewSnapshot {
    var session: SavedReviewSession
    var selection: Set<String>
    var reference: String?
    var anchor: String?
    var viewport: CGFloat?
    var mode: ReviewMode
    var comparisonIsVertical: Bool

    @MainActor init(_ tab: ReviewTab) {
        session = tab.reviewSession
        selection = tab.selection
        reference = tab.reference
        anchor = tab.anchor
        viewport = tab.contactSheetViewportY
        mode = tab.mode
        comparisonIsVertical = tab.comparisonIsVertical
    }

    @MainActor func restore(in tab: ReviewTab) {
        tab.selection = selection
        tab.reference = reference
        tab.anchor = anchor
        tab.contactSheetViewportY = viewport
        tab.mode = mode
        tab.comparisonIsVertical = comparisonIsVertical
    }
}

extension Workspace {
    func folderReference(for lease: FolderLease) -> FolderReference {
        let known = recents.first { $0.path == lease.url.path }
            ?? favorites.first { $0.path == lease.url.path }
            ?? sidebarRoots.root(containing: lease.url)?.reference
        return FolderReference(path: lease.url.path, bookmark: (try? lease.bookmarkData())
                               ?? (known?.path == lease.url.path ? known?.bookmark : nil))
    }

    func browserLocation(for lease: FolderLease, authorization: FolderReference? = nil) -> FolderBrowserLocation {
        let root = authorization ?? sidebarRoots.root(containing: lease.url)?.reference
            ?? browser.current?.authorization.flatMap { grant in
                lease.url.pathComponents.starts(with: grant.url.pathComponents) ? grant : nil
            }
        return FolderBrowserLocation(reference: folderReference(for: lease), authorization: root)
    }

    func recordExternalFolderVisit(_ lease: FolderLease, addsRoot: Bool = true) {
        browserRestorationStarted = true
        if addsRoot { _ = sidebarRoots.add(folderReference(for: lease)) }
        let location = browserLocation(for: lease)
        browser.commit(location, origin: .external)
        revealCurrentBrowserFolder()
        trimFolderBrowserContexts()
    }

    func openSidebarRoot(_ root: SidebarFolderRoot, selectionPath: String? = nil) {
        guard sidebarRoots.root(id: root.id) != nil else { return }
        let target = FolderReference(path: selectionPath ?? root.path, bookmark: selectionPath == nil ? root.reference.bookmark : nil)
        guard target.url.standardizedFileURL.pathComponents.starts(with: root.url.standardizedFileURL.pathComponents) else { return }
        requestFolderNavigation(
            FolderBrowserLocation(reference: target, authorization: root.reference),
            origin: .folders(rootID: root.id, path: target.url.standardizedFileURL.path),
            available: { [weak self] in self?.sidebarRoots.root(id: root.id)?.path == root.path }
        )
    }

    func openSidebarFavorite(_ reference: FolderReference, within root: FolderReference? = nil) {
        let root = root ?? reference
        guard favorites.contains(where: { $0.path == root.path }),
              reference.url.standardizedFileURL.pathComponents.starts(with: root.url.standardizedFileURL.pathComponents) else { return }
        requestFolderNavigation(
            FolderBrowserLocation(reference: reference, authorization: root),
            origin: .favorite(rootPath: root.path, path: reference.url.standardizedFileURL.path),
            addRoot: root,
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
                access.remember(lease, asRecent: true)
                addTab(lease)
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
            access.remember(lease, asRecent: false)
            sidebarRoots.replaceReference(id: root.id, reference: folderReference(for: lease))
            folderReconnectProblems[root.path] = nil
            browseFolderRevision += 1
            if let current = browser.current, current.reference.url.pathComponents.starts(with: root.url.pathComponents) {
                requestFolderNavigation(FolderBrowserLocation(reference: current.reference, authorization: folderReference(for: lease)),
                                        origin: browser.preferredSelection ?? .external, forceAuthorization: true)
            }
        }
    }

    func reconnectSidebarFavorite(_ reference: FolderReference) {
        guard favorites.contains(where: { $0.path == reference.path }), !hasReviewModal, !isQuitting else { return }
        pickFolders("Reconnect “\(reference.name)”", prompt: "Reconnect", startingAt: reference.url,
                    allowingNewFolders: false) { [weak self] urls in
            guard let self, favorites.contains(where: { $0.path == reference.path }),
                  let selected = urls.first, let lease = FolderLease.droppedFolder(selected),
                  FolderAccess.reconnectSelection(selected, matches: reference) else { return }
            if selected.standardizedFileURL.path != reference.path {
                reconnectMovedBrowserFolder(reference, favorite: true)
                return
            }
            access.remember(lease, asRecent: true)
            syncReferences()
            let renewed = favorites.first { $0.path == reference.path } ?? folderReference(for: lease)
            browseFolderRevision += 1
            requestFolderNavigation(FolderBrowserLocation(reference: renewed, authorization: renewed),
                                    origin: .favorite(rootPath: renewed.path, path: renewed.path),
                                    addRoot: renewed, forceAuthorization: true)
        }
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
            access.remember(lease, asRecent: true)
            if let root = sidebarRoots.roots.first(where: { $0.path == target.path }) {
                sidebarRoots.replaceReference(id: root.id, reference: folderReference(for: lease))
            }
            requestFolderNavigation(FolderBrowserLocation(reference: folderReference(for: lease)),
                                    origin: browser.preferredSelection ?? .external, forceAuthorization: true)
        }
    }

    private func reconnectMovedBrowserFolder(_ reference: FolderReference, favorite: Bool = false) {
        let current = browser.current.flatMap {
            $0.reference.url.pathComponents.starts(with: reference.url.pathComponents) ? $0 : nil
        }
        let location = current.map { FolderBrowserLocation(reference: $0.reference, authorization: reference) }
            ?? FolderBrowserLocation(reference: reference, authorization: reference)
        let origin: FolderBrowserOrigin = current != nil ? browser.preferredSelection ?? .external
            : favorite ? .favorite(rootPath: reference.path, path: reference.path) : .external
        requestFolderNavigation(location, origin: origin, addRoot: favorite ? reference : nil, forceAuthorization: true)
    }

    func restoreFolderBrowserIfNeeded() {
        guard !browserRestorationStarted else { return }
        browserRestorationStarted = true
        guard activeTab == nil, browser.requestID == nil, let location = browser.lastLocation else { return }
        requestFolderNavigation(location, origin: .restoration, history: .restore)
    }

    /// Authorization succeeds before either the visible location or the history cursor changes.
    func requestFolderNavigation(
        _ location: FolderBrowserLocation, origin: FolderBrowserOrigin,
        history: FolderHistoryMove = .visit, addRoot: FolderReference? = nil,
        forceAuthorization: Bool = false,
        available: @escaping @MainActor () -> Bool = { true },
        resolve: (@MainActor () async throws -> FolderLease)? = nil,
        onFailure: (@MainActor () -> Void)? = nil
    ) {
        guard !hasReviewModal, !isQuitting, available() else { return }
        let resumeNavigation: @MainActor () -> Void = { [weak self] in
            self?.requestFolderNavigation(location, origin: origin, history: history, addRoot: addRoot,
                                          forceAuthorization: forceAuthorization, available: available,
                                          resolve: resolve, onFailure: onFailure)
        }
        if deferSelectionMetadataDeparture(resume: resumeNavigation) { return }
        browserRestorationStarted = true
        cancelSidebarFolderOpen()
        let request = browser.beginRequest(location)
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
                                       move: move,
                                       resumeNavigation: resumeNavigation)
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
        move: BrowserFolderMove? = nil,
        resumeNavigation: @escaping @MainActor () -> Void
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
            // New drafts can appear during the asynchronous scan. Resolve those files before
            // remapping any location, rather than publishing a partially relocated workspace.
            if draftStore.draftSnapshot.values.contains(where: { draft in
                move.contains(draft.source.url)
                    && move.draftFiles[draft.source.url.path]?.revision != draft.source.revision
            }) { resumeNavigation(); return }
            applyBrowserFolderMove(move)
        }
        let location = move.map {
            FolderBrowserLocation(reference: $0.relocated(location.reference),
                                  authorization: location.authorization.map($0.relocated))
        } ?? location
        let origin = move?.relocated(origin) ?? origin
        let addRoot = addRoot.map { move?.relocated($0) ?? $0 }
        access.remember(lease, asRecent: history == .visit)
        finishMetadataAutosavesLeavingFocus()
        let previewMode = previewWindow?.isVisible == true ? activeTab?.mode : nil
        addTab(lease, reauthorizing: reauthorizing, restoringPosition: true, recordsBrowserVisit: false)
        guard let context = activeTab, context.lease.url.path == lease.url.path,
              browser.isCurrentRequest(request) else { return }
        if let previewMode, previewMode != .grid { context.mode = previewMode }
        if let addRoot { _ = sidebarRoots.add(addRoot) }
        folderReconnectProblems[location.reference.path] = nil
        let resolved = FolderBrowserLocation(reference: folderReference(for: lease), authorization: location.authorization)
        browser.commit(resolved, origin: origin, history: history)
        revealCurrentBrowserFolder()
        trimFolderBrowserContexts()
        syncReferences()
    }

    private func prepareBrowserFolderMove(_ proposed: BrowserFolderMove) async throws -> BrowserFolderMove {
        var move = proposed
        let drafts = draftStore.draftSnapshot.values.filter {
            move.contains($0.source.url)
        }
        let directories = Set(drafts.map {
            move.relocatedURL($0.source.url.deletingLastPathComponent())
        })
        var files: [String: PhotoFile] = [:]
        for directory in directories {
            for try await batch in PhotoLibrary.scan(directory) {
                try Task.checkCancellation()
                for capture in batch.captures {
                    for file in capture.files { files[file.url.standardizedFileURL.path] = file }
                }
            }
        }
        for draft in drafts {
            let path = move.relocatedURL(draft.source.url).standardizedFileURL.path
            guard let file = files[path], file.kind == draft.source.kind,
                  file.revision == draft.source.revision else { throw XMPStoreError.sourceChanged }
            move.draftFiles[draft.source.url.path] = file
        }
        return move
    }

    private func canApplyBrowserFolderMove(_ move: BrowserFolderMove) -> Bool {
        let affected = tabs.filter { move.contains($0.lease.url) }
        guard metadataEmbeddingProgress.map({ job in affected.contains { $0.id == job.tabID } }) != true,
              !editorialPastes.values.contains(where: { move.contains($0.capture.primary.url) }) else { return false }
        return !affected.contains { tab in
            tab.captures.contains { focusedMetadataWrites[$0.id] != nil || marksStore.entry(for: $0.id).isPending }
        }
    }

    private func applyBrowserFolderMove(_ move: BrowserFolderMove) {
        let drafts = draftStore.draftSnapshot
        let caseSensitive = PhotoLibrary.caseSensitiveNames(at: move.lease.url)
        for (id, draft) in drafts where move.draftFiles[draft.source.url.path] != nil {
            cancelMetadataAutosave(for: id)
        }
        relocateReviewFolder(from: move.source, into: move.lease,
                             canonicalSource: move.canonicalSource, caseSensitive: caseSensitive)
        for (id, draft) in drafts {
            guard let file = move.draftFiles[draft.source.url.path] else { continue }
            let relocatedID = PhotoLibrary.captureID(for: file.url, caseSensitive: caseSensitive)
            let recovered = draftStore.recoveredIDs.contains(id)
            setMetadataDraft(MetadataDraft(source: file, snapshot: draft.snapshot, baseline: draft.baseline,
                                           value: draft.value, invalidKeywordInput: draft.invalidKeywordInput), for: relocatedID)
            if relocatedID != id { setMetadataDraft(nil, for: id) }
            if recovered { draftStore.recoveredIDs.insert(relocatedID) }
        }
        for root in sidebarRoots.roots where root.url.pathComponents.starts(with: move.lease.url.pathComponents) {
            let lease = FolderLease(root.url, parent: move.lease)
            sidebarRoots.replaceReference(id: root.id, reference: folderReference(for: lease))
        }
        folderReconnectProblems = folderReconnectProblems.filter {
            !URL(filePath: $0.key).pathComponents.starts(with: move.source.pathComponents)
        }
    }

    func revealCurrentBrowserFolder() {
        guard let current = browser.current,
              let root = sidebarRoots.root(containing: current.reference.url) else { return }
        sidebarRoots.reveal(current.reference.url, in: root)
    }

    func touchFolderBrowserContext(_ tab: ReviewTab) {
        folderBrowserUsageCounter &+= 1
        folderBrowserUsage[tab.id] = folderBrowserUsageCounter
    }

    func suspendFolderBrowserContext(_ tab: ReviewTab) {
        if !tab.isProvisionalIngestTab {
            folderBrowserSnapshots[tab.lease.url.path] = FolderReviewSnapshot(tab)
        }
        folderBrowserSuspended.insert(tab.id)
        tab.pendingFolderRefresh = nil
        tab.scanTask?.cancel()
        tab.debounce?.cancel()
        tab.debounce = nil
        tab.dateTask?.cancel()
        tab.dateTask = nil
        tab.watcher = nil
        tab.arrangementTask?.cancel()
        tab.arrangementTask = nil
        tab.arrangementLoading = false
        tab.requestedArrangementGeneration = nil
        cancelAllReviewMarks(in: tab)
        cancelCustomSort(in: tab)
        finishMetadataAutosaves(in: tab)
    }

    func resumeFolderBrowserContext(_ tab: ReviewTab) {
        touchFolderBrowserContext(tab)
        guard folderBrowserSuspended.remove(tab.id) != nil else { return }
        watchFolder(in: tab)
        // Events were suspended while away; refresh through the existing revision-aware scanner.
        if tab.scanTask != nil { tab.pendingFolderRefresh = .fullScan }
        else { scan(tab) }
    }

    func trimFolderBrowserContexts() {
        let clean = tabs.filter { tab in
            guard activeID != tab.id, !tab.isRenaming, !tab.isProvisionalIngestTab,
                  !hasUncommittedSelectionMetadata(in: tab.id),
                  metadataRecoveryTasks[tab.id] == nil,
                  metadataEmbeddingProgress?.tabID != tab.id,
                  !editorialPastes.values.contains(where: { $0.tabID == tab.id }) else { return false }
            return !tab.captures.contains { capture in
                focusedMetadataWrites[capture.id] != nil || marksStore.entry(for: capture.id).isPending
                    || draftStore.session(for: capture.id).draft?.isDirty == true
            }
        }.sorted { folderBrowserUsage[$0.id, default: 0] < folderBrowserUsage[$1.id, default: 0] }
        for tab in clean.prefix(max(0, clean.count - 16)) {
            folderBrowserSnapshots[tab.lease.url.path] = FolderReviewSnapshot(tab)
            releaseFolderBrowserContext(tab)
        }
        let retained = Set(([browser.current].compactMap { $0 } + browser.backHistory + browser.forwardHistory).map { $0.reference.path })
            .union(tabs.map { $0.lease.url.path })
        folderBrowserSnapshots = folderBrowserSnapshots.filter { retained.contains($0.key) }
    }

    func relocateFolderBrowserSnapshots(from source: URL, to destination: URL, remapID: (String) -> String) {
        var relocated: [String: FolderReviewSnapshot] = [:]
        for (path, value) in folderBrowserSnapshots {
            var snapshot = value
            snapshot.selection = Set(snapshot.selection.map(remapID))
            snapshot.reference = snapshot.reference.map(remapID)
            snapshot.anchor = snapshot.anchor.map(remapID)
            let old = source.standardizedFileURL.pathComponents
            let components = URL(filePath: path).standardizedFileURL.pathComponents
            let next = components.starts(with: old)
                ? components.dropFirst(old.count).reduce(destination.standardizedFileURL) { $0.appending(path: $1) }.path : path
            let session = snapshot.session
            let position = session.position.map { ReviewPosition(captureID: remapID($0.captureID), index: $0.index) }
            snapshot.session = SavedReviewSession(folderPath: next, scope: session.scope, sort: session.sort,
                                                 reverse: session.reverse, enabledRatings: session.enabledRatings,
                                                 enabledColors: session.enabledColors, query: session.query,
                                                 position: position, selectedIDs: session.selectedIDs.map { Set($0.map(remapID)) },
                                                 customSortSlot: session.customSortSlot, findSelectsMatches: session.findSelectsMatches,
                                                 referenceID: session.referenceID.map(remapID), viewportY: session.viewportY)
            relocated[next] = snapshot
        }
        folderBrowserSnapshots = relocated
    }
}
