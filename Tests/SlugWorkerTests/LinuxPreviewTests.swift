#if os(Linux)
import Foundation
@testable import FrameReviewMetadata
import SlugWire
@testable import SlugWorker
import XCTest

extension SlugWorkerTests {
    private func rendition(_ worker: SlugWorker, size: Int = 2048, primary: Bool = false) throws -> CameraHeader? {
        let photo = try XCTUnwrap(listing(worker).photos.first)
        guard case .previews(let result) = try worker.execute(.previews(
            ids: [photo.id], size: size, preferPrimary: primary, revisions: [photo.id: photo.revision]
        )), let data = result[photo.id] else { return nil }
        XCTAssertLessThanOrEqual(data.count, 8 << 20)
        return try CameraHeader.read(MetadataBuffer(bytes: data), suffix: "jpg")
    }

    // The two JPEG directories below belong to the pinned Sony a7 III fixture.
    // Edit only the disposable copy, never the camera samples or sensor bytes.
    func testLinuxRAWUsesCameraPreviewOrDevelopsMissingTinyAndDamagedPreviews() throws {
        let source = ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_SONY_ARW"]
        guard let source else { throw XCTSkip("Requires the pinned Sony ARW") }
        let original = try Data(contentsOf: URL(fileURLWithPath: source))
        guard original.count == 25_639_680, original.starts(with: [0x49, 0x49, 42, 0]),
              original[151714..<151716] == Data([0xff, 0xd8]),
              original[43242..<43244] == Data([0xff, 0xd8]) else { throw XCTSkip("Requires 04_Sony.ARW") }

        try fixture { root, _, worker in
            let url = root.appendingPathComponent("A.ARW")
            func check(_ changes: [Int: UInt32], width: Int, height: Int, line: UInt = #line) throws {
                var sample = original
                for (offset, value) in changes {
                    withUnsafeBytes(of: value.littleEndian) { sample.replaceSubrange(offset..<offset + 4, with: $0) }
                }
                try sample.write(to: url, options: .atomic)
                let fit = try XCTUnwrap(rendition(worker), line: line)
                XCTAssertEqual(fit.width, width, line: line)
                XCTAssertEqual(fit.height, height, line: line)
                XCTAssertEqual(try Data(contentsOf: url), sample, line: line)
            }
            try check([:], width: 1616, height: 1080)
            try check([78: 6], width: 1080, height: 1616)
            try check([186: 0, 198: 0, 43110: 0, 43122: 0], width: 2048, height: 1368)
            XCTAssertEqual(try rendition(worker, size: 384)?.width, 384)
            try check([186: 43242, 198: 10456], width: 2048, height: 1368)
            try check([78: 6, 186: 43242, 198: 10456], width: 1368, height: 2048)
            try check([151714: 0], width: 2048, height: 1368)
            try check([198: 32015], width: 2048, height: 1368)
        }
    }

    func testLinuxRAWRespectsPairedRenderingAndFallsBackToTheOtherMember() throws {
        let source = ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_SONY_ARW"]
        guard let source else { throw XCTSkip("Requires the pinned Sony ARW") }
        // A 64 x 48 HEIF made from the same test JPEG with heif-enc.
        let hif = try XCTUnwrap(Data(base64Encoded: "AAAAHGZ0eXBoZWljAAAAAG1pZjFoZWljbWlhZgAAAbttZXRhAAAAAAAAACFoZGxyAAAAAAAAAABwaWN0AAAAAAAAAAAAAAAAAAAAADRpbG9jAAAAAERAAAIAAQAAAAAB3wABAAAAAAAAABYAAgAAAAAB9QABAAAAAAAAADwAAAA4aWluZgAAAAAAAgAAABVpbmZlAgAAAAABAABodmMxAAAAABVpbmZlAgAAAQACAABFeGlmAAAAAA5waXRtAAAAAAABAAAA+mlwcnAAAADaaXBjbwAAAHNodmNDAQNwAAAAAAAAAAAAHvAA/P34+AAADwNgAAEAGEABDAH//wNwAAADAJAAAAMAAAMAHroCQGEAAQAnQgEBA3AAAAMAkAAAAwAAAwAeoCCBBZbq5Ka5sCAAAAMDIAAAAwAhYgABAAZEAcFzwIkAAAATY29scm5jbHgAAQANAAaAAAAAFGlzcGUAAAAAAAAAQAAAAEAAAAAoY2xhcAAAAEAAAAABAAAAMAAAAAEAAAAAAAAAAv////AAAAACAAAAEHBpeGkAAAAAAwgICAAAABhpcG1hAAAAAAAAAAEAAQWBAgMFhAAAABppcmVmAAAAAAAAAA5jZHNjAAIAAQABAAAAWm1kYXQAAAASKAGvDOBJtM2b//uumAdrihJ8AAAAAE1NACoAAAAIAAGHaQAEAAAAAQAAABoAAAAAAAKgAgAEAAAAAQAAAECgAwAEAAAAAQAAADAAAAAA"))
        try fixture { root, _, worker in
            let raw = root.appendingPathComponent("A.ARW")
            try Data("Unsupported RAW".utf8).write(to: raw)
            XCTAssertNil(try rendition(worker))
            for (suffix, image) in [("jpg", jpeg), ("HIF", hif)] {
                let pair = root.appendingPathComponent("A." + suffix)
                try image.write(to: pair)
                XCTAssertEqual(try rendition(worker, primary: true)?.width, 64)
                try Data(contentsOf: URL(fileURLWithPath: source)).write(to: raw, options: .atomic)
                XCTAssertEqual(try rendition(worker)?.width, 64)
                let primary = try XCTUnwrap(rendition(worker, primary: true))
                XCTAssertGreaterThan(try XCTUnwrap(primary.width), 512)
                try Data("Damaged pair".utf8).write(to: pair, options: .atomic)
                XCTAssertEqual(try rendition(worker)?.width, primary.width)
                try FileManager.default.removeItem(at: pair)
                try Data("Unsupported RAW".utf8).write(to: raw, options: .atomic)
            }
        }
    }
}
#endif
