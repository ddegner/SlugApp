import Foundation
import Testing
import FrameReviewCore

struct IngestPlannerTests {
    @Test func previewsNestedTargetsFromTwoSourcesAndPublishesOneVerifiedJob() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let first = try fixture.write("DSC0042.ARW", in: fixture.first, contents: "first card image")
        let rawSidecar = try fixture.write("DSC0042.xmp", in: fixture.first, contents: "original metadata")
        let second = try fixture.write("DSC0042.JPG", in: fixture.second, contents: "second card image")
        let operations = try FileOperations(journalURL: fixture.journal)
        let preview = try await operations.previewIngest(groups: [
            IngestGroup(files: [first, rawSidecar], relativeDirectory: ["Assignment", "Card A", "DCIM"],
                        outputStem: "Portrait_0001", sourceRoot: fixture.first),
            IngestGroup(files: [second], relativeDirectory: ["Assignment", "Card B", "DCIM"],
                        sourceRoot: fixture.second)
        ], primary: fixture.destination)

        #expect(preview.captureCount == 2)
        #expect(preview.captureRanges == [0..<2, 2..<3])
        #expect(preview.skippedCaptureCount == 0)
        #expect(preview.items.map(\.bytes) == [16, 17, 17])
        #expect(preview.items.map(\.destination.lastPathComponent) == ["Portrait_0001.ARW", "Portrait_0001.xmp", "DSC0042.JPG"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path).isEmpty)
        #expect(try await operations.jobs().isEmpty)

