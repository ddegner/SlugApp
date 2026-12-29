import Foundation
import XCTest
import SlugWire
@testable import SlugWorker

extension SlugWorkerTests {
    private func runFolder(_ request: RemoteCommand, on worker: SlugWorker) throws -> RemoteResult {
        var reply = try worker.execute(request)
        while case .copyProgress(let progress) = reply {
            reply = try worker.execute(.continueCopy(progress: progress, stop: false))
        }
        guard case .result(let result) = reply else { throw RemoteError("Missing folder receipt.") }
        return result
    }

    @discardableResult
    private func exampleFolder(_ root: URL, name: String = "Shoot") throws -> URL {
        let source = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: source.appendingPathComponent("Day/Empty"), withIntermediateDirectories: true)
        try jpeg.write(to: source.appendingPathComponent("Day/A.jpg"))
        try seed.write(to: source.appendingPathComponent("Day/A.jpg.xmp"))
        try Data([7, 8, 9]).write(to: source.appendingPathComponent(".index"))
        try Data(repeating: 35, count: 1_100_000).write(to: source.appendingPathComponent("Notes.txt"))
        return source
    }

    func testFolderDisclosureLeavesPhotosWatchAndCopyDestinationIntact() throws {
        try fixture { root, state, worker in
            let source = try exampleFolder(root)
            try jpeg.write(to: root.appendingPathComponent("Frame.jpg"))
            try FileManager.default.createSymbolicLink(at: source.appendingPathComponent("Link"), withDestinationURL: state)
            let reader = try SlugWorker(root: root, expected: Directory.identifier(root), state: state)
            guard case .hello(let hello) = try reader.execute(.hello(version: SlugWire.version)) else { return XCTFail() }
            XCTAssertFalse(hello.writable)
            XCTAssertEqual(hello.folderChildren, true)
            for session in [reader, worker] {
                let id = try XCTUnwrap(listing(session).photos.first?.id)
                guard case .folderChildren(let path, let names) = try session.execute(.folderChildren(path: ["Shoot"])) else {
                    return XCTFail("Missing child folders")
                }
                XCTAssertEqual(path, ["Shoot"])
                XCTAssertEqual(names, ["Day"])
                XCTAssertThrowsError(try session.execute(.folderChildren(path: ["Shoot", "Link"])))
                guard case .fields(let fields) = try session.execute(.fields(ids: [id], order: order)) else { return XCTFail() }
                XCTAssertNotNil(fields[id])
                guard case .unchanged = try session.execute(.watch(path: [], priority: [id])) else { return XCTFail() }
            }
            guard case .copyParent(let parent) = try worker.execute(.copyParent(path: [])) else { return XCTFail() }
            _ = try worker.execute(.folderChildren(path: ["Shoot"]))
            let moved = try runFolder(.beginFolder(job: UUID(), source: ["Shoot", "Day"], base: [],
                                                   operation: .move(parent: parent.token)), on: worker)
            XCTAssertEqual(moved.folder?.destination, ["Day"])
        }
    }

    func testFolderDuplicateKeepsAllFilesAndEmptyDirectoriesAndReversesOnce() throws {
        try fixture { root, _, worker in
            let source = try exampleFolder(root)
            try seed.write(to: root.appendingPathComponent("Shoot copy"))
            _ = try listing(worker)
            let command = RemoteCommand.beginFolder(job: UUID(), source: ["Shoot"], base: [], operation: .duplicate)
            let value = try runFolder(command, on: worker)
            XCTAssertTrue(value.failures.isEmpty, "\(value.failures)")
            XCTAssertEqual(value.folder?.destination, ["Shoot copy 2"])
            XCTAssertEqual(value.folder?.files, 4)
            XCTAssertEqual(value.folder?.subfolders, 2)
            let copy = root.appendingPathComponent("Shoot copy 2")
            for file in ["Day/A.jpg", "Day/A.jpg.xmp", ".index", "Notes.txt"] {
                XCTAssertEqual(try Data(contentsOf: source.appendingPathComponent(file)),
                               try Data(contentsOf: copy.appendingPathComponent(file)))
            }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: copy.appendingPathComponent("Day/Empty").path), [])
            XCTAssertEqual(try runFolder(command, on: worker).saved, value.saved)
            XCTAssertEqual(try listing(worker).children, ["Shoot", "Shoot copy 2"])
            let undo = try runFolder(.undo(job: UUID(), previous: value.job), on: worker)
            XCTAssertEqual(try listing(worker).children, ["Shoot"])
            let redo = try runFolder(.undo(job: UUID(), previous: undo.job), on: worker)
            XCTAssertEqual(redo.folder?.destination, value.folder?.destination)
            XCTAssertEqual(try Data(contentsOf: copy.appendingPathComponent("Day/A.jpg")), jpeg)
            try seed.write(to: copy.appendingPathComponent("new.txt"))
            let refused = try runFolder(.undo(job: UUID(), previous: redo.job), on: worker)
            XCTAssertTrue(refused.saved.isEmpty && !refused.failures.isEmpty)
            XCTAssertEqual(try Data(contentsOf: copy.appendingPathComponent("new.txt")), seed)
        }
    }

    func testFolderRenameRebindsAnOpenDescendantAndRejectsAReplacementDuringUndo() throws {
        try fixture { root, _, worker in
            try exampleFolder(root)
            _ = try worker.execute(.list(path: ["Shoot", "Day"], known: nil))
            let rename = RemoteCommand.beginFolder(job: UUID(), source: ["Shoot"], base: [], operation: .rename("Edited"))
            let saved = try runFolder(rename, on: worker)
            XCTAssertEqual(saved.folder?.opened, ["Edited", "Day"])
            XCTAssertEqual(try runFolder(rename, on: worker).job, saved.job)
            let reversed = try runFolder(.undo(job: UUID(), previous: saved.job), on: worker)
            XCTAssertEqual(reversed.folder?.opened, ["Shoot", "Day"])
            let redone = try runFolder(.undo(job: UUID(), previous: reversed.job), on: worker)
            let file = root.appendingPathComponent("Edited/Day/A.jpg")
            try jpeg.write(to: file, options: .atomic)
            let changed = try runFolder(.undo(job: UUID(), previous: redone.job), on: worker)
            XCTAssertTrue(changed.saved.isEmpty && !changed.failures.isEmpty)
            XCTAssertEqual(try Data(contentsOf: file), jpeg)
        }
    }

    func testFolderMovePinsBothEndsAndRefusesSelfDescendantsAndOtherShortcuts() throws {
        try fixture { root, _, worker in
            try exampleFolder(root, name: "Share/Shoot")
            let fm = FileManager.default
            let other = root.appendingPathComponent("Share/Filed")
            try fm.createDirectory(at: other, withIntermediateDirectories: false)
            _ = try worker.execute(.list(path: ["Share"], known: nil))
            func move(to path: [String]) throws -> RemoteCommand {
                guard case .copyParent(let parent) = try worker.execute(.copyParent(path: path)) else {
                    throw RemoteError("Missing folder")
                }
                return .beginFolder(job: UUID(), source: ["Share", "Shoot"], base: ["Share"], operation: .move(parent: parent.token))
            }
            for path in [[], ["Share"], ["Share", "Shoot"], ["Share", "Shoot", "Day"]] {
                XCTAssertFalse(try runFolder(move(to: path), on: worker).failures.isEmpty)
            }
            let stale = try move(to: ["Share", "Filed"])
            try fm.moveItem(at: other, to: root.appendingPathComponent("Old"))
            try fm.createDirectory(at: other, withIntermediateDirectories: false)
            XCTAssertFalse(try runFolder(stale, on: worker).failures.isEmpty)
            let moved = try runFolder(move(to: ["Share", "Filed"]), on: worker)
            XCTAssertEqual(moved.folder?.destination, ["Share", "Filed", "Shoot"])
            let undo = try runFolder(.undo(job: UUID(), previous: moved.job), on: worker)
            XCTAssertEqual(undo.folder?.destination, ["Share", "Shoot"])
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("Share/Shoot/Day/A.jpg")), jpeg)
        }
    }

    func testFolderTrashRestoresFromParentAndKeepsAnyNameConflict() throws {
        try fixture { root, state, worker in
            let source = try exampleFolder(root)
            _ = try worker.execute(.list(path: ["Shoot", "Day"], known: nil))
            let job = UUID()
            let removal = try runFolder(.beginFolder(job: job, source: ["Shoot"], base: [], operation: .trash), on: worker)
            XCTAssertEqual(removal.folder?.opened, [])
            XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
            let reader = try SlugWorker(root: root, expected: Directory.identifier(root), state: state)
            _ = try reader.execute(.hello(version: SlugWire.version))
            guard case .trashBatches(let items) = try reader.execute(.listTrashWithFolders) else { return XCTFail("Missing Server Trash") }
            // Earlier clients understand only photo batches.
            guard case .trashBatches(let legacy) = try reader.execute(.listTrash) else { return XCTFail("Missing list") }
            XCTAssertTrue(legacy.isEmpty)
            XCTAssertEqual(items.first?.id, job)
            XCTAssertEqual(items.first?.isFolder, true)
            XCTAssertEqual(items.first?.files, 4)
            XCTAssertThrowsError(try reader.execute(.restoreTrash(job: UUID(), previous: job)))
            try seed.write(to: source)
            let conflict = try runFolder(.restoreTrash(job: UUID(), previous: job), on: worker)
            XCTAssertFalse(conflict.failures.isEmpty)
            XCTAssertEqual(try Data(contentsOf: source), seed)
            try FileManager.default.removeItem(at: source)
            let restore = try runFolder(.restoreTrash(job: UUID(), previous: job), on: worker)
            XCTAssertEqual(restore.folder?.destination, ["Shoot"])
            XCTAssertEqual(try Data(contentsOf: source.appendingPathComponent("Day/A.jpg")), jpeg)
            guard case .trashBatches(let empty) = try worker.execute(.listTrashWithFolders) else { return XCTFail("Missing list") }
            XCTAssertTrue(empty.isEmpty)
            let again = try runFolder(.undo(job: UUID(), previous: restore.job), on: worker)
            XCTAssertTrue(again.complete && !again.saved.isEmpty)
            let back = try runFolder(.undo(job: UUID(), previous: again.job), on: worker)
            XCTAssertEqual(back.folder?.destination, ["Shoot"])
        }
    }

    func testFolderJobRefusesUnissuedReplacedAndLinkedSourcesAndShortcutRoot() throws {
        try fixture { root, state, worker in
            let fm = FileManager.default
            let original = try exampleFolder(root)
            func refuse(_ path: [String], base: [String] = []) throws {
                let failed = try runFolder(.beginFolder(job: UUID(), source: path, base: base, operation: .trash), on: worker)
                XCTAssertTrue(failed.saved.isEmpty && !failed.failures.isEmpty)
            }
            try refuse(["Shoot"])
            _ = try listing(worker)
            try refuse([])
            try refuse(["Shoot"], base: ["Shoot"])
            try refuse([".."])
            try refuse(["Shoot", "Day"])
            try fm.moveItem(at: original, to: root.appendingPathComponent("Original"))
            try exampleFolder(root)
            _ = try worker.execute(.folderChildren(path: ["Shoot"]))
            try refuse(["Shoot"])
            _ = try listing(worker)
            try fm.createSymbolicLink(at: original.appendingPathComponent(".hidden"), withDestinationURL: state)
            try refuse(["Shoot"])
            try fm.removeItem(at: original.appendingPathComponent(".hidden"))
            try fm.createDirectory(at: original.appendingPathComponent("Day/CaptureOne"), withIntermediateDirectories: false)
            try refuse(["Shoot"])
            XCTAssertTrue(fm.fileExists(atPath: original.path))
        }
    }

    func testFolderStopRemovesOnlyItsOwnStageAndNeverPublishesPartialCopies() throws {
        try fixture { root, _, worker in
            let fm = FileManager.default
            try exampleFolder(root)
            _ = try listing(worker)
            for replacement in [false, true] {
                let job = UUID()
                let command = RemoteCommand.beginFolder(job: job, source: ["Shoot"], base: [], operation: .duplicate)
                guard case .copyProgress(let begin) = try worker.execute(command),
                      case .copyProgress(let next) = try worker.execute(.continueCopy(progress: begin, stop: false)) else {
                    return XCTFail("Expected a staged copy")
                }
                let stage = root.appendingPathComponent(".slug-folder-" + job.uuidString)
                let replaced = stage.appendingPathComponent(".index")
                if replacement { try seed.write(to: replaced, options: .atomic) }
                let stopped = try runFolder(.continueCopy(progress: next, stop: true), on: worker)
                XCTAssertEqual(stopped.stopped, true)
                XCTAssertTrue(stopped.saved.isEmpty)
                XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("Shoot copy").path))
                if replacement { XCTAssertEqual(try Data(contentsOf: replaced), seed) }
                else { XCTAssertFalse(fm.fileExists(atPath: stage.path)) }
            }
        }
    }

    func testFolderLateConflictsAndSourceChangesBlockPublication() throws {
        try fixture { root, _, worker in
            let source = try exampleFolder(root)
            _ = try listing(worker)
            for adding in [false, true] {
                let request = RemoteCommand.beginFolder(job: UUID(), source: ["Shoot"], base: [], operation: .rename("New"))
                guard case .copyProgress(let cursor) = try worker.execute(request) else { return XCTFail("No plan") }
                let late = adding ? source.appendingPathComponent("Extra.jpg") : root.appendingPathComponent("New")
                try jpeg.write(to: late)
                let refused = try runFolder(.continueCopy(progress: cursor, stop: false), on: worker)
                XCTAssertTrue(refused.complete && refused.saved.isEmpty && !refused.failures.isEmpty)
                XCTAssertEqual(try Data(contentsOf: late), jpeg)
                try FileManager.default.removeItem(at: late)
            }
            let changed = try runFolder(.beginFolder(job: UUID(), source: ["Shoot"], base: [], operation: .rename("SHOOT")), on: worker)
            XCTAssertEqual(changed.saved, ["SHOOT"])
            XCTAssertEqual(try listing(worker).children, ["SHOOT"])
        }
    }

    func testFolderRenameKeepsPhotoAndFolderTrashBoundToOriginalParent() throws {
        try fixture { root, _, worker in
            let first = try exampleFolder(root)
            try jpeg.write(to: first.appendingPathComponent("Photo.jpg"))
            guard case .folder(let folder) = try worker.execute(.list(path: ["Shoot"], known: nil)),
                  let photo = folder.photos.first else { return XCTFail("Source folder missing") }
            let photoJob = try runFolder(.beginTrash(job: UUID(), targets: [.init(photo)]), on: worker)
            let folderJob = try runFolder(.beginFolder(job: UUID(), source: ["Shoot", "Day"], base: [], operation: .trash),
                                          on: worker)
            _ = try worker.execute(.list(path: ["Shoot"], known: nil))
            let renamed = try runFolder(.beginFolder(job: UUID(), source: ["Shoot"], base: [], operation: .rename("Trip")),
                                        on: worker)
            XCTAssertEqual(renamed.folder?.opened, ["Trip"])
            try exampleFolder(root)
            _ = try worker.execute(.list(path: ["Shoot"], known: nil))
            guard case .trashBatches(let wrong) = try worker.execute(.listTrashWithFolders) else { return XCTFail("Missing list") }
            XCTAssertTrue(wrong.isEmpty)
            XCTAssertThrowsError(try worker.execute(.restoreTrash(job: UUID(), previous: photoJob.job)))
            _ = try worker.execute(.list(path: ["Trip"], known: nil))
            guard case .trashBatches(let actual) = try worker.execute(.listTrashWithFolders) else { return XCTFail("Missing list") }
            XCTAssertEqual(Set(actual.map(\.id)), [photoJob.job, folderJob.job])
            for job in [photoJob.job, folderJob.job] {
                let result = try runFolder(.restoreTrash(job: UUID(), previous: job), on: worker)
                XCTAssertTrue(result.complete && !result.saved.isEmpty, "\(result.failures)")
            }
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("Trip/Photo.jpg")), jpeg)
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("Trip/Day/A.jpg")), jpeg)
            XCTAssertFalse(FileManager.default.fileExists(atPath: first.appendingPathComponent("Photo.jpg").path))
        }
    }
}
