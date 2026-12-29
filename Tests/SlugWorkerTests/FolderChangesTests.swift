import Foundation
import SlugWire
import XCTest
@testable import SlugWorker

extension SlugWorkerTests {
    func testOnlyExplicitWatchCanTakeAnAvailableWriterLock() throws {
        try fixture { root, state, owner in
            let waiting = try SlugWorker(root: root, expected: Directory.identifier(root), state: state)
            guard case .hello(let hello) = try waiting.execute(.hello(version: SlugWire.version)), !hello.writable else { return XCTFail() }
            _ = try listing(waiting)
            _ = try listing(owner)
            let request = RemoteCommand.watch(path: [], priority: [], requestWriteAccess: true)
            guard case .unchanged = try waiting.execute(request),
                  case .unchanged = try owner.execute(.watch(path: [], priority: [])),
                  case .writeAccess(nil) = try owner.execute(request) else { return XCTFail() }
            try jpeg.write(to: root.appendingPathComponent("New.jpg"))
            guard case .changes = try waiting.execute(request),
                  case .writeAccess(let changes) = try owner.execute(request) else { return XCTFail() }
            XCTAssertEqual(changes?.updates.first?.photo.name, "New.jpg")
        }
    }

    func testIdleWatchDoesNotRescanAndOnlyChangedRowsCrossTheWire() throws {
        try fixture { folder, _, worker in
            for name in ["B.jpg", "C.jpg", "D.jpg"] {
                try jpeg.write(to: folder.appendingPathComponent(name))
            }
            let initial = try listing(worker)
            let command = RemoteCommand.watch(path: [], priority: [initial.photos[0].id])
            for _ in 0..<3 {
                guard case .unchanged = try worker.execute(command) else { return XCTFail() }
            }
            XCTAssertEqual(worker.listingCount, 1)
            XCTAssertThrowsError(try worker.execute(.watch(path: ["Elsewhere"], priority: [])))
            XCTAssertThrowsError(try worker.execute(.watch(path: [], priority: Array(repeating: "x", count: 17))))
            try FileManager.default.removeItem(at: folder.appendingPathComponent("C.jpg"))
            try jpeg.write(to: folder.appendingPathComponent("A.jpg"))
            try jpeg.write(to: folder.appendingPathComponent("E.jpg"))
            try FileManager.default.createDirectory(at: folder.appendingPathComponent("Next"), withIntermediateDirectories: false)
            try jpeg.write(to: folder.appendingPathComponent("Next/Nested.jpg"))
            guard case .changes(let update) = try worker.execute(command) else { return XCTFail() }
            let decoded = try JSONDecoder().decode(RemoteFolderChanges.self, from: JSONEncoder().encode(update))
            XCTAssertEqual(decoded.removed, [initial.photos[1].id])
            XCTAssertEqual(decoded.updates.map(\.index), [0, 3])
            XCTAssertEqual(decoded.updates.map(\.photo.name), ["A.jpg", "E.jpg"])
            XCTAssertThrowsError(try decoded.applying(to: [], children: [], at: []))
            XCTAssertThrowsError(try decoded.applying(to: initial.photos, children: [], at: ["Other"]))
            let next = try decoded.applying(to: initial.photos, children: [], at: [])
            XCTAssertEqual(next.photos.map(\.name), ["A.jpg", "B.jpg", "D.jpg", "E.jpg"])
            XCTAssertEqual(next.children, ["Next"])
            guard case .unchanged = try worker.execute(command) else { return XCTFail() }
            XCTAssertEqual(worker.listingCount, 2)
            XCTAssertEqual(try listing(worker).revision, next.revision)
        }
    }

    func testWatchRotatesOverInPlaceWritesAndChecksPriorityImmediately() throws {
        try fixture { folder, _, worker in
            for index in 0..<(Directory.revisionBatch + 4) {
                try jpeg.write(to: folder.appendingPathComponent("Frame\(index).jpg"))
            }
            let first = try listing(worker)
            func append(_ row: RemotePhoto) throws {
                let handle = try FileHandle(forWritingTo: folder.appendingPathComponent(row.name))
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: Data([0]))
            }
            let last = try XCTUnwrap(first.photos.last)
            try append(last)
            guard case .unchanged = try worker.execute(.watch(path: [], priority: [])),
                  case .changes(let rotated) = try worker.execute(.watch(path: [], priority: []))
            else { return XCTFail() }
            XCTAssertEqual(rotated.removed, [last.id])
            let new = try XCTUnwrap(rotated.updates.first?.photo)
            XCTAssertEqual(new.name, last.name)
            try append(new)
            guard case .changes(let priority) = try worker.execute(.watch(path: [], priority: [new.id]))
            else { return XCTFail() }
            XCTAssertEqual(priority.removed, [new.id])
            XCTAssertEqual(priority.updates.count, 1)
        }
    }

    func testWatchRevisesCompanionsWithoutMixingPreviewsOrEchoingOurOwnWrite() throws {
        try fixture { folder, _, worker in
            try jpeg.write(to: folder.appendingPathComponent("A.jpg"))
            let original = try XCTUnwrap(listing(worker).photos.first)
            let save = try result(worker, .save(job: UUID(), ids: [original.id], policy: .sidecar,
                                                patch: .init(caption: .set("saved")), order: order))
            let saved = try XCTUnwrap(save.photos[original.id])
            guard case .unchanged = try worker.execute(.watch(path: [], priority: [])) else { return XCTFail() }
            try seed.write(to: folder.appendingPathComponent("A.jpg.xmp"), options: .atomic)
            guard case .changes(let update) = try worker.execute(.watch(path: [], priority: [])),
                  let current = update.updates.first?.photo else { return XCTFail() }
            XCTAssertEqual(current.id, saved.id)
            XCTAssertNotEqual(current.revision, saved.revision)
            guard case .previews(let stale) = try worker.execute(.previews(
                ids: [saved.id], size: 384, revisions: [saved.id: saved.revision])),
                  case .previews(let fresh) = try worker.execute(.previews(
                ids: [current.id], size: 384, revisions: [current.id: current.revision]))
            else { return XCTFail() }
            XCTAssertTrue(stale.isEmpty)
            XCTAssertNotNil(fresh[current.id])
        }
    }
}
