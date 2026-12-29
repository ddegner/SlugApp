import Foundation
import XCTest
#if os(Linux)
import Glibc
#else
import Darwin
#endif
import SlugWire
import FrameReviewMetadata
@testable import SlugWorker

extension SlugWorkerTests {
    func testReleaseMatchesMajorAndMinorOnly() throws {
        try SlugWire.checkVersion(app: "0.2.0", server: "0.2.7")
        try SlugWire.checkVersion(app: "0.2.7", server: "0.2.0")
        for other in ["0.3.0", "0.20.0", "1.2.0"] {
            XCTAssertThrowsError(try SlugWire.checkVersion(app: "0.2.7", server: other)) { error in
                XCTAssertTrue(error.localizedDescription.contains("Update Slug on this Mac to \(other.dropLast())x"))
                XCTAssertTrue(error.localizedDescription.contains(other))
            }
            XCTAssertThrowsError(try SlugWire.checkVersion(app: other, server: "0.2.7")) { error in
                XCTAssertTrue(error.localizedDescription.contains("Update Slug Server"))
                XCTAssertTrue(error.localizedDescription.contains("0.2.7"))
            }
        }
        for invalid in ["", "0", "0.2", "0..2", "0.2.", "0.2.-1", "0.2.1.0", "0.2.1beta", "0.02.0", " 0.2.0"] {
            XCTAssertThrowsError(try SlugWire.checkVersion(app: invalid, server: "0.2.0"))
            XCTAssertThrowsError(try SlugWire.checkVersion(app: "0.2.0", server: invalid))
        }
    }

