import Foundation
import XCTest
import SlugWire
@testable import SlugWorker

extension SlugWorkerTests {
    private func parent(_ worker: SlugWorker, _ path: [String] = []) throws -> RemoteCopyParent {
        guard case .copyParent(let value) = try worker.execute(.copyParent(path: path)) else {
            throw RemoteError("Missing destination")
        }
        return value
    }

    private func copy(_ rows: [RemotePhoto], to parent: RemoteCopyParent, job: UUID = UUID(),
                      folder: String? = "Edit", keep: Bool = false) -> RemoteCommand {
        .beginCopy(job: job, plan: .init(parent: parent, subfolder: folder, keepSubfolders: keep,
                                         items: rows.map { .init($0, names: $0.files.map(\.name)) }))
    }

    private func runCopy(_ worker: SlugWorker, _ request: RemoteCommand) throws -> RemoteResult {
        var reply = try worker.execute(request)
        while case .copyProgress(let progress) = reply {
            reply = try worker.execute(.continueCopy(progress: progress, stop: false))
        }
        guard case .result(let value) = reply else { throw RemoteError("Missing copy receipt") }
        return value
    }

    func testQueuedDestinationsSurviveBrowsingWithoutRetargeting() throws {
        try fixture { root, _, worker in
            try jpeg.write(to: root.appendingPathComponent("A.jpg"))
            for name in ["First", "Second"] {
                try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: false)
            }
            let photos = try listing(worker).photos
            let first = try parent(worker, ["First"])
            guard case .copyParent(let second) = try worker.execute(.copyParent(path: ["Second"], retaining: [first.token]))
            else { return XCTFail() }
            for choice in [first, second] {
                let receipt = try runCopy(worker, copy(photos, to: choice, folder: nil))
                XCTAssertEqual(receipt.copy?.destination, choice.path)
                XCTAssertEqual(receipt.saved.count, 1)
                XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(choice.path[0] + "/A.jpg")), jpeg)
            }
        }
    }

    func testCopyPreservesGroupBytesTimesAndSelectionAndCanUndoRedoAfterListing() throws {
        try fixture { root, _, worker in
            let raw = Data(repeating: 83, count: 2_200_011)
            let source = ["A.jpg": jpeg, "A.ARW": raw, "A.xmp": seed]
            for (name, data) in source { try data.write(to: root.appendingPathComponent(name)) }
            let rows = try listing(worker).photos
            let row = try XCTUnwrap(rows.first)
            let destination = try parent(worker)
            let request = copy(rows, to: destination)
            let saved = try runCopy(worker, request)
            XCTAssertEqual(saved.saved.count, 3, "\(saved.failures)")
            XCTAssertTrue(saved.complete && saved.uncertain == nil && saved.photos.isEmpty)
            XCTAssertEqual(saved.copy?.destination, ["Edit"])
            XCTAssertEqual(try result(worker, request).job, saved.job)
            let edit = root.appendingPathComponent("Edit")
            for (name, data) in source {
                let url = edit.appendingPathComponent(name)
                XCTAssertEqual(try Data(contentsOf: url), data)
                XCTAssertEqual(try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                               try root.appendingPathComponent(name).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
            }
            XCTAssertEqual(try listing(worker).photos, rows)
            let undone = try runCopy(worker, .undo(job: UUID(), previous: saved.job))
            XCTAssertEqual(undone.copy?.removed, true)
            XCTAssertEqual(undone.saved.count, 3, "\(undone.failures)")
            for (name, data) in source {
                XCTAssertFalse(FileManager.default.fileExists(atPath: edit.appendingPathComponent(name).path))
                XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(name)), data)
            }
            let restored = try runCopy(worker, .undo(job: UUID(), previous: undone.job))
            XCTAssertEqual(restored.saved.count, 3, "\(restored.failures)")
            XCTAssertEqual(try Data(contentsOf: edit.appendingPathComponent("A.ARW")), raw)
            let only = RemoteCopyPlan(parent: try parent(worker), subfolder: "Web", keepSubfolders: false,
                                      items: [.init(row, names: ["A.jpg"])])
            XCTAssertEqual(try runCopy(worker, .beginCopy(job: UUID(), plan: only)).saved, ["Web/A.jpg"])
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Web").path), ["A.jpg"])
        }
    }

    func testCopyPreflightsLaterConflictsAndChangedSourceBeforeFirstPublication() throws {
        try fixture { root, _, worker in
            for name in ["A.jpg", "B.jpg"] { try jpeg.write(to: root.appendingPathComponent(name)) }
            let edit = root.appendingPathComponent("Edit")
            try FileManager.default.createDirectory(at: edit, withIntermediateDirectories: false)
            let rows = try listing(worker).photos
            for name in ["B.jpg", "B.ARW", "B.xmp"] {
                let neighbor = edit.appendingPathComponent(name)
                try seed.write(to: neighbor)
                let rejected = try runCopy(worker, copy(rows, to: parent(worker, ["Edit"]), folder: nil))
                XCTAssertTrue(rejected.complete && rejected.saved.isEmpty && !rejected.failures.isEmpty)
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: edit.path), [name])
                try FileManager.default.removeItem(at: neighbor)
            }
            try seed.write(to: root.appendingPathComponent("B.jpg"), options: .atomic)
            XCTAssertFalse(try runCopy(worker, copy(rows, to: parent(worker))).failures.isEmpty)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: edit.path), [])
        }
    }

    func testCopyNestedNamesStopAndResumeByReceiptOnly() throws {
        try fixture { root, _, worker in
            for name in ["Left", "Right"] {
                let dir = root.appendingPathComponent(name)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
                try jpeg.write(to: dir.appendingPathComponent("Test.jpg"))
            }
            guard case .treePage(let folder, nil) = try worker.execute(.listTree(path: [], next: nil)) else {
                return XCTFail("Expected two nested rows")
            }
            let decision = try parent(worker)
            XCTAssertEqual(decision.children, ["Left", "Right"])
            XCTAssertFalse(try runCopy(worker, copy(folder.photos, to: decision)).failures.isEmpty)
            let request = copy(folder.photos, to: decision, keep: true)
            guard case .copyProgress(let start) = try worker.execute(request),
                  case .copyProgress(let next) = try worker.execute(.continueCopy(progress: start, stop: false)) else {
                return XCTFail("Expected a checkpoint")
            }
            XCTAssertThrowsError(try worker.execute(.list(path: [], known: nil)))
            XCTAssertThrowsError(try worker.execute(.continueCopy(progress: start, stop: false)))
            let stopped = try result(worker, .continueCopy(progress: next, stop: true))
            XCTAssertEqual(stopped.stopped, true)
            XCTAssertEqual(stopped.saved, ["Edit/" + folder.photos[0].relativeName])
            XCTAssertEqual(try result(worker, .outcome(job: start.job)).saved, stopped.saved)
            XCTAssertEqual(try result(worker, request).saved, stopped.saved)
            XCTAssertEqual(try runCopy(worker, .undo(job: UUID(), previous: start.job)).saved, stopped.saved)
            let again = try runCopy(worker, copy(folder.photos, to: decision, keep: true))
            XCTAssertEqual(Set(again.saved), Set(["Edit/Left/Test.jpg", "Edit/Right/Test.jpg"]))
        }
    }

    func testCopyRefusesLinksUnissuedMembersReplacedParentsAndReadOnlySessions() throws {
        try fixture { root, state, worker in
            let fm = FileManager.default
            try jpeg.write(to: root.appendingPathComponent("A.jpg"))
            let real = root.appendingPathComponent("Real")
            try fm.createDirectory(at: real, withIntermediateDirectories: false)
            try fm.createSymbolicLink(at: root.appendingPathComponent("Link"), withDestinationURL: real)
            let rows = try listing(worker).photos
            XCTAssertThrowsError(try parent(worker, ["Link"]))
            XCTAssertThrowsError(try parent(worker, [".."]))
            let destination = try parent(worker)
            XCTAssertEqual(destination.children, ["Real"])
            for name in ["../x", ".private", "Link"] {
                XCTAssertFalse(try runCopy(worker, copy(rows, to: destination, folder: name)).failures.isEmpty)
            }
            let plan = RemoteCopyPlan(parent: destination, subfolder: nil, keepSubfolders: false,
                                      items: [.init(rows[0], names: ["other.jpg"])])
            XCTAssertFalse(try runCopy(worker, .beginCopy(job: UUID(), plan: plan)).failures.isEmpty)
            let pinned = try parent(worker, ["Real"])
            try fm.moveItem(at: real, to: root.appendingPathComponent("Old"))
            try fm.createDirectory(at: real, withIntermediateDirectories: false)
            XCTAssertFalse(try runCopy(worker, copy(rows, to: pinned)).failures.isEmpty)
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: real.path), [])
            let reader = try SlugWorker(root: root, expected: Directory.identifier(root), state: state)
            _ = try reader.execute(.hello(version: SlugWire.version))
            XCTAssertThrowsError(try parent(reader))
            XCTAssertThrowsError(try reader.execute(copy(rows, to: pinned)))
        }
    }

    func testCopyRefusesLatePairingAndUndoOrRedoOverReplacement() throws {
        try fixture { root, _, worker in
            let fm = FileManager.default
            try jpeg.write(to: root.appendingPathComponent("A.jpg"))
            let rows = try listing(worker).photos
            let destination = try parent(worker)
            guard case .copyProgress(let start) = try worker.execute(copy(rows, to: destination)) else {
                return XCTFail("Expected successful preflight")
            }
            let sidecar = root.appendingPathComponent("Edit/A.xmp")
            try seed.write(to: sidecar)
            XCTAssertFalse(try result(worker, .continueCopy(progress: start, stop: false)).failures.isEmpty)
            try fm.removeItem(at: sidecar)
            let saved = try runCopy(worker, copy(rows, to: destination))
            let parked = try runCopy(worker, .undo(job: UUID(), previous: saved.job))
            let file = root.appendingPathComponent("Edit/A.jpg")
            try seed.write(to: file)
            XCTAssertFalse(try runCopy(worker, .undo(job: UUID(), previous: parked.job)).failures.isEmpty)
            try fm.removeItem(at: file)
            let restored = try runCopy(worker, .undo(job: UUID(), previous: parked.job))
            try seed.write(to: file, options: .atomic)
            XCTAssertFalse(try runCopy(worker, .undo(job: UUID(), previous: restored.job)).failures.isEmpty)
            XCTAssertEqual(try Data(contentsOf: file), seed)
        }
    }

    func testCopyChecksMembersAndDirectoryAgainBeforeWriting() throws {
        try fixture { root, _, worker in
            let fm = FileManager.default
            try jpeg.write(to: root.appendingPathComponent("A.jpg"))
            try seed.write(to: root.appendingPathComponent("A.xmp"))
            let row = try XCTUnwrap(listing(worker).photos.first)
            let choice = try parent(worker)
            for names in [["A.xmp"], ["A.jpg", "A.jpg"], ["A.jpg", "../A.xmp"]] {
                let plan = RemoteCopyPlan(parent: choice, subfolder: "Edit", keepSubfolders: false,
                                          items: [.init(row, names: names)])
                let result = try runCopy(worker, .beginCopy(job: UUID(), plan: plan))
                XCTAssertTrue(result.saved.isEmpty && !result.failures.isEmpty)
            }
            guard case .copyProgress(let first) = try worker.execute(copy([row], to: choice)) else {
                return XCTFail("Expected a prepared destination")
            }
            let edit = root.appendingPathComponent("Edit")
            try fm.moveItem(at: edit, to: root.appendingPathComponent("Original"))
            try fm.createDirectory(at: edit, withIntermediateDirectories: false)
            let rejected = try result(worker, .continueCopy(progress: first, stop: false))
            XCTAssertTrue(rejected.saved.isEmpty && !rejected.failures.isEmpty)
            guard case .copyProgress(let second) = try worker.execute(copy([row], to: choice)) else {
                return XCTFail("Expected renewed preflight")
            }
            try seed.write(to: root.appendingPathComponent("A.xmp"), options: .atomic)
            let changed = try result(worker, .continueCopy(progress: second, stop: false))
            XCTAssertTrue(changed.saved.isEmpty && !changed.failures.isEmpty)
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: edit.path), [])
        }
    }
}
