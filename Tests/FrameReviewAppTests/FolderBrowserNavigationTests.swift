import CoreGraphics
import Foundation
import FrameReviewCore
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewApp

@MainActor
@Suite(.serialized)
struct FolderBrowserNavigationTests {
    @Test func sidebarBrowsingAndHistoryReuseOneRootAndRestoreFolderReviewState() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let root = try fixture.folder("Shoot", photos: ["Root.JPG"])
        let childFolder = try fixture.folder("Shoot/Selects", photos: ["First.JPG", "Second.JPG"])
        let siblingFolder = try fixture.folder("Shoot/Alternates", photos: ["Alternate.JPG"])
        let workspace = fixture.workspace()
        defer { closeAll(workspace) }
        workspace.addTab(FolderLease(root))
        let parent = try #require(workspace.activeTab)
        await settle(parent, in: workspace)
        let sidebarRoot = try #require(workspace.sidebarRoots.roots.first)
        workspace.openSidebarRoot(sidebarRoot, selectionPath: childFolder.path)
        await navigation(in: workspace)
        let child = try #require(workspace.activeTab)
        let second = try #require(child.visible.first { $0.filename == "Second.JPG" })
        workspace.setFilenameQuery("Second", in: child)
        workspace.select(second.id)
        child.reference = second.id
        child.reverse = true
        child.contactSheetViewportY = 145
        #expect(workspace.browser.preferredSelection == .folders(rootID: sidebarRoot.id, path: childFolder.path))
        #expect(workspace.sidebarRoots.roots.map(\.id) == [sidebarRoot.id])

