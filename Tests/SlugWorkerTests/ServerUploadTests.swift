import Foundation
import XCTest
import SlugWire
@testable import SlugWorker

extension SlugWorkerTests {
    private func upload(_ name: String, _ data: Data) -> RemoteUploadFile {
        RemoteUploadFile(name: name, bytes: Int64(data.count), modifiedNanoseconds: 1_700_000_000_123_456_000)
    }

    private func uploadStart(_ worker: SlugWorker, _ groups: [[RemoteUploadFile]],
                             to path: [String] = []) throws -> RemoteCopyProgress {
        let reply = try worker.execute(.beginUpload(job: UUID(), destination: path, groups: groups))
        guard case .copyProgress(let progress) = reply else { throw RemoteError("Upload was refused. \(reply)") }
        return progress
    }

    private func send(_ worker: SlugWorker, _ progress: RemoteCopyProgress, _ member: Int,
                      _ data: Data, offset: Int64 = 0) throws {
        let reply = try worker.execute(.uploadChunk(progress: progress, member: member, offset: offset,
                                                   data: data, checksum: digest(data)))
        guard case .ok = reply else { throw RemoteError("Chunk refused. \(reply)") }
    }

    private func reverseUpload(_ worker: SlugWorker, _ previous: UUID) throws -> RemoteResult {
        var reply = try worker.execute(.undo(job: UUID(), previous: previous))
        while case .copyProgress(let progress) = reply {
            reply = try worker.execute(.continueCopy(progress: progress, stop: false))
        }
        guard case .result(let result) = reply else { throw RemoteError("No receipt") }
        return result
    }

    func testOnlyTheOriginalVisitAndExactCursorCanFinishAnUpload() throws {
        try fixture { root, _, worker in
            _ = try listing(worker)
            let cursor = try uploadStart(worker, [[upload("A.jpg", jpeg)]])
            let other = UUID()
            _ = try worker.execute(.visit(id: other, request: .list(path: [], known: nil)))
            let finish = RemoteCommand.continueCopy(progress: cursor, stop: false)
            XCTAssertThrowsError(try worker.execute(.visit(id: other, request: finish)))
            XCTAssertThrowsError(try worker.execute(.releaseVisit(id: nil)))
            var stale = cursor
            stale.completed += 1
            XCTAssertThrowsError(try worker.execute(.continueCopy(progress: stale, stop: true)))
            XCTAssertThrowsError(try worker.execute(.continueTemplate(progress: .init(job: cursor.job), stop: true)))
            try send(worker, cursor, 0, jpeg)
            XCTAssertThrowsError(try worker.execute(.visit(id: other, request: .outcome(job: cursor.job))))
            let file = root.appendingPathComponent("A.jpg")
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
            let saved = try result(worker, finish)
            XCTAssertEqual(saved.saved, ["A.jpg"])
            XCTAssertThrowsError(try worker.execute(finish))
            XCTAssertEqual(try result(worker, .outcome(job: cursor.job)).saved, saved.saved)
            XCTAssertEqual(try Data(contentsOf: file), jpeg)
            _ = try worker.execute(.releaseVisit(id: other))
        }
    }

    func testRecoveringAnUploadDiscardsUnpublishedBytesAndRetiresItsCursor() throws {
        try fixture { root, _, worker in
            _ = try listing(worker)
            let cursor = try uploadStart(worker, [[upload("A.jpg", jpeg)]])
            try send(worker, cursor, 0, jpeg)
            let receipt = try result(worker, .outcome(job: cursor.job))
            XCTAssertTrue(receipt.complete && receipt.stopped == true && receipt.saved.isEmpty)
            XCTAssertThrowsError(try worker.execute(.continueCopy(progress: cursor, stop: false)))
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
            XCTAssertTrue(try listing(worker).photos.isEmpty)
        }
    }

