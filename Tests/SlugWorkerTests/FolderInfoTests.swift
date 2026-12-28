import Foundation
import SlugWire
import XCTest
@testable import SlugWorker

extension SlugWorkerTests {
    private func details(_ worker: SlugWorker, _ path: [String], _ next: UUID? = nil) throws -> RemoteFolderInfo {
        guard case .folderInfo(let info) = try worker.execute(.folderInfo(path: path, next: next))
        else { throw RemoteError("No folder details") }
        return info
    }

    func testFolderInfoCountsShareFilesWithoutChangingTheReview() throws {
        try fixture { root, state, worker in
            let fm = FileManager.default
            let child = root.appendingPathComponent("Frames #2")
            let nested = child.appendingPathComponent("Pick")
            try fm.createDirectory(at: nested, withIntermediateDirectories: true)
            try jpeg.write(to: root.appendingPathComponent("A.jpg"))
            try jpeg.write(to: nested.appendingPathComponent("B.jpg"))
            try Data("abc".utf8).write(to: child.appendingPathComponent("notes.txt"))
            try Data("hidden".utf8).write(to: child.appendingPathComponent(".hidden"))
            try fm.createSymbolicLink(at: child.appendingPathComponent("Loop"), withDestinationURL: root)
            try fm.createSymbolicLink(at: child.appendingPathComponent("State"), withDestinationURL: state)
            let row = try XCTUnwrap(listing(worker).photos.first)
            let scans = worker.listingCount
            var info = try details(worker, ["Frames #2"])
            while let next = info.next { info = try details(worker, ["Frames #2"], next) }
            XCTAssertEqual(info.files, 2)
            XCTAssertEqual(info.folders, 1)
            XCTAssertEqual(info.bytes, Int64(jpeg.count + 3))
            XCTAssertLessThan(abs(info.modified.timeIntervalSinceNow), 30)
            #if os(macOS)
            XCTAssertNotNil(info.created)
            #endif
            XCTAssertThrowsError(try details(worker, ["Frames #2", "State"]))
            XCTAssertThrowsError(try details(worker, [".."]))
            XCTAssertThrowsError(try details(worker, ["Frames #2/Pick"]))
            guard case .ok = try worker.execute(.checkExport(targets: [RemotePhotoVersion(row)])),
                  case .unchanged = try worker.execute(.watch(path: [], priority: [row.id])) else { return XCTFail() }
            XCTAssertEqual(worker.listingCount, scans)
        }
    }

    func testFolderInfoResumesStopsAndRejectsAReplacedDirectory() throws {
        try fixture { root, _, worker in
            let child = root.appendingPathComponent("Many")
            try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
            for index in 0..<530 { try Data("ab".utf8).write(to: child.appendingPathComponent("\(index).txt")) }
            let path = ["Many"]
            var info = try details(worker, path)
            let first = try XCTUnwrap(info.next)
            XCTAssertLessThan(info.files, 530)
            guard case .ok = try worker.execute(.ping) else { return XCTFail() }
            XCTAssertThrowsError(try details(worker, [], first))
            while let cursor = info.next { info = try details(worker, path, cursor) }
            XCTAssertEqual(info.files, 530)
            XCTAssertEqual(info.bytes, 1060)
            XCTAssertThrowsError(try details(worker, path, first))
            let cancel = try XCTUnwrap(details(worker, path).next)
            guard case .ok = try worker.execute(.folderInfo(path: path, next: cancel, stop: true)) else { return XCTFail() }
            XCTAssertThrowsError(try details(worker, path, cancel))
            let stale = try XCTUnwrap(details(worker, path).next)
            try FileManager.default.moveItem(at: child, to: root.appendingPathComponent("Earlier"))
            try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
            XCTAssertThrowsError(try details(worker, path, stale))
            XCTAssertEqual(try details(worker, path).files, 0)
        }
    }
}
