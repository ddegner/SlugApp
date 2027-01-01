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

    func testTinyThumbnailsAreOptionalAndRevisionScoped() throws {
        try fixture { root, _, worker in
            // Little-endian EXIF with a 90° primary and a JPEG at IFD1 offset 68.
            var exif = Data([69,120,105,102,0,0, 73,73,42,0,8,0,0,0,
                1,0, 18,1,3,0,1,0,0,0,6,0,0,0, 26,0,0,0,
                3,0, 3,1,3,0,1,0,0,0,6,0,0,0, 1,2,4,0,1,0,0,0,68,0,0,0, 2,2,4,0,1,0,0,0])
            let length = jpeg.count + 2
            exif.append(contentsOf: [UInt8(length % 256), UInt8(length / 256),0,0, 0,0,0,0])
            exif.append(jpeg)
            exif.append(contentsOf: [1, 2])
            let header = Data([255,216,255,225,UInt8((exif.count + 2) / 256),UInt8((exif.count + 2) % 256)])
            let frame = try XCTUnwrap(jpeg.range(of: Data([255,192])))
            let input = header + exif + jpeg[frame.lowerBound...]
            let file = root.appendingPathComponent("A.JPG")
            try input.write(to: file)
            try Data("unreadable".utf8).write(to: root.appendingPathComponent("A.ARW"))
            try jpeg.write(to: root.appendingPathComponent("B.JPG"))
            let rows = try listing(worker).photos
            let pair = try XCTUnwrap(rows.first { $0.files.count == 2 })
            func load(primary: Bool = false, revision: String? = nil) throws -> [String: CameraThumbnail] {
                let revisions = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, revision ?? $0.revision) })
                guard case .thumbnails(let images) = try worker.execute(.previews(
                    ids: rows.map(\.id), size: 384, preferPrimary: primary, revisions: revisions, allowEmbedded: true
                )) else { throw RemoteError("Missing thumbnail reply") }
                return images
            }
            let result = try load()
            XCTAssertEqual(result.count, 1)
            XCTAssertEqual(result[pair.id]?.jpeg, jpeg)
            XCTAssertEqual(result[pair.id]?.orientation, 6)
            XCTAssertTrue(try load(primary: true).isEmpty)
            XCTAssertTrue(try load(revision: "old").isEmpty)
            try input.write(to: file, options: .atomic)
            XCTAssertTrue(try load().isEmpty)
            XCTAssertThrowsError(try worker.execute(.previews(ids: Array(repeating: pair.id, count: 17),
                                                               size: 384, allowEmbedded: true)))
        }
    }

    func testSonyHIFWithOnlyALinkedPreview() throws {
        // A synthetic 10-bit HEVC color field with a Sony-style full-range
        // bitstream, limited-range container, padded thumbnail and 90° rotation.
        // Neither the primary payload nor the paired RAW contains usable pixels.
        let url = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "Fixtures/LinkedPreview.HIF")
        let hif = try Data(contentsOf: url)
        let source = MetadataBuffer(bytes: hif)
        let camera = try CameraHeader.read(source, suffix: "hif")
        XCTAssertEqual(camera.make, "SONY")
        XCTAssertEqual(camera.model, "ILCE-7RM5")
        XCTAssertNotNil(try HEIFCaptureMetadata.sonyPreviewHeader(in: source))
        try fixture { root, _, worker in
            let url = root.appendingPathComponent("A.HIF")
            try hif.write(to: url)
            try Data("Unreadable".utf8).write(to: root.appendingPathComponent("A.ARW"))
            for size in [384, 512, 1280] {
                #if os(Linux)
                let image = try XCTUnwrap(rendition(worker, size: size))
                XCTAssertEqual(image.width, 3 * size / 4)
                XCTAssertEqual(image.height, size)
                #else
                // The linked image is lighter than ImageIO's primary.
                XCTAssertNil(try rendition(worker, size: size))
                #endif
            }
            // A thumbnail can never supply the settled 2,048-pixel request.
            XCTAssertNil(try rendition(worker, size: 2048))
            XCTAssertEqual(try Data(contentsOf: url), hif)
        }
    }

    #if os(Linux)
    func testSonyPrimaryScalesBeforeApplyingEitherPortraitTurn() throws {
        // Four synthetic 10-bit HEVC tiles, no linked preview and no usable RAW.
        let url = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "Fixtures/SonyPrimary.HIF")
        var hif = try Data(contentsOf: url)
        let turn = try XCTUnwrap(hif.range(of: Data("irot".utf8))).upperBound
        try fixture { root, _, worker in
            let source = root.appendingPathComponent("A.HIF")
            try Data("Unreadable".utf8).write(to: root.appendingPathComponent("A.ARW"))
            for rotation: UInt8 in [1, 3] {
                hif[turn] = rotation
                try hif.write(to: source, options: .atomic)
                let image = try XCTUnwrap(rendition(worker))
                XCTAssertEqual(image.width, 1535)
                XCTAssertEqual(image.height, 2048)
                XCTAssertEqual(image.orientation ?? 1, 1)
                XCTAssertEqual(try Data(contentsOf: source), hif)
            }
        }
    }

    func testUnrecognizedSonyUsesOnlyABoundedOrientedCameraJPEG() throws {
        guard let source = ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_SONY_ARW"] else {
            throw XCTSkip("Requires the pinned Sony ARW")
        }
        let original = try Data(contentsOf: URL(fileURLWithPath: source))
        let camera = try XCTUnwrap(SonyARWXMPLayout.cameraJPEG(in: original))
        var sample = Data([73, 73, 42, 0, 8, 0, 0, 0, 6, 0])
        func entry(_ tag: UInt16, _ type: UInt16, _ count: UInt32, _ value: UInt32) {
            withUnsafeBytes(of: tag.littleEndian) { sample.append(contentsOf: $0) }
            withUnsafeBytes(of: type.littleEndian) { sample.append(contentsOf: $0) }
            withUnsafeBytes(of: count.littleEndian) { sample.append(contentsOf: $0) }
            withUnsafeBytes(of: value.littleEndian) { sample.append(contentsOf: $0) }
        }
        entry(254, 4, 1, 1)
        entry(259, 3, 1, 6)
        entry(271, 2, 5, 86)
        entry(274, 3, 1, 6)
        entry(513, 4, 1, 92)
        entry(514, 4, 1, UInt32(camera.range.count))
        sample.append(contentsOf: [0, 0, 0, 0, 83, 79, 78, 89, 0, 0])
        sample.append(original[camera.range])
        try fixture { folder, _, worker in
            let url = folder.appendingPathComponent("Camera.ARW")
            // IFD0 tag 274 is the fourth entry. Include reflected versions.
            for orientation: UInt8 in 1...8 {
                sample[10 + 3 * 12 + 8] = orientation
                try sample.write(to: url, options: .atomic)
                let image = try XCTUnwrap(rendition(worker, size: 384))
                XCTAssertEqual(image.height, orientation >= 5 ? 384 : 257)
                XCTAssertEqual(image.orientation ?? 1, 1)
            }
            XCTAssertEqual(try rendition(worker)?.height, 1616)
            sample.removeLast()
            XCTAssertNil(SonyARWXMPLayout.cameraJPEG(in: sample))
            try sample.write(to: url, options: .atomic)
            XCTAssertNil(try rendition(worker))
        }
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
    #endif
}
