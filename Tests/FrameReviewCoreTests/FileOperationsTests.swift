import CryptoKit
@testable import FrameReviewCore
import Foundation
import Testing
import os

func expectSealed(_ service: FileOperations, jobID: UUID) async throws {
    let before = try #require(try await service.job(id: jobID))
    do {
        _ = try await service.run(jobID: jobID)
        Issue.record("An interrupted command was allowed to resume.")
    } catch FileOperationError.invalidRecipe {}
    let after = try #require(try await service.job(id: jobID))
    #expect(before.items.map(\.status) == after.items.map(\.status))
    #expect(before.items.map(\.verifiedSHA256) == after.items.map(\.verifiedSHA256))
}

struct FileOperationsTests {
    @Test func dedicatedXMPAndImageKeepOneStemInEitherOrder() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let image = try fixture.makeFile("Frame.jpg", bytes: Data([1]))
        let xmp = try fixture.makeFile("Frame.jpg.xmp", bytes: Data([2]))
        let operations = try FileOperations(journalURL: fixture.journal)
        let rename = RenameRecipe(parts: [.literal("Edit-"), .original], sequence: .init(start: 1, digits: 2))
        for files in [[xmp, image], [image, xmp]] {
            let job = try await operations.previewCopy(groups: [files], primary: fixture.output, rename: rename)
            #expect(Set(job.items.map { $0.destination.lastPathComponent }) == ["Edit-Frame.jpg", "Edit-Frame.jpg.xmp"])
        }
    }

    @Test func trashHonorsAnotherWorkersJournalLease() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let file = try fixture.makeFile("A.NEF", bytes: Data([1]))
        let photo = try #require(try PhotoLibrary.currentCapture(containing: file))
        let operations = try FileOperations(journalURL: fixture.journal)
        let lease = try OperationJournal(url: fixture.journal).acquireExecutionLease()
        defer { withExtendedLifetime(lease) {} }
        do {
            _ = try await operations.movePhotosToTrash([photo], under: fixture.source, expectedRoot: nil) { _ in
                Issue.record("The move must wait for exclusive access.")
                throw CancellationError()
            }
            Issue.record("Expected the journal to be busy.")
        } catch FileOperationError.journal {}
        #expect(try Data(contentsOf: file) == Data([1]))
    }

    @Test(arguments: [false, true], ["Frame.xmp", "Frame.tif.xmp"])
    func restoreChecksPhotoOwnershipBeforeMovingAnyFiles(redoCopy: Bool, companion: String) async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let service = try FileOperations(journalURL: fixture.journal)
        let jpeg = try fixture.makeFile("Frame.jpg", bytes: Data([1]))
        let other = try fixture.makeFile("Other.jpg", bytes: Data([2]))
        let receipts: [FileLocationReceipt]
        if redoCopy {
            let plan = try await service.planCopy(groups: [[jpeg], [other]], primary: fixture.output)
            try #require(try await service.run(jobID: plan.id).isComplete)
            let undo = try await service.copyLocations(for: plan.id)
            receipts = try undo.reversed().map { receipt in
                try receipt.moveToTrash { url in
                    let moved = fixture.root.appending(path: url.lastPathComponent)
                    try FileManager.default.moveItem(at: url, to: moved)
                    return moved
                }
            }
        } else {
            let photos = try [other, jpeg].map { try #require(try PhotoLibrary.currentCapture(containing: $0)) }
            receipts = try await service.movePhotosToTrash(photos, under: fixture.source, expectedRoot: nil) { url in
                let moved = fixture.output.appending(path: url.lastPathComponent)
                try FileManager.default.moveItem(at: url, to: moved)
                return moved
            }.receipts
        }
        try #require(receipts.count == 2)
        let folder = redoCopy ? fixture.output : fixture.source
        let tiff = folder.appending(path: "Frame.tif")
        let xmp = folder.appending(path: companion)
        try Data([3]).write(to: tiff)
        try Data([4]).write(to: xmp)
        if companion == "Frame.xmp" {
            do {
                _ = try await service.reverseLocations(receipts) { _ in Issue.record("Moved a file before checking the group") }
                Issue.record("Detached the TIFF’s caption")
            } catch FileOperationError.companionDestinationConflict {}
            for receipt in receipts {
                #expect(!FileManager.default.fileExists(atPath: receipt.original.path))
                let saved = try #require(receipt.trash)
                #expect(FileManager.default.fileExists(atPath: saved.path))
            }
        } else {
            _ = try await service.reverseLocations(receipts) { _ in }
            #expect(try Data(contentsOf: folder.appending(path: "Frame.jpg")) == Data([1]))
            #expect(try Data(contentsOf: folder.appending(path: "Other.jpg")) == Data([2]))
        }
        let owner = try #require(try PhotoLibrary.currentCapture(containing: tiff))
        #expect(owner.files.map(\.url) == [tiff, xmp])
        #expect(try Data(contentsOf: xmp) == Data([4]))
    }

    @Test(arguments: [false, true])
    func restoringPartOfAPairRequiresTheOriginalSibling(replaceJPEG: Bool) async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let service = try FileOperations(journalURL: fixture.journal)
        let raw = try fixture.makeFile("Frame.ARW", bytes: Data([1]))
        let jpeg = try fixture.makeFile("Frame.jpg", bytes: Data([2]))
        let pair = try #require(try PhotoLibrary.currentCapture(containing: raw))
        let result = try await service.movePhotosToTrash([pair], under: fixture.source, expectedRoot: nil) { url in
            guard url != jpeg else { throw InjectedInterruption.stop }
            let moved = fixture.output.appending(path: url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: moved)
            return moved
        }
        try #require(result.receipts.map(\.original) == [raw])
        if replaceJPEG {
            try Data([3]).write(to: jpeg, options: .atomic)
            do {
                _ = try await service.reverseLocations(result.receipts) { _ in Issue.record("Rejoined a replacement") }
                Issue.record("Accepted a different JPEG")
            } catch FileOperationError.changed(let url) { #expect(url == jpeg) }
            #expect(!FileManager.default.fileExists(atPath: raw.path))
        } else {
            _ = try await service.reverseLocations(result.receipts) { _ in }
            #expect(try Data(contentsOf: raw) == Data([1]))
        }
        #expect(try Data(contentsOf: jpeg) == Data([replaceJPEG ? 3 : 2]))
    }

    @Test(arguments: ["Frame.xmp", "Frame.acr", "Frame.tif.xmp"])
    func addingAJPEGKeepsTheExistingTIFFCompanion(_ companion: String) async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let jpeg = try fixture.makeFile("Frame.jpg", bytes: Data([1]))
        let tiff = fixture.output.appending(path: "Frame.tif")
        let sidecar = fixture.output.appending(path: companion)
        try Data([2]).write(to: tiff)
        try Data([3]).write(to: sidecar)
        let service = try FileOperations(journalURL: fixture.journal)
        let preview = try await service.previewPhotoTransfer(groups: [.init(files: [jpeg])], destination: fixture.output)
        let dedicated = companion == "Frame.tif.xmp"
        #expect(preview.conflicts.isEmpty == dedicated)
        if !dedicated {
            await expectCompanionConflict(between: ["Frame.jpg", companion]) {
                try await service.planCopy(groups: [[jpeg]], primary: fixture.output)
            }
        }
        let job = try #require(try await service.confirmPhotoTransfer(preview, choices: preview.keepBothChoices))
        try #require(try await service.run(jobID: job.id).isComplete)
        let name = dedicated ? "Frame.jpg" : "Frame copy.jpg"
        #expect(try Data(contentsOf: fixture.output.appending(path: name)) == Data([1]))
        let owner = try #require(try PhotoLibrary.currentCapture(containing: tiff))
        #expect(owner.files.map(\.url) == [tiff, sidecar])
        #expect(try Data(contentsOf: sidecar) == Data([3]))
    }

    @Test(arguments: [false, true], [false, true])
    func finderDropKeepsDedicatedJPEGSidecarAcrossSameStemTIFF(interleaved: Bool, keepBoth: Bool) async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let jpeg = try fixture.makeFile("Frame.jpg", bytes: Data([1]))
        let tiff = try fixture.makeFile("Frame.tif", bytes: Data([2]))
        let xmp = try fixture.makeFile("Frame.jpg.xmp", bytes: Data([3]))
        let order = interleaved ? [jpeg, tiff, xmp] : [jpeg, xmp, tiff]
        let existing = fixture.output.appending(path: "Frame.jpg")
        if keepBoth { try Data([4]).write(to: existing) }
        let identity = try #require(FolderScanRootIdentity.identity(at: fixture.output))
        let prepared = try await PhotoDropPlan.prepare(.files(order), staged: [], move: false,
                                                       destination: fixture.output, identity: identity)
        let drop = try #require(prepared)
        let operations = try FileOperations(journalURL: fixture.journal)
        let preview = try await operations.previewPhotoTransfer(groups: drop.groups, destination: fixture.output)
        #expect(preview.conflicts.map(\.filename) == (keepBoth ? ["Frame.jpg"] : []))
        let accepted = try await operations.confirmPhotoTransfer(preview, choices: preview.keepBothChoices,
                                                                 finderOrder: order)
        let plan = try #require(accepted)
        let result = try await operations.run(jobID: plan.id)
        try #require(result.isComplete)
        let stem = keepBoth ? "Frame copy" : "Frame"
        let copied = try #require(try PhotoLibrary.currentCapture(containing: fixture.output.appending(path: stem + ".jpg")))
        #expect(copied.files.map(\.name) == [stem + ".jpg", stem + ".jpg.xmp"])
        let names = order.map { $0 == tiff ? "Frame.tif" : ($0 == jpeg ? stem + ".jpg" : stem + ".jpg.xmp") }
        #expect(result.items.map(\.destination.lastPathComponent) == names)
        if keepBoth { #expect(try Data(contentsOf: existing) == Data([4])) }
    }

    @Test(arguments: [false, true])
    func trashLeavesUnassignedXMPEvenWhenBothPhotographsAreRemoved(both: Bool) async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let jpeg = try fixture.makeFile("Photo.jpg", bytes: Data([1]))
        let tiff = try fixture.makeFile("Photo.tif", bytes: Data([2]))
        let xmp = try fixture.makeFile("Photo.xmp", bytes: Data([3]))
        let photos = try (both ? [tiff, jpeg] : [tiff]).map { try #require(try PhotoLibrary.currentCapture(containing: $0)) }
        let operations = try FileOperations(journalURL: fixture.journal)
        let result = try await operations.movePhotosToTrash(photos, under: fixture.source, expectedRoot: nil) { url in
            let destination = fixture.output.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: destination)
            return destination
        }
        #expect(result.failure == nil)
        #expect(result.receipts.map(\.original) == (both ? [tiff, jpeg] : [tiff]))
        #expect(try Data(contentsOf: xmp) == Data([3]))
        if !both { #expect(try Data(contentsOf: jpeg) == Data([1])) }
    }

    @Test(arguments: [false, true])
    func sameNameJPEGAndTIFFCanBeCopiedTogetherOrRenamedSeparately(existingXMP: Bool) async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let jpeg = try fixture.makeFile("Photo.jpg", bytes: Data([1]))
        let tiff = try fixture.makeFile("Photo.tif", bytes: Data([2]))
        let sidecar = fixture.source.appending(path: "Photo.xmp")
        if existingXMP { try Data([3]).write(to: sidecar) }
        let operations = try FileOperations(journalURL: fixture.journal)
        let plan = try await operations.planCopy(groups: [[jpeg], [tiff]], primary: fixture.output)
        #expect(try await operations.run(jobID: plan.id).isComplete)
        #expect(try Data(contentsOf: fixture.output.appending(path: "Photo.jpg")) == Data([1]))
        #expect(try Data(contentsOf: fixture.output.appending(path: "Photo.tif")) == Data([2]))

        let photo = try #require(try PhotoLibrary.currentCapture(containing: jpeg))
        let rename = try await operations.previewRename(captures: [photo], recipe: .init(prefix: "", exactStem: "Renamed"))
        _ = try await operations.confirmRename(rename, captures: [photo])
        #expect(try await operations.run(jobID: rename.id).isComplete)
        #expect(try Data(contentsOf: fixture.source.appending(path: "Renamed.jpg")) == Data([1]))
        #expect(try Data(contentsOf: tiff) == Data([2]))
        if existingXMP { #expect(try Data(contentsOf: sidecar) == Data([3])) }
    }

    @Test func developedSidecarsKeepTheirFullNamesDuringCopyAndRename() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let names = ["Frame.NEF", "Frame.jpg", "Frame.xmp", "Frame.acr", "Frame.tif", "Frame.tif.xmp",
                     "Frame.HEIC", "Frame.HEIC.XMP", "Frame.png", "Frame.png.xmp"]
        for name in names { _ = try fixture.makeFile(name, bytes: Data(name.utf8)) }
        let photos = try ["Frame.NEF", "Frame.tif", "Frame.HEIC", "Frame.png"].map { name in
            try #require(try PhotoLibrary.currentCapture(containing: fixture.source.appending(path: name)))
        }
        let operations = try FileOperations(journalURL: fixture.journal)
        let groups = photos.map { PhotoCopyGroup(files: $0.files.map(\.url), outputStem: "Copy", reviewedCapture: $0) }
        let preview = try await operations.previewPhotoCopy(groups: groups, destination: fixture.output, conflicts: .fail)
        let job = try await operations.confirmPhotoCopy(preview, after: nil)
        #expect(try await operations.run(jobID: job.id).isComplete)
        for name in names {
            let copy = fixture.output.appending(path: name.replacingOccurrences(of: "Frame.", with: "Copy."))
            #expect(try Data(contentsOf: copy) == Data(name.utf8))
        }
        let rename = try await operations.previewRename(captures: [photos[1]], recipe: .init(prefix: "", exactStem: "Renamed"))
        _ = try await operations.confirmRename(rename, captures: [photos[1]])
        #expect(try await operations.run(jobID: rename.id).isComplete)
        let renamed = try #require(try PhotoLibrary.currentCapture(containing: fixture.source.appending(path: "Renamed.tif")))
        #expect(renamed.files.map(\.url.lastPathComponent) == ["Renamed.tif", "Renamed.tif.xmp"])
        #expect(try Data(contentsOf: renamed.sidecar) == Data("Frame.tif.xmp".utf8))
        #expect(try PhotoLibrary.currentCompanions(of: [photos[0], photos[2], photos[3]]) == [photos[0], photos[2], photos[3]])
    }

    @Test func interruptedCopyKeepsUntouchedFilesUnattemptedWhenVolumeDisappears() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let first = try fixture.makeFile("One.JPG", bytes: Data([1]))
        let second = try fixture.makeFile("Two.JPG", bytes: Data([2]))
        let away = fixture.root.appending(path: "Disconnected", directoryHint: .isDirectory)
        let operations = try FileOperations(journalURL: fixture.journal) { item, checkpoint in
            guard item.group == 0, case .beforePublish = checkpoint else { return }
            try FileManager.default.moveItem(at: fixture.output, to: away)
            throw CocoaError(.fileWriteUnknown)
        }
        let plan = try await operations.planCopy(groups: [[first], [second]], primary: fixture.output)
        let result = try await operations.run(jobID: plan.id)
        #expect(result.items.map(\.outcome) == [.uncertain, .unattempted])
        #expect(!FileManager.default.fileExists(atPath: away.appending(path: "Two.JPG").path))
        try await expectSealed(operations, jobID: plan.id)
    }

    @Test func interruptedRenamePreservesPublishedChangesWhenTheSourceReturns() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let first = try fixture.makeFile("One.JPG", bytes: Data([1]))
        let second = try fixture.makeFile("Two.JPG", bytes: Data([2]))
        let third = try fixture.makeFile("Three.JPG", bytes: Data([3]))
        let away = fixture.root.appending(path: "Disconnected", directoryHint: .isDirectory)
        let operations = try FileOperations(journalURL: fixture.journal) { item, checkpoint in
            guard item.group == 1, case .beforePublish = checkpoint else { return }
            try FileManager.default.moveItem(at: fixture.source, to: away)
            throw CocoaError(.fileNoSuchFile)
        }
        let job = try await operations.planRename(groups: [[first], [second], [third]], recipe: .init(prefix: "New"))
        let failed = try await operations.runReportingProgress(jobID: job.id, stageBeforePublishing: true) { _ in }.job
        #expect(!failed.isComplete && !failed.wasReversed)
        #expect(failed.items.map(\.outcome) == [.verified, .uncertain, .unattempted])
        #expect(failed.completedCount == 1)
        #expect(try Data(contentsOf: away.appending(path: "New0001.JPG")) == Data([1]))
        let reopened = try FileOperations(journalURL: fixture.journal)
        do {
            _ = try await reopened.run(jobID: job.id)
            Issue.record("A failed batch must never be resumed.")
        } catch FileOperationError.invalidRecipe {}
        let manager = FileManager.default
        try manager.createDirectory(at: fixture.source, withIntermediateDirectories: false)
        let other = try fixture.makeFile("New0001.JPG", bytes: Data([9]))
        let blocked = try await reopened.recoverPhotoBatches()
        #expect(blocked.isEmpty)
        #expect(try Data(contentsOf: other) == Data([9]))
        try manager.removeItem(at: other)
        try manager.removeItem(at: fixture.source)
        try manager.moveItem(at: away, to: fixture.source)
        let restored = try await reopened.recoverPhotoBatches()
        #expect(restored.isEmpty)
        #expect(try Data(contentsOf: fixture.source.appending(path: "New0001.JPG")) == Data([1]))
        #expect(try Data(contentsOf: second) == Data([2]))
        #expect(try manager.contentsOfDirectory(atPath: fixture.source.path).sorted() == ["New0001.JPG", "Three.JPG", "Two.JPG"])
        #expect(try await reopened.recoverPhotoBatches().isEmpty)
        #expect(try await reopened.unfinishedJobs(kind: .rename).isEmpty)
    }

    @Test func moveToTrashRejectsANewPairedImageBeforeMovingAnyFiles() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let first = try fixture.makeFile("First.NEF", bytes: Data([1]))
        let second = try fixture.makeFile("Second.JPG", bytes: Data([2]))
        let reviewed = try [first, second].map { url in
            try #require(try PhotoLibrary.currentCapture(containing: url))
        }
        let companion = try fixture.makeFile("Second.NEF", bytes: Data([3]))
        let operations = try FileOperations(journalURL: fixture.journal)
        do {
            _ = try await operations.movePhotosToTrash(
                reviewed, under: fixture.source, expectedRoot: FolderScanRootIdentity.identity(at: fixture.source)
            )
            Issue.record("Expected new companion to block moving the selection to the Trash.")
        } catch FileOperationError.changed(let url) {
            #expect(url == second)
        }
        #expect(try [first, second, companion].map { try Data(contentsOf: $0) } == [Data([1]), Data([2]), Data([3])])
    }

    @Test(arguments: ["lost receipt", "replacement", "stop", "stop after last"])
    func photoTrashAccountsForEachFileAtTheFirstInterruption(_ scenario: String) async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let files = try ["A.JPG", "B.JPG", "C.JPG"].map { try fixture.makeFile($0, bytes: Data([1])) }
        let captures = try files.map { try #require(try PhotoLibrary.currentCapture(containing: $0)) }
        let operations = try FileOperations(journalURL: fixture.journal)
        let result = try await Task {
            try await operations.movePhotosToTrash(captures, under: fixture.source, expectedRoot: nil) { url in
                let destination = fixture.output.appendingPathComponent(url.lastPathComponent)
                try FileManager.default.moveItem(at: url, to: destination)
                switch (url.lastPathComponent, scenario) {
                case ("A.JPG", "replacement"): try Data([9]).write(to: files[1], options: .atomic)
                case ("B.JPG", "lost receipt"): throw CocoaError(.fileWriteUnknown)
                case ("A.JPG", "stop"), ("C.JPG", "stop after last"): withUnsafeCurrentTask { $0?.cancel() }
                default: break
                }
                return destination
            }
        }.value
        let expected: [OperationOutcome] = switch scenario {
        case "lost receipt": [.verified, .uncertain, .unattempted]
        case "replacement": [.verified, .failed, .unattempted]
        case "stop": [.verified, .unattempted, .unattempted]
        default: [.verified, .verified, .verified]
        }
        #expect(result.failure != nil)
        #expect(result.stopped == scenario.hasPrefix("stop"))
        #expect(files.indices.map { result.outcome(at: $0) } == expected)
        #expect(result.receipts.count == expected.count { $0 == .verified })
        if scenario != "stop after last" { #expect(try Data(contentsOf: files[2]) == Data([1])) }
        if scenario == "replacement" { #expect(try Data(contentsOf: files[1]) == Data([9])) }
        if scenario == "lost receipt" { #expect(try Data(contentsOf: fixture.output.appending(path: "B.JPG")) == Data([1])) }
    }

    @Test func moveToTrashMovesTheReviewedPairAndSidecar() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let stem = "FrameReviewPhotoTrash-\(UUID())"
        let pair = try ["NEF", "JPG", "xmp"].enumerated().map { index, suffix in
            try fixture.makeFile("\(stem).\(suffix)", bytes: Data([UInt8(index)]))
        }
        let other = try fixture.makeFile("Other.JPG", bytes: Data([9]))
        let manager = FileManager.default
        let trash = try manager.url(for: .trashDirectory, in: .userDomainMask, appropriateFor: pair[0], create: false)
        let trashed = pair.map { trash.appendingPathComponent($0.lastPathComponent) }
        defer {
            for file in trashed where manager.fileExists(atPath: file.path) { try? manager.removeItem(at: file) }
        }
        let reviewed = try #require(try PhotoLibrary.currentCapture(containing: pair[0]))
        let operations = try FileOperations(journalURL: fixture.journal)
        let result = try await operations.movePhotosToTrash(
            [reviewed], under: fixture.source, expectedRoot: FolderScanRootIdentity.identity(at: fixture.source)
        )
        #expect(result.failure == nil)
        #expect(result.movedFileCount == 3)
        #expect(pair.allSatisfy { !manager.fileExists(atPath: $0.path) })
        #expect(try trashed.map { try Data(contentsOf: $0) } == [Data([0]), Data([1]), Data([2])])
        #expect(try Data(contentsOf: other) == Data([9]))
    }

    @Test(arguments: [false, true])
    func interruptedHistoryRenameRecordsTheSplitAndCannotRunAgain(_ externalEdit: Bool) async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let one = try fixture.makeFile("First.NEF", bytes: Data([1]))
        let modification = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: modification], ofItemAtPath: one.path)
        let companion = try fixture.makeFile("First.xmp", bytes: Data([2]))
        let two = try fixture.makeFile("Second.JPG", bytes: Data([3]))
        let operations = try FileOperations(journalURL: fixture.journal) { item, checkpoint in
            if item.destination == one, case .afterPublish = checkpoint {
                if externalEdit {
                    // Keep the inode, size and mtime. The exact publication receipt still detects the edit.
                    let writer = try FileHandle(forWritingTo: one)
                    try writer.write(contentsOf: Data([9]))
                    try writer.close()
                    try FileManager.default.setAttributes([.modificationDate: modification], ofItemAtPath: one.path)
                }
                throw InjectedInterruption.stop
            }
        }
        let forward = try await operations.planRename(groups: [[one, companion], [two]], recipe: .init(prefix: "Rename"))
        let sources = try await operations.fileHistorySources(for: forward)
        let changed = try await operations.run(jobID: forward.id)
        let receipt = try await operations.fileHistoryReceipt(for: changed, renameSources: sources)
        let jobID = UUID()
        do {
            _ = try await operations.replayFileHistory(receipt, direction: .undo, jobID: jobID, progress: { _ in })
            Issue.record("Expected the verification failure to stop the reversal.")
        } catch let failure as FileHistoryReplayFailure {
            #expect(failure.files.map(\.outcome) == [externalEdit ? .uncertain : .moved, .unchanged, .unchanged])
            #expect(failure.files.first?.destination == one)
            #expect(failure.files.first?.source == changed.items.first?.destination)
            #expect(!failure.stopped)
            #expect(failure.verifiedRenames == nil)
        }
        #expect(try Data(contentsOf: one) == Data([externalEdit ? 9 : 1]))
        #expect(!FileManager.default.fileExists(atPath: companion.path))
        #expect(!FileManager.default.fileExists(atPath: two.path))
        let reopened = try FileOperations(journalURL: fixture.journal)
        #expect(try await reopened.job(id: jobID)?.items.map(\.status) == [.failed, .pending, .pending])
        #expect(try await reopened.job(id: jobID)?.items.first?.outcome == (externalEdit ? .uncertain : .verified))
        #expect(try await reopened.unfinishedJobs().isEmpty)
        await #expect(throws: FileOperationError.self) {
            _ = try await reopened.run(jobID: jobID)
        }
        #expect(!FileManager.default.fileExists(atPath: companion.path))
        #expect(!FileManager.default.fileExists(atPath: two.path))
    }

    @Test(arguments: [false, true])
    func partialHistoryRenameCanReverseJustTheVerifiedChange(_ stop: Bool) async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let one = try fixture.makeFile("First.JPG", bytes: Data([1]))
        let two = try fixture.makeFile("Second.JPG", bytes: Data([2]))
        let worker = try FileOperations(journalURL: fixture.journal) { item, checkpoint in
            if item.destination == one, case .afterPublish = checkpoint {
                if !stop { throw InjectedInterruption.stop }
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        let job = try await worker.planRename(groups: [[one], [two]], recipe: .init(prefix: "Rename"))
        let sources = try await worker.fileHistorySources(for: job)
        let renamed = try await worker.run(jobID: job.id)
        let receipt = try await worker.fileHistoryReceipt(for: renamed, renameSources: sources)
        let undo = Task { try await worker.replayFileHistory(receipt, direction: .undo, jobID: UUID(), progress: { _ in }) }
        do {
            _ = try await undo.value
            Issue.record("Expected the reversal to end before the second rename.")
        } catch let failure as FileHistoryReplayFailure {
            #expect(failure.stopped == stop)
            #expect(failure.files.map(\.outcome) == [.moved, .unchanged])
            let partial = try #require(failure.verifiedRenames)
            #expect(partial.members.map(\.original.url) == [one])
            let result = try await worker.replayFileHistory(partial, direction: .redo, jobID: UUID(), progress: { _ in })
            #expect(result.job.completedCount == 1)
            #expect(try Data(contentsOf: renamed.items[0].destination) == Data([1]))
            #expect(try Data(contentsOf: renamed.items[1].destination) == Data([2]))
        }
    }

    @Test(arguments: ["unchanged", "changed", "new"])
    func partialRenameReunitesOnlyTheOriginalMembers(_ condition: String) async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let single = try fixture.makeFile("First.JPG", bytes: Data([1]))
        let raw = try fixture.makeFile("Second.NEF", bytes: Data([2]))
        let sidecar = try fixture.makeFile("Second.xmp", bytes: Data([3]))
        let worker = try FileOperations(journalURL: fixture.journal) { item, checkpoint in
            if item.source == sidecar, case .beforePublish = checkpoint { throw InjectedInterruption.stop }
        }
        let plan = try await worker.planRename(groups: [[single], [raw, sidecar]], recipe: .init(prefix: "New"))
        let sources = try await worker.fileHistorySources(for: plan)
        let renamed = try await worker.run(jobID: plan.id)
        try #require(renamed.items.map(\.status) == [.complete, .complete, .failed])
        let receipt = try await worker.fileHistoryReceipt(for: renamed, renameSources: sources)
        #expect(receipt.members.map(\.original.url) == [single, raw])
        if condition != "unchanged" {
            if condition == "changed" { try Data([4]).write(to: sidecar, options: .atomic) }
            else { _ = try fixture.makeFile("Second.acr", bytes: Data([5])) }
            await #expect(throws: FileHistoryReplayFailure.self) {
                _ = try await worker.replayFileHistory(receipt, direction: .undo, jobID: UUID(), progress: { _ in })
            }
            #expect(try Data(contentsOf: renamed.items[0].destination) == Data([1]))
            #expect(try Data(contentsOf: renamed.items[1].destination) == Data([2]))
            #expect(try Data(contentsOf: sidecar) == Data([condition == "changed" ? 4 : 3]))
            return
        }
        var reversed = try await worker.replayFileHistory(receipt, direction: .undo, jobID: UUID(), progress: { _ in }).receipt
        #expect(try Data(contentsOf: single) == Data([1]))
        #expect(try Data(contentsOf: raw) == Data([2]))
        #expect(try Data(contentsOf: sidecar) == Data([3]))
        reversed.excludeRepairedGroups()
        #expect(reversed.members.map(\.original.url) == [single])
        _ = try await worker.replayFileHistory(reversed, direction: .redo, jobID: UUID(), progress: { _ in })
        #expect(try Data(contentsOf: raw) == Data([2]))
    }

    private func changeStatusTime(_ url: URL) throws {
        let before = try FileVersion.read(url)
        let permissions = try #require(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)
        try FileManager.default.setAttributes([.posixPermissions: permissions.intValue ^ 0o100], ofItemAtPath: url.path)
        let after = try FileVersion.read(url)
        try #require(after.changed != before.changed && after.matchesAfterRename(before))
    }

    @Test func stoppedRepeatTrashRejoinsTheLastVerifiedPair() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let name = UUID().uuidString
        let raw = try fixture.makeFile(name + ".ARW", bytes: Data([1]))
        let jpeg = try fixture.makeFile(name + ".jpg", bytes: Data([2]))
        let pair = try #require(try PhotoLibrary.currentCapture(containing: raw))
        let service = try FileOperations(journalURL: fixture.journal)
        let removed = try await service.movePhotosToTrash([pair], under: fixture.source, expectedRoot: nil) { url in
            let moved = fixture.output.appending(path: url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: moved)
            return moved
        }
        let redo = try await service.reverseLocations(removed.receipts) { _ in }
        try #require(redo.count == 2)
        try changeStatusTime(redo[1].original)
        let task = Task {
            try await service.reverseLocations(redo) { _ in withUnsafeCurrentTask { $0?.cancel() } }
        }
        do {
            _ = try await task.value
            Issue.record("Expected Stop after one file")
        } catch let partial as LocationReplayFailure {
            defer { for receipt in partial.verified { if let trash = receipt.trash { try? FileManager.default.removeItem(at: trash) } } }
            try #require(partial.stopped && partial.verified.count == 1)
            _ = try await service.reverseLocations(partial.verified) { _ in }
        }
        #expect(try Data(contentsOf: raw) == Data([1]))
        #expect(try Data(contentsOf: jpeg) == Data([2]))
    }

    @Test func trashHistoryAcceptsStatusChangesWithoutOverwritingAnOccupiedName() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let original = try fixture.makeFile("\(UUID()).JPG", bytes: Data([1]))
        let directory = try JobDirectory(url: fixture.source, writable: true)
        let receipt = FileLocationReceipt(original: original, folder: directory, version: try FileVersion.read(original))
        let operations = try FileOperations(journalURL: fixture.journal)
        try changeStatusTime(original)
        let restore = try await operations.reverseLocations([receipt]) { _ in }
        let trash = try #require(restore.first?.trash)
        defer { try? FileManager.default.removeItem(at: trash) }
        try changeStatusTime(trash)
        try Data([2]).write(to: original)
        await #expect(throws: FileOperationError.self) {
            _ = try await operations.reverseLocations(restore) { _ in Issue.record("Overwrote another file") }
        }
        #expect(try Data(contentsOf: original) == Data([2]))
        #expect(try Data(contentsOf: trash) == Data([1]))
        try FileManager.default.removeItem(at: original)
        _ = try await operations.reverseLocations(restore) { _ in }
        #expect(try Data(contentsOf: original) == Data([1]))
    }

    @Test(arguments: [false, true])
    func copyHistoryDistinguishesStatusChangesFromEditsWithRestoredDates(inTrash: Bool) async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let source = try fixture.makeFile("\(UUID()).JPG", bytes: Data([1]))
        let modified = Date(timeIntervalSince1970: 1_000_000_000)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: source.path)
        let operations = try FileOperations(journalURL: fixture.journal)
        let plan = try await operations.planCopy(groups: [[source]], primary: fixture.output)
        let copy = try await operations.run(jobID: plan.id)
        let output = try #require(copy.items.first?.destination)
        try changeStatusTime(output)
        let undo = try await operations.copyLocations(for: copy.id)
        let redo = try await operations.reverseLocations(undo) { _ in }
        let trash = try #require(redo.first?.trash)
        defer { try? FileManager.default.removeItem(at: trash) }
        try changeStatusTime(trash)
        let receipts = try await inTrash ? redo : operations.reverseLocations(redo) { _ in }
        let edited = inTrash ? trash : output
        let before = try FileVersion.read(edited)
        let writer = try FileHandle(forWritingTo: edited)
        try writer.write(contentsOf: Data([2]))
        try writer.close()
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: edited.path)
        try #require(try FileVersion.read(edited).matchesAfterRename(before))
        await #expect(throws: FileOperationError.self) {
            _ = try await operations.reverseLocations(receipts) { _ in Issue.record("Moved a changed copy") }
        }
        #expect(try Data(contentsOf: source) == Data([1]))
        #expect(try Data(contentsOf: edited) == Data([2]))
        #expect(FileManager.default.fileExists(atPath: output.path) == !inTrash)

        // Undoing a later metadata edit can restore those same edited bytes
        // on a new inode. That still isn't the copy Slug originally wrote.
        if !inTrash {
            let prior = try #require(PhotoFile(url: output, kind: .raster))
            try Data([2]).write(to: output, options: .atomic)
            let restored = try #require(PhotoFile(url: output, kind: .raster))
            await #expect(throws: FileOperationError.self) {
                _ = try await operations.reverseLocations(receipts, restored: [output: (prior, restored)]) { _ in
                    Issue.record("Moved the edit that metadata Undo restored")
                }
            }
            #expect(try Data(contentsOf: output) == Data([2]))
        }
    }

    @Test func historyRenameRestoresEveryCompanionAndReplaysWithNewProof() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let image = try fixture.makeFile("Frame.NEF", bytes: Data([1]))
        let sidecar = try fixture.makeFile("Frame.xmp", bytes: Data([2]))
        let operations = try FileOperations(journalURL: fixture.journal)
        let forward = try await operations.planRename(groups: [[image, sidecar]], recipe: .init(prefix: "Rename"))
        let sources = try await operations.fileHistorySources(for: forward)
        let changed = try await operations.run(jobID: forward.id)
        let receipt = try await operations.fileHistoryReceipt(for: changed, renameSources: sources)
        try changeStatusTime(changed.items[0].destination)
        let (undone, rebound) = try await operations.replayFileHistory(receipt, direction: .undo, jobID: UUID(), progress: { _ in })
        #expect(undone.isComplete)
        #expect(try Data(contentsOf: image) == Data([1]))
        #expect(try Data(contentsOf: sidecar) == Data([2]))
        try changeStatusTime(sidecar)
        let (redone, _) = try await operations.replayFileHistory(rebound, direction: .redo, jobID: UUID(), progress: { _ in })
        #expect(redone.isComplete)
        for (index, member) in rebound.members.enumerated() {
            #expect(try Data(contentsOf: member.moved.url) == Data([UInt8(index + 1)]))
            #expect(!FileManager.default.fileExists(atPath: member.original.url.path))
        }
    }

    @Test func caseOnlyRenameSupportsUndoAndRedoForEveryMember() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let image = try fixture.makeFile("Portrait.JPG", bytes: Data([1]))
        _ = try fixture.makeFile("Portrait.xmp", bytes: Data([2]))
        let capture = try #require(try PhotoLibrary.currentCapture(containing: image))
        let interrupted = try FileOperations(journalURL: fixture.journal)
        let preview = try await interrupted.previewRename(captures: [capture], recipe: .init(prefix: "", exactStem: "portrait"))
        let sources = try await interrupted.fileHistorySources(for: preview)
        try await interrupted.confirmRename(preview)
        // Verify history for the entire case-only rename in a single submission.

        let operations = try FileOperations(journalURL: fixture.journal)
        let renamed = try await operations.run(jobID: preview.id)
        try #require(renamed.isComplete)
        func leaves() throws -> Set<String> { Set(try FileManager.default.contentsOfDirectory(atPath: fixture.source.path)) }
        #expect(try leaves() == ["portrait.JPG", "portrait.xmp"])
        let receipt = try await operations.fileHistoryReceipt(for: renamed, renameSources: sources)
        let (_, undone) = try await operations.replayFileHistory(receipt, direction: .undo, jobID: UUID(), progress: { _ in })
        #expect(try leaves() == ["Portrait.JPG", "Portrait.xmp"])
        _ = try await operations.replayFileHistory(undone, direction: .redo, jobID: UUID(), progress: { _ in })
        #expect(try leaves() == ["portrait.JPG", "portrait.xmp"])
        #expect(try Data(contentsOf: fixture.source.appending(path: "portrait.JPG")) == Data([1]))
        #expect(try Data(contentsOf: fixture.source.appending(path: "portrait.xmp")) == Data([2]))
    }

    @Test func batchRenameRejectsAHiddenPrefixBeforePublishing() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let original = try fixture.makeFile("Portrait.JPG", bytes: Data([42]))
        let operations = try FileOperations(journalURL: fixture.journal)
        await #expect(throws: FileOperationError.self) {
            try await operations.planRename(groups: [[original]], recipe: .init(prefix: ".Job"))
        }
        #expect(try Data(contentsOf: original) == Data([42]))
        #expect(try await operations.jobs().isEmpty)
    }

    @Test(arguments: [false, true])
    func moveReusesVerifiedCopiesAndUndoKeepsEarlierCopies(_ allAlreadyPresent: Bool) async throws {
        let fixture = try OperationFixture()
        let stem = "FrameReviewExistingMove-\(UUID())"
        defer {
            if let trash = try? FileManager.default.url(for: .trashDirectory, in: .userDomainMask,
                                                        appropriateFor: fixture.output, create: false),
               let files = try? FileManager.default.contentsOfDirectory(at: trash, includingPropertiesForKeys: nil) {
                for file in files where file.lastPathComponent.hasPrefix(stem) {
                    try? FileManager.default.removeItem(at: file)
                }
            }
            fixture.cleanUp()
        }
        let extensions = ["ARW", "HIF", "xmp"]
        let bytes = [Data([1]), Data([2]), Data([3])]
        let originals = try zip(extensions, bytes).map { suffix, data in
            try fixture.makeFile("\(stem).\(suffix)", bytes: data)
        }
        let outputs = originals.map { fixture.output.appending(path: $0.lastPathComponent) }
        let earlierCopies = allAlreadyPresent ? Array(outputs.indices) : [0]
        for index in earlierCopies { try bytes[index].write(to: outputs[index]) }
        let earlierRevisions = try earlierCopies.map { index in
            let kind = try #require(PhotoFile.Kind.from(extension: extensions[index]))
            return try #require(PhotoFile(url: outputs[index], kind: kind))
        }

        let operations = try FileOperations(journalURL: fixture.journal)
        let preview = try await operations.previewPhotoCopy(groups: [PhotoCopyGroup(files: originals)], destination: fixture.output,
                                                            conflicts: .unique)
        #expect(preview.alreadyPresentFileCount == earlierCopies.count)
        let plan = try await operations.confirmPhotoCopy(preview, after: nil)
        let copied = try await operations.run(jobID: plan.id)
        try #require(copied.isComplete)
        let receipt = try await operations.fileHistoryReceipt(for: copied)
        #expect(receipt.relocatedCaptureGroups.isEmpty)
        try await operations.trashVerifiedCopySources(copied)
        #expect(originals.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })

        let (undone, restored) = try await operations.replayFileHistory(receipt, direction: .undo, jobID: UUID(), progress: { _ in })
        #expect(undone.isComplete)
        for index in originals.indices {
            #expect(try Data(contentsOf: originals[index]) == bytes[index])
            #expect(FileManager.default.fileExists(atPath: outputs[index].path) == earlierCopies.contains(index))
        }
        #expect(earlierRevisions.allSatisfy { $0.isCurrent() })

        try changeStatusTime(originals[0])
        let (redone, _) = try await operations.replayFileHistory(restored, direction: .redo, jobID: UUID(), progress: { _ in })
        #expect(redone.isComplete)
        #expect(originals.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        #expect(earlierRevisions.allSatisfy { $0.isCurrent() })
        #expect(try outputs.map { try Data(contentsOf: $0) } == bytes)
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: fixture.output.path)) == Set(outputs.map(\.lastPathComponent)))
    }

    @Test func moveRejectsAChangedExistingCopyBeforeRetiringOriginals() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let image = try fixture.makeFile("Frame.ARW", bytes: Data([1]))
        let sidecar = try fixture.makeFile("Frame.xmp", bytes: Data([2]))
        let outputImage = fixture.output.appending(path: image.lastPathComponent)
        let outputSidecar = fixture.output.appending(path: sidecar.lastPathComponent)
        try Data([1]).write(to: outputImage)
        try Data([2]).write(to: outputSidecar)

        let operations = try FileOperations(journalURL: fixture.journal)
        let preview = try await operations.previewPhotoCopy(groups: [PhotoCopyGroup(files: [image, sidecar])],
                                                            destination: fixture.output, conflicts: .unique)
        let plan = try await operations.confirmPhotoCopy(preview, after: nil)
        let copied = try await operations.run(jobID: plan.id)
        try #require(copied.isComplete)
        _ = try await operations.fileHistoryReceipt(for: copied)
        try Data([9]).write(to: outputSidecar, options: .atomic)

        do {
            try await operations.trashVerifiedCopySources(copied)
            Issue.record("Expected the altered destination to block source retirement.")
        } catch FileOperationError.changed(let path) {
            #expect(path == outputSidecar)
        }
        #expect(try Data(contentsOf: image) == Data([1]))
        #expect(try Data(contentsOf: sidecar) == Data([2]))
        #expect(try Data(contentsOf: outputSidecar) == Data([9]))
    }

    @Test func photoMoveReviewsIdenticalNamesAndKeepBothNumbersTheEntireCapture() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let originals = try ["ARW", "HIF", "xmp"].map { try fixture.makeFile("Frame.\($0)", bytes: Data($0.utf8)) }
        for original in originals { try FileManager.default.copyItem(at: original, to: fixture.output.appending(path: original.lastPathComponent)) }
        let earlierCopy = fixture.output.appending(path: "Frame copy.xmp")
        try Data([9]).write(to: earlierCopy)
        let skipped = try fixture.makeFile("Skip.JPG", bytes: Data([1]))
        let existingSkipped = fixture.output.appending(path: skipped.lastPathComponent)
        try Data([2]).write(to: existingSkipped)

        let operations = try FileOperations(journalURL: fixture.journal)
        let preview = try await operations.previewPhotoTransfer(groups: [.init(files: originals), .init(files: [skipped])],
                                                             destination: fixture.output)
        #expect(preview.conflicts.map(\.filename) == ["Frame.ARW", "Skip.JPG"])
        #expect(try await operations.jobs().isEmpty)
        let plan = try #require(try await operations.confirmPhotoTransfer(preview, choices: [0: .keepBoth, 1: .skip]))
        #expect(plan.items.map(\.destination.lastPathComponent) == ["Frame copy 2.ARW", "Frame copy 2.HIF", "Frame copy 2.xmp"])
        let written = try await operations.runReportingProgress(jobID: plan.id) { _ in }.job
        #expect(written.isComplete)
        for item in written.items { #expect(try Data(contentsOf: item.destination) == Data(contentsOf: item.source)) }
        #expect(try Data(contentsOf: earlierCopy) == Data([9]))
        #expect(try Data(contentsOf: existingSkipped) == Data([2]))
        #expect(try Data(contentsOf: skipped) == Data([1]))
    }

    @Test func photoMoveWithAnExtraDestinationCompanionCanSkipWithoutWriting() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let image = try fixture.makeFile("Frame.ARW", bytes: Data([1]))
        let sidecar = fixture.output.appending(path: "Frame.xmp")
        try Data([2]).write(to: sidecar)
        let operations = try FileOperations(journalURL: fixture.journal)
        let preview = try await operations.previewPhotoTransfer(groups: [.init(files: [image])], destination: fixture.output)
        let conflict = try #require(preview.conflicts.first)
        guard case .companionDestinationConflict(_, let existing) = conflict.replacementBlock else {
            Issue.record("Expected a destination-only companion to prevent Replace.")
            return
        }
        #expect(existing == sidecar)
        #expect(try await operations.confirmPhotoTransfer(preview, choices: [conflict.id: .skip]) == nil)
        #expect(try await operations.jobs().isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.output.path) == [sidecar.lastPathComponent])
    }

    @Test func photoMoveReplaceRejectsAnEditAfterApprovalBeforePublishing() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let source = try fixture.makeFile("Frame.ARW", bytes: Data([1]))
        let target = fixture.output.appending(path: source.lastPathComponent)
        try Data([2]).write(to: target)
        let operations = try FileOperations(journalURL: fixture.journal) { item, checkpoint in
            if item.destination == target, case .beforePublish = checkpoint { try Data([3]).write(to: target, options: .atomic) }
        }
        let preview = try await operations.previewPhotoTransfer(groups: [.init(files: [source])], destination: fixture.output)
        let plan = try #require(try await operations.confirmPhotoTransfer(preview, choices: [0: .replace]))
        let copy = try await operations.runReportingProgress(jobID: plan.id) { _ in }.job
        #expect(copy.items.map(\.status) == [.failed])
        #expect(try Data(contentsOf: source) == Data([1]))
        #expect(try Data(contentsOf: target) == Data([3]))
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.output.path) == [target.lastPathComponent])
    }

    @Test(arguments: [false, true])
    func photoMoveReplacePreservesTheEarlierCopyThroughPublication(_ interrupted: Bool) async throws {
        let fixture = try OperationFixture()
        let stem = "FrameReviewReplace-\(UUID())"
        let trash = try FileManager.default.url(for: .trashDirectory, in: .userDomainMask, appropriateFor: fixture.output, create: false)
        defer {
            if let files = try? FileManager.default.contentsOfDirectory(at: trash, includingPropertiesForKeys: nil) {
                for file in files where file.lastPathComponent.hasPrefix(stem) { try? FileManager.default.removeItem(at: file) }
            }
            fixture.cleanUp()
        }
        let source = try fixture.makeFile("\(stem).ARW", bytes: Data([1]))
        let sidecar = try fixture.makeFile("\(stem).xmp", bytes: Data([2]))
        let target = fixture.output.appending(path: source.lastPathComponent)
        let targetSidecar = fixture.output.appending(path: sidecar.lastPathComponent)
        try Data([3]).write(to: target)
        try Data([4]).write(to: targetSidecar)
        let operations = try FileOperations(journalURL: fixture.journal) { item, checkpoint in
            if interrupted, item.source == source, case .afterPublish = checkpoint { throw InjectedInterruption.stop }
        }
        let preview = try await operations.previewPhotoTransfer(groups: [.init(files: [source, sidecar])], destination: fixture.output)
        let plan = try #require(try await operations.confirmPhotoTransfer(preview, choices: [0: .replace]))
        let copy = try await operations.runReportingProgress(jobID: plan.id) { _ in }.job
        #expect(try Data(contentsOf: target) == Data([1]))
        if interrupted {
            #expect(copy.items.map(\.status) == [.failed, .pending])
            let backup = try #require(copy.items[0].residualStage)
            #expect(try Data(contentsOf: backup) == Data([3]))
            #expect(try Data(contentsOf: targetSidecar) == Data([4]))
            #expect(try Data(contentsOf: source) == Data([1]))
            #expect(try Data(contentsOf: sidecar) == Data([2]))
        } else {
            try #require(copy.isComplete)
            #expect(try Data(contentsOf: targetSidecar) == Data([2]))
            #expect(try Data(contentsOf: trash.appending(path: target.lastPathComponent)) == Data([3]))
            #expect(try Data(contentsOf: trash.appending(path: targetSidecar.lastPathComponent)) == Data([4]))
            _ = try await operations.fileHistoryReceipt(for: copy)
            try await operations.trashVerifiedCopySources(copy)
            #expect(!FileManager.default.fileExists(atPath: source.path))
            #expect(!FileManager.default.fileExists(atPath: sidecar.path))
            let reopened = try FileOperations(journalURL: fixture.journal)
            let receipts = try await reopened.copyLocations(for: copy.id)
            try #require(receipts.count == 6)
            let redo = try await reopened.reverseLocations(receipts) { _ in }
            #expect(try Data(contentsOf: source) == Data([1]))
            #expect(try Data(contentsOf: sidecar) == Data([2]))
            #expect(try Data(contentsOf: target) == Data([3]))
            #expect(try Data(contentsOf: targetSidecar) == Data([4]))
            _ = try await reopened.reverseLocations(redo) { _ in }
            #expect(!FileManager.default.fileExists(atPath: source.path))
            #expect(!FileManager.default.fileExists(atPath: sidecar.path))
            #expect(try Data(contentsOf: target) == Data([1]))
            #expect(try Data(contentsOf: targetSidecar) == Data([2]))
        }
    }

    @Test func lostRetirementReceiptNeverLetsUndoTrashTheLastCopy() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let stem = UUID().uuidString
        let first = try fixture.makeFile(stem + "-1.JPG", bytes: Data([1]))
        let second = try fixture.makeFile(stem + "-2.JPG", bytes: Data([2]))
        let trash = OSAllocatedUnfairLock(initialState: [URL]())
        defer {
            for url in trash.withLock({ $0 }) where url.lastPathComponent.hasPrefix(stem) {
                try? FileManager.default.removeItem(at: url)
            }
        }
        let operations = try FileOperations(journalURL: fixture.journal) { item, checkpoint in
            if item.source == second, case .afterSourceTrash = checkpoint { throw InjectedInterruption.stop }
        }
        let plan = try await operations.planCopy(groups: [[first], [second]], primary: fixture.output)
        let copy = try await operations.run(jobID: plan.id)
        try #require(copy.isComplete)
        await #expect(throws: InjectedInterruption.self) {
            try await operations.trashVerifiedCopySources(copy) { item in
                if let url = item.trashLocation { trash.withLock { $0.append(url) } }
            }
        }
        let reopened = try FileOperations(journalURL: fixture.journal)
        let receipts = try await reopened.copyLocations(for: copy.id)
        try #require(receipts.count == 2)
        _ = try await reopened.reverseLocations(receipts) { item in
            if let url = item.trash { trash.withLock { $0.append(url) } }
        }
        #expect(try Data(contentsOf: first) == Data([1]))
        #expect(!FileManager.default.fileExists(atPath: second.path))
        #expect(try Data(contentsOf: copy.items[1].destination) == Data([2]))
    }

    @Test func stopDuringTheLastRetirementAndItsUndoKeepsBothReceipts() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let file = try fixture.makeFile("\(UUID()).JPG", bytes: Data([1]))
        let worker = try FileOperations(journalURL: fixture.journal)
        let plan = try await worker.planCopy(groups: [[file]], primary: fixture.output)
        let copy = try await worker.run(jobID: plan.id)
        let destination = try #require(copy.items.first?.destination)
        let moving = Task {
            try await worker.trashVerifiedCopySources(copy) { _ in withUnsafeCurrentTask { $0?.cancel() } }
        }
        await #expect(throws: CancellationError.self) { try await moving.value }
        let receipts = try await worker.copyLocations(for: plan.id)
        try #require(receipts.count == 2)
        #expect(receipts.first?.trash != nil)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(try Data(contentsOf: destination) == Data([1]))
        let undo = Task {
            try await worker.reverseLocations(receipts) { moved in
                if moved.trash != nil { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        do {
            _ = try await undo.value
            Issue.record("Stop during the last move must still stop Undo.")
        } catch let failure as LocationReplayFailure {
            #expect(failure.stopped)
            #expect(failure.verified.map(\.original) == [destination, file])
            #expect(try Data(contentsOf: file) == Data([1]))
            #expect(!FileManager.default.fileExists(atPath: destination.path))
            let moved = try await worker.reverseLocations(failure.verified) { _ in }
            #expect(try Data(contentsOf: destination) == Data([1]))
            #expect(!FileManager.default.fileExists(atPath: file.path))
            // Restore this disposable source so nothing remains in Trash.
            let original = try #require(moved.first { $0.original == file })
            _ = try await worker.reverseLocations([original]) { _ in }
            #expect(try Data(contentsOf: file) == Data([1]))
        }
    }

    @Test func partialRetirementRestoresOnlyProvenSourcesAndPreservesLaterEdits() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let stem = UUID().uuidString
        let first = try fixture.makeFile(stem + "1.JPG", bytes: Data([1]))
        let second = try fixture.makeFile(stem + "2.JPG", bytes: Data([2]))
        let operations = try FileOperations(journalURL: fixture.journal)
        let plan = try await operations.planCopy(groups: [[first], [second]], primary: fixture.output)
        let copy = try await operations.run(jobID: plan.id)
        try #require(copy.isComplete)
        await #expect(throws: FileOperationError.self) {
            try await operations.trashVerifiedCopySources(copy) { member in
                if member.source == first { try? Data([44]).write(to: second, options: .atomic) }
            }
        }
        let reopened = try FileOperations(journalURL: fixture.journal)
        let receipts = try await reopened.copyLocations(for: copy.id)
        try #require(receipts.count == 3)
        let redo = try await reopened.reverseLocations(receipts) { _ in }
        #expect(try Data(contentsOf: first) == Data([1]))
        #expect(try Data(contentsOf: second) == Data([44]))
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.output.path).isEmpty)
        for url in redo.compactMap(\.trash) where url.lastPathComponent.hasPrefix(stem) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    @Test func moveReplayKeepsTheRemainingSourceWhenARestoredCopyChangesMidRetirement() async throws {
        let fixture = try OperationFixture()
        let stem = "FrameReviewUndoRetirement-" + UUID().uuidString
        defer {
            if let trash = try? FileManager.default.url(for: .trashDirectory, in: .userDomainMask,
                                                        appropriateFor: fixture.output, create: false),
               let files = try? FileManager.default.contentsOfDirectory(at: trash, includingPropertiesForKeys: nil) {
                for file in files where file.lastPathComponent.hasPrefix(stem) {
                    try? FileManager.default.removeItem(at: file)
                }
            }
            fixture.cleanUp()
        }
        let first = try fixture.makeFile(stem + "-1.JPG", bytes: Data([1]))
        let second = try fixture.makeFile(stem + "-2.JPG", bytes: Data([2]))
        let movedSecond = fixture.output.appending(path: second.lastPathComponent)
        let operations = try FileOperations(journalURL: fixture.journal)
        let move = try await operations.planCopy(groups: [[first], [second]], primary: fixture.output)
        let copy = try await operations.run(jobID: move.id)
        let receipt = try await operations.fileHistoryReceipt(for: copy)
        try await operations.trashVerifiedCopySources(copy)
        let retirement = OSAllocatedUnfairLock(initialState: Set<UUID>())
        do {
            _ = try await operations.replayFileHistory(receipt, direction: .undo, jobID: UUID(), progress: { _ in }) { item in
                retirement.withLock { _ = $0.insert(item.id) }
                if item.destination == first { try? Data([9]).write(to: second, options: .atomic) }
            }
            Issue.record("Expected the changed copy to stop source retirement.")
        } catch let failure as FileHistoryReplayFailure {
            #expect(failure.files.map(\.outcome) == [.copiedWithSourceAbsent, .uncertain])
        }
        #expect(retirement.withLock { $0.count } == 1)
        #expect(try Data(contentsOf: first) == Data([1]))
        #expect(try Data(contentsOf: second) == Data([9]))
        #expect((try? Data(contentsOf: movedSecond)) == Data([2]))
    }

    @Test(arguments: [false, true])
    func copyStopsAtFirstFailureAndLeavesPublishedFilesUntouched(_ afterPublish: Bool) async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let raw = try fixture.makeFile("Frame.NEF", bytes: Data([1]))
        let jpeg = try fixture.makeFile("Frame.JPG", bytes: Data([2]))
        let sidecar = try fixture.makeFile("Frame.xmp", bytes: Data([3]))
        let later = try fixture.makeFile("Later.JPG", bytes: Data([4]))
        let operations = try FileOperations(journalURL: fixture.journal) { item, checkpoint in
            guard item.source == sidecar else { return }
            switch checkpoint {
            case .afterPublish where afterPublish, .beforePublish where !afterPublish:
                throw InjectedInterruption.stop
            default: break
            }
        }

        let job = try await operations.planCopy(groups: [[raw, jpeg, sidecar], [later]], primary: fixture.output)
        let result = try await operations.runReportingProgress(jobID: job.id) { _ in }
        #expect(result.job.items.map(\.status) == [.complete, .complete, .failed, .pending])
        let recorded = try #require(try await operations.job(id: job.id))
        #expect(recorded.items.map(\.status) == result.job.items.map(\.status))
        #expect(recorded.items[2].error != nil)
        #expect(recorded.items.map(\.outcome) == [.verified, .verified, afterPublish ? .uncertain : .failed, .unattempted])
        #expect(recorded.items.allSatisfy { $0.residualStage == nil })
        let names = try FileManager.default.contentsOfDirectory(atPath: fixture.output.path)
        #expect(Set(names) == Set(afterPublish ? ["Frame.NEF", "Frame.JPG", "Frame.xmp"] : ["Frame.NEF", "Frame.JPG"]))
        let sources = afterPublish ? [raw, jpeg, sidecar] : [raw, jpeg]
        for source in sources {
            let output = fixture.output.appendingPathComponent(source.lastPathComponent)
            #expect(try Data(contentsOf: output) == Data(contentsOf: source))
        }
    }

    @Test func stoppedCopyOnlyOffersVerifiedFilesForUndoAndProtectsLaterEdits() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let first = try fixture.makeFile("First.JPG", bytes: Data([1]))
        let second = try fixture.makeFile("Second.JPG", bytes: Data([2]))
        let operations = try FileOperations(journalURL: fixture.journal) { item, checkpoint in
            if item.source == second, case .afterPublish = checkpoint { throw InjectedInterruption.stop }
        }
        let job = try await operations.planCopy(groups: [[first], [second]], primary: fixture.output)
        let partial = try await operations.run(jobID: job.id)
        #expect(partial.items.map(\.status) == [.complete, .failed])
        let receipts = try await operations.copyLocations(for: job.id)
        #expect(receipts.map(\.original) == [partial.items[0].destination])
        try Data([3]).write(to: partial.items[0].destination, options: .atomic)
        await #expect(throws: FileOperationError.self) {
            _ = try await operations.reverseLocations(receipts) { _ in Issue.record("Moved an external edit") }
        }
        #expect(try Data(contentsOf: partial.items[0].destination) == Data([3]))
        #expect(try Data(contentsOf: partial.items[1].destination) == Data([2]))
    }

    @Test func repeatCopyRejectsAReplacedDestinationBetweenBatches() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let contents = Data([1])
        var groups: [PhotoCopyGroup] = []
        var names: Set<String> = []
        for index in 0..<33 {
            let name = "Frame-\(index).JPG"
            let source = try fixture.makeFile(name, bytes: contents)
            try contents.write(to: fixture.output.appendingPathComponent(name))
            groups.append(PhotoCopyGroup(files: [source]))
            names.insert(name)
        }
        let operations = try FileOperations(journalURL: fixture.journal)
        let preview = try await operations.previewPhotoCopy(groups: groups, destination: fixture.output, conflicts: .review)
        #expect(preview.alreadyPresentFileCount == 33)
        let plan = try await operations.confirmPhotoCopy(preview, after: nil)
        let parked = fixture.root.appendingPathComponent("Original Output", isDirectory: true)
        let result = try await operations.runReportingProgress(jobID: plan.id) { progress in
            guard progress.completedCount == 1, progress.failedCount == 0 else { return }
            #expect(throws: Never.self) {
                try FileManager.default.moveItem(at: fixture.output, to: parked)
                try FileManager.default.createDirectory(at: fixture.output, withIntermediateDirectories: false)
            }
        }

        #expect(result.job.completedCount == 32)
        #expect(result.job.failedCount == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.output.path).isEmpty)
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: parked.path)) == names)
    }

    @Test(arguments: ["ingest", "copy", "rename"], [false, true])
    func stopAtTheLastPublicationKeepsOnlyCompletedFiles(_ command: String, afterPublication: Bool) async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let original = try fixture.makeFile("Frame.JPG", bytes: Data([1]))
        let operations = try FileOperations(journalURL: fixture.journal) { _, checkpoint in
            switch checkpoint {
            case .beforePublish where !afterPublication, .afterPublish where afterPublication:
                withUnsafeCurrentTask { $0?.cancel() }
            default: break
            }
        }
        let plan: FileJob
        switch command {
        case "ingest":
            let preview = try await operations.previewIngest(groups: [IngestGroup(files: [original])], primary: fixture.output)
            plan = try await operations.confirmIngest(preview)
        case "copy":
            let preview = try await operations.previewPhotoCopy(groups: [PhotoCopyGroup(files: [original])],
                                                                 destination: fixture.output, conflicts: .review)
            plan = try await operations.confirmPhotoCopy(preview, after: nil)
        default:
            plan = try await operations.planRename(groups: [[original]], recipe: .init(prefix: "New"))
        }
        let running = Task {
            try await operations.runReportingProgress(jobID: plan.id, stageBeforePublishing: command != "ingest") { _ in }
        }
        await #expect(throws: CancellationError.self) { _ = try await running.value }
        let reopened = try FileOperations(journalURL: fixture.journal)
        let job = try #require(try await reopened.job(id: plan.id))
        #expect(job.items.map(\.outcome) == [afterPublication ? .verified : .unattempted])
        #expect(FileManager.default.fileExists(atPath: job.items[0].destination.path) == afterPublication)
        #expect(FileManager.default.fileExists(atPath: original.path) == (!afterPublication || command != "rename"))
        if command == "ingest" {
            #expect(try await reopened.recoverPhotoBatches().first?.ingestEnding == .stopped)
            try await reopened.finishIngestReport(plan.id)
            #expect(try await reopened.recoverPhotoBatches().isEmpty)
        }
        try await expectSealed(reopened, jobID: plan.id)
    }

    @Test func stoppingCopyRecordsPreviouslyPublishedFilesBeforeReturning() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let first = try fixture.makeFile("First.JPG", bytes: Data([1]))
        let second = try fixture.makeFile("Second.JPG", bytes: Data([2]))
        let interrupted = try fixture.makeFile("Third.JPG", bytes: Data([3]))
        let operations = try FileOperations(journalURL: fixture.journal) { item, checkpoint in
            guard item.source == interrupted, case .afterStageSync = checkpoint else { return }
            withUnsafeCurrentTask { $0?.cancel() }
        }
        let plan = try await operations.planCopy(groups: [[first], [second], [interrupted]], primary: fixture.output)
        let running = Task {
            try await operations.runReportingProgress(jobID: plan.id) { _ in }
        }
        await #expect(throws: CancellationError.self) { _ = try await running.value }

        let recorded = try #require(try await operations.historyReader.job(id: plan.id))
        #expect(recorded.items.map(\.status) == [.complete, .complete, .pending])
        for (source, byte) in [(first, UInt8(1)), (second, UInt8(2))] {
            let output = fixture.output.appendingPathComponent(source.lastPathComponent)
            #expect(try Data(contentsOf: output) == Data([byte]))
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: fixture.output.path)
        #expect(Set(names) == Set(["First.JPG", "Second.JPG"]))
    }

    @Test func copyKeepsASubstitutedStageAndRecordsItsPath() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let source = try fixture.makeFile("Frame.NEF", bytes: Data([1]))
        let foreignBytes = Data("unrelated".utf8)
        let operations = try FileOperations(journalURL: fixture.journal) { item, checkpoint in
            guard case .beforePublish = checkpoint else { return }
            let stage = item.destination.deletingLastPathComponent().appendingPathComponent(".frame-review-\(item.id).partial")
            try foreignBytes.write(to: stage, options: .atomic)
            throw InjectedInterruption.stop
        }
        let job = try await operations.planCopy(groups: [[source]], primary: fixture.output)
        let result = try await operations.runReportingProgress(jobID: job.id) { _ in }
        let item = try #require(result.job.items.first)
        #expect(item.status == .failed)
        let residual = try #require(item.residualStage)
        #expect(try Data(contentsOf: residual) == foreignBytes)
        #expect(!FileManager.default.fileExists(atPath: item.destination.path))
        let recorded = try #require(try await operations.job(id: job.id))
        #expect(recorded.items.first?.residualStage == residual)
        #expect(recorded.items.first?.stageCleanupIssue != nil)
    }

    @Test func previewThenVerifiedCopyPreservesCompanionNamesAndSources() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let raw = try fixture.makeFile("DSC0001.ARW", bytes: Data(repeating: 211, count: 1_200_000))
        let sidecar = try fixture.makeFile("DSC0001.xmp", bytes: Data("<xmp/>".utf8))
        let service = try FileOperations(journalURL: fixture.journal)
        let plan = try await service.previewCopy(
            groups: [[raw, sidecar]], primary: fixture.output, rename: RenameRecipe(prefix: "Job_", start: 28)
        )
        #expect(try await service.jobs().isEmpty)
        #expect(plan.items.map(\.destination.lastPathComponent) == ["Job_0028.ARW", "Job_0028.xmp"])

        try await service.persist(plan)
        let (result, _) = try await service.runReportingProgress(jobID: plan.id) { progress in
            #expect((progress.verifiedPrimaryDirectory != nil) == (progress.completedCount == progress.totalCount))
        }
        #expect(result.isComplete)
        #expect(result.completedCount == 2)
        for item in result.items {
            let original = try Data(contentsOf: item.source)
            #expect(try Data(contentsOf: item.destination) == original)
            #expect(item.verifiedSHA256 == SHA256.hash(data: original).map { String(format: "%02x", $0) }.joined())
        }
        #expect(try await service.jobs().first?.isComplete == true)
    }

    @Test func companionGroupRemainsProtectedUntilItsPublishedSidecarHasAVerifiedReceipt() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let raw = try fixture.makeFile("Café.ARW", bytes: Data("raw data".utf8))
        let jpeg = try fixture.makeFile("Partial_Detail.JPG", bytes: Data("jpeg data".utf8))
        let sidecarData = Data("existing xmp".utf8)
        let sidecar = try fixture.makeFile("Café.xmp", bytes: sidecarData)
        let aliasJPEG = try fixture.makeFile("CAFE\u{301}.JPG", bytes: Data("matching stem".utf8))
        let other = try fixture.makeFile("Other_Detail.HEIC", bytes: Data("other group".utf8))
        let tail = try fixture.makeFile("Tail.JPG", bytes: Data("last group".utf8))
        let service = try FileOperations(journalURL: fixture.journal) { item, checkpoint in
            if item.group == 0, item.source.pathExtension == "xmp", case .afterPublish = checkpoint {
                throw InjectedInterruption.stop
            }
        }
        let plan = try await service.planCopy(
            groups: [[raw, jpeg, sidecar, aliasJPEG], [other], [tail]], primary: fixture.output
        )
        let ids = plan.items.map { CopyDestinations.captureID(for: $0.destination) }
        let partialIDs = Set(ids)
        #expect(ids[0] == ids[2])
        #expect(ids[0] == ids[3])
        #expect(Set(ids).count == 4)

        let trace = TransferProgressTrace()
        let (partial, partialDestinations) = try await service.runReportingProgress(jobID: plan.id, progress: trace.record)
        try trace.expectReplay(from: plan, through: partial, destinations: partialDestinations)
        #expect(plan.copyDestinations.waitingCaptureIDs == partialIDs)
        #expect(trace.releases.isEmpty)
        #expect(trace.updates.allSatisfy { $0.verifiedPrimaryDirectory == nil })
        #expect(partialDestinations.waitingCaptureIDs == partialIDs)
        #expect(!partialDestinations.hasVerifiedPrimaryCapture)
        #expect(partial.items.map(\.status) == [.complete, .complete, .failed, .pending, .pending, .pending])
        let publishedSidecar = partial.items[2]
        #expect(publishedSidecar.verifiedSHA256 != nil)
        #expect(try Data(contentsOf: publishedSidecar.destination) == sidecarData)
        try FileManager.default.removeItem(at: sidecar)

        let relaunched = try FileOperations(journalURL: fixture.journal)
        let persisted = try await relaunched.jobs()
        #expect(persisted.first?.copyDestinations.waitingCaptureIDs == partialIDs)
        try await expectSealed(relaunched, jobID: plan.id)
        #expect(try Data(contentsOf: publishedSidecar.destination) == sidecarData)
    }

    @Test func progressKeepsAnAliasReservedUntilBothGroupsVerify() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let raw = try fixture.makeFile("Café.ARW", bytes: Data([1]))
        let sidecar = try fixture.makeFile("Café.xmp", bytes: Data([2]))
        // An auxiliary file can share the conservative reservation for another capture group.
        let alias = try fixture.makeFile("CAFE\u{301}.notes", bytes: Data([3]))
        let detail = try fixture.makeFile("Detail.HEIC", bytes: Data([4]))
        let tail = try fixture.makeFile("Tail.JPG", bytes: Data([5]))
        let service = try FileOperations(journalURL: fixture.journal) { item, checkpoint in
            if item.source == alias, case .afterPublish = checkpoint { throw InjectedInterruption.stop }
        }
        let plan = try await service.planCopy(groups: [[raw, sidecar], [alias, detail], [tail]], primary: fixture.output)
        let captureIDs = plan.items.map { CopyDestinations.captureID(for: $0.destination) }
        let shared = captureIDs[0]
        #expect(captureIDs[1] == shared)
        #expect(captureIDs[2] == shared)
        let waiting = Set(captureIDs)

        let firstRun = TransferProgressTrace()
        let partial = try await service.runReportingProgress(jobID: plan.id, progress: firstRun.record)
        try firstRun.expectReplay(from: plan, through: partial.job, destinations: partial.destinations)
        let firstReady = try #require(firstRun.updates.first { $0.verifiedPrimaryDirectory != nil })
        #expect(firstReady.primary.completed == 2)
        #expect(firstReady.releasedCaptureIDs.isEmpty)
        #expect(firstReady.releasedImages == [plan.items[0].destination])
        #expect(firstReady.newlyVerifiedPrimaryDirectories.isEmpty)
        #expect(firstRun.updates.flatMap(\.newlyVerifiedPrimaryDirectories).isEmpty)
        #expect(firstRun.releases.isEmpty)
        #expect(partial.destinations.waitingCaptureIDs == waiting)
        #expect(partial.job.items.map(\.status) == [.complete, .complete, .failed, .pending, .pending])
        let published = partial.job.items[2]
        #expect(published.verifiedSHA256 != nil)
        #expect(try Data(contentsOf: published.destination) == Data([3]))
        try FileManager.default.removeItem(at: alias)

        let relaunched = try FileOperations(journalURL: fixture.journal)
        try await expectSealed(relaunched, jobID: plan.id)
        #expect(try Data(contentsOf: published.destination) == Data([3]))
        #expect(!FileManager.default.fileExists(atPath: plan.items[4].destination.path))
    }

    @Test(arguments: [MetadataWritePolicy.sidecarAndRAW, .raw])
    func ingestSonyRAWMatchesTheExistingRenderer(_ policy: MetadataWritePolicy) async throws {
        var original = SonyARWFixture().file(packet: SonyARWFixture.reservedPacket)
        if original.count.isMultiple(of: 2) { original.append(0x35) }
        try await checkSonyIngest(original, policy: policy)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_SONY_ARW"] != nil))
    func cameraSonyIngestMatchesRenderer() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_SONY_ARW"])
        let original = try Data(contentsOf: URL(filePath: path))
        for policy in [MetadataWritePolicy.sidecarAndRAW, .raw] {
            try await checkSonyIngest(original, policy: policy)
        }
    }

    private func checkSonyIngest(_ original: Data, policy: MetadataWritePolicy) async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let raw = try fixture.makeFile("Frame.ARW", bytes: original)
        let sidecar = fixture.source.appending(path: "Frame.xmp")
        let patch = XMPPatch(headline: .set("Streaming RAW"), creator: .set("Frame Review"))
        let rendered = try XMPStore.renderCopyMetadata(patch, sourceSidecar: sidecar, sourceImage: raw)
        let expected = try #require(try XMPStore.renderMetadataProjection(rendered.projection, in: raw))
        let metadata = PhotoCopyMetadata(image: raw, sidecar: sidecar, patch: patch, writePolicy: policy)
        let operations = try FileOperations(journalURL: fixture.journal)
        let backup = ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_BACKUP_VOLUME"].map {
            URL(filePath: $0).appending(path: fixture.root.lastPathComponent, directoryHint: .isDirectory)
        }
        if let backup { try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: false) }
        defer { if let backup { try? FileManager.default.removeItem(at: backup) } }
        let preview = try await operations.previewIngest(
            groups: [IngestGroup(files: [raw], metadata: metadata)], primary: fixture.output, backup: backup
        )
        let plan = try await operations.confirmIngest(preview)
        let (job, _) = try await operations.runReportingProgress(jobID: plan.id) { _ in }
        let images = job.items.filter { $0.destination.pathExtension == "ARW" }
        let digest = SHA256.hash(data: expected).map { String(format: "%02x", $0) }.joined()

        #expect(job.isComplete)
        #expect(images.count == (backup == nil ? 1 : 2))
        for item in images {
            #expect(item.verifiedSHA256 == digest)
            #expect(item.metadataIssue == nil)
            #expect(try Data(contentsOf: item.destination) == expected)
        }
        #expect(try Data(contentsOf: raw) == original)
        #expect(FileManager.default.fileExists(atPath: fixture.output.appending(path: "Frame.xmp").path) == policy.writesSidecar)
    }

    @Test func ingestSonyRAWStopsForAnUnsupportedLayout() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let original = SonyARWFixture().file(packet: SonyARWFixture.reservedPacket, invalid: .unknownFirmware)
        let raw = try fixture.makeFile("Frame.ARW", bytes: original)
        let sidecar = fixture.source.appending(path: "Frame.xmp")
        let metadata = PhotoCopyMetadata(image: raw, sidecar: sidecar, patch: XMPPatch(headline: .set("Sidecar fallback")),
                                         writePolicy: .sidecarAndRAW)
        let operations = try FileOperations(journalURL: fixture.journal)
        let preview = try await operations.previewIngest(groups: [IngestGroup(files: [raw], metadata: metadata)], primary: fixture.output)
        await #expect(throws: FileOperationError.self) { _ = try await operations.confirmIngest(preview) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.output.path).isEmpty)
        #expect(try Data(contentsOf: raw) == original)
    }

    @Test func ingestChecksumsFullAndPartialBuffersInOrder() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        var bytes = Data()
        for byte in UInt8(0)..<UInt8(9) {
            bytes.append(Data(repeating: byte, count: 1_048_576))
        }
        bytes.append(contentsOf: [0x12, 0x34, 0x56])
        let raw = try fixture.makeFile("Large.ARW", bytes: bytes)
        let operations = try FileOperations(journalURL: fixture.journal)
        let preview = try await operations.previewIngest(groups: [IngestGroup(files: [raw])], primary: fixture.output)
        let plan = try await operations.confirmIngest(preview)
        let (job, _) = try await operations.runReportingProgress(jobID: plan.id) { _ in }
        let item = try #require(job.items.first)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()

        #expect(job.isComplete)
        #expect(item.verifiedSHA256 == digest)
        #expect(try Data(contentsOf: item.destination) == bytes)
    }

    @Test func interruptedIngestKeepsSplitCompanionsProtectedAfterLogging() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let image = try fixture.makeFile("One.ARW", bytes: Data([1]))
        let sidecar = try fixture.makeFile("One.xmp", bytes: Data([2]))
        let worker = try FileOperations(journalURL: fixture.journal) { item, stage in
            if item.source == sidecar, case .beforePublish = stage { throw CocoaError(.fileWriteOutOfSpace) }
        }
        let preview = try await worker.previewIngest(groups: [IngestGroup(files: [image, sidecar])], primary: fixture.output)
        let plan = try await worker.confirmIngest(preview)
        let job = try await worker.run(jobID: plan.id)
        try #require(job.completedCount == 1 && job.failedCount == 1)
        let reopened = try FileOperations(journalURL: fixture.journal)
        let recovered = try await reopened.recoverPhotoBatches()
        #expect(recovered.first?.ingestEnding == .failed)
        try await reopened.finishIngestReport(plan.id)
        #expect(try await reopened.recoverPhotoBatches().isEmpty)
        #expect(try await reopened.unfinishedJobs().map(\.id) == [plan.id])
        let root = try #require(FolderScanRootIdentity.identity(at: fixture.output))
        let moved = fixture.output.deletingLastPathComponent().appending(path: "Other", directoryHint: .isDirectory)
        await #expect(throws: FileOperationError.self) {
            try await reopened.renameReviewFolder(fixture.output, to: moved, identity: root)
        }
        #expect(try Data(contentsOf: job.items[0].destination) == Data([1]))
    }

    @Test func ingestCrashBeforeTheFirstWriteReportsInterruptionOnce() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let photo = try fixture.makeFile("First.JPG", bytes: Data([3]))
        let worker = try FileOperations(journalURL: fixture.journal)
        let preview = try await worker.previewIngest(groups: [IngestGroup(files: [photo])], primary: fixture.output)
        let job = try await worker.confirmIngest(preview)
        var first = job.items[0]
        first.started = true
        try OperationJournal(url: fixture.journal).update(first, jobID: job.id)
        let reopened = try FileOperations(journalURL: fixture.journal)
        let recovered = try await reopened.recoverPhotoBatches()
        #expect(recovered.first?.ingestEnding == .interrupted)
        #expect(try await reopened.unfinishedJobs().isEmpty)
        #expect(try await reopened.recoverPhotoBatches().first?.id == job.id)
        try await reopened.finishIngestReport(job.id)
        #expect(try await reopened.recoverPhotoBatches().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: first.destination.path))
        try await expectSealed(reopened, jobID: job.id)
    }

    @Test func canceledIngestRetainsVerifiedProgressWithoutResuming() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let raw = try fixture.makeFile("First.ARW", bytes: Data([1]))
        let sidecar = try fixture.makeFile("First.xmp", bytes: Data([2]))
        let second = try fixture.makeFile("Second.JPG", bytes: Data([3]))
        let last = try fixture.makeFile("Last.JPG", bytes: Data([4]))
        let service = try FileOperations(journalURL: fixture.journal) { item, checkpoint in
            guard case .afterPublish = checkpoint else { return }
            // Cancellation follows the first fully verified capture.
            if item.source == second { withUnsafeCurrentTask { $0?.cancel() } }
        }
        let preview = try await service.previewIngest(groups: [
            IngestGroup(files: [raw, sidecar], relativeDirectory: ["First"]),
            IngestGroup(files: [second], relativeDirectory: ["Second"]),
            IngestGroup(files: [last], relativeDirectory: ["Last"]),
        ], primary: fixture.output)
        let plan = try await service.confirmIngest(preview)
        let firstRun = TransferProgressTrace()
        let attempt = Task { try await service.runReportingProgress(jobID: plan.id, progress: firstRun.record) }
        await #expect(throws: CancellationError.self) { _ = try await attempt.value }

        let relaunched = try FileOperations(journalURL: fixture.journal)
        let persisted = try await relaunched.job(id: plan.id)
        let partial = try #require(persisted)
        #expect(partial.items.map(\.status) == [.complete, .complete, .complete, .pending])
        let firstFolder = fixture.output.appendingPathComponent("First", isDirectory: true)
        #expect(firstRun.updates.last?.verifiedPrimaryDirectory == firstFolder)
        #expect(firstRun.updates.flatMap(\.newlyVerifiedPrimaryDirectories).contains(firstFolder))
        try firstRun.expectReplay(from: plan, through: partial, destinations: partial.copyDestinations)

        try await expectSealed(relaunched, jobID: plan.id)
        #expect(!FileManager.default.fileExists(atPath: plan.items[3].destination.path))
    }

    @Test func progressReplaysRenameReceiptsWithoutCopyReservations() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let raw = try fixture.makeFile("Original.ARW", bytes: Data([1]))
        let jpeg = try fixture.makeFile("Original.JPG", bytes: Data([2]))
        let service = try FileOperations(journalURL: fixture.journal)
        let plan = try await service.planRename(groups: [[raw, jpeg]], recipe: RenameRecipe(prefix: "Selected-"))
        let trace = TransferProgressTrace()
        let complete = try await service.runReportingProgress(jobID: plan.id, progress: trace.record)
        try trace.expectReplay(from: plan, through: complete.job, destinations: complete.destinations)
        #expect(complete.job.isComplete)
        #expect(complete.job.items.map(\.destination.lastPathComponent) == ["Selected-0001.ARW", "Selected-0001.JPG"])
        #expect(trace.updates.flatMap(\.newlyVerifiedPrimaryDirectories).isEmpty)
    }

    @Test func companionOnlyOutputDoesNotAnnounceACullablePrimaryFolder() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let sidecar = try fixture.makeFile("Orphan.xmp", bytes: Data([1]))
        let service = try FileOperations(journalURL: fixture.journal)
        let plan = try await service.planCopy(groups: [[sidecar]], primary: fixture.output)
        let trace = TransferProgressTrace()
        let complete = try await service.runReportingProgress(jobID: plan.id, progress: trace.record)
        #expect(complete.job.isComplete)
        #expect(trace.updates.flatMap(\.newlyVerifiedPrimaryDirectories).isEmpty)
    }

    @Test func restartPreservesUnconfirmedPublishWithoutTheSource() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let data = Data(repeating: 13, count: 100)
        let raw = try fixture.makeFile("DSC0001.ARW", bytes: data)
        let interrupted = try FileOperations(journalURL: fixture.journal) { _, checkpoint in
            if case .afterPublish = checkpoint { throw InjectedInterruption.stop }
        }
        let plan = try await interrupted.planCopy(groups: [[raw]], primary: fixture.output)
        let initial = try await interrupted.run(jobID: plan.id)
        let item = try #require(initial.items.first)
        #expect(item.status == .failed)
        #expect(item.verifiedSHA256 != nil)
        #expect(try Data(contentsOf: item.destination) == data)
        try FileManager.default.removeItem(at: raw)

        let relaunched = try FileOperations(journalURL: fixture.journal)
        try await expectSealed(relaunched, jobID: plan.id)
        #expect(try Data(contentsOf: item.destination) == data)
    }

    @Test func freshCopyAfterFailurePreservesModificationTime() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let contents = Data("staged data".utf8)
        let raw = try fixture.makeFile("DSC0001.ARW", bytes: contents)
        let modified = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: raw.path)
        let interrupted = try FileOperations(journalURL: fixture.journal) { _, checkpoint in
            if case .afterStageSync = checkpoint { throw InjectedInterruption.stop }
        }
        let plan = try await interrupted.planCopy(groups: [[raw]], primary: fixture.output)
        let initial = try await interrupted.run(jobID: plan.id)
        let item = try #require(initial.items.first)
        #expect(item.status == .failed)
        #expect(!FileManager.default.fileExists(atPath: item.destination.path))

        let relaunched = try FileOperations(journalURL: fixture.journal)
        try await expectSealed(relaunched, jobID: plan.id)
        let next = try await relaunched.planCopy(groups: [[raw]], primary: fixture.output)
        #expect(next.id != plan.id)
        #expect(try await relaunched.run(jobID: next.id).isComplete)
        #expect(try Data(contentsOf: item.destination) == contents)
        #expect(try item.destination.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate == modified)
    }

    @Test func retryDoesNotTreatAnOlderDigestAsVerificationOfANewStage() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let contents = Data("source file".utf8)
        let raw = try fixture.makeFile("DSC0001.ARW", bytes: contents)
        let failedPublish = try FileOperations(journalURL: fixture.journal) { _, checkpoint in
            if case .beforePublish = checkpoint { throw InjectedInterruption.stop }
        }
        let plan = try await failedPublish.planCopy(groups: [[raw]], primary: fixture.output)
        let initial = try await failedPublish.run(jobID: plan.id)
        let item = try #require(initial.items.first)
        #expect(item.verifiedSHA256 != nil)
        let stage = fixture.output.appendingPathComponent(".frame-review-\(item.id.uuidString).partial")
        #expect(!FileManager.default.fileExists(atPath: stage.path))
        let replacement = Data("outside file".utf8)
        try replacement.write(to: stage)
        let relaunched = try FileOperations(journalURL: fixture.journal)
        try await expectSealed(relaunched, jobID: plan.id)
        #expect(try Data(contentsOf: stage) == replacement)
        #expect(!FileManager.default.fileExists(atPath: item.destination.path))
    }

    @Test func unownedStagingPathIsLeftUntouched() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let contents = Data("source file".utf8)
        let raw = try fixture.makeFile("DSC0001.ARW", bytes: contents)
        let service = try FileOperations(journalURL: fixture.journal)
        let plan = try await service.planCopy(groups: [[raw]], primary: fixture.output)
        let item = try #require(plan.items.first)
        let unownedStage = fixture.output.appendingPathComponent(".frame-review-\(item.id.uuidString).partial")
        let unknownContents = Data("unowned file".utf8)
        try unknownContents.write(to: unownedStage)

        #expect(try await service.run(jobID: plan.id).isComplete)
        #expect(try Data(contentsOf: unownedStage) == unknownContents)
        #expect(try Data(contentsOf: item.destination) == contents)
    }

    @Test func destinationCreatedAfterPlanningIsPreserved() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let source = try fixture.makeFile("File.jpg", bytes: Data("original".utf8))
        let service = try FileOperations(journalURL: fixture.journal)
        let plan = try await service.planCopy(groups: [[source]], primary: fixture.output)
        let destination = try #require(plan.items.first?.destination)
        let newcomer = Data("new file".utf8)
        try newcomer.write(to: destination)

        let result = try await service.run(jobID: plan.id)
        #expect(result.failedCount == 1)
        #expect(try Data(contentsOf: destination) == newcomer)
        #expect(try Data(contentsOf: source) == Data("original".utf8))
    }

    @Test(arguments: ["Café.ARW", "Cafe\u{301}.JPEG", "Cafe\u{301}.XMP", "Café.ACR", "Café.WAV"])
    func copyPlanRejectsAnExistingCompanion(_ existingName: String) async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let source = try fixture.makeFile("Café.JPG", bytes: Data("new image".utf8))
        let existing = fixture.output.appendingPathComponent(existingName)
        let prior = Data("previous capture".utf8)
        try prior.write(to: existing)
        let service = try FileOperations(journalURL: fixture.journal)

        await expectCompanionConflict(between: ["Café.JPG", existingName]) {
            try await service.planCopy(groups: [[source]], primary: fixture.output)
        }
        #expect(try await service.jobs().isEmpty)
        #expect(try Data(contentsOf: existing) == prior)
        #expect(try Data(contentsOf: source) == Data("new image".utf8))
    }

    @Test func renamePlanRejectsAnExistingCompanionButAllowsAWholeCaptureNoOp() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let original = try fixture.makeFile("Frame.ARW", bytes: Data("source raw".utf8))
        let existing = try fixture.makeFile("Select_0001.JPG", bytes: Data("existing JPEG".utf8))
        let service = try FileOperations(journalURL: fixture.journal)
        let recipe = RenameRecipe(prefix: "Select_")

        await expectCompanionConflict(between: ["Select_0001.ARW", "Select_0001.JPG"]) {
            try await service.planRename(groups: [[original]], recipe: recipe)
        }
        #expect(try await service.jobs().isEmpty)

        let sidecar = try fixture.makeFile("Select_0001.xmp", bytes: Data("existing sidecar".utf8))
        let noOp = try await service.planRename(groups: [[existing, sidecar]], recipe: recipe)
        #expect(try await service.run(jobID: noOp.id).isComplete)
        #expect(try Data(contentsOf: original) == Data("source raw".utf8))
        #expect(try Data(contentsOf: existing) == Data("existing JPEG".utf8))
        #expect(try Data(contentsOf: sidecar) == Data("existing sidecar".utf8))
    }

    @Test func distinctGroupsCannotFlattenOntoOneCaptureStem() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let raw = try fixture.makeFile("Café.ARW", bytes: Data("first capture".utf8))
        let otherFolder = fixture.source.appendingPathComponent("Second Card", isDirectory: true)
        try FileManager.default.createDirectory(at: otherFolder, withIntermediateDirectories: false)
        let jpeg = otherFolder.appendingPathComponent("Cafe\u{301}.JPG")
        try Data("second capture".utf8).write(to: jpeg)
        let service = try FileOperations(journalURL: fixture.journal)

        await expectCompanionConflict(between: ["Café.ARW", "Cafe\u{301}.JPG"]) {
            try await service.planCopy(groups: [[raw], [jpeg]], primary: fixture.output)
        }
        #expect(try await service.jobs().isEmpty)

        let plan = try await service.planCopy(
            groups: [[raw], [jpeg]], primary: fixture.output, rename: RenameRecipe(prefix: "Separate_")
        )
        #expect(try await service.run(jobID: plan.id).isComplete)
        #expect(plan.items.map(\.destination.lastPathComponent) == ["Separate_0001.ARW", "Separate_0002.JPG"])
    }

    @Test(arguments: [FileJobKind.copy, .rename])
    func plannedCompanionsCannotContainTwoRasterImages(_ kind: FileJobKind) async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let raw = try fixture.makeFile("Frame.ARW", bytes: Data("camera RAW".utf8))
        let jpeg = try fixture.makeFile("Frame.JPG", bytes: Data("camera JPEG".utf8))
        let tiff = try fixture.makeFile("Frame.TIFF", bytes: Data("edited TIFF".utf8))
        let service = try FileOperations(journalURL: fixture.journal)
        let recipe = RenameRecipe(prefix: "Job_")
        let groups = [[raw, jpeg, tiff]]

        await expectCompanionConflict(between: ["Job_0001.JPG", "Job_0001.TIFF"]) {
            switch kind {
            case .copy: try await service.planCopy(groups: groups, primary: fixture.output, rename: recipe)
            case .rename: try await service.planRename(groups: groups, recipe: recipe)
            }
        }
        #expect(try await service.jobs().isEmpty)
    }

    @Test func unrelatedExtensionDoesNotReserveTheCaptureStem() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let data = Data("image".utf8)
        let image = try fixture.makeFile("Frame.JPG", bytes: data)
        let listing = fixture.output.appendingPathComponent("Frame.txt")
        let listingData = Data("production notes".utf8)
        try listingData.write(to: listing)
        let differentStem = fixture.output.appendingPathComponent("Frame.JPG.ARW")
        try data.write(to: differentStem)
        let service = try FileOperations(journalURL: fixture.journal)

        let plan = try await service.planCopy(groups: [[image]], primary: fixture.output)
        #expect(try await service.run(jobID: plan.id).isComplete)
        #expect(try Data(contentsOf: fixture.output.appendingPathComponent("Frame.JPG")) == data)
        #expect(try Data(contentsOf: listing) == listingData)
        #expect(try Data(contentsOf: differentStem) == data)
    }

    @Test func maximumLengthCopyNameSkipsOverlongCompanionCandidates() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let filename = String(repeating: "f", count: 251) + ".JPG"
        let data = Data("long filename capture".utf8)
        let source = try fixture.makeFile(filename, bytes: data)
        let service = try FileOperations(journalURL: fixture.journal)

        let plan = try await service.planCopy(groups: [[source]], primary: fixture.output)
        #expect(try await service.run(jobID: plan.id).isComplete)
        #expect(try Data(contentsOf: fixture.output.appendingPathComponent(filename)) == data)
    }

    @Test func lateCompanionConflictsWithMaximumLengthUnicodeStem() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let stem = String(repeating: "字", count: 251)
        let original = Data("photo fixture".utf8)
        let source = try fixture.makeFile(stem + ".JPG", bytes: original)
        let destination = fixture.output.appendingPathComponent(stem + ".JPG")
        let companion = fixture.output.appendingPathComponent(stem + ".xmp")
        let foreignMetadata = Data("external metadata".utf8)
        let service = try FileOperations(journalURL: fixture.journal) { _, checkpoint in
            if case .beforePublish = checkpoint { try foreignMetadata.write(to: companion) }
        }
        let plan = try await service.planCopy(groups: [[source]], primary: fixture.output)

        let held = try await service.run(jobID: plan.id)
        #expect(held.failedCount == 1)
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        #expect(try Data(contentsOf: companion) == foreignMetadata)

        let parked = fixture.root.appendingPathComponent("Original-companion.xmp")
        try FileManager.default.moveItem(at: companion, to: parked)
        let relaunched = try FileOperations(journalURL: fixture.journal)
        try await expectSealed(relaunched, jobID: plan.id)
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        #expect(try Data(contentsOf: source) == original)
        #expect(try Data(contentsOf: parked) == foreignMetadata)
    }

    @Test(arguments: [FileJobKind.copy, .rename])
    func companionArrivingAtPublishPreventsMutation(_ kind: FileJobKind) async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let original = Data("new capture".utf8)
        let raw = try fixture.makeFile("Frame.ARW", bytes: original)
        let recipe = RenameRecipe(prefix: "Job_")
        let folder = kind == .copy ? fixture.output : fixture.source
        let destination = folder.appendingPathComponent("Job_0001.ARW")
        let newcomer = folder.appendingPathComponent("Job_0001.JPG")
        let newcomerData = Data("external JPEG".utf8)
        let service = try FileOperations(journalURL: fixture.journal) { _, checkpoint in
            if case .beforePublish = checkpoint { try newcomerData.write(to: newcomer) }
        }
        let plan = switch kind {
        case .copy: try await service.planCopy(groups: [[raw]], primary: folder, rename: recipe)
        case .rename: try await service.planRename(groups: [[raw]], recipe: recipe)
        }

        let result = try await service.run(jobID: plan.id)
        #expect(result.failedCount == 1)
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        #expect((try? Data(contentsOf: raw)) == original)
        #expect(try Data(contentsOf: newcomer) == newcomerData)
    }

    @Test(arguments: [FileJobKind.copy, .rename])
    func companionArrivingAfterPublicationDoesNotInvalidateACompletedFile(_ kind: FileJobKind) async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let original = Data("camera RAW".utf8)
        let raw = try fixture.makeFile("Frame.ARW", bytes: original)
        let folder = kind == .copy ? fixture.output : fixture.source
        let recipe = RenameRecipe(prefix: "Job_")
        let destination = folder.appendingPathComponent("Job_0001.ARW")
        let newcomer = folder.appendingPathComponent("Job_0001.xmp")
        let newcomerData = Data("external metadata file".utf8)
        let service = try FileOperations(journalURL: fixture.journal) { _, checkpoint in
            if case .afterPublish = checkpoint { try newcomerData.write(to: newcomer) }
        }
        let plan = switch kind {
        case .copy: try await service.planCopy(groups: [[raw]], primary: folder, rename: recipe)
        case .rename: try await service.planRename(groups: [[raw]], recipe: recipe)
        }

        let result = try await service.run(jobID: plan.id)
        #expect(result.isComplete)
        #expect(result.items.map(\.outcome) == [.verified])
        #expect(try Data(contentsOf: destination) == original)
        #expect(try Data(contentsOf: newcomer) == newcomerData)

        let relaunched = try FileOperations(journalURL: fixture.journal)
        try await expectSealed(relaunched, jobID: plan.id)
        let displaced = fixture.root.appendingPathComponent("Moved.xmp")
        try FileManager.default.moveItem(at: newcomer, to: displaced)
        try await expectSealed(relaunched, jobID: plan.id)
        #expect(try Data(contentsOf: destination) == original)
        #expect(try Data(contentsOf: displaced) == newcomerData)
    }

    @Test(arguments: [false, true])
    func renameChecksEveryPhotoSharingAStemBeforeCreatingAJob(tiffFirst: Bool) async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let raw = try fixture.makeFile("Frame.ARW", bytes: Data([1]))
        let tiff = try fixture.makeFile("Frame.tif", bytes: Data([2]))
        let xmp = try fixture.makeFile("Frame.tif.xmp", bytes: Data([3]))
        let service = try FileOperations(journalURL: fixture.journal)
        let recipe = RenameRecipe(prefix: "Select_")
        do {
            _ = try await service.planRename(groups: tiffFirst ? [[tiff], [raw]] : [[raw], [tiff]], recipe: recipe)
            Issue.record("Accepted a rename that omits the TIFF’s XMP")
        } catch FileOperationError.unplannedSourceCompanion(let source, let existing) {
            #expect(source == tiff)
            #expect(existing == xmp)
        }
        #expect(try await service.jobs().isEmpty)
        let complete = try await service.previewRename(groups: [[raw], [tiff, xmp]], recipe: recipe)
        #expect(complete.items.map(\.source) == [raw, tiff, xmp])
    }

    @Test func renamePlanRequiresExistingSourceCompanionsBeforeCreatingAJob() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let raw = try fixture.makeFile("Frame.ARW", bytes: Data("RAW".utf8))
        let jpeg = try fixture.makeFile("Frame.JPG", bytes: Data("JPEG".utf8))
        let sidecarData = Data("existing metadata".utf8)
        let sidecar = try fixture.makeFile("Frame.XmP", bytes: sidecarData)
        let operations = try FileOperations(journalURL: fixture.journal)
        let recipe = RenameRecipe(prefix: "Job_")

        do {
            _ = try await operations.previewRename(groups: [[raw, jpeg]], recipe: recipe)
            Issue.record("Expected preview to reject the omitted source sidecar.")
        } catch FileOperationError.unplannedSourceCompanion(let source, let existing) {
            #expect(source == raw)
            #expect(existing == sidecar)
        }
        await #expect(throws: FileOperationError.self) {
            _ = try await operations.planRename(groups: [[raw, jpeg], [sidecar]], recipe: recipe)
        }
        #expect(try await operations.jobs().isEmpty)

        let plan = try await operations.planRename(groups: [[raw, jpeg, sidecar]], recipe: recipe)
        let result = try await operations.run(jobID: plan.id)
        #expect(result.isComplete)
        #expect(try Data(contentsOf: fixture.source.appendingPathComponent("Job_0001.XmP")) == sidecarData)
    }

    @Test(arguments: ["source", "rename", "copy"], ["JPG", "HIF"])
    func pairedPublicationChecksTheDedicatedSidecarBeforeTheFirstRAW(_ location: String, suffix: String) async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let raw = try fixture.makeFile("Frame.ARW", bytes: Data([1]))
        let rendering = try fixture.makeFile("Frame.\(suffix)", bytes: Data([2]))
        let folder = location == "copy" ? fixture.output : fixture.source
        let name = (location == "source" ? "Frame" : "Job_0001") + ".\(suffix).xmp"
        let sidecar = folder.appendingPathComponent(name)
        let service = try FileOperations(journalURL: fixture.journal) { item, checkpoint in
            if item.source == raw, case .beforePublish = checkpoint { try Data([3]).write(to: sidecar) }
        }
        let recipe = RenameRecipe(prefix: "Job_")
        let plan = if location == "copy" {
            try await service.planCopy(groups: [[raw, rendering]], primary: folder, rename: recipe)
        } else {
            try await service.planRename(groups: [[raw, rendering]], recipe: recipe)
        }
        let result = try await service.run(jobID: plan.id)
        #expect(result.items.map(\.outcome) == [.failed, .unattempted])
        #expect(result.items.first?.error?.lowercased().contains(name.lowercased()) == true)
        #expect(result.items.allSatisfy { !FileManager.default.fileExists(atPath: $0.destination.path) })
        #expect(try Data(contentsOf: raw) == Data([1]))
        #expect(try Data(contentsOf: rendering) == Data([2]))
        #expect(try Data(contentsOf: sidecar) == Data([3]))
    }

    @Test(arguments: [false, true])
    func renameProtectsAnUnplannedSourceCompanionBeforeTheNextMove(afterMove: Bool) async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let rawData = Data("original raw".utf8)
        let jpegData = Data("original jpeg".utf8)
        let newcomerData = Data("new metadata".utf8)
        let raw = try fixture.makeFile("Frame.ARW", bytes: rawData)
        let jpeg = try fixture.makeFile("Frame.JPG", bytes: jpegData)
        let newcomer = fixture.source.appendingPathComponent("Frame.xmp")
        let rawDestination = fixture.source.appendingPathComponent("Job_0001.ARW")
        let jpegDestination = fixture.source.appendingPathComponent("Job_0001.JPG")
        let sidecarDestination = fixture.source.appendingPathComponent("Job_0001.xmp")
        let operations = try FileOperations(journalURL: fixture.journal) { item, checkpoint in
            guard item.source == raw else { return }
            if checkpoint == (afterMove ? .afterPublish : .beforePublish) { try newcomerData.write(to: newcomer) }
        }
        let plan = try await operations.planRename(groups: [[raw, jpeg]], recipe: RenameRecipe(prefix: "Job_"))

        let held = try await operations.run(jobID: plan.id)
        let expected: [OperationOutcome] = afterMove ? [.verified, .failed] : [.failed, .unattempted]
        #expect(held.items.map(\.outcome) == expected)
        #expect(held.items[afterMove ? 1 : 0].error == FileOperationError.unplannedSourceCompanion(
            source: afterMove ? jpeg : raw, existing: newcomer
        ).localizedDescription)
        #expect(held.renameReservations == plan.renameReservations)
        #expect(try Data(contentsOf: afterMove ? rawDestination : raw) == rawData)
        #expect(try Data(contentsOf: jpeg) == jpegData)
        #expect(try Data(contentsOf: newcomer) == newcomerData)
        #expect(!FileManager.default.fileExists(atPath: jpegDestination.path))
        #expect(!FileManager.default.fileExists(atPath: sidecarDestination.path))

        let relaunched = try FileOperations(journalURL: fixture.journal)
        try await expectSealed(relaunched, jobID: plan.id)
        let displaced = fixture.root.appendingPathComponent("Preserved.xmp")
        try FileManager.default.moveItem(at: newcomer, to: displaced)
        try await expectSealed(relaunched, jobID: plan.id)
        #expect(!FileManager.default.fileExists(atPath: jpegDestination.path))
        #expect(try Data(contentsOf: jpeg) == jpegData)
        #expect(try Data(contentsOf: displaced) == newcomerData)
        #expect(!FileManager.default.fileExists(atPath: sidecarDestination.path))
    }

    @Test func renameKeepsTheVerifiedMemberWhenAnotherFileTakesItsOldName() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let original = Data("camera RAW".utf8)
        let replacement = Data("external RAW".utf8)
        let raw = try fixture.makeFile("Frame.ARW", bytes: original)
        let jpeg = try fixture.makeFile("Frame.JPG", bytes: Data("JPEG".utf8))
        let operations = try FileOperations(journalURL: fixture.journal) { item, checkpoint in
            if item.source == raw, case .afterPublish = checkpoint { try replacement.write(to: raw) }
        }
        let plan = try await operations.planRename(groups: [[raw, jpeg]], recipe: RenameRecipe(prefix: "Job_"))
        let destination = try #require(plan.items.first?.destination)
        let expected = FileOperationError.unplannedSourceCompanion(source: jpeg, existing: raw).localizedDescription
        let result = try await operations.run(jobID: plan.id)
        #expect(result.items.last?.error == expected)
        #expect(try Data(contentsOf: destination) == original)
        #expect(try Data(contentsOf: raw) == replacement)

        let relaunched = try FileOperations(journalURL: fixture.journal)
        try await expectSealed(relaunched, jobID: plan.id)
        let held = try #require(try await relaunched.job(id: plan.id))
        #expect(held.items.last?.error == expected)
        #expect(held.items.map(\.outcome) == [.verified, .failed])
        let parked = fixture.root.appendingPathComponent("Preserved.ARW")
        try FileManager.default.moveItem(at: raw, to: parked)
        try await expectSealed(relaunched, jobID: plan.id)
        #expect(try Data(contentsOf: destination) == original)
        #expect(try Data(contentsOf: parked) == replacement)
    }

    @Test(arguments: [FileJobKind.copy, .rename], [false, true])
    func resumeDistinguishesPublishedCompanionFromForeignCompanion(
        _ kind: FileJobKind, replacesPublishedRAW: Bool
    ) async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let original = Data("camera raw".utf8)
        let originalMetadata = Data("camera metadata".utf8)
        let raw = try fixture.makeFile("Frame.ARW", bytes: original)
        let sidecar = try fixture.makeFile("Frame.xmp", bytes: originalMetadata)
        let folder = kind == .copy ? fixture.output : fixture.source
        let recipe = RenameRecipe(prefix: "Job_")
        let interrupted = try FileOperations(journalURL: fixture.journal) { item, checkpoint in
            if item.source == sidecar, case .beforePublish = checkpoint { throw InjectedInterruption.stop }
        }
        let plan = switch kind {
        case .copy: try await interrupted.planCopy(groups: [[raw, sidecar]], primary: folder, rename: recipe)
        case .rename: try await interrupted.planRename(groups: [[raw, sidecar]], recipe: recipe)
        }
        let initial = try await interrupted.run(jobID: plan.id)
        #expect(initial.items.map(\.status) == [.complete, .failed])

        let rawDestination = folder.appendingPathComponent("Job_0001.ARW")
        let sidecarDestination = folder.appendingPathComponent("Job_0001.xmp")
        let parkedRAW = fixture.root.appendingPathComponent("Parked.ARW")
        let newcomer = replacesPublishedRAW ? rawDestination : folder.appendingPathComponent("Job_0001.JPG")
        let newcomerData = Data("foreign image".utf8)
        if replacesPublishedRAW { try FileManager.default.moveItem(at: rawDestination, to: parkedRAW) }
        try newcomerData.write(to: newcomer)

        let relaunched = try FileOperations(journalURL: fixture.journal)
        try await expectSealed(relaunched, jobID: plan.id)
        let held = try #require(try await relaunched.job(id: plan.id))
        #expect(held.completedCount == 1)
        #expect(try Data(contentsOf: replacesPublishedRAW ? parkedRAW : rawDestination) == original)
        #expect(try Data(contentsOf: newcomer) == newcomerData)
        #expect(!FileManager.default.fileExists(atPath: sidecarDestination.path))
        #expect((try? Data(contentsOf: sidecar)) == originalMetadata)

        let displaced = fixture.root.appendingPathComponent(newcomer.lastPathComponent)
        try FileManager.default.moveItem(at: newcomer, to: displaced)
        if replacesPublishedRAW { try FileManager.default.moveItem(at: parkedRAW, to: rawDestination) }
        try await expectSealed(relaunched, jobID: plan.id)
        #expect(try Data(contentsOf: rawDestination) == original)
        #expect(!FileManager.default.fileExists(atPath: sidecarDestination.path))
        #expect(try Data(contentsOf: displaced) == newcomerData)
    }

    @Test(arguments: [false, true])
    func exclusivePublishPreservesFileCreatedAfterVerification(_ createsSymbolicLink: Bool) async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let source = try fixture.makeFile("File.jpg", bytes: Data("source".utf8))
        let newcomer = Data("simultaneous writer".utf8)
        let linkTarget = try fixture.makeFile("External.txt", bytes: newcomer)
        let service = try FileOperations(journalURL: fixture.journal) { item, checkpoint in
            guard case .beforePublish = checkpoint else { return }
            if createsSymbolicLink {
                try FileManager.default.createSymbolicLink(at: item.destination, withDestinationURL: linkTarget)
            } else {
                try newcomer.write(to: item.destination)
            }
        }
        let plan = try await service.planCopy(groups: [[source]], primary: fixture.output)
        let initial = try await service.run(jobID: plan.id)
        let item = try #require(initial.items.first)
        #expect(item.status == .failed)
        #expect(item.verifiedSHA256 != nil)
        #expect(try Data(contentsOf: item.destination) == newcomer)

        let relaunched = try FileOperations(journalURL: fixture.journal)
        try await expectSealed(relaunched, jobID: plan.id)
        let recovered = try #require(try await relaunched.job(id: plan.id))
        #expect(recovered.failedCount == 1)
        #expect(try Data(contentsOf: item.destination) == newcomer)
        if createsSymbolicLink {
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: item.destination.path) == linkTarget.path)
        }
    }

    @Test func changedInPlaceRenameSourceReportsThatItsVersionChanged() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let jpeg = try fixture.makeFile("Select_0001.JPG", bytes: Data("original JPEG".utf8))
        let raw = try fixture.makeFile("Other.ARW", bytes: Data("camera raw".utf8))
        let service = try FileOperations(journalURL: fixture.journal)
        let plan = try await service.planRename(groups: [[jpeg, raw]], recipe: RenameRecipe(prefix: "Select_"))
        let replacement = Data("updated JPEG".utf8)
        try replacement.write(to: jpeg)

        let result = try await service.run(jobID: plan.id)
        #expect(result.items.map(\.outcome) == [.failed, .unattempted])
        #expect(result.items.first?.error == FileOperationError.changed(jpeg).localizedDescription)
        #expect(try Data(contentsOf: jpeg) == replacement)
        #expect(try Data(contentsOf: raw) == Data("camera raw".utf8))
        #expect(!FileManager.default.fileExists(atPath: fixture.source.appendingPathComponent("Select_0001.ARW").path))
    }

    @Test(arguments: [FileJobKind.copy, .rename])
    func resumeRejectsSameInodeCompanionRewrittenAfterPublication(_ kind: FileJobKind) async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let manager = FileManager.default
        let original = Data("camera-original".utf8)
        let replacement = Data("outside-rewrite".utf8)
        try #require(original.count == replacement.count)
        let originalDate = Date(timeIntervalSince1970: 1_600_000_000)
        let raw = try fixture.makeFile("Frame.ARW", bytes: original)
        try manager.setAttributes([.modificationDate: originalDate], ofItemAtPath: raw.path)
        let originalMetadata = Data("camera metadata".utf8)
        let sidecar = try fixture.makeFile("Frame.xmp", bytes: originalMetadata)
        let folder = kind == .copy ? fixture.output : fixture.source
        let recipe = RenameRecipe(prefix: "Job_")
        let interrupted = try FileOperations(journalURL: fixture.journal) { item, checkpoint in
            if item.source == sidecar, case .beforePublish = checkpoint { throw InjectedInterruption.stop }
        }
        let plan = switch kind {
        case .copy: try await interrupted.planCopy(groups: [[raw, sidecar]], primary: folder, rename: recipe)
        case .rename: try await interrupted.planRename(groups: [[raw, sidecar]], recipe: recipe)
        }
        #expect(try await interrupted.run(jobID: plan.id).items.map(\.status) == [.complete, .failed])

        let published = folder.appendingPathComponent("Job_0001.ARW")
        let pending = folder.appendingPathComponent("Job_0001.xmp")
        let inode = try #require(try manager.attributesOfItem(atPath: published.path)[.systemFileNumber] as? NSNumber)
        try replacement.write(to: published)
        try manager.setAttributes([.modificationDate: originalDate.addingTimeInterval(5)], ofItemAtPath: published.path)
        #expect(try manager.attributesOfItem(atPath: published.path)[.systemFileNumber] as? NSNumber == inode)

        let relaunched = try FileOperations(journalURL: fixture.journal)
        try await expectSealed(relaunched, jobID: plan.id)
        let held = try #require(try await relaunched.job(id: plan.id))
        #expect(held.items.map(\.status) == [.complete, .failed])
        #expect(!manager.fileExists(atPath: pending.path))
        #expect(try Data(contentsOf: published) == replacement)

        try original.write(to: published)
        try manager.setAttributes([.modificationDate: originalDate], ofItemAtPath: published.path)
        try await expectSealed(relaunched, jobID: plan.id)
        #expect(try Data(contentsOf: published) == original)
        #expect(!manager.fileExists(atPath: pending.path))
    }

    @Test func changedSourceCannotPublishCopy() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let source = try fixture.makeFile("File.jpg", bytes: Data("first".utf8))
        let service = try FileOperations(journalURL: fixture.journal)
        let plan = try await service.planCopy(groups: [[source]], primary: fixture.output)
        try Data("replacement".utf8).write(to: source, options: .atomic)

        let result = try await service.run(jobID: plan.id)
        let item = try #require(result.items.first)
        #expect(item.status == .failed)
        #expect(!FileManager.default.fileExists(atPath: item.destination.path))
        #expect(try Data(contentsOf: source) == Data("replacement".utf8))
    }

    @Test func restartPreservesInterruptedCompanionRename() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let raw = try fixture.makeFile("DSC0001.ARW", bytes: Data("image".utf8))
        let sidecar = try fixture.makeFile("DSC0001.xmp", bytes: Data("sidecar".utf8))
        let interrupted = try FileOperations(journalURL: fixture.journal) { item, checkpoint in
            if item.source == raw, case .afterPublish = checkpoint { throw InjectedInterruption.stop }
        }
        let plan = try await interrupted.planRename(groups: [[raw, sidecar]], recipe: RenameRecipe(prefix: "New_"))
        let reserved = Set([raw, try #require(plan.items.first?.destination)].map { CopyDestinations.captureID(for: $0) })
        #expect(reserved.count == 2)
        #expect(plan.renameReservations == reserved)
        let initial = try await interrupted.run(jobID: plan.id)
        #expect(initial.items.map(\.status) == [.failed, .pending])
        #expect(initial.renameReservations == reserved)
        #expect(FileManager.default.fileExists(atPath: sidecar.path))
        #expect(!FileManager.default.fileExists(atPath: raw.path))

        let relaunched = try FileOperations(journalURL: fixture.journal)
        #expect(try await relaunched.jobs().first?.renameReservations == reserved)
        try await expectSealed(relaunched, jobID: plan.id)
        let recovered = try #require(try await relaunched.job(id: plan.id))
        #expect(recovered.items.map(\.destination.lastPathComponent) == ["New_0001.ARW", "New_0001.xmp"])
        #expect(!recovered.isComplete)
        #expect(try Data(contentsOf: recovered.items[0].destination) == Data("image".utf8))
        #expect(!FileManager.default.fileExists(atPath: recovered.items[1].destination.path))
        #expect(try Data(contentsOf: sidecar) == Data("sidecar".utf8))
    }

    @Test func adjustedCaptureOneFolderAndSameVolumeBackupAreRejected() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let source = try fixture.makeFile("DSC0001.ARW", bytes: Data("image".utf8))
        let captureOneSettings = fixture.source.appendingPathComponent("CaptureOne", isDirectory: true)
        try FileManager.default.createDirectory(at: captureOneSettings, withIntermediateDirectories: false)
        let service = try FileOperations(journalURL: fixture.journal)

        await #expect(throws: FileOperationError.self) {
            _ = try await service.previewRename(groups: [[source]], recipe: RenameRecipe(prefix: "New_"))
        }
        await #expect(throws: FileOperationError.self) {
            _ = try await service.previewCopy(groups: [[source]], primary: fixture.output, backup: fixture.source)
        }
        #expect(try await service.jobs().isEmpty)
    }

    @Test func adjacentCaptureOneCatalogBlocksRenamePreviewConfirmationAndResumeButAllowsNamedCopy() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let image = Data("original raw".utf8)
        let source = try fixture.makeFile("Frame.ARW", bytes: image)
        let operations = try FileOperations(journalURL: fixture.journal)
        let recipe = RenameRecipe(prefix: "New_")
        let accepted = try await operations.planRename(groups: [[source]], recipe: recipe)
        let preview = try await operations.previewRename(groups: [[source]], recipe: recipe)
        let catalog = fixture.source.appendingPathComponent("Selects.COCATALOG", isDirectory: true)
        try FileManager.default.createDirectory(at: catalog, withIntermediateDirectories: false)

        await #expect(throws: FileOperationError.self) {
            _ = try await operations.previewRename(groups: [[source]], recipe: recipe)
        }
        await #expect(throws: FileOperationError.self) {
            try await operations.confirmRename(preview)
        }
        let relaunched = try FileOperations(journalURL: fixture.journal)
        let held = try await relaunched.run(jobID: accepted.id)
        #expect(held.items.first?.error == FileOperationError.dirtyCaptureOneFolder(fixture.source).localizedDescription)
        #expect(try Data(contentsOf: source) == image)
        #expect(!FileManager.default.fileExists(atPath: accepted.items[0].destination.path))

        let copyPreview = try await relaunched.previewPhotoCopy(
            groups: [PhotoCopyGroup(files: [source], outputStem: "Renamed Copy")], destination: fixture.output, conflicts: .fail
        )
        let copy = try await relaunched.confirmPhotoCopy(copyPreview, after: nil)
        #expect(try await relaunched.run(jobID: copy.id).isComplete)
        #expect(try Data(contentsOf: fixture.output.appendingPathComponent("Renamed Copy.ARW")) == image)
        #expect(try Data(contentsOf: source) == image)
    }

    @Test func captureOneProtectionCoversExactNestedOriginalsAcrossRestart() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let nested = fixture.source.appendingPathComponent("Day 1", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        let source = try fixture.makeFile("Day 1/Selected.NEF", bytes: Data("selected".utf8))
        let unrelated = try fixture.makeFile("Day 1/Unselected.NEF", bytes: Data("unselected".utf8))
        let operations = try FileOperations(journalURL: fixture.journal)
        let recipe = RenameRecipe(prefix: "New_")
        let accepted = try await operations.planRename(groups: [[source]], recipe: recipe)
        let preview = try await operations.previewRename(groups: [[source]], recipe: recipe)
        let catalog = fixture.source.appendingPathComponent("Selects.cocatalog", isDirectory: true)
        try FileManager.default.createDirectory(at: catalog, withIntermediateDirectories: false)

        await operations.setCaptureOneProtectedSources([source])
        await #expect(throws: FileOperationError.self) {
            _ = try await operations.previewRename(groups: [[source]], recipe: recipe)
        }
        await #expect(throws: FileOperationError.self) {
            try await operations.confirmRename(preview)
        }
        let relaunched = try FileOperations(journalURL: fixture.journal, captureOneProtectedSources: [source])
        let held = try await relaunched.run(jobID: accepted.id)
        #expect(held.items.first?.error == FileOperationError.captureOneReferencedOriginal(source).localizedDescription)
        #expect(FileManager.default.fileExists(atPath: source.path))
        #expect(!FileManager.default.fileExists(atPath: accepted.items[0].destination.path))

        let unrelatedRename = try await relaunched.planRename(
            groups: [[unrelated]], recipe: RenameRecipe(prefix: "Unselected_")
        )
        #expect(try await relaunched.run(jobID: unrelatedRename.id).isComplete)
        #expect(try Data(contentsOf: unrelatedRename.items[0].destination) == Data("unselected".utf8))
    }

    @Test func missingCaptureOneProtectionBlocksRenameButDoesNotBlockCopy() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let source = try fixture.makeFile("Frame.ARW", bytes: Data("original".utf8))
        let recipe = RenameRecipe(prefix: "Renamed_")
        let operations = try FileOperations(journalURL: fixture.journal)
        let accepted = try await operations.planRename(groups: [[source]], recipe: recipe)
        let relaunched = try FileOperations(journalURL: fixture.journal, captureOneProtectedSources: nil)

        do {
            _ = try await relaunched.previewRename(groups: [[source]], recipe: recipe)
            Issue.record("Expected an unavailable Capture One protection error.")
        } catch FileOperationError.captureOneProtectionUnavailable {}
        let held = try await relaunched.run(jobID: accepted.id)
        #expect(held.items.first?.error == FileOperationError.captureOneProtectionUnavailable.localizedDescription)
        #expect(FileManager.default.fileExists(atPath: source.path))
        let copy = try await relaunched.planCopy(groups: [[source]], primary: fixture.output, rename: recipe)
        #expect(try await relaunched.run(jobID: copy.id).isComplete)

        await relaunched.setCaptureOneProtectedSources([])
        try await expectSealed(relaunched, jobID: accepted.id)
        #expect(FileManager.default.fileExists(atPath: source.path))
    }

    private func expectCompanionConflict(
        between names: Set<String>, _ operation: () async throws -> FileJob
    ) async {
        do {
            _ = try await operation()
            Issue.record("Expected a collision between \(names.sorted().joined(separator: " and ")).")
        } catch FileOperationError.companionDestinationConflict(let destination, let existing) {
            #expect(Set([destination.lastPathComponent, existing.lastPathComponent]) == names)
        } catch {
            Issue.record("Expected a companion destination collision. Received \(error).")
        }
    }
}