        workspace.openSidebarRoot(sidebarRoot, selectionPath: siblingFolder.path)
        await navigation(in: workspace)
        #expect(workspace.activeTab?.lease.url.path == siblingFolder.path)
        #expect(child.watcher == nil && child.debounce == nil && child.dateTask == nil)
        #expect(workspace.browser.backHistory.map { $0.reference.path } == [root.path, childFolder.path])
        workspace.navigateFolderBack()
        await navigation(in: workspace)
        #expect(workspace.activeTab === child)
        #expect(child.filenameQuery == "Second" && child.reverse)
        #expect(child.selection == [second.id])
        #expect(child.focused?.id == second.id && child.pinned?.id == second.id)
        #expect(child.contactSheetViewportY == 145)
        #expect(workspace.browser.forwardDestination?.reference.path == siblingFolder.path)
        workspace.navigateFolderForward()
        await navigation(in: workspace)
        #expect(workspace.activeTab?.lease.url.path == siblingFolder.path)
        workspace.navigateFolderBack()
        await navigation(in: workspace)
        workspace.openSidebarRoot(sidebarRoot)
        await navigation(in: workspace)
        #expect(workspace.activeTab === parent)
        #expect(workspace.browser.forwardHistory.isEmpty)
        #expect(workspace.sidebarRoots.roots.map(\.id) == [sidebarRoot.id])
    }

    @Test func favoriteDescendantsAddTheirPinnedRootOnceAndKeepTheirSelectionOrigin() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let current = try fixture.folder("Current", photos: ["Current.JPG"])
        let favoriteFolder = try fixture.folder("Saved")
        let firstFolder = try fixture.folder("Saved/First", photos: ["First.JPG"])
        let secondFolder = try fixture.folder("Saved/Second", photos: ["Second.JPG"])
        let workspace = fixture.workspace()
        defer { closeAll(workspace) }
        workspace.addTab(FolderLease(current))
        await navigation(in: workspace)
        workspace.setFolderFavorite(true, at: favoriteFolder)
        let favorite = try #require(workspace.favorites.first)
        workspace.openSidebarFavorite(fixture.reference(firstFolder), within: favorite)
        await navigation(in: workspace)
        let first = try #require(workspace.activeTab)
        let rootIDs = workspace.sidebarRoots.roots.map(\.id)
        #expect(workspace.sidebarRoots.roots.map(\.path) == [current.path, favoriteFolder.path])
        #expect(workspace.browser.preferredSelection == .favorite(rootPath: favoriteFolder.path, path: firstFolder.path))
        workspace.openSidebarFavorite(fixture.reference(secondFolder), within: favorite)
        await navigation(in: workspace)
        #expect(workspace.activeTab?.lease.url.path == secondFolder.path)
        workspace.openSidebarFavorite(fixture.reference(firstFolder), within: favorite)
        await navigation(in: workspace)
        #expect(workspace.activeTab === first)
        #expect(workspace.sidebarRoots.roots.map(\.id) == rootIDs)
        #expect(workspace.tabs.count == 3)
        let historyCount = workspace.browser.backHistory.count
        workspace.openSidebarFavorite(fixture.reference(firstFolder), within: favorite)
        await navigation(in: workspace)
        #expect(workspace.browser.backHistory.count == historyCount)
        #expect(workspace.sidebarRoots.roots.map(\.id) == rootIDs)
        workspace.setFolderFavorite(false, at: favoriteFolder)
        #expect(workspace.activeTab === first)
        #expect(workspace.sidebarRoots.roots.map(\.id) == rootIDs)
    }

    @Test func supersededAuthorizationAndFailureLeaveOnlyTheSuccessfulVisitInHistory() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let initialFolder = try fixture.folder("Initial", photos: ["Initial.JPG"])
        let slowFolder = try fixture.folder("Slow", photos: ["Slow.JPG"])
        let latestFolder = try fixture.folder("Latest", photos: ["Latest.JPG"])
        let workspace = fixture.workspace()
        defer { closeAll(workspace) }
        workspace.addTab(FolderLease(initialFolder))
        await navigation(in: workspace)
        var releaseSlow: CheckedContinuation<Void, Never>?
        defer { releaseSlow?.resume() }
        workspace.requestFolderNavigation(fixture.location(slowFolder), origin: .external,
                                          addRoot: fixture.reference(slowFolder), forceAuthorization: true,
                                          resolve: {
            await withCheckedContinuation { releaseSlow = $0 }
            return FolderLease(slowFolder)
        })
        let old = try #require(workspace.sidebarFolderTask)
        try await wait { releaseSlow != nil }
        workspace.requestFolderNavigation(fixture.location(latestFolder), origin: .external,
                                          addRoot: fixture.reference(latestFolder), forceAuthorization: true,
                                          resolve: { FolderLease(latestFolder) })
        await navigation(in: workspace)
        releaseSlow?.resume()
        releaseSlow = nil
        await old.value
        #expect(workspace.activeTab?.lease.url.path == latestFolder.path)
        #expect(workspace.browser.current?.reference.path == latestFolder.path)
        #expect(workspace.browser.backHistory.map { $0.reference.path } == [initialFolder.path])
        #expect(workspace.sidebarRoots.roots.map(\.path) == [initialFolder.path, latestFolder.path])
        let current = workspace.browser.current
        let history = workspace.browser.backHistory
        workspace.requestFolderNavigation(fixture.location(slowFolder), origin: .external,
                                          addRoot: fixture.reference(slowFolder), forceAuthorization: true,
                                          resolve: { throw FolderAccessError.reconnect("Slow") })
        await navigation(in: workspace)
        #expect(workspace.browser.current == current)
        #expect(workspace.browser.backHistory == history)
        #expect(workspace.browser.error != nil)
        #expect(workspace.sidebarRoots.roots.map(\.path) == [initialFolder.path, latestFolder.path])
    }

    @Test func launchKeepsTheLastFolderClosedByDefaultAndAvailableInTheSidebar() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let photos = try fixture.folder("Shoot", photos: ["First.JPG"])
        let original = fixture.workspace()
        defer { closeAll(original) }
        original.addTab(FolderLease(photos))
        await navigation(in: original)
        let root = try #require(original.sidebarRoots.roots.first)
        original.preferences.autoAdvance = false
        original.savePreferences()

        let reopened = fixture.workspace()
        defer { closeAll(reopened) }
        #expect(!reopened.preferences.autoAdvance)
        #expect(!reopened.preferences.reopensLastFolderOnLaunch)
        reopened.restoreFolderBrowserIfNeeded()
        #expect(reopened.sidebarFolderTask == nil && reopened.browser.current == nil)
        #expect(reopened.tabs.isEmpty && reopened.browser.error == nil)
        #expect(reopened.sidebarRoots.roots == [root])
        #expect(reopened.browser.lastLocation == nil)
        #expect(FolderBrowserState(defaults: fixture.defaults).lastLocation?.reference.path == photos.path)

        // Changing the preference only affects the next launch.
        reopened.preferences.reopensLastFolderOnLaunch = true
        reopened.restoreFolderBrowserIfNeeded()
        #expect(reopened.sidebarFolderTask == nil && reopened.activeTab == nil)
        reopened.openSidebarRoot(root)
        await navigation(in: reopened)
        #expect(reopened.activeTab?.captures.map(\.filename) == ["First.JPG"])
        #expect(reopened.browser.backHistory.isEmpty)
    }

    @Test func removedRootCanRestoreItsCurrentDescendantWithoutBeingRecreated() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let rootFolder = try fixture.folder("Shoot", photos: ["Root.JPG"])
        let childFolder = try fixture.folder("Shoot/Selects", photos: ["Select.JPG"])
        let workspace = fixture.workspace()
        defer { closeAll(workspace) }
        workspace.addTab(FolderLease(rootFolder))
        await navigation(in: workspace)
        let root = try #require(workspace.sidebarRoots.roots.first)
        workspace.openSidebarRoot(root, selectionPath: childFolder.path)
        await navigation(in: workspace)
        let current = try #require(workspace.activeTab)
        workspace.removeSidebarRoot(root.id)
        #expect(workspace.activeTab === current)
        #expect(workspace.browser.current?.reference.path == childFolder.path)
        #expect(workspace.browser.current?.authorization?.path == rootFolder.path)
        #expect(workspace.sidebarRoots.roots.isEmpty)
        if let writes = workspace.flushPendingSaves() { _ = await writes.value }

        let restored = fixture.workspace()
        defer { closeAll(restored) }
        #expect(restored.activeTab == nil)
        #expect(restored.sidebarRoots.roots.isEmpty)
        restored.preferences.reopensLastFolderOnLaunch = true
        restored.restoreFolderBrowserIfNeeded()
        await navigation(in: restored)
        #expect(restored.activeTab?.lease.url.path == childFolder.path)
        #expect(restored.activeTab?.captures.map(\.filename) == ["Select.JPG"])
        #expect(restored.browser.backHistory.isEmpty && restored.browser.forwardHistory.isEmpty)
        #expect(restored.sidebarRoots.roots.isEmpty)
    }

    @Test func closeClearsTheBrowserAndHistoryWhileKeepingSidebarLocations() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let firstFolder = try fixture.folder("First", photos: ["First.JPG"])
        let secondFolder = try fixture.folder("Second", photos: ["Second.JPG"])
        let workspace = fixture.workspace()
        defer { closeAll(workspace) }
        workspace.addTab(FolderLease(firstFolder))
        await navigation(in: workspace)
        workspace.addTab(FolderLease(secondFolder))
        await navigation(in: workspace)
        let roots = workspace.sidebarRoots.roots
        workspace.close(try #require(workspace.activeTab))
        #expect(workspace.activeTab == nil)
        #expect(workspace.browser.current == nil && workspace.browser.lastLocation == nil)
        #expect(workspace.browser.backHistory.isEmpty && workspace.browser.forwardHistory.isEmpty)
        #expect(workspace.sidebarRoots.roots == roots)
        #expect(SidebarRootStore(defaults: fixture.defaults).roots == roots)
    }

    @Test(arguments: [false, true])
    func lastFolderRestorationPreservesItsSelectionPolicyPinFiltersSortingAndViewport(selectedScope: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let photos = try fixture.folder("Shoot", photos: ["First.JPG", "Second A.JPG", "Second B.JPG"])
        let original = fixture.workspace()
        defer { closeAll(original) }
        original.addTab(FolderLease(photos))
        await navigation(in: original)
        let source = try #require(original.activeTab)
        let second = try #require(source.captures.first { $0.filename == "Second A.JPG" })
        let third = try #require(source.captures.first { $0.filename == "Second B.JPG" })
        source.sort = .filename
        source.reverse = true
        original.setFilenameQuery("Second", in: source)
        source.selection = [second.id, third.id]
        if selectedScope {
            source.scope = .selected
            original.changeFilters()
        }
        source.focus = second.id
        source.reference = third.id
        source.contactSheetViewportY = 245
        original.preferences.reopensLastFolderOnLaunch = true
        original.savePreferences()
        if let writes = original.flushReviewSessions() { await writes.value }
        if let writes = original.flushPendingSaves() { _ = await writes.value }
        let sessions = try JSONDecoder().decode([SavedReviewSession].self,
            from: Data(contentsOf: fixture.root.appending(path: "Support/ReviewSessions.json")))
        let saved = try #require(sessions.first { $0.folderPath == photos.path })
        #expect(saved.selectedIDs == (selectedScope ? Set([second.id, third.id]) : nil))
        #expect(saved.referenceID == third.id && saved.viewportY == 245)

        let restored = fixture.workspace()
        defer { closeAll(restored) }
        restored.restoreFolderBrowserIfNeeded()
        await navigation(in: restored)
        let current = try #require(restored.activeTab)
        #expect(current !== source)
        #expect(current.lease.url.path == photos.path)
        #expect(current.selection == (selectedScope ? Set([second.id, third.id]) : []))
        #expect(current.scope == (selectedScope ? .selected : .all))
        #expect(current.focused?.id == second.id && current.pinned?.id == third.id)
        #expect(current.filenameQuery == "Second")
        #expect(current.sort == .filename && current.reverse)
        #expect(current.contactSheetViewportY == 245)
        #expect(restored.browser.backHistory.isEmpty && restored.browser.forwardHistory.isEmpty)
    }

    @Test func cleanContextEvictionSuspendsResourcesAndRestoresTheLightweightVisitSnapshot() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let firstFolder = try fixture.folder("First", photos: ["One.JPG", "Two.JPG"])
        let workspace = fixture.workspace()
        defer { closeAll(workspace) }
        workspace.addTab(FolderLease(firstFolder))
        await navigation(in: workspace)
        let first = try #require(workspace.activeTab)
        let two = try #require(first.visible.first { $0.filename == "Two.JPG" })
        workspace.setFilenameQuery("Two", in: first)
        workspace.select(two.id)
        first.reference = two.id
        first.anchor = two.id
        first.reverse = true
        first.contactSheetViewportY = 178
        let secondFolder = try fixture.folder("Second", photos: ["Frame.JPG"])
        workspace.addTab(FolderLease(secondFolder))
        await navigation(in: workspace)
        let second = try #require(workspace.activeTab)
        for index in 0..<19 {
            if index == 14 {
                // This old context should survive the next eviction because it was just used.
                workspace.activate(second)
                await navigation(in: workspace)
            }
            let folder = try fixture.folder("Visit \(index)", photos: ["Frame.JPG"])
            workspace.addTab(FolderLease(folder))
            await navigation(in: workspace)
        }
        #expect(workspace.tabs.count == 17)
        #expect(workspace.tabs.contains { $0 === second })
        #expect(workspace.browser.isSuspended(second))
        #expect(!workspace.tabs.contains { $0 === first })
        #expect(!workspace.browser.isSuspended(first))
        #expect(first.watcher == nil && first.scanTask == nil && first.debounce == nil && first.dateTask == nil)
        #expect(workspace.browser.snapshot(for: firstFolder) != nil)
        let rootCount = workspace.sidebarRoots.roots.count
        workspace.requestFolderNavigation(fixture.location(firstFolder), origin: .history)
        await navigation(in: workspace)
        let restored = try #require(workspace.activeTab)
        #expect(restored !== first)
        #expect(restored.lease.url.path == firstFolder.path)
        #expect(restored.filenameQuery == "Two" && restored.reverse)
        #expect(restored.visible.map(\.filename) == ["Two.JPG"])
        #expect(restored.selection == [two.id])
        #expect(restored.focused?.id == two.id && restored.pinned?.id == two.id)
        #expect(restored.anchor == two.id && restored.contactSheetViewportY == 178)
        #expect(workspace.sidebarRoots.roots.count == rootCount)
        #expect(workspace.tabs.count <= 17)
    }

    @Test func pendingEditorialPasteMustBeResolvedBeforeSwitchingFolderContexts() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let firstFolder = try fixture.folder("First", photos: ["Source.JPG", "Target.JPG"])
        let workspace = fixture.workspace()
        defer { closeAll(workspace) }
        workspace.addTab(FolderLease(firstFolder))
        await navigation(in: workspace)
        let first = try #require(workspace.activeTab)
        let source = try #require(first.captures.first { $0.filename == "Source.JPG" })
        let target = try #require(first.captures.first { $0.filename == "Target.JPG" })
        let snapshot = try await workspace.metadata.readEditorialMetadataSnapshot(for: source)
        let version = try await workspace.metadata.read(target.sidecar).version
        first.focus = target.id
        first.selection = []
        workspace.editorialPastes[target.id] = SingleEditorialPaste(
            tabID: first.id, capture: target, expectedSidecarVersion: version,
            clipboard: EditorialClipboard(sourceName: source.filename, snapshot: snapshot), fields: [.metadata(.caption)]
        )
        let folder = try fixture.folder("Next", photos: ["Frame.JPG"])
        workspace.addTab(FolderLease(folder))
        let cancel = try #require(workspace.selectionMetadataState.departure)
        #expect(cancel.applyTitle == "Apply to 1 Photo")
        workspace.resolveSelectionMetadataDeparture(cancel, decision: .cancel)
        #expect(workspace.activeTab === first && first.focus == target.id)
        #expect(workspace.editorialPastes[target.id] != nil)
        workspace.addTab(FolderLease(folder))
        let discard = try #require(workspace.selectionMetadataState.departure)
        workspace.resolveSelectionMetadataDeparture(discard, decision: .discard)
        await navigation(in: workspace)
        #expect(workspace.activeTab?.lease.url.path == folder.path)
        #expect(workspace.editorialPastes[target.id] == nil)
        #expect(try await workspace.metadata.read(target.sidecar).version == version)
        #expect(first.watcher == nil)
    }

    @Test(arguments: [false, true])
    func batchEditsDuringAuthorizationRestartTheCompleteNavigationAfterDeparture(discard: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let firstFolder = try fixture.folder("First", photos: ["One.JPG", "Two.JPG"])
        let destination = try fixture.folder("Favorite", photos: ["Favorite.JPG"])
        let workspace = fixture.workspace()
        defer { closeAll(workspace) }
        workspace.addTab(FolderLease(firstFolder))
        await navigation(in: workspace)
        let first = try #require(workspace.activeTab)
        first.selection = Set(first.captures.map(\.id))
        workspace.refreshSelectionMetadata()
        await workspace.selectionMetadataLoadTask?.value
        let session = try #require(workspace.selectionMetadataSession)
        try #require(session.canEdit && !session.isDirty)
        workspace.setFolderFavorite(true, at: destination)
        let current = workspace.browser.current
        let roots = workspace.sidebarRoots.roots
        let origin = FolderBrowserOrigin.favorite(rootPath: destination.path, path: destination.path)
        var releaseAuthorization: CheckedContinuation<Void, Never>?
        var resolutions = 0
        defer { releaseAuthorization?.resume() }
        workspace.requestFolderNavigation(fixture.location(destination), origin: origin,
                                          addRoot: fixture.reference(destination), forceAuthorization: true,
                                          available: { workspace.favorites.contains { $0.path == destination.path } },
                                          resolve: {
            resolutions += 1
            if resolutions == 1 { await withCheckedContinuation { releaseAuthorization = $0 } }
            return FolderLease(destination)
        })
        let pending = try #require(workspace.sidebarFolderTask)
        try await wait { releaseAuthorization != nil }
        workspace.editSelectionMetadata(.metadata(.headline), value: .text("Edited during authorization"), in: session.scope)
        try #require(session.isDirty)
        releaseAuthorization?.resume()
        releaseAuthorization = nil
        await pending.value

        let departure = try #require(workspace.selectionMetadataState.departure)
        #expect(workspace.activeTab === first)
        #expect(workspace.browser.current == current)
        #expect(workspace.browser.backHistory.isEmpty)
        #expect(workspace.sidebarRoots.roots == roots)
        #expect(workspace.browser.requestID == nil)
        workspace.resolveSelectionMetadataDeparture(departure, decision: discard ? .discard : .cancel)
        await navigation(in: workspace)
        if discard {
            #expect(resolutions == 2)
            #expect(workspace.activeTab?.lease.url.path == destination.path)
            #expect(workspace.browser.current?.reference.path == destination.path)
            #expect(workspace.browser.preferredSelection == origin)
            #expect(workspace.browser.backHistory.map { $0.reference.path } == [firstFolder.path])
            #expect(workspace.sidebarRoots.roots.map(\.path) == [firstFolder.path, destination.path])
            #expect(!session.isDirty)
        } else {
            #expect(resolutions == 1)
            #expect(workspace.activeTab === first)
            #expect(workspace.browser.current == current)
            #expect(workspace.browser.backHistory.isEmpty)
            #expect(workspace.sidebarRoots.roots == roots)
            #expect(session.isDirty)
        }
        #expect(workspace.selectionMetadataState.departure == nil)
        #expect(first.captures.allSatisfy { !FileManager.default.fileExists(atPath: $0.sidecar.path) })
    }

    @Test(arguments: [false, true])
    func batchDraftDepartureDoesNotCommitNavigationUntilTheDecision(discard: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let firstFolder = try fixture.folder("First", photos: ["One.JPG", "Two.JPG"])
        let destination = try fixture.folder("Destination", photos: ["Destination.JPG"])
        let workspace = fixture.workspace()
        defer { closeAll(workspace) }
        workspace.addTab(FolderLease(firstFolder))
        await navigation(in: workspace)
        let first = try #require(workspace.activeTab)
        first.selection = Set(first.captures.map(\.id))
        workspace.refreshSelectionMetadata()
        await workspace.selectionMetadataLoadTask?.value
        let session = try #require(workspace.selectionMetadataSession)
        try #require(session.canEdit)
        workspace.editSelectionMetadata(.metadata(.headline), value: .text("Unsaved selection headline"), in: session.scope)
        try #require(session.isDirty)
        let current = workspace.browser.current
        let roots = workspace.sidebarRoots.roots
        workspace.requestFolderNavigation(fixture.location(destination), origin: .external,
                                          addRoot: fixture.reference(destination), resolve: { FolderLease(destination) })
        let departure = try #require(workspace.selectionMetadataState.departure)
        #expect(workspace.activeTab === first)
        #expect(workspace.browser.current == current)
        #expect(workspace.browser.backHistory.isEmpty)
        #expect(workspace.sidebarRoots.roots == roots)
        workspace.resolveSelectionMetadataDeparture(departure, decision: discard ? .discard : .cancel)
        await navigation(in: workspace)
        #expect(workspace.selectionMetadataState.departure == nil)
        if discard {
            #expect(workspace.activeTab?.lease.url.path == destination.path)
            #expect(workspace.browser.backHistory.map { $0.reference.path } == [firstFolder.path])
            #expect(!session.isDirty)
        } else {
            #expect(workspace.activeTab === first)
            #expect(workspace.browser.current == current)
            #expect(workspace.sidebarRoots.roots == roots)
            #expect(session.isDirty)
        }
        #expect(first.captures.allSatisfy { !FileManager.default.fileExists(atPath: $0.sidecar.path) })
    }

    private func navigation(in workspace: Workspace) async {
        await workspace.sidebarFolderTask?.value
        if let tab = workspace.activeTab { await settle(tab, in: workspace) }
    }

    private func settle(_ tab: ReviewTab, in workspace: Workspace) async {
        while let scan = tab.scanTask { await scan.value }
        await tab.allRatingsTask?.value
        await tab.dateTask?.value
        await workspace.focusedMetadataTask?.value
    }

    private func wait(until predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !predicate() {
            guard ContinuousClock.now < deadline else { throw CocoaError(.coderReadCorrupt) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func closeAll(_ workspace: Workspace) {
        workspace.cancelSidebarFolderOpen()
        workspace.discardSelectionMetadata()
        for paste in Array(workspace.editorialPastes.values) { workspace.discardEditorialPaste(for: paste.capture) }
        for tab in workspace.tabs { workspace.close(tab) }
    }

    private struct Fixture {
        let root: URL
        let defaults: UserDefaults
        let domain: String

        init() throws {
            let directory = testPrivateDirectory
                .appending(path: "FrameReview-BrowserNavigation-\(UUID())", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            root = directory.standardizedFileURL
            domain = testDefaultsDomain("FrameReview.BrowserNavigation.\(UUID())")
            defaults = try #require(UserDefaults(suiteName: domain))
        }

        func folder(_ path: String, photos: [String] = []) throws -> URL {
            let folder = root.appending(path: path, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let normalized = folder.standardizedFileURL
            for name in photos {
                let context = try #require(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
                context.setFillColor(CGColor(red: 0.3, green: 0.5, blue: 0.7, alpha: 1))
                context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
                let destination = try #require(CGImageDestinationCreateWithURL(normalized.appending(path: name) as CFURL,
                                                                                UTType.jpeg.identifier as CFString, 1, nil))
                CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
                try #require(CGImageDestinationFinalize(destination))
            }
            return normalized
        }

        func reference(_ url: URL) -> FolderReference { FolderReference(path: url.path, bookmark: nil) }
        func location(_ url: URL) -> FolderBrowserLocation { FolderBrowserLocation(reference: reference(url)) }

        @MainActor func workspace() -> Workspace {
            let workspace = testWorkspace(supportDirectory: root.appending(path: "Support"), defaults: defaults,
                                          folderAccess: FolderAccess(defaults: defaults))
            workspace.preferences.metadataWriteMode = .sidecar
            return workspace
        }

        func remove() {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: root)
        }
    }
}
