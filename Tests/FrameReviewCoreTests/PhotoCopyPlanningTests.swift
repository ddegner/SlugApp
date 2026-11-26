import Foundation
import Testing
import FrameReviewCore

struct PhotoCopyPlanningTests {
    @Test func previewFreezesFilteredFilesAndCreatesItsSubfolderOnlyAtCommit() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let jpeg = try fixture.write("DSC0001.JPEG", to: fixture.source, contents: "jpeg")
        let raw = try fixture.write("DSC0001.ARW", to: fixture.source, contents: "raw")
        let sidecar = try fixture.write("DSC0001.XMP", to: fixture.source, contents: "metadata")
        let voice = try fixture.write("DSC0001.WAV", to: fixture.source, contents: "voice")
        let second = try fixture.write("DSC0012.JPG", to: fixture.source, contents: "second capture")
        let service = try FileOperations(journalURL: fixture.journal)

        let preview = try await service.previewPhotoCopy(
            groups: [PhotoCopyGroup(files: [jpeg, sidecar, voice], outputStem: "Story_Paris_0042"),
                     PhotoCopyGroup(files: [second])],
            destination: fixture.output, subfolder: "Selects", conflicts: .fail
        )
        #expect(!FileManager.default.fileExists(atPath: preview.destination.path))
        #expect(try await service.jobs().isEmpty)
        #expect(preview.items.map(\.destination.lastPathComponent) == [
            "Story_Paris_0042.JPEG", "Story_Paris_0042.XMP", "Story_Paris_0042.WAV", "DSC0012.JPG"
        ])

        let planned = try await service.materializePhotoCopy(preview)
        #expect(planned.items.map(\.id) == preview.items.map(\.id))
        #expect(planned.items.map(\.destination) == preview.items.map(\.destination))
        #expect(try FileManager.default.contentsOfDirectory(atPath: preview.destination.path).isEmpty)
        try await service.persist(planned)
        let relaunched = try FileOperations(journalURL: fixture.journal)
        let written = try await relaunched.run(jobID: planned.id)
        #expect(written.isComplete)
        for item in written.items {
            #expect(try Data(contentsOf: item.destination) == Data(contentsOf: item.source))
        }
        #expect(try Data(contentsOf: raw) == Data("raw".utf8))
        #expect(!FileManager.default.fileExists(atPath: preview.destination.appendingPathComponent("Story_Paris_0042.ARW").path))
    }

    @Test func companionCollisionCanFailSkipTheWholeCaptureOrUseASingleUniqueStem() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let raw = try fixture.write("Input.ARW", to: fixture.source, contents: "raw")
        let jpeg = try fixture.write("Input.JPG", to: fixture.source, contents: "jpeg")
        let sidecar = try fixture.write("Input.xmp", to: fixture.source, contents: "metadata")
        let other = try fixture.write("Next.NEF", to: fixture.source, contents: "next capture")
        let third = try fixture.write("Third.WEBP", to: fixture.source, contents: "another photo")
        let collision = try fixture.write("Deliver.WAV", to: fixture.output, contents: "existing audio")
        _ = try fixture.write("Deliver_2.HEIC", to: fixture.output, contents: "existing image")
        let service = try FileOperations(journalURL: fixture.journal)
        let plans = [
            PhotoCopyGroup(files: [raw, jpeg, sidecar], outputStem: "Deliver"),
            PhotoCopyGroup(files: [other], outputStem: "Deliver_3"),
            PhotoCopyGroup(files: [third], outputStem: "Deliver_3"),
        ]

        do {
            _ = try await service.previewPhotoCopy(groups: plans, destination: fixture.output, conflicts: .fail)
            Issue.record("Expected the audio companion to block all members of the first capture.")
        } catch FileOperationError.companionDestinationConflict(let proposed, let existing) {
            #expect(proposed.lastPathComponent == "Deliver.ARW")
            #expect(existing == collision)
        }

        let skipped = try await service.previewPhotoCopy(groups: plans, destination: fixture.output, conflicts: .skip)
        #expect(skipped.skippedGroups == [0, 2])
        #expect(skipped.items.map(\.destination.lastPathComponent) == ["Deliver_3.NEF"])
        let allSkipped = try await service.previewPhotoCopy(
            groups: [plans[0]], destination: fixture.output, conflicts: .skip
        )
        #expect(allSkipped.items.isEmpty)
        #expect(allSkipped.skippedGroups == [0])
        await #expect(throws: FileOperationError.self) { _ = try await service.materializePhotoCopy(allSkipped) }

        let unique = try await service.previewPhotoCopy(groups: plans, destination: fixture.output, conflicts: .unique)
        #expect(unique.skippedGroups.isEmpty)
        #expect(unique.items.map(\.destination.lastPathComponent) == [
            "Deliver_3.ARW", "Deliver_3.JPG", "Deliver_3.xmp", "Deliver_3_2.NEF", "Deliver_3_3.WEBP"
        ])
        let plan = try await service.materializePhotoCopy(unique)
        try await service.persist(plan)
        #expect(try await service.run(jobID: plan.id).isComplete)
        #expect(try Data(contentsOf: collision) == Data("existing audio".utf8))
        #expect(try Data(contentsOf: raw) == Data("raw".utf8))
    }

    @Test func appearedSubfolderOrLateCompanionCannotChangeTheReviewedOutput() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let image = try fixture.write("Frame.JPG", to: fixture.source, contents: "image")
        let service = try FileOperations(journalURL: fixture.journal)
        let group = PhotoCopyGroup(files: [image])
        let missing = try await service.previewPhotoCopy(
            groups: [group], destination: fixture.output, subfolder: "Selects", conflicts: .fail
        )
        let sentinel = try fixture.write("Foreign.JPG", to: fixture.source, contents: "foreign")
        try FileManager.default.createSymbolicLink(at: missing.destination, withDestinationURL: fixture.source)
        await #expect(throws: FileOperationError.self) { _ = try await service.materializePhotoCopy(missing) }
        await #expect(throws: FileOperationError.self) {
            _ = try await service.previewPhotoCopy(
                groups: [group], destination: fixture.output, subfolder: "Selects", conflicts: .fail
            )
        }
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: missing.destination.path) == fixture.source.path)
        #expect(try Data(contentsOf: sentinel) == Data("foreign".utf8))

        let unchanged = try await service.previewPhotoCopy(
            groups: [group], destination: fixture.output, conflicts: .unique
        )
        let late = try fixture.write("Frame.wav", to: fixture.output, contents: "late")
        do {
            _ = try await service.materializePhotoCopy(unchanged)
            Issue.record("A companion appeared after review. Commit must not select a new name or publish a file.")
        } catch FileOperationError.companionDestinationConflict(_, let existing) {
            #expect(existing == late)
        }
        #expect(try await service.jobs().isEmpty)
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: fixture.output.path)) == ["Selects", "Frame.wav"])
    }

    @Test func changedSourceStopsCommitBeforeCreatingTheDestinationFolder() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let image = try fixture.write("Frame.JPG", to: fixture.source, contents: "original")
        let service = try FileOperations(journalURL: fixture.journal)
        let preview = try await service.previewPhotoCopy(
            groups: [PhotoCopyGroup(files: [image])], destination: fixture.output, subfolder: "Selects", conflicts: .fail
        )
        _ = try fixture.write("Frame.JPG", to: fixture.source, contents: "external replacement")
        do {
            _ = try await service.materializePhotoCopy(preview)
            Issue.record("Expected source version to be validated before creating Selects.")
        } catch FileOperationError.changed(let changed) {
            #expect(changed == image)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.output.path).isEmpty)
        #expect(try await service.jobs().isEmpty)
    }

    @Test func copiesInOriginalFolderOnlyAfterAnUnusedCompanionStemIsReviewed() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let raw = try fixture.write("Frame.ARW", to: fixture.source, contents: "raw")
        let sidecar = try fixture.write("Frame.xmp", to: fixture.source, contents: "sidecar")
        let unrelated = try fixture.write("Frame_2.WAV", to: fixture.source, contents: "other capture")
        let service = try FileOperations(journalURL: fixture.journal)
        let preview = try await service.previewPhotoCopy(
            groups: [PhotoCopyGroup(files: [raw, sidecar])], destination: fixture.source, conflicts: .unique
        )
        #expect(preview.items.map(\.destination.lastPathComponent) == ["Frame_3.ARW", "Frame_3.xmp"])
        let plan = try await service.materializePhotoCopy(preview)
        try await service.persist(plan)
        #expect(try await service.run(jobID: plan.id).isComplete)
        #expect(try Data(contentsOf: unrelated) == Data("other capture".utf8))
        #expect(try Data(contentsOf: sidecar) == Data("sidecar".utf8))
    }

    private struct Fixture {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("FrameReviewPhotoCopy-\(UUID().uuidString)", isDirectory: true)
        var source: URL { root.appendingPathComponent("Source", isDirectory: true) }
        var output: URL { root.appendingPathComponent("Output", isDirectory: true) }
        var journal: URL { root.appendingPathComponent("Journal/operations.sqlite3") }

        init() throws {
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        }

        func write(_ name: String, to directory: URL, contents: String) throws -> URL {
            let file = directory.appendingPathComponent(name)
            try Data(contents.utf8).write(to: file)
            return file
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }
}
