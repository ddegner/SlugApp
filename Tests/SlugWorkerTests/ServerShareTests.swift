import Foundation
import SlugServerAdmin
import SlugWire
import XCTest
@testable import SlugWorker

extension SlugWorkerTests {
    func testClientGrantProtectsActiveSessionsAndCannotBeReusedAfterRevocation() throws {
        try fixture { _, state, _ in
            let fm = FileManager.default
            let clients = state.appendingPathComponent(".clients")
            try fm.createDirectory(at: clients, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let id = UUID().uuidString
            let grant = clients.appendingPathComponent(id)
            XCTAssertNil(try ServerAccess(receipts: state.path, client: nil))
            XCTAssertThrowsError(try ServerAccess(receipts: state.path, client: "../" + id))
            XCTAssertThrowsError(try ServerAccess(receipts: state.path, client: id))
            XCTAssertTrue(fm.createFile(atPath: grant.path, contents: nil, attributes: [.posixPermissions: 0o600]))
            do {
                let access = try XCTUnwrap(ServerAccess(receipts: state.path, client: id))
                XCTAssertThrowsError(try ServerAccess.directoryLock(clients.path))
                XCTAssertTrue(try Data(contentsOf: grant).isEmpty)
                try access.connected()
                XCTAssertEqual(try Data(contentsOf: grant).count, 1)
                XCTAssertFalse(access.revoked)
                try fm.removeItem(at: grant)
                XCTAssertTrue(access.revoked)
                XCTAssertThrowsError(try ServerAccess(receipts: state.path, client: id))
            }
            let updating = try ServerAccess.directoryLock(clients.path)
            defer { try? updating.close() }
            XCTAssertThrowsError(try ServerAccess.directoryLock(clients.path, exclusive: false))
        }
    }

    func testShareOnlyClearsItsOwnDisabledMarker() throws {
        try fixture { photos, _, _ in
            let install = photos.deletingLastPathComponent().appendingPathComponent("Private")
            let share = try ServerShare.setup(photos: photos.path, installation: install.path)
            let marker = install.appendingPathComponent("disabled")
            let unrelated = Data("operator note\n".utf8)
            try unrelated.write(to: marker)
            XCTAssertThrowsError(try share.enable())
            XCTAssertEqual(try Data(contentsOf: marker), unrelated)
        }
    }

    func testSetupUsesTheLaunchersLayoutAndPreservesExistingReceipts() throws {
        try fixture { photos, _, _ in
            let install = photos.deletingLastPathComponent().appendingPathComponent("Private files")
            let share = try ServerShare.setup(photos: photos.path, installation: install.path)
            XCTAssertEqual(ServerShare.version, SlugWire.version)
            XCTAssertEqual(ServerShare.build, SlugWire.build)
            XCTAssertEqual(share.identity, try Directory.identifier(photos))
            let receipts = install.appendingPathComponent("receipts")
            let worker = try SlugWorker(root: photos, expected: share.identity, state: receipts)
            guard case .hello(let hello) = try worker.execute(.hello(version: SlugWire.version)) else { return XCTFail() }
            XCTAssertTrue(hello.writable)
            let photo = photos.appendingPathComponent("Original.jpg")
            try jpeg.write(to: photo)
            let id = try XCTUnwrap(listing(worker).photos.first?.id)
            let job = UUID()
            _ = try result(worker, .save(job: job, ids: [id], policy: .sidecar, patch: .init(rating: .set(2)), order: order))
            let receipt = receipts.appendingPathComponent(job.uuidString + ".json")
            let bytes = try Data(contentsOf: receipt)
            let original = try Directory.identifier(receipts)
            _ = try ServerShare.setup(photos: photos.path, installation: install.path)
            XCTAssertEqual(try Directory.identifier(receipts), original)
            XCTAssertEqual(try Data(contentsOf: receipt), bytes)
            XCTAssertEqual(try Data(contentsOf: photo), jpeg)
            XCTAssertThrowsError(try share.checkLauncher())
        }
    }

    func testSetupCannotRepinAnotherDirectoryOrFollowLinks() throws {
        try fixture { photos, state, _ in
            let fm = FileManager.default
            let install = photos.deletingLastPathComponent().appendingPathComponent("Private")
            let inside = photos.appendingPathComponent("receipts")
            let link = photos.deletingLastPathComponent().appendingPathComponent("Alias")
            try fm.createSymbolicLink(at: link, withDestinationURL: photos)
            for path in [inside.path, link.appendingPathComponent("receipts").path, "relative"] {
                XCTAssertThrowsError(try ServerShare.setup(photos: photos.path, installation: path))
            }
            XCTAssertFalse(fm.fileExists(atPath: inside.path))
            XCTAssertThrowsError(try ServerShare.setup(photos: link.path, installation: install.path))
            XCTAssertFalse(fm.fileExists(atPath: install.path))
            let share = try ServerShare.setup(photos: photos.path, installation: install.path)
            XCTAssertThrowsError(try ServerShare.setup(photos: state.path, installation: install.path))
            let moved = photos.deletingLastPathComponent().appendingPathComponent("Original")
            try fm.moveItem(at: photos, to: moved)
            try fm.createDirectory(at: photos, withIntermediateDirectories: false)
            XCTAssertThrowsError(try ServerShare.status(installation: install.path))
            XCTAssertThrowsError(try ServerShare.setup(photos: photos.path, installation: install.path))
            XCTAssertEqual(try String(contentsOf: install.appendingPathComponent("photo-id"), encoding: .utf8), share.identity + "\n")
        }
    }

    func testManualShareRequiresPrivateStorageAndSingleLineConfiguration() throws {
        try fixture { photos, install, _ in
            let fm = FileManager.default
            let receipts = install.appendingPathComponent("receipts")
            let root = install.appendingPathComponent("photo-root")
            let identity = try Directory.identifier(photos)
            try fm.createDirectory(at: receipts, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try Data((photos.path + "\n").utf8).write(to: root)
            try Data((identity + "\n").utf8).write(to: install.appendingPathComponent("photo-id"))
            XCTAssertEqual(try ServerShare.status(installation: install.path).identity, identity)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: receipts.path)
            XCTAssertThrowsError(try ServerShare.status(installation: install.path))
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: receipts.path)
            try Data((photos.path + "\nsecond\n").utf8).write(to: root)
            XCTAssertThrowsError(try ServerShare.status(installation: install.path))
            try fm.removeItem(at: root)
            try fm.createSymbolicLink(at: root, withDestinationURL: install.appendingPathComponent("photo-id"))
            XCTAssertThrowsError(try ServerShare.status(installation: install.path))
        }
    }
}
