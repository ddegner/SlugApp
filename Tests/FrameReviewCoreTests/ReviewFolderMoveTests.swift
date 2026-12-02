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
        #expect(try Data(contentsOf: fixture.source.appending(path: "Keep.JPG")) == fixture.bytes)
        #expect(!FileManager.default.fileExists(atPath: plan.destination.path))
    }

    @Test func anUnopenedFolderWithAnInterruptedTransferCannotMove() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let operations = try FileOperations(journalURL: fixture.root.appending(path: "Transfers.sqlite"))
        _ = try await operations.planCopy(groups: [[fixture.source.appending(path: "Keep.JPG")]], primary: fixture.output)
        let plan = try FileOperations.previewReviewFolderMove(fixture.source, into: fixture.output)
        await #expect(throws: (any Error).self) { try await operations.moveReviewFolder(plan) }
        #expect(try Data(contentsOf: fixture.source.appending(path: "Keep.JPG")) == fixture.bytes)
        #expect(!FileManager.default.fileExists(atPath: plan.destination.path))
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
