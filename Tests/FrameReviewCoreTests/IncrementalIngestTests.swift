import Foundation
import Synchronization
@testable import FrameReviewCore
import Testing

struct IncrementalIngestTests {
    @Test func proofRequiresReceiptsForEveryCompanionAndIntendedDestination() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let raw = try fixture.write("Frame.ARW", contents: "camera data")
        let voice = try fixture.write("Frame.WAV", contents: "voice note")
        let service = try FileOperations(journalURL: fixture.journal)
        let imageOnly = try await service.previewCopy(groups: [[raw]], primary: fixture.primary)
        let complete = try await service.previewCopy(groups: [[raw, voice]], primary: fixture.primary)
        let secondOutput = try await service.previewCopy(groups: [[raw, voice]], primary: fixture.secondary)
        try await service.persist(imageOnly)
        _ = try await service.run(jobID: imageOnly.id)

        let firstIndex = IngestVerificationIndex(jobs: try await service.jobs())
        #expect(try firstIndex.prove(imageOnly.items) != nil)
        #expect(try firstIndex.prove(complete.items) == nil)

        try await service.persist(secondOutput)
        _ = try await service.run(jobID: secondOutput.id)
        let secondIndex = IngestVerificationIndex(jobs: try await service.jobs())
        #expect(try secondIndex.prove(secondOutput.items) != nil)
        #expect(try secondIndex.prove(complete.items + secondOutput.items) == nil)
        #expect(try secondIndex.prove(imageOnly.items + secondOutput.items) != nil)
    }

    @Test func oldReceiptDoesNotSkipNewBytesEvenWithTheSameNamesAndDates() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let historical = try fixture.write("Frame.ARW", contents: "one")
        let newCardFolder = fixture.source.appendingPathComponent("Other Card", isDirectory: true)
        try FileManager.default.createDirectory(at: newCardFolder, withIntermediateDirectories: true)
        let fresh = newCardFolder.appendingPathComponent(historical.lastPathComponent)
        try Data("two".utf8).write(to: fresh)
        let time = Date(timeIntervalSince1970: 1_700_000_000)
        for input in [historical, fresh] {
            try FileManager.default.setAttributes([.modificationDate: time], ofItemAtPath: input.path)
        }
        let service = try FileOperations(journalURL: fixture.journal)
        let committed = try await service.previewCopy(groups: [[historical]], primary: fixture.primary)
        let candidate = try await service.previewCopy(groups: [[fresh]], primary: fixture.primary)
        try await service.persist(committed)
        #expect(try await service.run(jobID: committed.id).isComplete)
        let index = IngestVerificationIndex(jobs: try await service.jobs())
        #expect(try index.prove(committed.items) != nil)
        #expect(try index.prove(candidate.items) == nil)
    }

    @Test func outputHashMismatchAndLateEditBothInvalidateASkip() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let raw = try fixture.write("Frame.ARW", contents: "one")
        var contents = Data(repeating: 0x01, count: 8 * 1024 * 1024 + 17)
        try contents.write(to: raw)
        let service = try FileOperations(journalURL: fixture.journal)
        let candidate = try await service.planCopy(groups: [[raw]], primary: fixture.primary)
        let committed = try await service.run(jobID: candidate.id)
        let item = try #require(committed.items.first)
        let index = IngestVerificationIndex(jobs: [committed])
        let existingProof = try index.prove(candidate.items)
        let proof = try #require(existingProof)
        try proof.revalidate()

        let attributes = try FileManager.default.attributesOfItem(atPath: item.destination.path)
        let modifiedAt = try #require(attributes[.modificationDate] as? Date)
        contents[contents.count - 1] = 0x02
        try contents.write(to: item.destination)
        try FileManager.default.setAttributes([.modificationDate: modifiedAt], ofItemAtPath: item.destination.path)

        #expect(throws: FileOperationError.self) { try proof.revalidate() }
        #expect(try index.prove(candidate.items) == nil)
    }

    @Test func aTemplateChangeInvalidatesTheGeneratedSidecarReceipt() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let raw = try fixture.write("Frame.ARW", contents: "one")
        let sidecar = raw.deletingPathExtension().appendingPathExtension("xmp")
        let service = try FileOperations(journalURL: fixture.journal)
        func plan(_ caption: String) async throws -> FileJob {
            let metadata = PhotoCopyMetadata(image: raw, sidecar: sidecar, patch: XMPPatch(caption: .set(caption)))
            let copy = try await service.previewPhotoCopy(
                groups: [PhotoCopyGroup(files: [raw], metadata: metadata)], destination: fixture.primary, conflicts: .fail
            )
            return try await service.materializePhotoCopy(copy)
        }
        let delivery = try await plan("Original template")
        let changed = try await plan("Different template")
        try await service.persist(delivery)
        let committed = try await service.run(jobID: delivery.id)
        #expect(committed.isComplete)
        let index = IngestVerificationIndex(jobs: try await service.jobs())
        #expect(try index.prove(delivery.items) != nil)
        #expect(try index.prove(changed.items) == nil)
    }

    @Test func expandedPreviewSkipsOnlyVerifiedGroupsAndRechecksThemBeforeMakingFolders() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let copied = try fixture.write("First.ARW", contents: "old")
        let incoming = try fixture.write("Second.ARW", contents: "new")
        let sidecar = copied.deletingPathExtension().appendingPathExtension("xmp")
        let existing = IngestGroup(files: [copied], relativeDirectory: ["Existing"], expectedNoSidecar: sidecar)
        let additional = IngestGroup(files: [incoming], relativeDirectory: ["New"])
        let service = try FileOperations(journalURL: fixture.journal)
        let first = try await service.previewIngest(groups: [existing], primary: fixture.primary)
        let firstJob = try await service.confirmIngest(first)
        #expect(try await service.run(jobID: firstJob.id).isComplete)
        let allSkipped = try await service.previewIngest(groups: [existing], primary: fixture.primary, incremental: true)
        #expect(allSkipped.skippedCaptureCount == 1)
        #expect(allSkipped.items.isEmpty)
        #expect(try await service.jobs().count == 1)

        let checkingUpdates = Mutex([(checked: Int, total: Int)]())
        let mixed = try await service.previewIngest(groups: [additional, existing], primary: fixture.primary, incremental: true) { checked, total in
            checkingUpdates.withLock { $0.append((checked, total)) }
        }
        let counts = checkingUpdates.withLock { $0 }
        #expect(counts.first?.checked == 0)
        #expect(counts.last?.checked == 2)
        #expect(counts.allSatisfy { $0.total == 2 })
        #expect(mixed.skippedCaptureCount == 1)
        #expect(mixed.items.map(\.destination.lastPathComponent) == ["Second.ARW"])
        let newFolder = fixture.primary.appendingPathComponent("New", isDirectory: true)
        #expect(!FileManager.default.fileExists(atPath: newFolder.path))
        try Data("<xmp/>".utf8).write(to: sidecar)
        await #expect(throws: FileOperationError.self) {
            _ = try await service.confirmIngest(mixed)
        }
        #expect(!FileManager.default.fileExists(atPath: newFolder.path))
        #expect(try await service.jobs().count == 1)
    }

    @Test func incrementalPreviewReportsAnOccupiedPathBeforeCheckingLaterCaptures() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let source = try fixture.write("Frame.ARW", contents: "input")
        let existing = fixture.primary.appendingPathComponent(source.lastPathComponent)
        try Data("unverified output".utf8).write(to: existing)
        let missing = fixture.source.appendingPathComponent("Missing.ARW")
        let service = try FileOperations(journalURL: fixture.journal)

        let error = await #expect(throws: FileOperationError.self) {
            _ = try await service.previewIngest(groups: [IngestGroup(files: [source]), IngestGroup(files: [missing])],
                                                primary: fixture.primary, incremental: true)
        }
        guard case let .duplicateDestination(url)? = error else {
            Issue.record("Expected the existing destination to be reported first")
            return
        }
        #expect(url == existing)
        #expect(try await service.jobs().isEmpty)
    }

    private struct Fixture {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("FrameReviewIncremental-" + UUID().uuidString, isDirectory: true)
        var source: URL { root.appendingPathComponent("Source", isDirectory: true) }
        var primary: URL { root.appendingPathComponent("Primary", isDirectory: true) }
        var secondary: URL { root.appendingPathComponent("Secondary", isDirectory: true) }
        var journal: URL { root.appendingPathComponent("Journal/operations.sqlite3") }

        init() throws {
            for folder in [source, primary, secondary] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
        }

        func write(_ name: String, contents: String) throws -> URL {
            let file = source.appendingPathComponent(name)
            try Data(contents.utf8).write(to: file)
            return file
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }
}
