import Foundation
@testable import SlugServerAdmin
import SlugWire
import XCTest
@testable import SlugWorker

extension SlugWorkerTests {
    func testPairingOnlyAcceptsOnePublicKeyWithoutSSHOptions() throws {
        let key = Data([0,0,0,11] + Array("ssh-ed25519".utf8) + [0,0,0,32] + [UInt8](repeating: 7, count: 32))
            .base64EncodedString()
        let line = "ssh-ed25519 \(key)"
        XCTAssertEqual(try ServerInvitation(host: "archive", user: "editor", hostKey: key).hostKey, key)
        XCTAssertEqual(ServerInvitation.keyBody(line + " editor"), key)
        XCTAssertThrowsError(try ClientKey(key))
        for invalid in [line + "\n" + line, "restrict " + line, "ssh-rsa " + key, line + "x"] {
            XCTAssertThrowsError(try ClientKey(invalid))
            XCTAssertThrowsError(try ServerInvitation(host: "archive", user: "editor", hostKey: invalid))
        }
    }

    func testPairingAndUpdateChecksRequireCanonicalVersions() throws {
        XCTAssertNoThrow(try SlugWire.checkVersion(app: "0.3.1", server: "0.3.19"))
        for invalid in ["0.3", "0.3.0.1", "0..3.0", "0.03.1", "0.3.-1", "0.3.1beta"] {
            XCTAssertNil(SlugWire.versionNumbers(invalid))
            XCTAssertThrowsError(try SlugWire.checkVersion(app: "0.3.1", server: invalid))
        }
    }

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

    func testVolumePinsAndFileRevisionsExcludeTheMountDevice() throws {
        try fixture { photos, _, _ in
            let folder = try Directory(root: photos, expected: Directory.identifier(photos), path: [])
            var before = stat()
            XCTAssertEqual(fstat(folder.fd, &before), 0)
            var after = before
            after.st_dev += 4
            let remounted = try ServerVolume(fd: folder.fd, state: after)
            XCTAssertEqual(folder.volume.identity(before), remounted.identity(after))
            XCTAssertEqual(folder.volume.fileRevision(before), remounted.fileRevision(after))
            XCTAssertNotNil(UUID(uuidString: String(folder.rootID.prefix(36))))
            after.st_ino += 1
            XCTAssertNotEqual(folder.volume.identity(before), remounted.identity(after))
            let other = UUID().uuidString + ":\(before.st_ino)"
            XCTAssertThrowsError(try Directory(root: photos, expected: other, path: []))
            let install = photos.deletingLastPathComponent().appendingPathComponent("Legacy")
            _ = try ServerShare.setup(photos: photos.path, installation: install.path)
            let pin = install.appendingPathComponent("photo-id")
            let old = Data("\(before.st_dev):\(before.st_ino)\n".utf8)
            try old.write(to: pin)
            XCTAssertThrowsError(try ServerShare.setup(photos: photos.path, installation: install.path))
            XCTAssertEqual(try Data(contentsOf: pin), old)
        }
    }

    func testUpdateAdvisoryUnderstandsNumericReleasesAndIgnoresInvalidData() {
        let current = ServerShare.version
        XCTAssertTrue(ServerShare.describeUpdate(Data("{\"version\":\"\(current)\",\"build\":\(ServerShare.build + 1)}".utf8)).contains("available"))
        XCTAssertTrue(ServerShare.describeUpdate(Data(#"{"version":"0.0.1","build":9000}"#.utf8)).contains("No newer"))
        XCTAssertTrue(ServerShare.describeUpdate(Data(#"{"version":"99.10.0","build":1}"#.utf8)).contains("Mac app"))
        XCTAssertTrue(ServerShare.describeUpdate(Data("bad".utf8)).contains("Unavailable"))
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
