import Foundation
import Testing
@testable import FrameReviewApp

@MainActor
struct AutoIngestAccessTests {
    @Test func settingsShowApprovedGrantsAndFrozenIngestOptions() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        func grant(_ path: String) throws -> AutoIngestFolderGrant {
            let folder = try fixture.folder(path)
            return try AutoIngestFolderGrant(lease: FolderLease(folder), bookmark: Data("fixture bookmark".utf8))
        }
        let source = try grant("Card/DCIM")
        let primary = try grant("Primary")
        let backup = try grant("Backup")
        let options = IngestOptions(
            primaryPath: "/old/preset/primary", backupPath: "/old/preset/backup", layout: .preserveHierarchy, separateSources: true,
            jobFolderPattern: " {job}_{sequence} ", jobName: " Assignment ", jobSequence: 2, jobSequenceDigits: 3,
            filenamePattern: " {original}_{sequence} ", sequenceStart: 12, sequenceDigits: 4,
            fileFilter: .rawOnly, lockFilter: .locked, incremental: true,
            metadata: .job, jobTemplate: CaptionTemplate(caption: "Approved caption", headline: "Approved headline"),
            completion: .finished, openInBackground: true, ejectWhenComplete: true
        )
        var rule = AutoIngestRule(cardName: "Card", presetName: "On Assignment", options: options,
                                  source: source, primary: primary, backup: backup, sourceRelativePath: ["DCIM"])
        let details = AutoIngestRuleDetails(rule)

        #expect(details.locations == [
            .init("Source", source.path), .init("Volume UUID", source.volumeUUID),
            .init("Primary", primary.path), .init("Backup", backup.path)
        ])
        let summary = Dictionary(uniqueKeysWithValues: details.options.map { ($0.title, $0.value) })
        #expect(summary["Folder layout"] == IngestFolderLayout.preserveHierarchy.rawValue)
        #expect(summary["Source folders"] == "Use the source folder name")
        #expect(summary["File type"] == "RAW only")
        #expect(summary["Lock status"] == "Locked only")
        #expect(summary["Job name"] == "Assignment")
        #expect(summary["Folder name pattern"] == "{job}_{sequence}")
        #expect(summary["Job sequence"] == "2 (3 digits)")
        #expect(summary["Filenames"] == "{original}_{sequence}")
        #expect(summary["Filename sequence starts at"] == "0012")
        #expect(summary["Repeated ingest"] == "Skip verified copies")
        #expect(summary["Metadata"] == "Caption, Headline")
        #expect(summary["Contact Sheet"] == "Open in the background after ingest completes")
        #expect(summary["Card"] == "Eject after all copies verify")

        rule.options.jobName = " \t"
        rule.options.jobFolderPattern = " \n"
        rule.options.filenamePattern = "  "
        let defaultNames = Dictionary(uniqueKeysWithValues: AutoIngestRuleDetails(rule).options.map { ($0.title, $0.value) })
        #expect(defaultNames["Job name"] == nil)
        #expect(defaultNames["Folder name pattern"] == nil)
        #expect(defaultNames["Filenames"] == "Keep original names")
    }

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
