import Foundation
import Testing
@testable import FrameReviewApp

@MainActor
struct FolderAccessTests {
    @Test func newWorkspaceStartsWithRemovableUnopenedFavorites() throws {
        let suite = testDefaultsDomain("FrameReview.StarterFavorites.\(UUID())")
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let workspace = testWorkspace(defaults: defaults)
        #expect(workspace.favorites.map(\.name) == ["Desktop", "Documents"])
        #expect(workspace.favorites.allSatisfy { $0.bookmark == nil })
        #expect(workspace.recents.isEmpty)
        #expect(defaults.object(forKey: "authorizedFolders") == nil)
        for favorite in workspace.favorites { workspace.access.setFavorite(false, at: favorite.url) }
        #expect(testWorkspace(defaults: defaults).favorites.isEmpty)
    }

    @Test func existingFolderListsDoNotReceiveStarterFavorites() throws {
        for key in ["reviewFolders", "favoriteFolders", "authorizedFolders", "browseFolders"] {
            let suite = testDefaultsDomain("FrameReview.ExistingFavorites.\(UUID())")
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(try JSONEncoder().encode([FolderReference]()), forKey: key)
            #expect(testWorkspace(defaults: defaults).favorites.isEmpty)
        }
    }

    @Test func legacyBrowseLocationsMigrateOnceWithoutLosingBookmarksOrTruncatingFavorites() throws {
        let suite = testDefaultsDomain("FrameReview.FolderMigration.\(UUID())")
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let existing = (0..<42).map { reference("Favorite\($0)", bookmark: 1) }
        let pathOnly = FolderReference(path: "/Shared", bookmark: nil)
        let browse = [reference("Shared", bookmark: 2), reference("Offline", bookmark: 3),
                      FolderReference(path: "/Offline/../Offline", bookmark: Data([4]))]
        let legacyData = try JSONEncoder().encode(browse)
        defaults.set(try JSONEncoder().encode(existing + [pathOnly]), forKey: "favoriteFolders")
        defaults.set(legacyData, forKey: "browseFolders")

        let access = FolderAccess(defaults: defaults)
        #expect(access.favorites == existing + [browse[0], browse[1]])
        #expect(defaults.data(forKey: "browseFolders") == legacyData)
        access.setFavorite(true, at: URL(filePath: "/New"))
        #expect(access.favorites.count == 45)
        access.setFavorite(false, at: URL(filePath: "/Offline"))
        let afterRemoval = access.favorites
        #expect(FolderAccess(defaults: defaults).favorites == afterRemoval)
        #expect(!afterRemoval.contains { $0.path == "/Offline" })
        #expect(defaults.data(forKey: "browseFolders") == legacyData)
    }

    @Test func migrationRetainsUnreadablePreferencesAndRetriesAfterRecovery() throws {
        let suite = testDefaultsDomain("FrameReview.FolderMigrationRecovery.\(UUID())")
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let damaged = Data([0, 1, 2])
        let browse = [reference("Offline", bookmark: 3)]
        defaults.set(damaged, forKey: "favoriteFolders")
        defaults.set(try JSONEncoder().encode(browse), forKey: "browseFolders")
        _ = FolderAccess(defaults: defaults)
        #expect(defaults.data(forKey: "favoriteFolders") == damaged)
        #expect(!defaults.bool(forKey: "reviewBrowseFoldersMigratedToFavorites"))
        defaults.set(try JSONEncoder().encode([FolderReference]()), forKey: "favoriteFolders")
        #expect(FolderAccess(defaults: defaults).favorites == browse)
    }

    @Test func rememberingAPathOnlyLeaseKeepsItsExistingBookmarks() throws {
        let suite = testDefaultsDomain("FrameReview.FolderAccessTests.\(UUID())")
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let folder = URL(filePath: suite).appending(path: "Missing", directoryHint: .isDirectory)
        let grants = FolderReference(path: folder.path, bookmark: Data([1]))
        let recent = FolderReference(path: folder.path, bookmark: Data([2]))
        let favorite = FolderReference(path: folder.path, bookmark: Data([3]))
        let encoder = JSONEncoder()
        defaults.set(try encoder.encode([grants]), forKey: "authorizedFolders")
        defaults.set(try encoder.encode([recent]), forKey: "reviewFolders")
        defaults.set(try encoder.encode([favorite]), forKey: "favoriteFolders")
        let lease = FolderLease(folder)
        #expect(throws: (any Error).self) { try lease.bookmarkData() }

        FolderAccess(defaults: defaults).remember(lease, asRecent: true)

        let reopened = FolderAccess(defaults: defaults)
        let saved = try JSONDecoder().decode([FolderReference].self, from: #require(defaults.data(forKey: "authorizedFolders")))
        #expect(saved == [grants])
        #expect(reopened.recent == [recent])
        #expect(reopened.favorites == [favorite])

        defaults.removeObject(forKey: "reviewFolders")
        reopened.remember(lease, asRecent: true)
        #expect(reopened.recent == [grants])
    }

    @Test func failedBookmarkRenewalKeepsAllSavedGrantsByteIdentical() throws {
        let suite = testDefaultsDomain("FrameReview.FolderAccessTests.\(UUID())")
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let stale = reference("Original", bookmark: 1)
        let another = reference("Another", bookmark: 2)
        let before = try JSONEncoder().encode([another, stale])
        let keys = ["authorizedFolders", "reviewFolders", "favoriteFolders"]
        for key in keys { defaults.set(before, forKey: key) }
        let access = FolderAccess(defaults: defaults)

        access.refreshSavedBookmark(stale, at: "/Moved", bookmark: nil)

        for key in keys { #expect(defaults.data(forKey: key) == before) }
    }

    @Test func bookmarkRenewalMatchesSavedPathAndKeepsTheOriginalPositionAfterAMove() throws {
        let suite = testDefaultsDomain("FrameReview.FolderAccessTests.\(UUID())")
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let opened = reference("Original", bookmark: 1)
        let otherSavedCopy = reference("Original", bookmark: 2)
        let oldDestination = reference("Moved", bookmark: 3)
        let first = reference("First", bookmark: 4)
        let last = reference("Last", bookmark: 5)
        let renewed = reference("Moved", bookmark: 6)
        let encoder = JSONEncoder()
        defaults.set(try encoder.encode([first, otherSavedCopy, oldDestination, last]), forKey: "authorizedFolders")
        defaults.set(try encoder.encode([first, otherSavedCopy, oldDestination, last]), forKey: "reviewFolders")
        defaults.set(try encoder.encode([oldDestination, first, otherSavedCopy, last]), forKey: "favoriteFolders")
        let access = FolderAccess(defaults: defaults)

        access.refreshSavedBookmark(opened, at: renewed.path, bookmark: renewed.bookmark)

        let grants = try JSONDecoder().decode(
            [FolderReference].self, from: #require(defaults.data(forKey: "authorizedFolders"))
        )
        #expect(grants == [renewed, first, otherSavedCopy, last])
        #expect(access.recent == [first, renewed, last])
        #expect(access.favorites == [first, renewed, last])
    }

    private func reference(_ name: String, bookmark: UInt8) -> FolderReference {
        FolderReference(path: "/\(name)", bookmark: Data([bookmark]))
    }
}
