import Foundation
import SlugWire
import XCTest
@testable import SlugWorker

extension SlugWorkerTests {
    private func treeListing(_ worker: SlugWorker, path: [String] = []) throws -> [RemotePhoto] {
        var cursor: UUID?
        var photos = [RemotePhoto]()
        repeat {
            guard case let .treePage(folder, next) = try worker.execute(.listTree(path: path, next: cursor)),
                  folder.path == path, folder.includesSubfolders else { throw RemoteError("Missing page") }
            photos += folder.photos
            cursor = next
        } while cursor != nil
        return photos
    }

    func testRecursiveReviewUsesTheOwnerForPreviewsDownloadsMarksAndUndo() throws {
        try fixture { root, state, worker in
            let day = root.appendingPathComponent("Day #1")
            let nested = day.appendingPathComponent("50%")
            let hidden = root.appendingPathComponent(".skip")
            let fm = FileManager.default
            for dir in [nested, hidden] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
            try fm.createSymbolicLink(at: root.appendingPathComponent("Loop"), withDestinationURL: root)
            try fm.createSymbolicLink(at: day.appendingPathComponent("Other"), withDestinationURL: state)
            for dir in [root, day, hidden, state] { try jpeg.write(to: dir.appendingPathComponent("Frame.jpg")) }
            let bytes = jpeg + Data("nested".utf8)
            try bytes.write(to: nested.appendingPathComponent("Frame.jpg"))
            try Data([1,2]).write(to: day.appendingPathComponent("Frame.wav"))
            let flat = try XCTUnwrap(listing(worker).photos.first)
            let rows = try treeListing(worker)
            XCTAssertEqual(rows.map(\.relativeName), ["Frame.jpg", "Day #1/Frame.jpg", "Day #1/50%/Frame.jpg"])
            XCTAssertEqual(rows.first, flat)
            XCTAssertEqual(rows.map { $0.files.count }, [1, 2, 1])
            XCTAssertEqual(Set(rows.map(\.id)).count, 3)
            let last = try XCTUnwrap(rows.last)
            let file = try XCTUnwrap(last.files.first)
            guard case let .chunk(data, end) = try worker.execute(.download(id: last.id, name: file.name,
                    revision: file.revision, offset: 0)), end,
                  case .previews(let tiles) = try worker.execute(.previews(ids: rows.map(\.id), size: 384)),
                  case .camera(let facts) = try worker.execute(.camera(ids: rows.map(\.id), preferJPEG: true)) else {
                return XCTFail()
            }
            XCTAssertEqual(bytes, data)
            XCTAssertEqual(tiles.count, 3)
            XCTAssertEqual(facts[last.id]?.width, 64)
            let save = try result(worker, .save(job: UUID(), ids: rows.dropFirst().map(\.id), policy: .sidecar,
                                                patch: .init(rating: .set(4)), order: order))
            XCTAssertEqual(save.saved, ["Day #1/Frame.jpg.xmp", "Day #1/50%/Frame.jpg.xmp"])
            XCTAssertTrue(save.failures.isEmpty)
            XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("Frame.jpg.xmp").path))
            let refreshed = try treeListing(worker)
            guard case .fields(let fields) = try worker.execute(.fields(ids: refreshed.map(\.id), order: order)),
                  case .ok = try worker.execute(.checkExport(targets: refreshed.map(RemotePhotoVersion.init)))
            else { return XCTFail() }
            XCTAssertNotEqual(fields[flat.id]?.values.rating, 4)
            for row in refreshed.dropFirst() { XCTAssertEqual(fields[row.id]?.values.rating, 4) }
            let undone = try result(worker, .undo(job: UUID(), previous: save.job))
            XCTAssertTrue(undone.failures.isEmpty)
            for dir in [day, nested] { XCTAssertFalse(fm.fileExists(atPath: dir.appendingPathComponent("Frame.jpg.xmp").path)) }
            XCTAssertEqual(try Data(contentsOf: nested.appendingPathComponent("Frame.jpg")), bytes)
            let redone = try result(worker, .undo(job: UUID(), previous: undone.job))
            XCTAssertEqual(Set(redone.saved), Set(save.saved))
            _ = try listing(worker)
            XCTAssertThrowsError(try worker.execute(.checkExport(targets: [RemotePhotoVersion(last)])))
            let refused = try result(worker, .undo(job: UUID(), previous: redone.job))
            XCTAssertTrue(refused.complete && refused.saved.isEmpty && !refused.failures.isEmpty)
            let recorded = try result(worker, .outcome(job: refused.job))
            XCTAssertEqual(recorded.failures, refused.failures)
        }
    }

    func testTreePagesCommitTogetherAndRetireOldCursors() throws {
        try fixture { root, _, worker in
            try jpeg.write(to: root.appendingPathComponent("Top.jpg"))
            let prior = try XCTUnwrap(listing(worker).photos.first)
            let child = root.appendingPathComponent("Child")
            try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
            for i in 0..<521 { try jpeg.write(to: child.appendingPathComponent("Photo\(i).jpg")) }
            guard case .treePage(let first, let next?) = try worker.execute(.listTree(path: ["Child"], next: nil))
            else { return XCTFail() }
            XCTAssertEqual(first.photos.count, 512)
            XCTAssertThrowsError(try worker.execute(.listTree(path: [], next: next)))
            guard case .ok = try worker.execute(.checkExport(targets: [RemotePhotoVersion(prior)])) else { return XCTFail() }
            guard case .treePage(let rest, nil) = try worker.execute(.listTree(path: ["Child"], next: next)) else { return XCTFail() }
            XCTAssertEqual(rest.photos.count, 9)
            XCTAssertEqual(first.revision, rest.revision)
            XCTAssertThrowsError(try worker.execute(.listTree(path: ["Child"], next: next)))
            XCTAssertThrowsError(try worker.execute(.checkExport(targets: [RemotePhotoVersion(prior)])))
            XCTAssertEqual(try treeListing(worker).count, 522)
        }
    }

    func testTreeWatchFollowsNewBranchesChangesAndRemovals() throws {
        try fixture { root, _, worker in
            let fm = FileManager.default
            let child = root.appendingPathComponent("Original")
            let nested = child.appendingPathComponent("New")
            try fm.createDirectory(at: child, withIntermediateDirectories: false)
            try jpeg.write(to: child.appendingPathComponent("A.jpg"))
            let original = try treeListing(worker)
            let a = try XCTUnwrap(original.first)
            let watch = RemoteCommand.watch(path: [], priority: [a.id])
            guard case .unchanged = try worker.execute(watch) else { return XCTFail() }
            try fm.createDirectory(at: nested, withIntermediateDirectories: false)
            try jpeg.write(to: nested.appendingPathComponent("A.jpg"))
            guard case .changes(let arrival) = try worker.execute(watch) else { return XCTFail() }
            XCTAssertEqual(arrival.updates.count, 1)
            let folder = try arrival.applying(to: original, children: ["Original"], at: [], includesSubfolders: true)
            XCTAssertEqual(folder.photos.map(\.relativeName), ["Original/A.jpg", "Original/New/A.jpg"])
            let latest = try XCTUnwrap(folder.photos.last)
            try (jpeg + Data([0])).write(to: nested.appendingPathComponent("A.jpg"))
            guard case .changes(let edit) = try worker.execute(.watch(path: [], priority: [latest.id])) else { return XCTFail() }
            XCTAssertEqual(edit.removed, [latest.id])
            XCTAssertEqual(edit.updates.count, 1)
            try fm.moveItem(at: child, to: root.appendingPathComponent("Moved"))
            XCTAssertThrowsError(try worker.execute(.checkExport(targets: [RemotePhotoVersion(a)])))
            guard case .changes(let renamed) = try worker.execute(watch) else { return XCTFail() }
            XCTAssertEqual(renamed.children, ["Moved"])
            XCTAssertEqual(renamed.updates.map(\.photo.relativeFolder), [["Moved"], ["Moved","New"]])
            try fm.removeItem(at: root.appendingPathComponent("Moved"))
            guard case .changes(let removed) = try worker.execute(.watch(path: [], priority: [])) else { return XCTFail() }
            XCTAssertEqual(removed.removed.count, 2)
        }
    }

    func testTreeWatchCatchesBothSidesOfAMoveIntoTheFocusedBranch() throws {
        try fixture { root, _, worker in
            let fm = FileManager.default
            let origin = root.appendingPathComponent("East/Day")
            let destination = root.appendingPathComponent("West")
            for dir in [origin, destination] {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                try jpeg.write(to: dir.appendingPathComponent("A.jpg"))
            }
            var rows = try treeListing(worker)
            let focus = try XCTUnwrap(rows.first { $0.relativeFolder == ["West"] })
            try fm.moveItem(at: origin, to: destination.appendingPathComponent("Day"))
            do {
                if case let .changes(delta) = try worker.execute(.watch(path: [], priority: [focus.id])) {
                    rows = try delta.applying(to: rows, children: ["East", "West"], at: [],
                                              includesSubfolders: true).photos
                }
            }
            XCTAssertEqual(rows.map(\.relativeName), ["West/A.jpg", "West/Day/A.jpg"])
            XCTAssertEqual(rows, try treeListing(worker))
        }
    }

    func testTreeValidationRejectsEscapesUnlistedBranchesAndMixedModes() throws {
        try fixture { root, _, worker in
            try jpeg.write(to: root.appendingPathComponent("A.jpg"))
            let photo = try XCTUnwrap(listing(worker).photos.first)
            func validate(_ path: [String], recursive: Bool = true) throws {
                let row = RemotePhoto(id: photo.id, files: photo.files, ambiguous: false, relativeFolder: path)
                let folder = RemoteFolder(path: [], children: ["East"], photos: [row], revision: "r",
                                          includesSubfolders: recursive)
                try folder.validate(at: [], recursive: true)
            }
            try validate(["East", "Day"])
            for path in [["East", ".."], ["East", "/"], ["East", "A/B"], ["West"], ["East", ""]] {
                XCTAssertThrowsError(try validate(path))
            }
            XCTAssertThrowsError(try validate([], recursive: false))
        }
    }

    func testUndoDoesNotFollowAReplacementSubfolderWithTheSameFiles() throws {
        try fixture { root, _, worker in
            let fm = FileManager.default
            let child = root.appendingPathComponent("Day")
            try fm.createDirectory(at: child, withIntermediateDirectories: false)
            try jpeg.write(to: child.appendingPathComponent("A.jpg"))
            let photo = try XCTUnwrap(treeListing(worker).first)
            let saved = try result(worker, .save(job: UUID(), ids: [photo.id], policy: .sidecar,
                                                patch: .init(rating: .set(5)), order: order))
            let backup = root.appendingPathComponent("Previous")
            try fm.moveItem(at: child, to: backup)
            try fm.copyItem(at: backup, to: child)
            _ = try treeListing(worker)
            let refused = try result(worker, .undo(job: UUID(), previous: saved.job))
            XCTAssertTrue(refused.complete && refused.saved.isEmpty && !refused.failures.isEmpty)
            let recorded = try result(worker, .outcome(job: refused.job))
            XCTAssertEqual(recorded.failures, refused.failures)
            for directory in [backup, child] {
                XCTAssertTrue(fm.fileExists(atPath: directory.appendingPathComponent("A.jpg.xmp").path))
            }
        }
    }
}
