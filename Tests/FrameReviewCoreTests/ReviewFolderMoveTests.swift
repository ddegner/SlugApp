import Foundation
import Testing
@testable import FrameReviewCore

struct ReviewFolderMoveTests {
    @Test func moveKeepsTheWholeDirectoryAndItsIdentity() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let nested = fixture.source.appending(path: "Nested", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        try Data([4, 5]).write(to: nested.appending(path: "Notes.txt"))
        let plan = try FileOperations.previewReviewFolderMove(fixture.source, into: fixture.output)
        let operations = try FileOperations(journalURL: fixture.root.appending(path: "Transfers.sqlite"))
        try await operations.moveReviewFolder(plan)
        #expect(!FileManager.default.fileExists(atPath: fixture.source.path))
        #expect(FolderScanRootIdentity.identity(at: plan.destination) == plan.sourceIdentity)
        #expect(try Data(contentsOf: plan.destination.appending(path: "Keep.JPG")) == fixture.bytes)
        #expect(try Data(contentsOf: plan.destination.appending(path: "Nested/Notes.txt")) == Data([4, 5]))
    }

    @Test(arguments: ["source", "parent", "destination"])
    func replacedDirectoryCannotReuseThePlan(_ replaced: String) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let plan = try FileOperations.previewReviewFolderMove(fixture.source, into: fixture.output)
        let original = switch replaced {
        case "source": fixture.source
        case "parent": fixture.source.deletingLastPathComponent()
        default: fixture.output
        }
        let parked = fixture.root.appending(path: "Parked", directoryHint: .isDirectory)
        try FileManager.default.moveItem(at: original, to: parked)
        try FileManager.default.createDirectory(at: original, withIntermediateDirectories: false)
        if replaced == "parent" {
            try FileManager.default.createDirectory(at: fixture.source, withIntermediateDirectories: false)
        }
        let operations = try FileOperations(journalURL: fixture.root.appending(path: "Transfers.sqlite"))
        await #expect(throws: (any Error).self) { try await operations.moveReviewFolder(plan) }
        #expect(!FileManager.default.fileExists(atPath: plan.destination.path))
        let kept = replaced == "source" ? parked : replaced == "parent" ? parked.appending(path: "Source") : fixture.source
        #expect(try Data(contentsOf: kept.appending(path: "Keep.JPG")) == fixture.bytes)
    }

    @Test func aCollisionAppearingAfterPreviewIsNeverMergedOrOverwritten() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let plan = try FileOperations.previewReviewFolderMove(fixture.source, into: fixture.output)
        try FileManager.default.createDirectory(at: plan.destination, withIntermediateDirectories: false)
        try Data([99]).write(to: plan.destination.appending(path: "Keep.JPG"))
        let operations = try FileOperations(journalURL: fixture.root.appending(path: "Transfers.sqlite"))
        await #expect(throws: (any Error).self) { try await operations.moveReviewFolder(plan) }
        #expect(try Data(contentsOf: fixture.source.appending(path: "Keep.JPG")) == fixture.bytes)
        #expect(try Data(contentsOf: plan.destination.appending(path: "Keep.JPG")) == Data([99]))
    }

    @Test func duplicateCopiesTheWholeFolderUnderAnUnusedSiblingName() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let files = FileManager.default
        let nested = fixture.source.appending(path: "Nested", directoryHint: .isDirectory)
        try files.createDirectory(at: nested, withIntermediateDirectories: false)
        try Data([4, 5]).write(to: nested.appending(path: "Notes.txt"))
        let identity = try #require(FolderScanRootIdentity.identity(at: fixture.source))
        let operations = try FileOperations(journalURL: fixture.root.appending(path: "Transfers.sqlite"))

        let first = try await operations.duplicateReviewFolder(fixture.source, identity: identity)
        let second = try await operations.duplicateReviewFolder(fixture.source, identity: identity)
        #expect(first.lastPathComponent == "Source copy")
        #expect(second.lastPathComponent == "Source copy 2")
        for folder in [first, second] {
            #expect(folder.deletingLastPathComponent().path == fixture.source.deletingLastPathComponent().resolvingSymlinksInPath().path)
            #expect(try Data(contentsOf: folder.appending(path: "Keep.JPG")) == fixture.bytes)
            #expect(try Data(contentsOf: folder.appending(path: "Nested/Notes.txt")) == Data([4, 5]))
        }
        #expect(FolderScanRootIdentity.identity(at: fixture.source) == identity)
    }

    @Test func selfDescendantSameParentAndSymlinkSourcesAreRejected() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let nested = fixture.source.appending(path: "Nested", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        for output in [fixture.source, nested, fixture.source.deletingLastPathComponent()] {
            #expect(throws: (any Error).self) { try FileOperations.previewReviewFolderMove(fixture.source, into: output) }
        }
        let link = fixture.root.appending(path: "Link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: fixture.source)
        #expect(throws: (any Error).self) { try FileOperations.previewReviewFolderMove(link, into: fixture.output) }
        #expect(try Data(contentsOf: fixture.source.appending(path: "Keep.JPG")) == fixture.bytes)
    }

    @Test(arguments: [false, true])
    func captureOneReferencesAndUnavailableProtectionPreventMoves(unavailable: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let plan = try FileOperations.previewReviewFolderMove(fixture.source, into: fixture.output)
        let protected: Set<URL>? = unavailable ? nil : [fixture.source.appending(path: "Keep.JPG")]
        let operations = try FileOperations(journalURL: fixture.root.appending(path: "Transfers.sqlite"),
                                            captureOneProtectedSources: protected)
        await #expect(throws: (any Error).self) { try await operations.moveReviewFolder(plan) }
        await #expect(throws: (any Error).self) {
            try await operations.trashReviewFolder(fixture.source, identity: plan.sourceIdentity)
        }
        #expect(try Data(contentsOf: fixture.source.appending(path: "Keep.JPG")) == fixture.bytes)
        #expect(!FileManager.default.fileExists(atPath: plan.destination.path))
    }

    @Test func anUnopenedFolderWithAnInterruptedTransferCannotMoveOrRename() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let operations = try FileOperations(journalURL: fixture.root.appending(path: "Transfers.sqlite"))
        _ = try await operations.planCopy(groups: [[fixture.source.appending(path: "Keep.JPG")]], primary: fixture.output)
        let plan = try FileOperations.previewReviewFolderMove(fixture.source, into: fixture.output)
        await #expect(throws: (any Error).self) { try await operations.moveReviewFolder(plan) }
        let identity = try #require(FolderScanRootIdentity.identity(at: fixture.source))
        let renamed = fixture.source.deletingLastPathComponent().appending(path: "Renamed", directoryHint: .isDirectory)
        await #expect(throws: (any Error).self) {
            try await operations.renameReviewFolder(fixture.source, to: renamed, identity: identity)
        }
        await #expect(throws: (any Error).self) {
            try await operations.trashReviewFolder(fixture.source, identity: identity)
        }
        #expect(try Data(contentsOf: fixture.source.appending(path: "Keep.JPG")) == fixture.bytes)
        #expect(!FileManager.default.fileExists(atPath: plan.destination.path))
        #expect(!FileManager.default.fileExists(atPath: renamed.path))
    }

    @Test func folderContainmentHandlesAliasesSimilarPrefixesAndCaseSensitivity() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let mixed = fixture.root.appending(path: "Input/Shoot", directoryHint: .isDirectory)
        let sibling = fixture.root.appending(path: "Input/Shoot 2", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: mixed, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        let alias = fixture.root.appending(path: "InputAlias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.root.appending(path: "Input"))
        let aliasedMixed = alias.appending(path: "Shoot", directoryHint: .isDirectory)

        let idInMixed = PhotoLibrary.captureID(for: mixed.appending(path: "Frame.JPG"), caseSensitive: false)
        let idInSibling = PhotoLibrary.captureID(for: sibling.appending(path: "Frame.JPG"), caseSensitive: false)
        let ambiguousID = "ambiguous-file:" + mixed.appending(path: "Pair.JPEG").path

        #expect(PhotoLibrary.captureID(idInMixed, isWithin: aliasedMixed))
        #expect(PhotoLibrary.captureID(ambiguousID, isWithin: aliasedMixed))
        #expect(!PhotoLibrary.captureID(idInSibling, isWithin: mixed))
        #expect(!PhotoLibrary.captureID(idInMixed, isWithin: sibling))

        let caseSensitiveID = PhotoLibrary.captureID(for: mixed.appending(path: "Frame.JPG"), caseSensitive: true)
        let wrongCaseFolder = fixture.root.appending(path: "Input/shoot", directoryHint: .isDirectory)
        #expect(PhotoLibrary.captureID(caseSensitiveID, isWithin: mixed, caseSensitive: true))
        #expect(!PhotoLibrary.captureID(caseSensitiveID, isWithin: wrongCaseFolder, caseSensitive: true))
    }

    private struct Fixture {
        let root: URL
        let source: URL
        let output: URL
        let bytes = Data([1, 2, 3])

        init() throws {
            root = FileManager.default.temporaryDirectory.appending(path: "FrameReview-FolderMove-\(UUID())", directoryHint: .isDirectory)
            source = root.appending(path: "Input/Source", directoryHint: .isDirectory)
            output = root.appending(path: "Output", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
            try bytes.write(to: source.appending(path: "Keep.JPG"))
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }
}