private enum InjectedInterruption: Error { case stop }

struct TransferProgressTrace: Sendable {
    private let log = OSAllocatedUnfairLock(initialState: [TransferProgressUpdate]())

    var updates: [TransferProgressUpdate] { log.withLock { $0 } }
    var releases: Set<String> { Set(updates.flatMap(\.releasedCaptureIDs)) }

    func record(_ update: TransferProgressUpdate) { log.withLock { $0.append(update) } }

    func expectReplay(from baseline: FileJob, through result: FileJob, destinations: CopyDestinations) throws {
        let reports = updates
        let first = try #require(reports.first)
        let reference = result.copyDestinations
        var waiting = baseline.copyDestinations.waitingCaptureIDs
        var images = baseline.copyDestinations.waitingImages
        #expect(first.updatedItems.isEmpty)
        #expect(first.releasedCaptureIDs.isEmpty)
        var receipts = Dictionary(uniqueKeysWithValues: baseline.items.map { ($0.id, $0) })
        for report in reports {
            #expect(report.jobID == baseline.id)
            #expect(report.totalCount == baseline.items.count)
            #expect(report.releasedCaptureIDs.isSubset(of: waiting))
            waiting.subtract(report.releasedCaptureIDs)
            #expect(Set(report.releasedImages).isSubset(of: images))
            images.subtract(report.releasedImages)
            #expect(Set(report.updatedItems.map(\.id)).count == report.updatedItems.count)
            for item in report.updatedItems {
                #expect(receipts[item.id] != nil)
                receipts[item.id] = item
            }
            #expect(report.completedCount == receipts.values.count { $0.status == .complete })
            #expect(report.failedCount == receipts.values.count { $0.status == .failed })
        }
        #expect(receipts.count == result.items.count)
        for item in result.items {
            let receipt = try #require(receipts[item.id])
            #expect(receipt.status == item.status)
            #expect(receipt.error == item.error)
            #expect(receipt.verifiedSHA256 == item.verifiedSHA256)
        }
        let last = try #require(reports.last)
        #expect(waiting == reference.waitingCaptureIDs)
        #expect(images == reference.waitingImages)
        #expect(destinations.waitingImages == images)
        #expect(destinations.waitingCaptureIDs == reference.waitingCaptureIDs)
        #expect(last.verifiedPrimaryDirectory == reference.verifiedPrimaryDirectory)
        #expect(destinations.verifiedPrimaryDirectory == reference.verifiedPrimaryDirectory)
        #expect(last.primary.completed == reference.primary.completed)
        #expect(last.primary.total == reference.primary.total)
        #expect(destinations.primary.completed == reference.primary.completed)
        #expect(destinations.primary.total == reference.primary.total)
        #expect(last.backup.completed == reference.backup.completed)
        #expect(last.backup.total == reference.backup.total)
        #expect(destinations.backup.completed == reference.backup.completed)
        #expect(destinations.backup.total == reference.backup.total)
    }
}

