import Foundation
import XCTest
import SlugWire
@testable import SlugWorker

extension SlugWorkerTests {
    private func fileJob(_ worker: SlugWorker, _ command: RemoteCommand) throws -> RemoteResult {
        var reply = try worker.execute(command)
        while case .copyProgress(let cursor) = reply {
            reply = try worker.execute(.continueCopy(progress: cursor, stop: false))
        }
        guard case .result(let result) = reply else { throw RemoteError("Missing receipt") }
        return result
    }

    func testDuplicateChoosesOneStemForTheCompletePhotoAndRecordsUndoRedo() throws {
        try fixture { root, _, worker in
            let files = ["Frame.ARW": seed, "Frame.jpg": jpeg, "Frame.xmp": seed, "Frame.wav": Data([42])]
            for (name, data) in files { try data.write(to: root.appendingPathComponent(name)) }
            try seed.write(to: root.appendingPathComponent("Frame copy.xmp"))
            let row = try XCTUnwrap(listing(worker).photos.first)
            XCTAssertEqual(row.files.count, files.count)
            let command = RemoteCommand.beginDuplicate(job: UUID(), targets: [.init(row)])
            let saved = try fileJob(worker, command)
            XCTAssertTrue(saved.complete && saved.failures.isEmpty, "\(saved.failures)")
            XCTAssertEqual(saved.copy?.kind, .duplicate)
            let expected = Set(files.keys.map { $0.replacingOccurrences(of: "Frame.", with: "Frame copy 2.") })
            XCTAssertEqual(Set(saved.saved), expected)
            XCTAssertEqual(try result(worker, command).job, saved.job)
            for (name, data) in files {
                XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(name)), data)
                let output = name.replacingOccurrences(of: "Frame.", with: "Frame copy 2.")
                XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(output)), data)
            }
            let undo = try fileJob(worker, .undo(job: UUID(), previous: saved.job))
            XCTAssertEqual(undo.copy?.kind, .duplicate)
            XCTAssertEqual(try listing(worker).photos, [row])
            let redo = try fileJob(worker, .undo(job: UUID(), previous: undo.job))
            XCTAssertEqual(Set(redo.saved), expected)
            XCTAssertEqual(try listing(worker).photos.count, 2)
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("Frame copy.xmp")), seed)
        }
    }

    func testDuplicateKeepsCompoundSuffixAndReservesAnEntireGroupWithoutReplacingALink() throws {
        try fixture { root, _, worker in
            try jpeg.write(to: root.appendingPathComponent("Studio.jpg"))
            try seed.write(to: root.appendingPathComponent("Studio.jpg.xmp"))
            let link = root.appendingPathComponent("Studio copy.jpg")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root.appendingPathComponent("Studio.jpg"))
            let row = try XCTUnwrap(listing(worker).photos.first)
            let result = try fileJob(worker, .beginDuplicate(job: UUID(), targets: [.init(row)]))
            XCTAssertEqual(Set(result.saved), ["Studio copy 2.jpg", "Studio copy 2.jpg.xmp"])
            XCTAssertEqual(try Data(contentsOf: link), jpeg)
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path),
                           root.appendingPathComponent("Studio.jpg").path)
        }
    }

    func testDuplicateUsesEachNestedOwnerAndReportsBothBranchesInOneRefresh() throws {
        try fixture { root, _, worker in
            for name in ["Day A", "Day B"] {
                let child = root.appendingPathComponent(name)
                try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
                try jpeg.write(to: child.appendingPathComponent("Shot.jpg"))
            }
            guard case .treePage(let initial, nil) = try worker.execute(.listTree(path: [], next: nil)) else {
                return XCTFail("Missing recursive listing")
            }
            let targets = initial.photos.map(RemotePhotoVersion.init)
            let result = try fileJob(worker, .beginDuplicate(job: UUID(), targets: targets))
            XCTAssertEqual(Set(result.saved), ["Day A/Shot copy.jpg", "Day B/Shot copy.jpg"])
            guard case .changes(let changed) = try worker.execute(.watch(path: [], priority: [])) else {
                return XCTFail("Missing new copies")
            }
            XCTAssertEqual(changed.updates.count, 2)
            XCTAssertTrue(changed.removed.isEmpty)
            _ = try fileJob(worker, .undo(job: UUID(), previous: result.job))
            guard case .changes(let removed) = try worker.execute(.watch(path: [], priority: [])) else {
                return XCTFail("Missing undo update")
            }
            XCTAssertEqual(removed.removed.count, 2)
        }
    }

    func testDuplicateRejectsStaleCompanionsAndConflictsAfterPreflight() throws {
        try fixture { root, _, worker in
            for name in ["A.jpg", "B.jpg"] { try jpeg.write(to: root.appendingPathComponent(name)) }
            let targets = try listing(worker).photos.map(RemotePhotoVersion.init)
            try seed.write(to: root.appendingPathComponent("B.jpg.xmp"))
            let stale = try fileJob(worker, .beginDuplicate(job: UUID(), targets: targets))
            XCTAssertTrue(stale.saved.isEmpty && !stale.failures.isEmpty)
            let rows = try listing(worker).photos
            let request = RemoteCommand.beginDuplicate(job: UUID(), targets: rows.map(RemotePhotoVersion.init))
            guard case .copyProgress(let start) = try worker.execute(request) else { return XCTFail("Preflight") }
            try seed.write(to: root.appendingPathComponent("B copy.jpg"))
            let stopped = try fileJob(worker, .continueCopy(progress: start, stop: false))
            XCTAssertTrue(stopped.saved.isEmpty && !stopped.failures.isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("A copy.jpg").path))
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("B copy.jpg")), seed)
        }
    }

    func testRenameMovesAPairAndCompanionsAsOneUndoAndRedo() throws {
        try fixture { root, _, worker in
            let original = ["A.ARW": seed, "A.jpg": jpeg, "A.xmp": seed, "A.wav": Data([9])]
            for (name, value) in original { try value.write(to: root.appendingPathComponent(name)) }
            let row = try XCTUnwrap(listing(worker).photos.first)
            let request = RemoteCommand.beginRename(job: UUID(), targets: [.init(row, stem: "Final 1")])
            let saved = try fileJob(worker, request)
            let renamed = try XCTUnwrap(saved.photos[row.id], "\(saved.failures)")
            XCTAssertEqual(saved.copy?.kind, .rename)
            XCTAssertEqual(renamed.name, "Final 1.ARW")
            XCTAssertEqual(saved.targets?[row.id]?.replacedImages?.count, 2)
            XCTAssertEqual(try result(worker, request).job, saved.job)
            for (leaf, data) in original {
                let name = leaf.replacingOccurrences(of: "A.", with: "Final 1.")
                XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(name)), data)
                XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(leaf).path))
            }
            guard case .changes(let change) = try worker.execute(.watch(path: [], priority: [])) else {
                return XCTFail("Missing rename update")
            }
            XCTAssertEqual(change.removed, [row.id])
            XCTAssertEqual(change.updates.map(\.photo), [renamed])
            let undo = try fileJob(worker, .undo(job: UUID(), previous: saved.job))
            XCTAssertEqual(undo.saved.count, 4, "\(undo.failures)")
            XCTAssertEqual(try listing(worker).photos.first?.name, row.name)
            let redo = try fileJob(worker, .undo(job: UUID(), previous: undo.job))
            XCTAssertEqual(redo.saved.count, 4, "\(redo.failures)")
            XCTAssertEqual(try listing(worker).photos.first?.name, renamed.name)
        }
    }

    func testRenameRefusesLateTargetsInvalidNamesAndChangesToSidecarOwnership() throws {
        try fixture { root, _, worker in
            let fm = FileManager.default
            for name in ["First.jpg", "Second.jpg"] { try jpeg.write(to: root.appendingPathComponent(name)) }
            try seed.write(to: root.appendingPathComponent("Second.jpg.xmp"))
            let rows = try listing(worker).photos
            func rename(_ a: String, _ b: String) -> RemoteCommand {
                .beginRename(job: UUID(), targets: [.init(rows[0], stem: a), .init(rows[1], stem: b)])
            }
            for stem in ["First", "../Other", ".private", "bad:name", "one", ""] {
                let result = try fileJob(worker, rename("One", stem))
                XCTAssertTrue(result.saved.isEmpty && !result.failures.isEmpty, stem)
            }
            // First has no dedicated sidecar and would attach to an unrelated RAW.
            for name in ["One.ARW", "Two.jpg.xmp", "CaptureOne", "Album.cocatalog"] {
                let neighbor = root.appendingPathComponent(name)
                try seed.write(to: neighbor)
                let failed = try fileJob(worker, rename("One", "Two"))
                XCTAssertTrue(failed.saved.isEmpty && !failed.failures.isEmpty, name)
                try fm.removeItem(at: neighbor)
            }
            guard case .copyProgress(let start) = try worker.execute(rename("One", "Two")) else {
                return XCTFail("Expected a valid rename")
            }
            try seed.write(to: root.appendingPathComponent("Two.jpg"))
            let failed = try fileJob(worker, .continueCopy(progress: start, stop: false))
            XCTAssertTrue(failed.saved.isEmpty && !failed.failures.isEmpty)
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("First.jpg")), jpeg)
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("Two.jpg")), seed)
            XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("One.jpg").path))
        }
    }

    func testRenameHistoryFollowsOnlyVerifiedReversalsAndRefusesAReplacement() throws {
        try fixture { root, _, worker in
            try jpeg.write(to: root.appendingPathComponent("A.jpg"))
            func move(_ newName: String) throws -> RemoteResult {
                let row = try XCTUnwrap(listing(worker).photos.first)
                return try fileJob(worker, .beginRename(job: UUID(), targets: [.init(row, stem: newName)]))
            }
            let first = try move("B")
            let second = try move("C")
            XCTAssertEqual(try fileJob(worker, .undo(job: UUID(), previous: second.job)).saved, ["B.jpg"])
            let undo = try fileJob(worker, .undo(job: UUID(), previous: first.job))
            XCTAssertEqual(undo.saved, ["A.jpg"], "\(undo.failures)")
            let file = root.appendingPathComponent("A.jpg")
            try jpeg.write(to: file, options: .atomic)
            let failed = try fileJob(worker, .undo(job: UUID(), previous: undo.job))
            XCTAssertTrue(failed.saved.isEmpty && !failed.failures.isEmpty)
            XCTAssertEqual(try Data(contentsOf: file), jpeg)
        }
    }

    func testRenameRetainsDedicatedSidecarsAcrossCaseChangesAndStoppedBatches() throws {
        try fixture { root, _, worker in
            try jpeg.write(to: root.appendingPathComponent("A.jpg"))
            try seed.write(to: root.appendingPathComponent("A.jpg.xmp"))
            try jpeg.write(to: root.appendingPathComponent("B.jpg"))
            let rows = try listing(worker).photos
            let command = RemoteCommand.beginRename(job: UUID(), targets: [.init(rows[0], stem: "a"), .init(rows[1], stem: "b")])
            guard case .copyProgress(let start) = try worker.execute(command),
                  case .copyProgress(let next) = try worker.execute(.continueCopy(progress: start, stop: false)) else {
                return XCTFail("Expected a verified case-only rename")
            }
            let stopped = try result(worker, .continueCopy(progress: next, stop: true))
            XCTAssertEqual(stopped.stopped, true)
            XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: root.path)), ["a.jpg", "a.jpg.xmp", "B.jpg"])
            XCTAssertEqual(try fileJob(worker, .undo(job: UUID(), previous: start.job)).saved.count, 2)
            XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: root.path)), ["A.jpg", "A.jpg.xmp", "B.jpg"])
        }
    }

    private func batches(_ worker: SlugWorker) throws -> [RemoteTrashBatch] {
        guard case .trashBatches(let batches) = try worker.execute(.listTrash) else { throw RemoteError("Missing Trash") }
        return batches
    }

    func testTrashHoldsAWholePhotoPrivatelyAndRestoresOriginalBytesOnce() throws {
        try fixture { root, state, worker in
            let files = ["Shot.ARW": seed, "Shot.jpg": jpeg, "Shot.xmp": seed, "Shot.wav": Data([3])]
            for (name, data) in files { try data.write(to: root.appendingPathComponent(name)) }
            let photo = try XCTUnwrap(listing(worker).photos.first)
            let job = UUID()
            let command = RemoteCommand.beginTrash(job: job, targets: [.init(photo)])
            let saved = try fileJob(worker, command)
            XCTAssertEqual(Set(saved.saved), Set(files.keys))
            XCTAssertEqual(saved.copy?.kind, .trash)
            XCTAssertEqual(try fileJob(worker, command).saved, saved.saved)
            XCTAssertTrue(try listing(worker).photos.isEmpty)
            let trash = root.appendingPathComponent(".slug-trash-" + job.uuidString)
            let permissions = try FileManager.default.attributesOfItem(atPath: trash.path)[.posixPermissions] as? NSNumber
            XCTAssertEqual(permissions?.intValue, 0o700)
            for (name, data) in files { XCTAssertEqual(try Data(contentsOf: trash.appendingPathComponent(name)), data) }
            let reader = try SlugWorker(root: root, expected: Directory.identifier(root), state: state)
            _ = try reader.execute(.hello(version: SlugWire.version))
            let batch = try XCTUnwrap(batches(reader).first)
            XCTAssertEqual(batch.id, job)
            XCTAssertEqual(batch.files, files.count)
            XCTAssertEqual(batch.examples, ["Shot.ARW"])
            XCTAssertNil(batch.problem)
            XCTAssertThrowsError(try reader.execute(.restoreTrash(job: UUID(), previous: job)))
            let restore = RemoteCommand.restoreTrash(job: UUID(), previous: job)
            let restored = try fileJob(worker, restore)
            XCTAssertEqual(Set(restored.saved), Set(files.keys))
            XCTAssertEqual(restored.photos[photo.id]?.files.count, files.count)
            XCTAssertEqual(try fileJob(worker, restore).job, restored.job)
            XCTAssertTrue(try batches(worker).isEmpty)
            for (name, data) in files { XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(name)), data) }
            let again = try fileJob(worker, .undo(job: UUID(), previous: restored.job))
            XCTAssertEqual(try batches(worker).map(\.id), [again.job])
            XCTAssertTrue(try listing(worker).photos.isEmpty)
            let back = try fileJob(worker, .undo(job: UUID(), previous: again.job))
            XCTAssertEqual(Set(back.saved), Set(files.keys))
            XCTAssertTrue(try batches(worker).isEmpty)
        }
    }

    func testTrashRefusesPreexistingStorageAndRechecksBeforeMoving() throws {
        try fixture { root, _, worker in
            let source = root.appendingPathComponent("Keep.jpg")
            try jpeg.write(to: source)
            let photo = try XCTUnwrap(listing(worker).photos.first)
            let job = UUID()
            try FileManager.default.createSymbolicLink(at: root.appendingPathComponent(".slug-trash-" + job.uuidString),
                                                        withDestinationURL: root)
            let failed = try fileJob(worker, .beginTrash(job: job, targets: [.init(photo)]))
            XCTAssertTrue(failed.saved.isEmpty && !failed.failures.isEmpty)
            XCTAssertEqual(try Data(contentsOf: source), jpeg)
            guard case .copyProgress(let cursor) = try worker.execute(.beginTrash(job: UUID(), targets: [.init(photo)])) else {
                return XCTFail("Expected a prepared move")
            }
            try jpeg.write(to: source, options: .atomic)
            let changed = try fileJob(worker, .continueCopy(progress: cursor, stop: false))
            XCTAssertTrue(changed.saved.isEmpty && !changed.failures.isEmpty)
            XCTAssertEqual(try Data(contentsOf: source), jpeg)
            XCTAssertTrue(try batches(worker).isEmpty)
        }
    }

    func testRestoreChecksNewNeighborsAndReplacementOfTrashedCompanions() throws {
        try fixture { root, _, worker in
            try jpeg.write(to: root.appendingPathComponent("Keep.jpg"))
            let sidecar = root.appendingPathComponent("Keep.xmp")
            try seed.write(to: sidecar)
            let photo = try XCTUnwrap(listing(worker).photos.first)
            let job = UUID()
            _ = try fileJob(worker, .beginTrash(job: job, targets: [.init(photo)]))
            try Data([77]).write(to: sidecar)
            let failed = try fileJob(worker, .restoreTrash(job: UUID(), previous: job))
            XCTAssertFalse(failed.failures.isEmpty)
            XCTAssertEqual(try Data(contentsOf: sidecar), Data([77]))
            XCTAssertTrue(try listing(worker).photos.isEmpty)
            try FileManager.default.removeItem(at: sidecar)
            let stored = root.appendingPathComponent(".slug-trash-" + job.uuidString + "/Keep.xmp")
            try seed.write(to: stored, options: .atomic)
            XCTAssertNotNil(try batches(worker).first?.problem)
            let changed = try fileJob(worker, .undo(job: UUID(), previous: job))
            XCTAssertFalse(changed.failures.isEmpty)
            XCTAssertTrue(try listing(worker).photos.isEmpty)
        }
    }

    func testTrashRestoreCanStopBetweenBranchesThenFinishRemainingGroups() throws {
        try fixture { root, _, worker in
            for day in ["One", "Two"] {
                let folder = root.appendingPathComponent(day)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                try jpeg.write(to: folder.appendingPathComponent("Photo.jpg"))
            }
            guard case .treePage(let initial, nil) = try worker.execute(.listTree(path: [], next: nil)) else {
                return XCTFail("Missing recursive listing")
            }
            let job = UUID()
            let saved = try fileJob(worker, .beginTrash(job: job, targets: initial.photos.map(RemotePhotoVersion.init)))
            XCTAssertEqual(Set(saved.saved), ["One/Photo.jpg", "Two/Photo.jpg"])
            guard case .changes(let change) = try worker.execute(.watch(path: [], priority: [])) else {
                return XCTFail("Expected both removals")
            }
            XCTAssertEqual(change.removed.count, 2)
            guard case .copyProgress(let cursor) = try worker.execute(.restoreTrash(job: UUID(), previous: job)),
                  case .copyProgress(let next) = try worker.execute(.continueCopy(progress: cursor, stop: false)) else {
                return XCTFail("Expected two restores")
            }
            let partial = try fileJob(worker, .continueCopy(progress: next, stop: true))
            XCTAssertEqual(partial.saved.count, 1)
            XCTAssertEqual(try batches(worker).first?.count, 1)
            let rest = try fileJob(worker, .restoreTrash(job: UUID(), previous: job))
            XCTAssertEqual(Set(partial.saved + rest.saved), Set(saved.saved))
            XCTAssertTrue(try batches(worker).isEmpty)
        }
    }
}
