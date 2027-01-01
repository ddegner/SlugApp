import Foundation
import Testing
@testable import FrameReviewApp

@MainActor
struct FolderBrowserStateTests {
    @Test func backForwardAndNewVisitsHaveBrowserHistorySemantics() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let browser = FolderBrowserState(defaults: fixture.defaults)
        let a = fixture.location("A"), b = fixture.location("B"), c = fixture.location("C"), d = fixture.location("D")
        for location in [a, b, c] { browser.commit(location, origin: .external) }
        #expect(browser.backHistory == [a, b])
        browser.commit(b, origin: .history, history: .back)
        #expect(browser.current == b)
        #expect(browser.forwardDestination == c)
        browser.commit(a, origin: .history, history: .back)
        #expect(browser.backDestination == nil)
        #expect(browser.forwardHistory == [c, b])
        browser.commit(b, origin: .history, history: .forward)
        #expect(browser.backHistory == [a])
        #expect(browser.forwardDestination == c)
        browser.commit(d, origin: .external)
        #expect(browser.current == d)
        #expect(browser.backHistory == [a, b])
        #expect(browser.forwardHistory.isEmpty)
    }

    @Test func reselectingTheCurrentFolderUpdatesItsOriginAndGrantWithoutAnotherVisit() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let browser = FolderBrowserState(defaults: fixture.defaults)
        let a = fixture.location("A"), b = fixture.location("B")
        browser.commit(a, origin: .external)
        browser.commit(b, origin: .external)
        browser.commit(a, origin: .history, history: .back)
        let rootID = UUID()
        let renewed = FolderBrowserLocation(reference: FolderReference(path: a.reference.path + "/", bookmark: Data([2])),
                                             authorization: a.authorization)
        let origin = FolderBrowserOrigin.folders(rootID: rootID, path: a.reference.path)
        browser.commit(renewed, origin: origin)
        #expect(browser.backHistory.isEmpty)
        #expect(browser.forwardHistory == [b])
        #expect(browser.current?.reference.bookmark == Data([2]))
        #expect(browser.preferredSelection == origin)
    }

    @Test func supersededAndFailedRequestsCannotClearTheNewRequestOrChangeHistory() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let browser = FolderBrowserState(defaults: fixture.defaults)
        let a = fixture.location("A"), b = fixture.location("B"), c = fixture.location("C")
        browser.commit(a, origin: .external)
        let old = browser.beginRequest(.local(b))
        let current = browser.beginRequest(.local(c))
        #expect(!browser.isCurrentRequest(old))
        #expect(browser.isCurrentRequest(current))
        browser.endRequest(old)
        #expect(browser.request?.destination == .local(c))
        browser.error = "Folder unavailable"
        browser.endRequest(current)
        #expect(browser.requestID == nil)
        #expect(browser.request == nil)
        #expect(browser.error == "Folder unavailable")
        #expect(browser.current == a)
        #expect(browser.lastLocation == a)
        #expect(browser.backHistory.isEmpty)
        #expect(browser.forwardHistory.isEmpty)
        let retry = browser.beginRequest(.local(b))
        #expect(browser.error == nil)
        browser.cancelRequest()
        #expect(!browser.isCurrentRequest(retry))
        #expect(browser.current == a)
    }

    @Test func historyIsBoundedAndAnInvalidHistoryCommitDoesNotReplaceTheCurrentFolder() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let browser = FolderBrowserState(defaults: fixture.defaults)
        for index in 0..<130 { browser.commit(fixture.location("Folder \(index)"), origin: .external) }
        #expect(browser.backHistory.count == 99)
        #expect(browser.backHistory.first?.reference.name == "Folder 30")
        #expect(browser.current?.reference.name == "Folder 129")
        let current = browser.current
        let history = browser.backHistory
        browser.commit(fixture.location("Unrelated"), origin: .history, history: .back)
        #expect(browser.current == current)
        #expect(browser.backHistory == history)
    }

    @Test func restorationRetainsAuthorizationAndStartsFreshWithoutReaddingRemovedRoots() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let roots = SidebarRootStore(defaults: fixture.defaults)
        let reference = FolderReference(path: fixture.root.appending(path: "A").path, bookmark: Data([1, 2, 3]))
        let root = roots.add(reference)
        let child = FolderBrowserLocation(reference: FolderReference(path: reference.url.appending(path: "Child").path, bookmark: nil),
                                           authorization: reference)
        let browser = FolderBrowserState(defaults: fixture.defaults)
        browser.commit(FolderBrowserLocation(reference: reference), origin: .external)
        browser.commit(child, origin: .folders(rootID: root.id, path: child.reference.path))
        roots.remove(root.id)
        #expect(browser.current == child)
        #expect(browser.backHistory.count == 1)

        let restored = FolderBrowserState(defaults: fixture.defaults)
        #expect(restored.current == nil)
        #expect(restored.backHistory.isEmpty && restored.forwardHistory.isEmpty)
        #expect(restored.lastLocation == child)
        #expect(restored.lastLocation?.authorization?.bookmark == Data([1, 2, 3]))
        let location = try #require(restored.takeRestorationLocation(reopen: true))
        #expect(restored.takeRestorationLocation(reopen: true) == nil)
        restored.commit(location, origin: .restoration, history: .restore)
        #expect(restored.current == child)
        #expect(SidebarRootStore(defaults: fixture.defaults).roots.isEmpty)
        restored.clear()
        #expect(restored.current == nil && restored.lastLocation == nil)
        #expect(FolderBrowserState(defaults: fixture.defaults).lastLocation == nil)
    }

    @Test func cancelledNavigationTakesPrecedenceOverStartupRestoration() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let saved = fixture.location("Saved")
        FolderBrowserState(defaults: fixture.defaults).commit(saved, origin: .external)
        let browser = FolderBrowserState(defaults: fixture.defaults)
        browser.beginRequest(.local(fixture.location("Another")))
        browser.cancelRequest()
        #expect(browser.takeRestorationLocation(reopen: true) == nil)
        #expect(browser.lastLocation == saved)
    }

    @Test func aReleasedSnapshotFollowsForwardHistoryUntilANewVisitReplacesIt() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let browser = FolderBrowserState(defaults: fixture.defaults)
        let first = fixture.location("First")
        let next = FolderBrowserLocation(reference: FolderReference(path: fixture.root.path, bookmark: nil))
        let tab = ReviewTab(lease: FolderLease(fixture.root))
        tab.selection = ["selected"]
        tab.reference = "pinned"
        tab.anchor = "anchor"
        browser.commit(first, origin: .external)
        browser.commit(next, origin: .external)
        browser.release(tab)
        browser.commit(first, origin: .history, history: .back)
        browser.trimSnapshots(openTabs: [])
        #expect(browser.snapshot(for: fixture.root)?.anchor == "anchor")

        let moved = fixture.root.deletingLastPathComponent().appending(path: "Moved")
        browser.relocate(FolderRelocation(from: fixture.root, to: moved)) { "moved-\($0)" }
        let snapshot = try #require(browser.snapshot(for: moved))
        #expect(browser.snapshot(for: fixture.root) == nil)
        #expect(snapshot.session.folderPath == moved.path)
        #expect(snapshot.session.referenceID == "moved-pinned")
        #expect(snapshot.reference == "moved-pinned")
        #expect(snapshot.selection == ["moved-selected"])
        #expect(snapshot.anchor == "moved-anchor")

        browser.commit(fixture.location("New visit"), origin: .external)
        browser.trimSnapshots(openTabs: [])
        #expect(browser.snapshot(for: moved) == nil)
    }

    @Test func relocationUpdatesHistoryAndSelectionAndDropsAnOutgrownAuthorization() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let browser = FolderBrowserState(defaults: fixture.defaults)
        let grant = FolderReference(path: fixture.root.appending(path: "A").path, bookmark: Data([1]))
        let child = FolderBrowserLocation(reference: FolderReference(path: grant.url.appending(path: "Child").path, bookmark: Data([2])),
                                           authorization: grant)
        let siblingPrefix = fixture.location("AB")
        browser.commit(siblingPrefix, origin: .external)
        browser.commit(child, origin: .favorite(rootPath: grant.path, path: child.reference.path))
        let renamed = fixture.root.appending(path: "Renamed", directoryHint: .isDirectory)
        browser.relocate(FolderRelocation(from: grant.url, to: renamed))
        let movedChild = renamed.appending(path: "Child", directoryHint: .isDirectory)
        #expect(browser.current?.reference.path == movedChild.path)
        #expect(browser.current?.authorization?.path == renamed.path)
        #expect(browser.preferredSelection == .favorite(rootPath: renamed.path, path: movedChild.path))
        #expect(browser.backDestination == siblingPrefix)

        let outside = fixture.root.appending(path: "Other/Child", directoryHint: .isDirectory)
        browser.relocate(FolderRelocation(from: movedChild, to: outside))
        #expect(browser.current?.reference.path == outside.path)
        #expect(browser.current?.authorization == nil)
        #expect(browser.current?.reference.bookmark == Data([2]))
        #expect(FolderBrowserState(defaults: fixture.defaults).lastLocation == browser.current)
    }

    @Test func malformedLastLocationIsPreservedInsteadOfOverwritten() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let unreadable = Data("not a location".utf8)
        fixture.defaults.set(unreadable, forKey: FolderBrowserState.lastLocationKey)
        let browser = FolderBrowserState(defaults: fixture.defaults)
        #expect(browser.persistenceProblem != nil)
        #expect(browser.lastLocation == nil)
        browser.commit(fixture.location("A"), origin: .external)
        #expect(browser.current?.reference.name == "A")
        browser.clear()
        #expect(fixture.defaults.data(forKey: FolderBrowserState.lastLocationKey) == unreadable)
    }

    private struct Fixture {
        let root: URL
        let domain: String
        let defaults: UserDefaults

        init() throws {
            let directory = testPrivateDirectory
                .appending(path: "FrameReview-BrowserState-\(UUID())", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            root = directory.standardizedFileURL
            domain = testDefaultsDomain("FrameReview.BrowserState.\(UUID())")
            defaults = try #require(UserDefaults(suiteName: domain))
        }

        func location(_ name: String) -> FolderBrowserLocation {
            FolderBrowserLocation(reference: FolderReference(path: root.appending(path: name).path, bookmark: nil))
        }

        func remove() {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: root)
        }
    }
}