    func testWrongReleaseCannotAcquireWriterBrowseOrRegainAccessByWatching() throws {
        try fixture { root, state, _ in
            let receipts = state.appendingPathComponent("other")
            try FileManager.default.createDirectory(at: receipts, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            let rejected = try SlugWorker(root: root, expected: Directory.identifier(root), state: receipts)
            for version in ["999.2.0", "0.20", "invalid"] {
                XCTAssertThrowsError(try rejected.execute(.hello(version: version)))
                XCTAssertThrowsError(try listing(rejected))
                XCTAssertThrowsError(try rejected.execute(.watch(path: [], priority: [], requestWriteAccess: true)))
                XCTAssertThrowsError(try rejected.execute(.undo(job: UUID(), previous: UUID())))
            }
            let accepted = try SlugWorker(root: root, expected: Directory.identifier(root), state: receipts)
            let parts = SlugWire.version.split(separator: ".")
            let patch = "\(parts[0]).\(parts[1]).\(parts[2] == "0" ? 7 : 0)"
            guard case .hello(let reply) = try accepted.execute(.hello(version: patch, build: SlugWire.build + 1))
            else { return XCTFail() }
            XCTAssertTrue(reply.writable)
            XCTAssertEqual(reply.version, SlugWire.version)
            XCTAssertEqual(reply.build, SlugWire.build)
            _ = try listing(accepted)
        }
    }

    func testRestoredImageProofSurvivesAChangeOfWorker() throws {
        try fixture { root, state, _ in
            let receipts = state.appendingPathComponent("second")
            try FileManager.default.createDirectory(at: receipts, withIntermediateDirectories: false,
                                                     attributes: [.posixPermissions: 0o700])
            let url = root.appendingPathComponent("A.jpg")
            try jpeg.write(to: url)
            func reconnect() throws -> SlugWorker {
                let worker = try SlugWorker(root: root, expected: Directory.identifier(root), state: receipts)
                _ = try worker.execute(.hello(version: SlugWire.version))
                _ = try listing(worker)
                return worker
            }
            let first = UUID(), second = UUID(), reversal = UUID()
            do {
                let worker = try reconnect()
                let id = try XCTUnwrap(listing(worker).photos.first?.id)
                _ = try result(worker, .save(job: first, ids: [id], policy: .sidecar,
                                              patch: .init(caption: .set("Caption")), order: order))
                _ = try result(worker, .save(job: second, ids: [id], policy: .jpeg,
                                              patch: .init(rating: .set(5)), order: order))
                let restored = try result(worker, .undo(job: reversal, previous: second))
                XCTAssertEqual(restored.saved, ["A.jpg"])
                XCTAssertEqual(try Data(contentsOf: url), jpeg)
            }
            let again = try reconnect()
            _ = try again.execute(.resumeHistory(jobs: [reversal]))
            let job = UUID()
            let removed = try result(again, .undo(job: job, previous: first))
            XCTAssertEqual(removed.saved, ["A.jpg.xmp"])
            XCTAssertEqual(try result(again, .undo(job: job, previous: first)).saved, removed.saved)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.appendingPathExtension("xmp").path))
        }
    }

    func testTornMetadataLogKeepsOnlyVerifiedChangesAndNeverReplays() throws {
        try fixture { root, state, _ in
            let folder = try Directory(root: root, expected: Directory.identifier(root), path: [])
            let job = UUID()
            var record = Receipt(rootID: folder.rootID, folderID: folder.dirID, path: [], result: RemoteResult(job: job))
            let target = RemoteTarget("A.jpg")
            record.result.targets = ["a": target, "b": RemoteTarget("B.jpg")]
            let fd = open(state.path, O_RDONLY | O_DIRECTORY)
            XCTAssertGreaterThanOrEqual(fd, 0)
            defer { close(fd) }
            let file = state.appendingPathComponent(job.uuidString + ".progress")
            let log = try MetadataLog(record, directory: fd)
            func intent(_ name: String, _ id: String) throws {
                let change = Directory.Change(name: name, file: nil, before: nil, after: seed)
                try log.intent(Reversal(change, photo: id), path: name, owner: nil)
            }
            try intent("A.jpg.xmp", "a")
            var saved = target
            saved.state = .saved
            try log.verified(RemotePhoto(id: "a", files: [], ambiguous: false), id: "a", target: saved,
                             restored: nil, boundary: true)
            let boundary = try MetadataLog.recover(Data(contentsOf: file))
            XCTAssertEqual(boundary.result.saved, ["A.jpg.xmp"])
            XCTAssertTrue(boundary.result.complete && boundary.result.stopped == true)
            try intent("B.jpg.xmp", "b")
            let torn = try Data(contentsOf: file) + Data("{\"verified\"".utf8)
            let recovered = try MetadataLog.recover(torn)
            XCTAssertEqual(recovered.changes.map(\.name), ["A.jpg.xmp"])
            XCTAssertEqual(recovered.result.uncertain, "B.jpg.xmp")
            XCTAssertEqual(recovered.result.targets?["b"]?.state, .uncertain)
            XCTAssertFalse(recovered.result.complete)
        }
    }

    func testEitherSyncFailurePreventsPublication() throws {
        try fixture { root, _, _ in
            let directory = try Directory(root: root, expected: Directory.identifier(root), path: [])
            let pipe = Pipe() // A pipe cannot be synced.
            let bad = pipe.fileHandleForWriting
            for failLog in [true, false] {
                var reachedSync = false
                XCTAssertThrowsError(try directory.publish("A.jpg.xmp", replacing: nil, with: seed,
                    syncBeforeExchange: { handle in
                        let stage = try XCTUnwrap(handle)
                        reachedSync = true
                        try MetadataLog.sync(failLog ? bad : stage, alongside: failLog ? stage : bad)
                    }, verify: { _ in XCTFail("Cannot publish after a failed sync") }))
                XCTAssertTrue(reachedSync)
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
            }
        }
    }

    func testUnchangedRowsAroundOneChangeStayOutOfUndoAndRedo() throws {
        try fixture { root, state, worker in
            for name in ["A.jpg", "B.jpg", "C.jpg"] { try jpeg.write(to: root.appendingPathComponent(name)) }
            let rows = try listing(worker).photos
            let edit = XMPPatch(caption: .set("Desk"))
            _ = try result(worker, .save(job: UUID(), ids: [rows[0].id, rows[2].id], policy: .sidecar,
                                          patch: edit, order: order))
            let before = try ["A", "C"].map { try Data(contentsOf: root.appendingPathComponent($0 + ".jpg.xmp")) }
            let job = UUID()
            let reply = try result(worker, .save(job: job, ids: rows.map(\.id), policy: .sidecar, patch: edit, order: order))
            XCTAssertEqual(reply.saved, ["B.jpg.xmp"])
            let directory = try Directory(root: root, expected: Directory.identifier(root), path: [])
            let receipt = try XCTUnwrap(Journal(url: state, directory: directory).lookup(job))
            XCTAssertEqual(rows.compactMap { receipt.result.targets?[$0.id]?.state }, [.unchanged, .saved, .unchanged])
            XCTAssertEqual(receipt.changes.map(\.photo), [rows[1].id])
            XCTAssertNil(receipt.pending)
            let undo = try result(worker, .undo(job: UUID(), previous: job))
            XCTAssertEqual(undo.saved, reply.saved)
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("B.jpg.xmp").path))
            XCTAssertEqual(try ["A", "C"].map { try Data(contentsOf: root.appendingPathComponent($0 + ".jpg.xmp")) }, before)
            let redo = try result(worker, .undo(job: UUID(), previous: undo.job))
            XCTAssertEqual(redo.saved, reply.saved)
        }
    }

    func testOtherFolderCanReadDuringSaveAndUndoButCannotTakeOverTheWriter() throws {
        try fixture { root, _, worker in
            let child = root.appendingPathComponent("Next")
            try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
            try jpeg.write(to: child.appendingPathComponent("A0.jpg"))
            for index in 0..<35 { try jpeg.write(to: root.appendingPathComponent("A\(index).jpg")) }
            let ids = try listing(worker).photos.map(\.id)
            let save = UUID(), visit = UUID()
            let request = RemoteCommand.save(job: save, ids: ids, policy: .sidecar,
                patch: .init(caption: .set("Original folder")), order: order, reportProgress: true)
            guard case .templateProgress(let cursor) = try worker.execute(request),
                  case .folder(let next) = try worker.execute(.visit(id: visit, request: .list(path: ["Next"], known: nil)))
            else { return XCTFail() }
            let id = try XCTUnwrap(next.photos.first?.id)
            func checkChild() throws {
                guard case .fields(let fields) = try worker.execute(.visit(id: visit, request: .fields(ids: [id], order: order))),
                      case .previews(let tiles) = try worker.execute(.visit(id: visit, request: .previews(ids: [id], size: 384)))
                else { return XCTFail() }
                XCTAssertNil(try XCTUnwrap(fields[id]).values.caption)
                XCTAssertNotNil(tiles[id])
                XCTAssertThrowsError(try worker.execute(.visit(id: visit, request: request)))
                XCTAssertThrowsError(try worker.execute(.releaseVisit(id: nil)))
            }
            try checkChild()
            XCTAssertThrowsError(try worker.execute(.visit(id: visit, request: .continueTemplate(progress: cursor, stop: true))))
            var reply = try worker.execute(.continueTemplate(progress: cursor, stop: false))
            while case .templateProgress(let next) = reply {
                reply = try worker.execute(.continueTemplate(progress: next, stop: false))
            }
            guard case .result(let done) = reply else { return XCTFail() }
            XCTAssertEqual(done.saved.count, ids.count)
            let undo = RemoteCommand.undo(job: UUID(), previous: save, reportProgress: true)
            guard case .templateProgress(let step) = try worker.execute(undo) else { return XCTFail() }
            try checkChild()
            let partial = try result(worker, .continueTemplate(progress: step, stop: true))
            XCTAssertEqual(partial.stopped, true)
            XCTAssertEqual(partial.saved.count, step.verified)
            XCTAssertEqual(try result(worker, undo).saved, partial.saved)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: child.path), ["A0.jpg"])
            _ = try worker.execute(.releaseVisit(id: visit))
            XCTAssertThrowsError(try worker.execute(.visit(id: visit, request: .fields(ids: [id], order: order))))
        }
    }

    func testSaveCheckpointAllowsReadsAndSurvivesStopOrLostReply() throws {
        for stop in [true, false] {
            try fixture { root, state, worker in
                for index in 0..<35 { try jpeg.write(to: root.appendingPathComponent("A\(index).jpg")) }
                let rows = try listing(worker).photos
                let ids = rows.map(\.id)
                let job = UUID()
                let save = RemoteCommand.save(job: job, ids: ids, policy: .sidecar,
                    patch: .init(caption: .set("Once")), order: order, reportProgress: true)
                guard case .templateProgress(let cursor) = try worker.execute(save) else { return XCTFail() }
                XCTAssertTrue((1...32).contains(cursor.verified))
                let first = try XCTUnwrap(rows.first)
                guard case .previews(let current) = try worker.execute(.previews(ids: [first.id], size: 384,
                        revisions: [first.id: first.revision])),
                      case .previews(let stale) = try worker.execute(.previews(ids: [first.id], size: 384,
                        revisions: [first.id: "unrelated"])),
                      case .trashBatches = try worker.execute(.listTrash) else { return XCTFail() }
                XCTAssertNotNil(current[first.id])
                XCTAssertTrue(stale.isEmpty)
                let pending = try XCTUnwrap(ids.last)
                guard case .fields(let fields) = try worker.execute(.fields(ids: [pending], order: order)),
                      case .previews(let tiles) = try worker.execute(.previews(ids: [pending], size: 384)) else { return XCTFail() }
                XCTAssertNil(fields[pending]?.values.caption)
                XCTAssertNotNil(tiles[pending])
                XCTAssertThrowsError(try worker.execute(save))
                let path = state.appendingPathComponent(job.uuidString + ".progress")
                let recovered = try MetadataLog.recover(Data(contentsOf: path))
                XCTAssertTrue(recovered.result.complete && recovered.result.stopped == true)
                XCTAssertEqual(recovered.changes.count, cursor.verified)
                XCTAssertNil(recovered.pending)
                let finished = try result(worker, stop ? .continueTemplate(progress: cursor, stop: true) : .outcome(job: job))
                XCTAssertEqual(finished.saved, recovered.result.saved)
                XCTAssertEqual(finished.targets?[pending]?.state, .unattempted)
                XCTAssertThrowsError(try worker.execute(.continueTemplate(progress: cursor, stop: false)))
                XCTAssertEqual(try result(worker, save).saved, finished.saved)
                let original = try finished.saved.map { try Data(contentsOf: root.appendingPathComponent($0)) }
                let undo = try result(worker, .undo(job: UUID(), previous: job))
                XCTAssertEqual(Set(undo.saved), Set(finished.saved))
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).count, rows.count)
                let redo = try result(worker, .undo(job: UUID(), previous: undo.job))
                XCTAssertEqual(Set(redo.saved), Set(finished.saved))
                XCTAssertEqual(try finished.saved.map { try Data(contentsOf: root.appendingPathComponent($0)) }, original)
            }
        }
    }

    func testHistoryRejectsReplacementEvenWhenTheSidecarBytesMatch() throws {
        for replacing in ["A.jpg", "A.jpg.xmp", "paired JPEG", "paired RAW", "before Redo"] {
            try fixture { root, _, worker in
                let image = root.appendingPathComponent("A.jpg")
                let raw = root.appendingPathComponent("A.NEF")
                let pair = replacing.hasPrefix("paired")
                let xmp = root.appendingPathComponent(pair ? "A.xmp" : "A.jpg.xmp")
                try jpeg.write(to: image)
                if pair { try jpeg.write(to: raw) }
                let photo = try XCTUnwrap(listing(worker).photos.first)
                var previous = try result(worker, .save(job: UUID(), ids: [photo.id], policy: .sidecar,
                    patch: .init(caption: .set("Only for A")), order: order))
                XCTAssertEqual(previous.saved, [xmp.lastPathComponent])
                if replacing == "before Redo" {
                    previous = try result(worker, .undo(job: UUID(), previous: previous.job))
                    XCTAssertFalse(FileManager.default.fileExists(atPath: xmp.path))
                }
                let target = replacing == "A.jpg.xmp" ? xmp : (replacing == "paired RAW" ? raw : image)
                let data = try Data(contentsOf: target)
                try data.write(to: target, options: .atomic)
                let before = try? Data(contentsOf: xmp)
                _ = try listing(worker)
                let job = UUID()
                let rejected = try result(worker, .undo(job: job, previous: previous.job))
                XCTAssertTrue(rejected.saved.isEmpty, replacing)
                XCTAssertEqual(rejected.failures.count, 1, replacing)
                XCTAssertEqual(try result(worker, .outcome(job: job)).failures, rejected.failures)
                XCTAssertEqual(try? Data(contentsOf: xmp), before)
                XCTAssertEqual(try Data(contentsOf: target), data)
            }
        }
    }

    func testHistoryConflictInLastMemberLeavesWholeBatchIntact() throws {
        try fixture { root, _, worker in
            for name in ["A.jpg", "B.jpg"] { try jpeg.write(to: root.appendingPathComponent(name)) }
            let ids = try listing(worker).photos.map(\.id)
            let saved = try result(worker, .save(job: UUID(), ids: ids, policy: .sidecar,
                                                patch: .init(rating: .set(2)), order: order))
            let names = try listing(worker).photos.sorted { $0.id < $1.id }.map { $0.name + ".xmp" }
            let first = root.appendingPathComponent(names[0])
            let last = root.appendingPathComponent(names[1])
            let verified = try Data(contentsOf: first)
            try seed.write(to: last, options: .atomic)
            _ = try listing(worker)
            let refused = try result(worker, .undo(job: UUID(), previous: saved.job))
            XCTAssertTrue(refused.saved.isEmpty)
            XCTAssertEqual(refused.failures.count, 1)
            XCTAssertEqual(try Data(contentsOf: first), verified)
            XCTAssertEqual(try Data(contentsOf: last), seed)
        }
    }

    func testExplicitColorAndClearsOutrankNumericClassesInBothReaders() throws {
        func packet(_ label: String?, _ number: Int) -> Data {
            let attr = label.map { "xmp:Label=\"\($0)\"" } ?? ""
            return Data("""
                <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/"
                    xmlns:p="http://ns.camerabits.com/photomechanic/1.0/" p:ColorClass="\(number)" \(attr)/>
                </rdf:RDF>
                """.utf8)
        }
        try fixture { root, _, worker in
            for label in ["Red", ""] {
                let body = Data("http://ns.adobe.com/xap/1.0/\0".utf8) + packet(label, 5)
                let n = body.count + 2
                let data = jpeg.prefix(2) + Data([255, 225, UInt8(n >> 8), UInt8(n & 255)]) + body + jpeg.dropFirst(2)
                try data.write(to: root.appendingPathComponent("Card.jpg"))
                try packet(nil, 7).write(to: root.appendingPathComponent("Card.jpg.xmp"))
                let id = try XCTUnwrap(listing(worker).photos.first?.id)
                for priority in MetadataReadOrder.allCases {
                    for request in [RemoteCommand.fields(ids: [id], order: priority.wire),
                                    .marks(ids: [id], order: priority.wire)] {
                        guard case .fields(let values) = try worker.execute(request) else { return XCTFail() }
                        let item = try XCTUnwrap(values[id])
                        XCTAssertNil(item.problem)
                        XCTAssertEqual(item.values.label, label.isEmpty ? nil : label, priority.rawValue)
                        XCTAssertEqual(item.portableLabel, label.isEmpty ? nil : label, priority.rawValue)
                    }
                }
            }
        }
    }
}