struct OperationFixture {
    let root: URL
    let source: URL
    let output: URL
    let journal: URL

    init() throws {
        root = testTemporaryDirectory
            .appendingPathComponent("FrameReviewOperations-\(UUID().uuidString)", isDirectory: true)
        source = root.appendingPathComponent("Source", isDirectory: true)
        output = root.appendingPathComponent("Output", isDirectory: true)
        journal = root.appendingPathComponent("Journal/operations.sqlite3", isDirectory: false)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    }

    func makeFile(_ name: String, bytes: Data) throws -> URL {
        let file = source.appendingPathComponent(name, isDirectory: false)
        try bytes.write(to: file)
        return file
    }

    func cleanUp() { try? FileManager.default.removeItem(at: root) }
}

extension FileOperationsTests {
    @Test(arguments: ["Frame.tif", "Frame.jpg"])
    func moveChecksEachSelectedPhotoBeforeRetiringOriginals(_ developedName: String) async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let raw = try fixture.makeFile("Frame.ARW", bytes: Data([1]))
        let developed = try fixture.makeFile(developedName, bytes: Data([2]))
        let groups = developedName == "Frame.tif" ? [[raw], [developed]] : [[raw, developed]]
        let service = try FileOperations(journalURL: fixture.journal)
        let plan = try await service.planCopy(groups: groups, primary: fixture.output)
        let copy = try await service.run(jobID: plan.id)
        try #require(copy.isComplete)
        let dedicated = try fixture.makeFile(developedName + ".xmp", bytes: Data([3]))
        do {
            try await service.trashVerifiedCopySources(copy) { _ in Issue.record("Retired an original") }
            Issue.record("Missed the developed image’s XMP")
        } catch FileOperationError.unplannedSourceCompanion(_, let existing) {
            #expect(existing.lastPathComponent.lowercased() == dedicated.lastPathComponent.lowercased())
        }
        for image in [raw, developed] {
            #expect(try Data(contentsOf: image) == Data(contentsOf: fixture.output.appending(path: image.lastPathComponent)))
        }
        #expect(try Data(contentsOf: dedicated) == Data([3]))
    }

    @Test(arguments: [true, false])
    func copyChecksTheConfirmedSourceAndMoveProtectsNewCompanions(replaced: Bool) async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let image = try fixture.makeFile("Photo.JPG", bytes: Data([12]))
        let capture = try #require(try PhotoLibrary.currentCapture(containing: image))
        let audio = image.deletingPathExtension().appendingPathExtension("WAV")
        let ops = try FileOperations(journalURL: fixture.journal) { _, checkpoint in
            guard case .beforePublish = checkpoint else { return }
            try Data([15]).write(to: replaced ? image : audio, options: .atomic)
        }
        let group = PhotoCopyGroup(files: [image], reviewedCapture: capture)
        let preview = try await ops.previewPhotoTransfer(groups: [group], destination: fixture.output)
        let copy = try #require(try await ops.confirmPhotoTransfer(preview, choices: [:]))
        let result = try await ops.run(jobID: copy.id)
        if replaced {
            #expect(result.failedCount == 1)
            #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.output.path).isEmpty)
        } else {
            try #require(result.isComplete)
            #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.output.path) == ["Photo.JPG"])
            #expect(try Data(contentsOf: fixture.output.appending(path: "Photo.JPG")) == Data([12]))
            await #expect(throws: FileOperationError.self) { try await ops.trashVerifiedCopySources(result) }
            #expect(try Data(contentsOf: audio) == Data([15]))
        }
        #expect(try Data(contentsOf: image) == Data([replaced ? 15 : 12]))
    }

    @Test func duplicatesAcrossFoldersKeepTheirOriginalOrderAndOneReceipt() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        for name in ["A", "B"] {
            try FileManager.default.createDirectory(at: fixture.source.appending(path: name), withIntermediateDirectories: true)
        }
        let first = try fixture.makeFile("A/Frame.JPG", bytes: Data([1]))
        let second = try fixture.makeFile("B/Frame.JPG", bytes: Data([2]))
        let third = try fixture.makeFile("A/Other.JPG", bytes: Data([3]))
        let groups = try [first, second, third].map { file in
            PhotoCopyGroup(files: [file], reviewedCapture: try PhotoLibrary.currentCapture(containing: file))
        }
        let operations = try FileOperations(journalURL: fixture.journal)
        let job = try await operations.planDuplicates(groups)
        let copy = try await operations.run(jobID: job.id)
        try #require(copy.isComplete)
        #expect(copy.items.map(\.group) == [0, 1, 2])
        #expect(try copy.items.map { try Data(contentsOf: $0.destination) } == [Data([1]), Data([2]), Data([3])])
        #expect(copy.items.allSatisfy { $0.destination.deletingLastPathComponent() == $0.source.deletingLastPathComponent() })
        #expect(try await operations.copyLocations(for: job.id).count == 3)
    }

    @Test func pluginContextRequiresApprovedFieldsAndTheActualVerifiedFiles() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let ops = try FileOperations(journalURL: fixture.journal)
        let fields: Set<ExportMetadataField> = [.slug, .templateName]
        for name in ["A", "B"] {
            let file = try fixture.makeFile(name + ".JPG", bytes: Data([1]))
            let preview = try await ops.previewIngest(groups: [IngestGroup(files: [file])], primary: fixture.output)
            let plan = try await ops.confirmIngest(preview, context: .init(slug: name, templateName: "Editorial"))
            let copy = try await ops.run(jobID: plan.id)
            try #require(copy.isComplete)
        }
        var photos: [PhotoCapture] = []
        for try await batch in PhotoLibrary.scan(fixture.output) where batch.isComplete { photos = batch.captures }
        try #require(photos.count == 2)
        let history = try FileOperations(journalURL: fixture.journal).historyReader
        let first = try #require(photos.first { $0.filename == "A.JPG" })
        let alias = fixture.root.appending(path: "OutputAlias", directoryHint: .isDirectory)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.output)
        let aliased = first.relocated(to: alias, id: first.id)
        #expect(try await history.exportContext(for: [aliased, photos[1]], enabled: fields) == ["templateName": "Editorial"])
        #expect(try await history.exportContext(for: [first], enabled: []).isEmpty)
        #expect(try await history.exportContext(for: [first], enabled: [.slug]) == ["slug": "A"])
        #expect(try await history.exportContext(for: photos, enabled: fields) == ["templateName": "Editorial"])
        let modified = try #require(first.primary.modified)
        try Data([2]).write(to: first.primary.url)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: first.primary.url.path)
        for try await batch in PhotoLibrary.scan(fixture.output) where batch.isComplete { photos = batch.captures }
        #expect(try await history.exportContext(for: photos, enabled: fields).isEmpty)
    }

    @Test func failedIngestReleasesVerifiedEmptyFolder() async throws {
        let fixture = try OperationFixture()
        defer { fixture.cleanUp() }
        let original = try fixture.makeFile("Frame.JPG", bytes: Data([4]))
        let failing = try FileOperations(journalURL: fixture.journal) { _, stage in
            if case .beforePublish = stage { throw InjectedInterruption.stop }
        }
        let inputs = [IngestGroup(files: [original])]
        let preview = try await failing.previewIngest(groups: inputs, primary: fixture.output)
        let job = try await failing.confirmIngest(preview)
        try #require(job.isIngest)
        let failed = try await failing.run(jobID: job.id)
        try #require(failed.failedCount == 1 && failed.completedCount == 0)
        try #require(try FileManager.default.contentsOfDirectory(atPath: fixture.output.path).isEmpty)
        let reopened = try FileOperations(journalURL: fixture.journal)
        _ = try await reopened.recoverPhotoBatches()
        try await expectSealed(reopened, jobID: job.id)
        let freshRoot = fixture.root.appending(path: "Fresh", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: freshRoot, withIntermediateDirectories: false)
        let fresh = try await reopened.previewIngest(groups: inputs, primary: freshRoot)
        let second = try await reopened.confirmIngest(fresh)
        let successful = try await reopened.run(jobID: second.id)
        try #require(successful.isComplete)
        let unfinished = try await reopened.unfinishedJobs()
        #expect(!unfinished.contains { $0.id == job.id })
        let identity = try #require(FolderScanRootIdentity.identity(at: fixture.output))
        let renamed = fixture.root.appending(path: "Renamed", directoryHint: .isDirectory)
        try await reopened.renameReviewFolder(fixture.output, to: renamed, identity: identity)
        #expect(try Data(contentsOf: freshRoot.appending(path: "Frame.JPG")) == Data([4]))
    }
}
