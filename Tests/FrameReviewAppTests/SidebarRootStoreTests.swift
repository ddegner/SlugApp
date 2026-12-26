import Foundation
import Testing
@testable import FrameReviewApp

@MainActor
struct SidebarRootStoreTests {
    @Test func addedRootsCoverDescendantsWithoutMultiplyingAndPreferTheDeepestExistingRoot() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let shoot = try fixture.folder("Shoot")
        let selects = try fixture.folder("Shoot/Selects")
        let delivery = try fixture.folder("Shoot/Selects/Delivery")
        let similarName = try fixture.folder("Shoots")
        let sibling = try fixture.folder("Shoot/Selects Other")
        let store = SidebarRootStore(defaults: fixture.defaults)

        let narrow = store.add(fixture.reference(selects))
        let wide = store.add(fixture.reference(shoot))
        #expect(store.roots.map(\.id) == [narrow.id, wide.id])
        #expect(store.add(fixture.reference(delivery)).id == narrow.id)
        #expect(store.root(containing: delivery)?.id == narrow.id)
        #expect(store.add(fixture.reference(sibling)).id == wide.id)
        let separate = store.add(fixture.reference(similarName))
        #expect(separate.id != wide.id)
        #expect(store.roots.count == 3)
    }

    @Test func exactRootRenewalAndReorderingPersistWithoutChangingIdentityOrLegacyFavorites() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let firstFolder = try fixture.folder("First")
        let secondFolder = try fixture.folder("Second")
        let legacy = Data("existing favorites stay intact".utf8)
        fixture.defaults.set(legacy, forKey: "favoriteFolders")
        fixture.defaults.set(legacy, forKey: "browseFolders")
        let store = SidebarRootStore(defaults: fixture.defaults)
        let first = store.add(fixture.reference(firstFolder))
        let second = store.add(fixture.reference(secondFolder))
        let renewed = store.add(FolderReference(path: firstFolder.path + "/", bookmark: Data([1, 2, 3])))
        #expect(renewed.id == first.id)
        #expect(renewed.reference.bookmark == Data([1, 2, 3]))
        store.move([second.id], before: first.id)

        let restored = SidebarRootStore(defaults: fixture.defaults)
        #expect(restored.roots.map(\.id) == [second.id, first.id])
        #expect(restored.roots.last?.reference.bookmark == Data([1, 2, 3]))
        #expect(fixture.defaults.data(forKey: "favoriteFolders") == legacy)
        #expect(fixture.defaults.data(forKey: "browseFolders") == legacy)
        #expect(restored.persistenceProblem == nil)
    }

    @Test func revealPersistsAncestorsButCollapsingOrRemovingARootPreservesFavoriteDisclosure() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let shoot = try fixture.folder("Shoot")
        let selects = try fixture.folder("Shoot/Selects")
        let delivery = try fixture.folder("Shoot/Selects/Delivery")
        let store = SidebarRootStore(defaults: fixture.defaults)
        let root = store.add(fixture.reference(shoot))
        let favoriteKey = "favorite:\(shoot.path)"
        store.setExpanded(true, path: shoot.path, in: favoriteKey)
        store.reveal(delivery, in: root)
        #expect(store.expandedPaths(in: root.disclosureKey) == [shoot.path, selects.path])
        #expect(!store.expandedPaths(in: root.disclosureKey).contains(delivery.path))

        store.setExpanded(false, path: shoot.path, in: root.disclosureKey)
        let restored = SidebarRootStore(defaults: fixture.defaults)
        #expect(restored.expandedPaths(in: root.disclosureKey) == [selects.path])
        #expect(restored.expandedPaths(in: favoriteKey) == [shoot.path])
        restored.remove(root.id)
        #expect(restored.roots.isEmpty)
        #expect(restored.expandedPaths(in: root.disclosureKey).isEmpty)
        #expect(restored.expandedPaths(in: favoriteKey) == [shoot.path])
    }

    @Test func relocationPreservesRootIDsAndDisclosureWithoutMatchingSimilarPrefixes() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let original = try fixture.folder("A")
        let nested = try fixture.folder("A/C/Deep")
        let similar = try fixture.folder("AB")
        let destination = fixture.root.appending(path: "Renamed", directoryHint: .isDirectory)
        let store = SidebarRootStore(defaults: fixture.defaults)
        let originalRoot = store.add(fixture.reference(original, bookmark: Data([1])))
        let similarRoot = store.add(fixture.reference(similar))
        store.reveal(nested, in: originalRoot)
        store.setExpanded(true, path: original.path, in: "favorite:\(original.path)")
        try FileManager.default.moveItem(at: original, to: destination)
        store.relocate(FolderRelocation(from: original, to: destination))

        let updated = try #require(store.root(id: originalRoot.id))
        #expect(updated.path == destination.path)
        #expect(updated.reference.bookmark == Data([1]))
        #expect(store.root(id: similarRoot.id)?.path == similar.path)
        #expect(store.expandedPaths(in: updated.disclosureKey) == [destination.path, destination.appending(path: "C").path])
        #expect(store.expandedPaths(in: "favorite:\(original.path)").isEmpty)
        #expect(store.expandedPaths(in: "favorite:\(destination.path)") == [destination.path])
        #expect(SidebarRootStore(defaults: fixture.defaults).roots.map(\.id) == [originalRoot.id, similarRoot.id])
    }

    @Test func malformedStorageIsPreservedWhileInMemoryBrowsingRemainsAvailable() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let folder = try fixture.folder("Root")
        let unreadable = Data("{unfinished preferences".utf8)
        fixture.defaults.set(unreadable, forKey: SidebarRootStore.persistenceKey)
        let store = SidebarRootStore(defaults: fixture.defaults)
        #expect(store.persistenceProblem != nil)
        let root = store.add(fixture.reference(folder))
        store.setExpanded(true, path: folder.path, in: root.disclosureKey)
        #expect(store.root(id: root.id)?.path == folder.path)
        store.remove(root.id)
        #expect(fixture.defaults.data(forKey: SidebarRootStore.persistenceKey) == unreadable)
    }

    @Test func duplicatedStoredRootsCannotCreateDuplicateIDsOrPaths() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let first = try fixture.folder("First")
        let second = try fixture.folder("Second")
        let id = UUID()
        let roots = [
            SidebarFolderRoot(id: id, reference: fixture.reference(first)),
            SidebarFolderRoot(id: id, reference: fixture.reference(second)),
            SidebarFolderRoot(reference: fixture.reference(first))
        ]
        let rootJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(roots))
        let data = try JSONSerialization.data(withJSONObject: ["roots": rootJSON, "disclosure": [:]])
        fixture.defaults.set(data, forKey: SidebarRootStore.persistenceKey)
        let store = SidebarRootStore(defaults: fixture.defaults)
        #expect(store.roots.map(\.id) == [id])
        #expect(store.roots.map(\.path) == [first.path])
    }

    private struct Fixture {
        let root: URL
        let defaults: UserDefaults
        let domain: String

        init() throws {
            let directory = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
                .appending(path: "FrameReview-SidebarRoots-\(UUID())", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            root = directory.standardizedFileURL
            domain = "FrameReview.SidebarRoots.\(UUID())"
            defaults = try #require(UserDefaults(suiteName: domain))
        }

        func folder(_ path: String) throws -> URL {
            let directory = root.appending(path: path, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return directory.standardizedFileURL
        }

        func reference(_ url: URL, bookmark: Data? = nil) -> FolderReference {
            FolderReference(path: url.path, bookmark: bookmark)
        }

        func remove() {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: root)
        }
    }
}
