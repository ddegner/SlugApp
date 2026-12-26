import Foundation
import Testing
import FrameReviewCore

struct PhotoCopyPlanningTests {
    @Test func moveDropKeepsExplicitCompanionsTogetherAndOnlyMovesOriginals() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let jpeg = try fixture.write("Frame.jpg", to: fixture.source, contents: "jpeg")
        let xmp = try fixture.write("Frame.xmp", to: fixture.source, contents: "sidecar")
        _ = try fixture.write("Frame.ARW", to: fixture.source, contents: "not dragged")
        let staged = try fixture.write("Promise.jpg", to: fixture.root, contents: "staged")
        let local = try fixture.write("Existing.jpg", to: fixture.output, contents: "already here")
        let alias = fixture.root.appendingPathComponent("Alias", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.output)
        let identity = try #require(FolderScanRootIdentity.identity(at: alias))
        let inputAlias = fixture.root.appendingPathComponent("InputAlias", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: inputAlias, withDestinationURL: fixture.source)
        let sameJPEG = inputAlias.appending(path: "Frame.jpg")
        let drop = try await PhotoDropPlan.prepare(.files([xmp, local, jpeg, sameJPEG, jpeg]), staged: [staged],
                                                   move: true, destination: alias, identity: identity)
        let plan = try #require(drop)
        #expect(plan.groups.map(\.files) == [[xmp, jpeg], [staged]])
        #expect(plan.movingGroups == (0..<1))
        #expect(!plan.copyInPlace)
        let copy = try await PhotoDropPlan.prepare(.files([local]), staged: [], move: false,
                                                   destination: alias, identity: identity)
        #expect(copy?.copyInPlace == true)
        #expect(copy?.movingGroups.isEmpty == true)
    }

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
        let third = try fixture.write("Third.NEF", to: fixture.source, contents: "another capture")
        let webp = try fixture.write("Developed.WEBP", to: fixture.source, contents: "independent image")
        let collision = try fixture.write("Deliver.WAV", to: fixture.output, contents: "existing audio")
        let existing = try fixture.write("Deliver_2.HEIC", to: fixture.output, contents: "existing image")
        let service = try FileOperations(journalURL: fixture.journal)
        let plans = [
            PhotoCopyGroup(files: [raw, jpeg, sidecar], outputStem: "Deliver"),
            PhotoCopyGroup(files: [other], outputStem: "Deliver_3"),
            PhotoCopyGroup(files: [third], outputStem: "Deliver_3"),
            PhotoCopyGroup(files: [webp], outputStem: "Deliver_3"),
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
        #expect(skipped.captureRanges == [0..<1, 1..<2])
        #expect(skipped.items.map(\.group) == [1, 3])
        #expect(skipped.items.map(\.destination.lastPathComponent) == ["Deliver_3.NEF", "Deliver_3.WEBP"])
        let allSkipped = try await service.previewPhotoCopy(
            groups: [plans[0]], destination: fixture.output, conflicts: .skip
        )
        #expect(allSkipped.items.isEmpty)
        #expect(allSkipped.skippedGroups == [0])
        #expect(allSkipped.captureRanges.isEmpty)
        await #expect(throws: FileOperationError.self) { _ = try await service.materializePhotoCopy(allSkipped) }

        let unique = try await service.previewPhotoCopy(groups: plans, destination: fixture.output, conflicts: .unique)
        #expect(unique.skippedGroups.isEmpty)
        #expect(unique.items.map(\.destination.lastPathComponent) == [
            "Deliver_3.ARW", "Deliver_3.JPG", "Deliver_3.xmp", "Deliver_3_2.NEF", "Deliver_3_3.NEF", "Deliver_3.WEBP"
        ])
        let plan = try await service.materializePhotoCopy(unique)
        try await service.persist(plan)
        #expect(try await service.run(jobID: plan.id).isComplete)
        for item in plan.items {
            #expect(try Data(contentsOf: item.destination) == Data(contentsOf: item.source))
        }
        #expect(try Data(contentsOf: collision) == Data("existing audio".utf8))
        #expect(try Data(contentsOf: existing) == Data("existing image".utf8))
        #expect(try Data(contentsOf: raw) == Data("raw".utf8))
    }

    @Test func reviewReportsCompanionAndExactNameConflictsAlongsideReadyCaptures() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let raw = try fixture.write("First.ARW", to: fixture.source, contents: "raw")
        let jpg = try fixture.write("First.JPG", to: fixture.source, contents: "jpeg")
        let xmp = try fixture.write("First.xmp", to: fixture.source, contents: "sidecar")
        let ready = try fixture.write("Second.JPG", to: fixture.source, contents: "ready")
        let plannedConflict = try fixture.write("Third.NEF", to: fixture.source, contents: "third")
        let existingConflict = try fixture.write("Fourth.DNG", to: fixture.source, contents: "fourth")
        let audio = try fixture.write("Existing.WAV", to: fixture.output, contents: "audio")
        let existing = try fixture.write("Fourth.DNG", to: fixture.output, contents: "existing")
        let service = try FileOperations(journalURL: fixture.journal)
        let groups = [
            PhotoCopyGroup(files: [raw, jpg, xmp], outputStem: "Existing"),
            PhotoCopyGroup(files: [ready], outputStem: "Delivery"),
            PhotoCopyGroup(files: [plannedConflict], outputStem: "Delivery"),
            PhotoCopyGroup(files: [existingConflict]),
        ]

        let preview = try await service.previewPhotoCopy(groups: groups, destination: fixture.output, conflicts: .review)
        #expect(preview.captureRanges == [0..<1])
        #expect(preview.items.map(\.group) == [1])
        #expect(preview.items.map(\.destination.lastPathComponent) == ["Delivery.JPG"])
        #expect(preview.skippedGroups.isEmpty)
        try #require(preview.nameConflicts.count == 3)
        #expect(preview.nameConflicts.map(\.group) == [0, 2, 3])
        #expect(preview.nameConflicts.map { $0.proposedDestinations.map(\.lastPathComponent) } == [
            ["Existing.ARW", "Existing.JPG", "Existing.xmp"], ["Delivery.NEF"], ["Fourth.DNG"],
        ])
        if case let .companionDestinationConflict(proposed, occupying) = preview.nameConflicts[0].reason {
            #expect(proposed.lastPathComponent == "Existing.ARW")
            #expect(occupying == audio)
        } else { Issue.record("Expected the existing audio companion as evidence.") }
        if case let .companionDestinationConflict(proposed, occupying) = preview.nameConflicts[1].reason {
            #expect(proposed.lastPathComponent == "Delivery.NEF")
            #expect(occupying.lastPathComponent == "Delivery.JPG")
        } else { Issue.record("Expected the already planned capture as evidence.") }
        if case .duplicateDestination(let proposed) = preview.nameConflicts[2].reason {
            #expect(proposed.path == existing.path)
        } else { Issue.record("Expected the exact existing filename as evidence.") }

        await #expect(throws: FileOperationError.self) { _ = try await service.materializePhotoCopy(preview) }
        await #expect(throws: FileOperationError.self) { _ = try await service.confirmPhotoCopy(preview, after: .open) }
        #expect(try Data(contentsOf: audio) == Data("audio".utf8))
        #expect(try Data(contentsOf: existing) == Data("existing".utf8))
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: fixture.output.path)) == ["Existing.WAV", "Fourth.DNG"])
        #expect(try await service.jobs().isEmpty)

        let absentFolder = try await service.previewPhotoCopy(
            groups: [groups[1], groups[2]], destination: fixture.output, subfolder: "Selects", conflicts: .review
        )
        #expect(absentFolder.nameConflicts.map(\.group) == [1])
        await #expect(throws: FileOperationError.self) { _ = try await service.confirmPhotoCopy(absentFolder, after: nil) }
        #expect(!FileManager.default.fileExists(atPath: absentFolder.destination.path))
        #expect(try await service.jobs().isEmpty)
    }

    @Test func reviewCanReportAnEntirelyConflictedSelectionAndThenConfirmAFreshPlan() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let frame = try fixture.write("Frame.JPG", to: fixture.source, contents: "frame")
        let other = try fixture.write("Other.NEF", to: fixture.source, contents: "other")
        _ = try fixture.write("Frame.JPG", to: fixture.output, contents: "existing frame")
        _ = try fixture.write("Other.xmp", to: fixture.output, contents: "existing sidecar")
        let service = try FileOperations(journalURL: fixture.journal)
        let groups = [PhotoCopyGroup(files: [frame]), PhotoCopyGroup(files: [other])]

        let conflicted = try await service.previewPhotoCopy(groups: groups, destination: fixture.output, conflicts: .review)
        #expect(conflicted.items.isEmpty)
        #expect(conflicted.captureRanges.isEmpty)
        #expect(conflicted.nameConflicts.map(\.group) == [0, 1])
        #expect(conflicted.nameConflicts.map { $0.proposedDestinations.map(\.lastPathComponent) } == [["Frame.JPG"], ["Other.NEF"]])
        await #expect(throws: FileOperationError.self) { _ = try await service.materializePhotoCopy(conflicted) }
        await #expect(throws: FileOperationError.self) { _ = try await service.confirmPhotoCopy(conflicted, after: nil) }
        #expect(try await service.jobs().isEmpty)

        let clear = try await service.previewPhotoCopy(
            groups: groups, destination: fixture.output, subfolder: "Selects", conflicts: .review
        )
        #expect(clear.nameConflicts.isEmpty)
        #expect(clear.captureRanges == [0..<1, 1..<2])
        let job = try await service.confirmPhotoCopy(clear, after: nil)
        #expect(job.items.map(\.destination) == clear.items.map(\.destination))
        #expect(try await service.jobs().map(\.id) == [job.id])
    }

    @Test func freshCopyUsesOnlyDiskContentsToFinishAPartialCapture() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let jpeg = try fixture.write("Frame.JPG", to: fixture.source, contents: "jpeg")
        let raw = try fixture.write("Frame.ARW", to: fixture.source, contents: "raw")
        let xmp = try fixture.write("Frame.xmp", to: fixture.source, contents: "sidecar")
        let outputJPEG = try fixture.write("Frame.JPG", to: fixture.output, contents: "jpeg")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 946_684_800)],
                                              ofItemAtPath: outputJPEG.path)
        let originalAttributes = try FileManager.default.attributesOfItem(atPath: outputJPEG.path)
        let service = try FileOperations(journalURL: fixture.journal) { item, _ in
            if item.destination == outputJPEG { throw CocoaError(.fileWriteUnknown) }
        }
        let groups = [PhotoCopyGroup(files: [jpeg, raw, xmp])]
        #expect(try await service.jobs().isEmpty)

        let preview = try await service.previewPhotoCopy(groups: groups, destination: fixture.output, conflicts: .review)
        #expect(preview.nameConflicts.isEmpty)
        #expect(preview.alreadyPresentFileCount == 1)
        #expect(preview.items.map(\.isAlreadyPresent) == [true, false, false])
        #expect(preview.captureRanges == [0..<3])
        let plan = try await service.confirmPhotoCopy(preview, after: nil)
        #expect(plan.isPhotoCopy)
        let completed = try await service.run(jobID: plan.id)
        #expect(completed.isComplete)
        #expect(completed.isPhotoCopy)
        let attributes = try FileManager.default.attributesOfItem(atPath: outputJPEG.path)
        #expect(attributes[.systemFileNumber] as? NSNumber == originalAttributes[.systemFileNumber] as? NSNumber)
        #expect(attributes[.modificationDate] as? Date == originalAttributes[.modificationDate] as? Date)
        for source in [raw, xmp] {
            let destination = fixture.output.appendingPathComponent(source.lastPathComponent)
            #expect(try Data(contentsOf: destination) == Data(contentsOf: source))
        }

        let secondService = try FileOperations(journalURL: fixture.journal.deletingLastPathComponent().appendingPathComponent("fresh.sqlite")) { _, _ in
            throw CocoaError(.fileWriteUnknown)
        }
        #expect(try await secondService.jobs().isEmpty)
        let verified = try await secondService.previewPhotoCopy(groups: groups, destination: fixture.output, conflicts: .review)
        #expect(verified.alreadyPresentFileCount == 3)
        let noWrites = try await secondService.confirmPhotoCopy(verified, after: .open)
        let unchanged = try await secondService.run(jobID: noWrites.id)
        #expect(unchanged.isComplete)
        #expect(unchanged.copyFinishAction == .open)
    }

    @Test func sameSizeDifferentBytesAndOriginalPathsAreStillCopyConflicts() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let source = try fixture.write("Frame.JPG", to: fixture.source, contents: "abc")
        let output = try fixture.write("Frame.JPG", to: fixture.output, contents: "def")
        let service = try FileOperations(journalURL: fixture.journal)
        let groups = [PhotoCopyGroup(files: [source])]
        let conflict = try await service.previewPhotoCopy(groups: groups, destination: fixture.output, conflicts: .review)
        #expect(conflict.items.isEmpty)
        #expect(conflict.nameConflicts.count == 1)
        #expect(try Data(contentsOf: output) == Data("def".utf8))

        let original = try await service.previewPhotoCopy(groups: groups, destination: fixture.source, conflicts: .review)
        #expect(original.alreadyPresentFileCount == 0)
        #expect(original.nameConflicts.count == 1)
        try Data("abc".utf8).write(to: output)
        let verified = try await service.previewPhotoCopy(groups: groups, destination: fixture.output, conflicts: .unique)
        #expect(verified.alreadyPresentFileCount == 1)
        #expect(verified.items.map(\.destination.lastPathComponent) == ["Frame.JPG"])
    }

    @Test func freshCopyReusesANumberedCaptureAcrossAnUnusedSuffix() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let jpeg = try fixture.write("Frame.JPG", to: fixture.source, contents: "jpeg")
        let raw = try fixture.write("Frame.ARW", to: fixture.source, contents: "raw")
        let originalConflict = try fixture.write("Frame.JPG", to: fixture.output, contents: "edit")
        let alternateJPEG = try fixture.write("Frame_3.JPG", to: fixture.output, contents: "jpeg")
        _ = try fixture.write("Frame_4.JPG", to: fixture.output, contents: "jpeg")
        _ = try fixture.write("Frame_4.WAV", to: fixture.output, contents: "unrelated")
        let service = try FileOperations(journalURL: fixture.journal)
        let groups = [PhotoCopyGroup(files: [jpeg, raw])]

        let preview = try await service.previewPhotoCopy(groups: groups, destination: fixture.output, conflicts: .review)
        #expect(preview.nameConflicts.isEmpty)
        #expect(preview.alreadyPresentFileCount == 1)
        #expect(preview.items.map(\.destination.lastPathComponent) == ["Frame_3.JPG", "Frame_3.ARW"])
        let plan = try await service.confirmPhotoCopy(preview, after: nil)
        #expect(try await service.run(jobID: plan.id).isComplete)
        #expect(try Data(contentsOf: alternateJPEG) == Data("jpeg".utf8))
        #expect(try Data(contentsOf: originalConflict) == Data("edit".utf8))
        #expect(try Data(contentsOf: fixture.output.appendingPathComponent("Frame_3.ARW")) == Data("raw".utf8))
        #expect(!FileManager.default.fileExists(atPath: fixture.output.appendingPathComponent("Frame_2.JPG").path))

        let unique = try await service.previewPhotoCopy(groups: groups, destination: fixture.output, conflicts: .unique)
        #expect(unique.alreadyPresentFileCount == 2)
        #expect(unique.items.map(\.destination.lastPathComponent) == ["Frame_3.JPG", "Frame_3.ARW"])
    }

    @Test func changedExistingCopyStopsConfirmationAndMissingCompanionPublication() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let jpeg = try fixture.write("Frame.JPG", to: fixture.source, contents: "jpeg")
        let raw = try fixture.write("Frame.ARW", to: fixture.source, contents: "raw")
        let outputJPEG = try fixture.write("Frame.JPG", to: fixture.output, contents: "jpeg")
        let outputRAW = fixture.output.appendingPathComponent("Frame.ARW")
        let service = try FileOperations(journalURL: fixture.journal) { item, checkpoint in
            if item.destination == outputRAW, checkpoint == .beforePublish {
                try Data("edit".utf8).write(to: outputJPEG)
            }
        }
        let groups = [PhotoCopyGroup(files: [jpeg, raw])]
        let stale = try await service.previewPhotoCopy(groups: groups, destination: fixture.output, conflicts: .review)
        try Data("edit".utf8).write(to: outputJPEG)
        await #expect(throws: FileOperationError.self) { _ = try await service.confirmPhotoCopy(stale, after: nil) }
        #expect(!FileManager.default.fileExists(atPath: outputRAW.path))

        try Data("jpeg".utf8).write(to: outputJPEG)
        let fresh = try await service.previewPhotoCopy(groups: groups, destination: fixture.output, conflicts: .review)
        let plan = try await service.confirmPhotoCopy(fresh, after: nil)
        let result = try await service.run(jobID: plan.id)
        #expect(result.failedCount == 1)
        #expect(!FileManager.default.fileExists(atPath: outputRAW.path))
        #expect(try Data(contentsOf: outputJPEG) == Data("edit".utf8))
    }

    @Test func reviewedCopyBatchesStopWhenAnOutputChanges() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let names = (0..<40).map { "Frame-\($0).JPG" }
        let inputs = try names.map { try fixture.write($0, to: fixture.source, contents: "jpeg") }
        let outputs = try names.map { try fixture.write($0, to: fixture.output, contents: "jpeg") }
        let groups = inputs.map { PhotoCopyGroup(files: [$0]) }
        let service = try FileOperations(journalURL: fixture.journal)
        let preview = try await service.previewPhotoCopy(groups: groups, destination: fixture.output, conflicts: .review)
        #expect(preview.alreadyPresentFileCount == outputs.count)
        let job = try await service.confirmPhotoCopy(preview, after: nil)

        let changed = outputs[34]
        try Data("edit".utf8).write(to: changed)
        let result = try await service.run(jobID: job.id)
        #expect(result.completedCount == 34)
        #expect(result.failedCount == 1)
        let reopened = try FileOperations(journalURL: fixture.journal)
        let persisted = try #require(try await reopened.job(id: job.id))
        #expect(persisted.items.filter { $0.status == .failed }.map(\.destination) == [changed])
        #expect(persisted.items.count { $0.status == .complete && $0.verifiedSHA256 != nil } == 34)
        #expect(try outputs.map { try String(contentsOf: $0, encoding: .utf8) } == names.indices.map { $0 == 34 ? "edit" : "jpeg" })

        let retry = try await reopened.previewPhotoCopy(groups: groups, destination: fixture.output, conflicts: .review)
        #expect(retry.alreadyPresentFileCount == outputs.count - 1)
        #expect(retry.nameConflicts.flatMap(\.proposedDestinations) == [changed])
    }

    @Test func stoppingReviewedCopyLeavesUnreportedChecksPending() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let names = (0..<80).map { "Frame-\($0).JPG" }
        let sources = try names.map { try fixture.write($0, to: fixture.source, contents: "jpeg") }
        let outputs = try names.map { try fixture.write($0, to: fixture.output, contents: "jpeg") }
        let groups = sources.map { PhotoCopyGroup(files: [$0]) }
        let service = try FileOperations(journalURL: fixture.journal)
        let preview = try await service.previewPhotoCopy(groups: groups, destination: fixture.output, conflicts: .review)
        let job = try await service.confirmPhotoCopy(preview, after: nil)
        let task = Task {
            try await service.runReportingProgress(jobID: job.id) { progress in
                if progress.completedCount > 0 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        await #expect(throws: CancellationError.self) { _ = try await task.value }

        let persisted = try #require(try await service.job(id: job.id))
        #expect(persisted.completedCount > 0 && persisted.completedCount < outputs.count)
        #expect(persisted.failedCount == 0)
        #expect(try outputs.allSatisfy { try Data(contentsOf: $0) == Data("jpeg".utf8) })
        let retry = try await service.previewPhotoCopy(groups: groups, destination: fixture.output, conflicts: .review)
        #expect(retry.alreadyPresentFileCount == outputs.count)
    }

    @Test func freshCopyRecognizesTheExactRenderedXMPAndProtectsLaterEdits() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let photo = try fixture.write("Frame.JPG", to: fixture.source, contents: "jpeg")
        let sourceXMP = fixture.source.appendingPathComponent("Frame.xmp")
        let destinationXMP = fixture.output.appendingPathComponent("Frame.xmp")
        let patch = XMPPatch(caption: .set("For release"))
        let group = PhotoCopyGroup(files: [photo],
                                   metadata: PhotoCopyMetadata(image: photo, sidecar: sourceXMP, patch: patch))
        let writer = try FileOperations(journalURL: fixture.journal)
        let first = try await writer.previewPhotoCopy(groups: [group], destination: fixture.output, conflicts: .review)
        let job = try await writer.confirmPhotoCopy(first, after: nil)
        #expect(try await writer.run(jobID: job.id).isComplete)
        #expect(!FileManager.default.fileExists(atPath: sourceXMP.path))

        let verifier = try FileOperations(journalURL: fixture.journal.deletingLastPathComponent().appendingPathComponent("fresh.sqlite"))
        let repeatPreview = try await verifier.previewPhotoCopy(groups: [group], destination: fixture.output, conflicts: .review)
        #expect(repeatPreview.alreadyPresentFileCount == 2)
        #expect(repeatPreview.items.first(where: { $0.destination == destinationXMP })?.isAlreadyPresent == true)

        let store = XMPStore()
        let original = try await store.read(destinationXMP)
        _ = try await store.apply(XMPPatch(caption: .set("Later edit.")), to: destinationXMP, expected: original.version)
        let conflict = try await verifier.previewPhotoCopy(groups: [group], destination: fixture.output, conflicts: .review)
        #expect(conflict.items.isEmpty)
        #expect(conflict.nameConflicts.count == 1)
        #expect(try await store.read(destinationXMP).metadata.caption == "Later edit.")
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
        let root = testTemporaryDirectory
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