    func testUploadVerifiesEveryBlockBeforePublishingAPairAndSupportsUndoRedo() throws {
        try fixture { root, _, worker in
            _ = try listing(worker)
            let raw = Data(repeating: 55, count: SlugWire.chunk + 43)
            let cursor = try uploadStart(worker, [[upload("Day.NEF", raw), upload("Day.jpg", jpeg), upload("Day.xmp", seed)]])
            try send(worker, cursor, 0, raw.prefix(SlugWire.chunk))
            try send(worker, cursor, 0, raw.suffix(43), offset: Int64(SlugWire.chunk))
            try send(worker, cursor, 1, jpeg)
            try send(worker, cursor, 2, seed)
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Day.NEF").path))
            XCTAssertThrowsError(try listing(worker))
            let saved = try result(worker, .continueCopy(progress: cursor, stop: false))
            XCTAssertEqual(saved.saved, ["Day.NEF", "Day.jpg", "Day.xmp"])
            XCTAssertEqual(saved.copy?.kind, .upload)
            XCTAssertEqual(try result(worker, .outcome(job: cursor.job)).saved, saved.saved)
            XCTAssertEqual(try result(worker, .beginUpload(job: cursor.job, destination: [], groups: [])).saved, saved.saved)
            let folder = try listing(worker)
            XCTAssertEqual(folder.photos.count, 1)
            let first = try XCTUnwrap(folder.photos.first?.files.first)
            XCTAssertEqual(first.modified.timeIntervalSince1970, 1_700_000_000.123456, accuracy: 0.000001)
            let undo = try reverseUpload(worker, cursor.job)
            XCTAssertTrue(undo.complete && undo.failures.isEmpty && undo.copy?.removed == true)
            XCTAssertTrue(try listing(worker).photos.isEmpty)
            let redo = try reverseUpload(worker, undo.job)
            XCTAssertEqual(redo.saved, saved.saved)
            for (name, data) in [("Day.NEF", raw), ("Day.jpg", jpeg), ("Day.xmp", seed)] {
                XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(name)), data)
            }
            let destination = root.appendingPathComponent("Day.xmp")
            try seed.write(to: destination, options: .atomic)
            let refused = try reverseUpload(worker, redo.job)
            XCTAssertFalse(refused.failures.isEmpty)
            XCTAssertEqual(try Data(contentsOf: destination), seed)
            XCTAssertEqual(try listing(worker).photos.first?.files.count, 3)
        }
    }

    func testUploadStopAndDisconnectKeepOnlyAcknowledgedGroups() throws {
        for stop in [true, false] {
            try fixture { root, _, worker in
                _ = try listing(worker)
                let cursor = try uploadStart(worker, [[upload("Brief.pdf", seed)], [upload("A.jpg", jpeg), upload("A.xmp", seed)]])
                try send(worker, cursor, 0, seed)
                guard case .copyProgress(let next) = try worker.execute(.continueCopy(progress: cursor, stop: false)) else {
                    return XCTFail("Missing progress")
                }
                try send(worker, next, 0, jpeg)
                try send(worker, next, 1, seed.prefix(11))
                if stop { _ = try worker.execute(.continueCopy(progress: next, stop: true)) }
                else { _ = try worker.execute(.hello(version: SlugWire.version)) }
                let stopped = try result(worker, .outcome(job: cursor.job))
                XCTAssertTrue(stopped.complete && stopped.stopped == true)
                XCTAssertEqual(stopped.saved, ["Brief.pdf"])
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["Brief.pdf"])
                XCTAssertTrue(try listing(worker).photos.isEmpty)
                let undo = try reverseUpload(worker, cursor.job)
                XCTAssertEqual(undo.saved, ["Brief.pdf"])
                XCTAssertEqual(try reverseUpload(worker, undo.job).saved, ["Brief.pdf"])
                XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("Brief.pdf")), seed)
            }
        }
    }

    func testUploadRefusesMalformedOrTruncatedStreamsWithoutLeavingStagingFiles() throws {
        try fixture { root, _, worker in
            _ = try listing(worker)
            for problem in ["digest", "offset", "order", "oversize", "empty", "truncated", "replay"] {
                let cursor = try uploadStart(worker, [[upload("A.jpg", jpeg)]])
                if problem == "replay" { try send(worker, cursor, 0, jpeg) }
                let data = problem == "oversize" ? Data(repeating: 0, count: SlugWire.chunk + 1) :
                    (problem == "empty" ? Data() : jpeg)
                let command = RemoteCommand.uploadChunk(progress: cursor, member: problem == "order" ? 1 : 0,
                    offset: problem == "offset" ? 1 : 0, data: data, checksum: problem == "digest" ? "wrong" : try digest(data))
                let stopped = try result(worker, problem == "truncated" ? .continueCopy(progress: cursor, stop: false) : command)
                XCTAssertTrue(stopped.complete && !stopped.failures.isEmpty && stopped.saved.isEmpty, problem)
                XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty, problem)
            }
        }
    }

    func testUploadPreflightsAllNamesUnissuedDestinationsAndUnsafeAssociations() throws {
        try fixture { root, state, worker in
            let fm = FileManager.default
            try jpeg.write(to: root.appendingPathComponent("Existing.jpg"))
            try seed.write(to: root.appendingPathComponent("Brief.pdf"))
            try fm.createSymbolicLink(at: root.appendingPathComponent("Link"), withDestinationURL: state)
            _ = try listing(worker)
            let child = root.appendingPathComponent("New")
            try fm.createDirectory(at: child, withIntermediateDirectories: false)
            let lead = [upload("First.jpg", jpeg)]
            for name in ["Existing.jpg", "existing.NEF", "Existing.xmp", "Link", "brief.pdf", "First.jpg",
                         "First.NEF", "../Other.jpg", "a/b.jpg", ".slug-undo-file", "CaptureOne", ""] {
                let response = try result(worker, .beginUpload(job: UUID(), destination: [], groups: [lead, [upload(name, seed)]]))
                XCTAssertFalse(response.failures.isEmpty, name)
                XCTAssertTrue(response.saved.isEmpty)
            }
            for path in [["New"], [".."], ["Link"]] {
                let refused = try result(worker, .beginUpload(job: UUID(), destination: path, groups: [lead]))
                XCTAssertFalse(refused.failures.isEmpty)
            }
            XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("First.jpg").path))
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("Brief.pdf")), seed)
            let reader = try SlugWorker(root: root, expected: Directory.identifier(root), state: state)
            _ = try reader.execute(.hello(version: SlugWire.version))
            _ = try listing(reader)
            XCTAssertThrowsError(try reader.execute(.beginUpload(job: UUID(), destination: [], groups: [lead])))
        }
    }

    func testUploadIntoAListedChildKeepsOrdinaryFilesAndRefusesALateCollision() throws {
        try fixture { root, _, worker in
            let child = root.appendingPathComponent("Desk")
            let fm = FileManager.default
            try fm.createDirectory(at: child, withIntermediateDirectories: false)
            _ = try listing(worker)
            let cursor = try uploadStart(worker, [[upload("Notes", Data())], [upload("A.xmp", seed)]], to: ["Desk"])
            try send(worker, cursor, 0, Data())
            guard case .copyProgress(let next) = try worker.execute(.continueCopy(progress: cursor, stop: false)) else {
                return XCTFail("Expected next group")
            }
            try send(worker, next, 0, seed)
            let conflict = child.appendingPathComponent("A.xmp")
            try jpeg.write(to: conflict)
            let saved = try result(worker, .continueCopy(progress: next, stop: false))
            XCTAssertEqual(saved.saved, ["Desk/Notes"])
            XCTAssertFalse(saved.failures.isEmpty)
            XCTAssertEqual(try Data(contentsOf: conflict), jpeg)
            XCTAssertEqual(try Data(contentsOf: child.appendingPathComponent("Notes")), Data())
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: child.path).sorted(), ["A.xmp", "Notes"])
            XCTAssertEqual(try reverseUpload(worker, cursor.job).saved, ["Desk/Notes"])
        }
    }

    func testUploadNeverFollowsAReplacedDirectoryOrDeletesAReplacedStage() throws {
        try fixture { root, _, worker in
            let fm = FileManager.default
            let child = root.appendingPathComponent("Desk")
            let old = root.appendingPathComponent("Old")
            try fm.createDirectory(at: child, withIntermediateDirectories: false)
            _ = try listing(worker)
            let cursor = try uploadStart(worker, [[upload("New.jpg", jpeg)]], to: ["Desk"])
            try send(worker, cursor, 0, jpeg)
            let file = try XCTUnwrap(fm.contentsOfDirectory(at: child, includingPropertiesForKeys: nil).first)
            try seed.write(to: file, options: .atomic)
            try fm.moveItem(at: child, to: old)
            try fm.createDirectory(at: child, withIntermediateDirectories: false)
            let failed = try result(worker, .continueCopy(progress: cursor, stop: false))
            XCTAssertTrue(failed.saved.isEmpty && !failed.failures.isEmpty)
            XCTAssertTrue(try fm.contentsOfDirectory(atPath: child.path).isEmpty)
            XCTAssertEqual(try Data(contentsOf: old.appendingPathComponent(file.lastPathComponent)), seed)
        }
    }
}
