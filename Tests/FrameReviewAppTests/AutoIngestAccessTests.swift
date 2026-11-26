import Foundation
import Testing
@testable import FrameReviewApp

@MainActor
struct AutoIngestAccessTests {
    @Test func automaticDestinationsRequireTheirOwnBookmarkAndLeaveAccessRecordsIntact() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let folder = try fixture.folder("Authorized")
        let child = try fixture.folder("Authorized/Child")
        let suiteName = "FrameReviewAutoIngestAccess." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let original = try JSONEncoder().encode([
            FolderReference(path: folder.standardizedFileURL.path, bookmark: Data([1, 2, 3])),
            FolderReference(path: child.standardizedFileURL.path, bookmark: nil)
        ])
        defaults.set(original, forKey: "authorizedFolders")
        let access = FolderAccess(defaults: defaults)

        #expect(throws: FolderAccessError.self) {
            _ = try access.autoIngestDestination(at: child.path)
        }
        #expect(throws: (any Error).self) {
            _ = try access.autoIngestDestination(at: folder.path)
        }
        #expect(defaults.data(forKey: "authorizedFolders") == original)
    }

    @Test func encodedGrantRemainsBoundToTheReviewedDirectoryAfterItMoves() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let folder = try fixture.folder("Output")
        let moved = fixture.root.appending(path: "Moved", directoryHint: .isDirectory)
        let original = try AutoIngestFolderGrant(lease: FolderLease(folder), bookmark: Data([1, 2, 3]))
        let restored = try JSONDecoder().decode(AutoIngestFolderGrant.self, from: JSONEncoder().encode(original))
        #expect(restored == original)
        try restored.verify(FolderLease(folder))

        try FileManager.default.moveItem(at: folder, to: moved)
        try restored.verify(FolderLease(moved))
        _ = try fixture.folder("Output")
        #expect(throws: (any Error).self) {
            try restored.verify(FolderLease(folder))
        }
    }

    @Test func ordinaryDirectoryNeverQualifiesAsAMountRoot() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let child = try fixture.folder("DCIM")
        #expect(AutoIngestMount.read(child) == nil)
    }

    private struct Fixture {
        let root: URL

        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("FrameReviewAutoGrant-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }

        func folder(_ relative: String) throws -> URL {
            let url = root.appending(path: relative, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }
}