        let job = try await operations.confirmIngest(preview, after: .openFirstInBackground)
        #expect(job.items.map(\.id) == preview.items.map(\.id))
        #expect(job.items.map(\.destination) == preview.items.map(\.destination))
        let reopened = try FileOperations(journalURL: fixture.journal)
        #expect(try await reopened.job(id: job.id)?.ingestFinishAction == .openFirstInBackground)
        let written = try await reopened.runReportingDestinations(jobID: job.id) { _, _ in }
        #expect(written.job.isComplete)
        #expect(written.destinations.primary.completed == 3)
        #expect(written.destinations.primary.total == 3)
        #expect(written.destinations.backup.total == 0)
        #expect(written.destinations.verifiedPrimaryDirectory?.path == preview.items[0].destination.deletingLastPathComponent().path)
        for item in written.job.items {
            #expect(try Data(contentsOf: item.source) == Data(contentsOf: item.destination))
        }
    }

    @Test func disallowsAFileShapedDestinationDirectoryBeforeConfirming() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let first = try fixture.write("Clash.JPG", in: fixture.first, contents: "one")
        let second = try fixture.write("Image.JPG", in: fixture.second, contents: "two")
        let operations = try FileOperations(journalURL: fixture.journal)
        await #expect(throws: FileOperationError.self) {
            _ = try await operations.previewIngest(groups: [
                IngestGroup(files: [first], relativeDirectory: ["Assignment"]),
                IngestGroup(files: [second], relativeDirectory: ["Assignment", "Clash.JPG"])
            ], primary: fixture.destination)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path).isEmpty)
    }

    @Test(.enabled(if: !PhotoLibrary.caseSensitiveNames(at: FileManager.default.temporaryDirectory)))
    func spellingAliasesResolveToTheSameExistingFolderBeforeAndAfterConfirmation() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let first = try fixture.write("First.JPG", in: fixture.first, contents: "first")
        let second = try fixture.write("Second.JPG", in: fixture.second, contents: "second")
        let existing = fixture.destination.appending(path: "Portraits", directoryHint: .isDirectory)
            .appending(path: "Café", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)
        let operations = try FileOperations(journalURL: fixture.journal)
        let preview = try await operations.previewIngest(groups: [
            IngestGroup(files: [first], relativeDirectory: ["portraits", "CAFÉ".decomposedStringWithCanonicalMapping]),
            IngestGroup(files: [second], relativeDirectory: ["PORTRAITS", "café"])
        ], primary: fixture.destination)

        for item in preview.items {
            #expect(Array(item.destination.deletingLastPathComponent().pathComponents.suffix(2)) == ["Portraits", "Café"])
        }
        let job = try await operations.confirmIngest(preview)
        #expect(job.items.map(\.destination) == preview.items.map(\.destination))
        #expect(try await operations.run(jobID: job.id).isComplete)
        #expect(try FileManager.default.contentsOfDirectory(atPath: existing.path).sorted() == ["First.JPG", "Second.JPG"])

        let photoCopy = try await operations.previewPhotoCopy(
            groups: [PhotoCopyGroup(files: [first])], destination: fixture.destination,
            subfolder: "portraits", conflicts: .fail
        )
        #expect(photoCopy.destination.lastPathComponent == "Portraits")
        let copyJob = try await operations.confirmPhotoCopy(photoCopy, after: nil)
        #expect(try await operations.run(jobID: copyJob.id).isComplete)

        await #expect(throws: FileOperationError.self) {
            _ = try await operations.previewIngest(groups: [
                IngestGroup(files: [first], relativeDirectory: ["card a", "New Folder"], sourceRoot: fixture.first)
            ], primary: fixture.root)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.first.path) == ["First.JPG"])
    }

    @Test func journalFailureRollsBackOnlyTheNewEmptyDestinationFolders() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let image = try fixture.write("Image.JPG", in: fixture.first, contents: "image")
        let existing = fixture.destination.appending(path: "Existing", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: false)
        let neighbor = try fixture.write("Keep.txt", in: existing, contents: "existing data")
        let newFolder = existing.appending(path: "Session", directoryHint: .isDirectory)
        let operations = try FileOperations(journalURL: fixture.journal)
        let preview = try await operations.previewIngest(groups: [
            IngestGroup(files: [image], relativeDirectory: ["Existing", "Session", "Nested"])
        ], primary: fixture.destination)
        let original = try await operations.confirmIngest(preview)
        try FileManager.default.removeItem(at: newFolder)

        // The preview ID is already journaled, but its originally absent folders are absent again.
        do {
            _ = try await operations.confirmIngest(preview)
            Issue.record("Expected the journal to reject the duplicate preview ID.")
        } catch let error as FileOperationError {
            guard case .journal = error else { throw error }
        }
        #expect(try await operations.jobs().map(\.id) == [original.id])
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path) == ["Existing"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: existing.path) == ["Keep.txt"])
        #expect(try String(contentsOf: neighbor, encoding: .utf8) == "existing data")
        #expect(try String(contentsOf: image, encoding: .utf8) == "image")
    }

    @Test func changedInputOrLateNestedSymlinkLeavesOtherTargetsUntouched() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let first = try fixture.write("First.JPG", in: fixture.first, contents: "initial")
        let second = try fixture.write("Second.JPG", in: fixture.second, contents: "initial")
        let existing = fixture.destination.appendingPathComponent("Existing", isDirectory: true)
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: false)
        let operations = try FileOperations(journalURL: fixture.journal)
        let groups = [
            IngestGroup(files: [first], relativeDirectory: ["Create Only After Confirmation"]),
            IngestGroup(files: [second], relativeDirectory: ["Existing", "Missing", "Nested"])
        ]
        let reviewed = try await operations.previewIngest(groups: groups, primary: fixture.destination)
        let link = existing.appendingPathComponent("Missing", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: fixture.first)
        await #expect(throws: FileOperationError.self) { _ = try await operations.confirmIngest(reviewed) }
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == fixture.first.path)
        try FileManager.default.removeItem(at: link)
        _ = try fixture.write("Second.JPG", in: fixture.second, contents: "modified")
        await #expect(throws: FileOperationError.self) { _ = try await operations.confirmIngest(reviewed) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path) == ["Existing"])
        #expect(try await operations.jobs().isEmpty)
    }

    @Test func rejectsIngestInsideTheSourceAndBackupOnTheSameVolume() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let first = try fixture.write("Image.JPG", in: fixture.first, contents: "image")
        let operations = try FileOperations(journalURL: fixture.journal)
        let groups = [IngestGroup(files: [first], relativeDirectory: ["New", "Destination"], sourceRoot: fixture.first)]
        await #expect(throws: FileOperationError.self) {
            _ = try await operations.previewIngest(groups: groups, primary: fixture.first)
        }
        await #expect(throws: FileOperationError.self) {
            _ = try await operations.previewIngest(groups: groups, primary: fixture.destination, backup: fixture.second)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.first.path) == ["Image.JPG"])
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_BACKUP_VOLUME"] != nil))
    func missingCardRecoversTheTemplatedBackupFromItsVerifiedPrimary() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let backup = try fixture.makeBackupFolder()
        defer { try? FileManager.default.removeItem(at: backup) }
        let image = try fixture.write("Image.JPG", in: fixture.first, contents: "source jpeg")
        let sidecar = fixture.first.appendingPathComponent("Image.xmp")
        let operations = try FileOperations(journalURL: fixture.journal) { item, checkpoint in
            if item.role == .backup, item.destination.pathExtension.lowercased() == "xmp", checkpoint == .afterStageSync {
                throw FileOperationError.changed(item.destination)
            }
        }
        let preview = try await operations.previewIngest(groups: [
            IngestGroup(files: [image], relativeDirectory: ["Session", "Card A"],
                        metadata: PhotoCopyMetadata(image: image, sidecar: sidecar, patch: XMPPatch(caption: .set("Studio"))))
        ], primary: fixture.destination, backup: backup)
        #expect(preview.items.count == 4)
        #expect(preview.items.filter { $0.destination.pathExtension == "xmp" }.map(\.bytes).allSatisfy { $0 > 17 })
        let job = try await operations.confirmIngest(preview)
        let firstTrace = TransferProgressTrace()
        let firstRun = try await operations.runReportingProgress(jobID: job.id, progress: firstTrace.record)
        try firstTrace.expectReplay(from: job, through: firstRun.job, destinations: firstRun.destinations)
        #expect(firstRun.destinations.primary.completed == 2)
        #expect(firstRun.destinations.backup.completed == 1)
        let failedBackup = try #require(firstRun.job.items.first { $0.status == .failed })
        let backupID = CopyDestinations.captureID(for: failedBackup.destination)
        #expect(failedBackup.role == .backup)
        #expect(firstRun.destinations.waitingCaptureIDs == [backupID])
        try FileManager.default.removeItem(at: fixture.first)

        let resumeTrace = TransferProgressTrace()
        let resumed = try await FileOperations(journalURL: fixture.journal).runReportingProgress(jobID: job.id, progress: resumeTrace.record)
        let recovered = resumed.job
        try resumeTrace.expectReplay(from: firstRun.job, through: recovered, destinations: resumed.destinations)
        #expect(resumeTrace.updates.first?.initialWaitingCaptureIDs == [backupID])
        #expect(resumeTrace.releases == [backupID])
        #expect(resumeTrace.updates.flatMap(\.updatedItems).map(\.id) == [failedBackup.id])
        #expect(recovered.isComplete)
        let outputs = recovered.items.filter { $0.destination.pathExtension == "xmp" }
        #expect(outputs.count == 2)
        #expect(outputs.first?.verifiedSHA256 == outputs.last?.verifiedSHA256)
        let primary = try #require(outputs.first?.destination)
        let secondary = try #require(outputs.last?.destination)
        #expect(try Data(contentsOf: primary) == Data(contentsOf: secondary))
        #expect(try await XMPStore().read(secondary).metadata.caption == "Studio")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_BACKUP_VOLUME"] != nil))
    func incrementalIngestRequiresBothVolumesAndTheSameGeneratedXMP() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let backup = try fixture.makeBackupFolder()
        defer { try? FileManager.default.removeItem(at: backup) }
        let image = try fixture.write("Frame.JPG", in: fixture.first, contents: "image")
        let sidecar = fixture.first.appendingPathComponent("Frame.xmp")
        let source = IngestGroup(
            files: [image], relativeDirectory: ["Editorial", "Card A"],
            metadata: PhotoCopyMetadata(image: image, sidecar: sidecar, patch: XMPPatch(caption: .set("Delivery")))
        )
        let operations = try FileOperations(journalURL: fixture.journal)
        let plan = try await operations.previewIngest(groups: [source], primary: fixture.destination, backup: backup)
        let job = try await operations.confirmIngest(plan)
        #expect(try await operations.run(jobID: job.id).isComplete)
        let incremental = try await operations.previewIngest(
            groups: [source], primary: fixture.destination, backup: backup, incremental: true
        )
        #expect(incremental.skippedCaptureCount == 1)
        #expect(incremental.items.isEmpty)

        let reversedDestinations = try await operations.previewIngest(
            groups: [source], primary: backup, backup: fixture.destination, incremental: true
        )
        #expect(reversedDestinations.skippedCaptureCount == 1)
        #expect(reversedDestinations.items.isEmpty)

        let secondaryXMP = try #require(job.items.first { $0.role == .backup && $0.destination.pathExtension == "xmp" }?.destination)
        try Data("edited externally".utf8).write(to: secondaryXMP)
        await #expect(throws: FileOperationError.self) {
            _ = try await operations.previewIngest(
                groups: [source], primary: fixture.destination, backup: backup, incremental: true
            )
        }
        #expect(try Data(contentsOf: secondaryXMP) == Data("edited externally".utf8))
        #expect(try await operations.jobs().count == 1)
    }

    @Test func sourceHistoryIngestReservesOneSuffixForTheCaptureAndPlannedFolders() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let raw = try fixture.write("Frame.ARW", in: fixture.first, contents: "camera image")
        let heif = try fixture.write("Frame.HIF", in: fixture.first, contents: "raster companion")
        let audio = try fixture.write("Frame.WAV", in: fixture.first, contents: "voice note")
        let sidecar = raw.deletingPathExtension().appendingPathExtension("xmp")
        let occupied = try fixture.write("Frame.ARW", in: fixture.destination, contents: "existing image")
        let occupiedCompanion = try fixture.write("Frame_2.WAV", in: fixture.destination, contents: "existing note")
        let nested = try fixture.write("Nested.ARW", in: fixture.second, contents: "another image")
        let operations = try FileOperations(journalURL: fixture.journal)

        let preview = try await operations.previewIngest(groups: [
            IngestGroup(files: [raw, heif, audio], metadata: PhotoCopyMetadata(
                image: raw, sidecar: sidecar, patch: XMPPatch(caption: .set("New capture")))),
            IngestGroup(files: [nested], relativeDirectory: ["Frame_3.ARW"])
        ], primary: fixture.destination, renamesNewConflicts: true)
        #expect(Set(preview.items.filter { $0.group == 0 }.map(\.destination.lastPathComponent))
                == ["Frame_4.ARW", "Frame_4.HIF", "Frame_4.WAV", "Frame_4.xmp"])
        #expect(preview.items.last?.destination.deletingLastPathComponent().lastPathComponent == "Frame_3.ARW")

        let late = try fixture.write("Frame_4.JPG", in: fixture.destination, contents: "late companion")
        await #expect(throws: FileOperationError.self) { _ = try await operations.confirmIngest(preview) }
        #expect(try await operations.jobs().isEmpty)
        #expect(try String(contentsOf: occupied, encoding: .utf8) == "existing image")
        #expect(try String(contentsOf: occupiedCompanion, encoding: .utf8) == "existing note")
        #expect(try String(contentsOf: late, encoding: .utf8) == "late companion")
        #expect(!FileManager.default.fileExists(atPath: fixture.destination.appendingPathComponent("Frame_3.ARW").path))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_BACKUP_VOLUME"] != nil))
    func sourceHistoryIngestUsesTheSameSuffixWhenOnlyTheBackupConflicts() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let backup = try fixture.makeBackupFolder()
        defer { try? FileManager.default.removeItem(at: backup) }
        let raw = try fixture.write("Frame.ARW", in: fixture.first, contents: "image")
        let heif = try fixture.write("Frame.HIF", in: fixture.first, contents: "companion")
        let occupied = try fixture.write("Frame.HIF", in: backup, contents: "older image")
        let operations = try FileOperations(journalURL: fixture.journal)
        let preview = try await operations.previewIngest(groups: [IngestGroup(files: [raw, heif])],
            primary: fixture.destination, backup: backup, renamesNewConflicts: true)
        #expect(preview.items.count == 4)
        #expect(Set(preview.items.map(\.destination.lastPathComponent)) == ["Frame_2.ARW", "Frame_2.HIF"])
        let job = try await operations.confirmIngest(preview)
        #expect(try await operations.run(jobID: job.id).isComplete)
        #expect(try String(contentsOf: occupied, encoding: .utf8) == "older image")
    }

    private struct Fixture {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("FrameReviewIngestPlanner-\(UUID().uuidString)", isDirectory: true)
        var first: URL { root.appendingPathComponent("Card A", isDirectory: true) }
        var second: URL { root.appendingPathComponent("Card B", isDirectory: true) }
        var destination: URL { root.appendingPathComponent("Output", isDirectory: true) }
        var journal: URL { root.appendingPathComponent("Support/operations.sqlite3") }

        init() throws {
            for folder in [first, second, destination] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
        }

        func write(_ name: String, in folder: URL, contents: String) throws -> URL {
            let file = folder.appendingPathComponent(name)
            try Data(contents.utf8).write(to: file)
            return file
        }

        func makeBackupFolder() throws -> URL {
            let volume = try #require(ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_BACKUP_VOLUME"])
            let folder = URL(filePath: volume, directoryHint: .isDirectory)
                .appendingPathComponent("IngestPlanner-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            return folder
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }
}
