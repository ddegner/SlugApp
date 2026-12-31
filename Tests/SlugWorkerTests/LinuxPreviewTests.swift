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

    func testSonyHIFWithOnlyALinkedPreview() throws {
        // A synthetic 10-bit HEVC color field with a Sony-style full-range
        // bitstream, limited-range container, padded thumbnail and 90° rotation.
        // Neither the primary payload nor the paired RAW contains usable pixels.
        let hif = try XCTUnwrap(Data(base64Encoded: """
            AAAAGGZ0eXBoZWl4AAAAAGhlaXhtaWYxAAAB6G1ldGEAAAAAAAAAIWhkbHIAAAAAAAAAAHBpY3QAAAAAAAAAAAAAAAAAAAAADnBp
            dG0AAAAAAAEAAABNaWluZgAAAAAAAwAAABVpbmZlAgAAAAABAABodmMxAAAAABVpbmZlAgAAAAACAABodmMxAAAAABVpbmZlAgAA
            AAADAABFeGlmAAAAAChpcmVmAAAAAAAAAA50aG1iAAIAAQABAAAADmNkc2MAAwABAAEAAAD+aXBycAAAANZpcGNvAAAACWlyb3QB
            AAAAE2NvbHJuY2x4AAEADQAFAAAAABBwaXhpAAAAAAMKCgoAAAB6aHZjQwEECAAAAJ0IAAAAAHjwAPz++voAAA8DoAABABdAAQwB
            //8ECAAAAwCdCAAAAwAAeJWYCaEAAQAuQgEBBAgAAAMAnQgAAAMAAHiwAuCAEQTZZWaSTK8BbgIaCggAAAMACAAAAwAIQKIAAQAH
            RAHBcrRiQAAAABRpc3BlAAAAAAAAIQAAABjAAAAAFGlzcGUAAAAAAAAFoAAABDgAAAAgaXBtYQAAAAAAAAACAAEFBYQDAoEAAgUG
            hAMCgQAAADppbG9jAAAAAEQAAAMAAQAAAAEAAAIIAAAABAACAAAAAQAAAgwAAAHXAAMAAAABAAAD4wAAADkAAAIcbWRhdAAAAAAA
            AAHTKAGvCMImxecbaYXXXXXXWWWWgKR4xD/9Mt//rzYw5fmH3PRXKNIm5X/mOAEGBUhlAAADAAADAAADAAADAAADAAADACLgpPV8
            cAIAC6CnAAADAAADAAADAAADAAADAAADAAASMJMC5C2AAAADAAADAAADAAADAAADAAADAAADAHFAhwAAAwAAAwAAAwAAAwAAAwAA
            AwAAAwAAAwBFwAAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAAwCdgAAAAwAAAwAAAwAAAwAAAwAAAwAAAwAAKOAAAAMAAAMAAAMAAAMA
            AAMAAAMAAAMAAiIAAAMAAAMAAAMAAAMAAAMAAAMAAAMACsgAAAMAAAMAAAMAAAMAAAMAAAMAAAMAKGAAAAMAAAMAAAMAAAMAAAMA
            AAMAAAMAR8AAAAMAAAMAAAMAAAMAAAMAAAMAAAMAf4AAAAMAAAMAAAMAAAMAAAMAAAMAAAMAyYAAAAMAAAMAAAMAAAMAAAMAAAMA
            AAMBLwAAAwAAAwAAAwAAAwAAAwAAAwAAAwHTAAADAAADAAADAAADAAADAAADAAADAnoAAAMAAAMAAAMAAAMAAAMAAAMAAAMDjgAA
            AwAAAwAAAwAAAwAAAwAAAwAABMwAAAAATU0AKgAAAAgAAgEPAAIAAAAFAAAAJgEQAAIAAAAKAAAAKwAAAABTT05ZAElMQ0UtN1JN
            NQA=
            """, options: .ignoreUnknownCharacters))
        let source = MetadataBuffer(bytes: hif)
        let camera = try CameraHeader.read(source, suffix: "hif")
        XCTAssertEqual(camera.make, "SONY")
        XCTAssertEqual(camera.model, "ILCE-7RM5")
        XCTAssertNotNil(try HEIFCaptureMetadata.sonyPreviewHeader(in: source))
        #if os(Linux)
        try fixture { root, _, worker in
            let url = root.appendingPathComponent("A.HIF")
            try hif.write(to: url)
            try Data("Unreadable".utf8).write(to: root.appendingPathComponent("A.ARW"))
            for size in [384, 512, 1280] {
                let image = try XCTUnwrap(rendition(worker, size: size))
                XCTAssertEqual(image.width, 3 * size / 4)
                XCTAssertEqual(image.height, size)
            }
            XCTAssertEqual(try Data(contentsOf: url), hif)
        }
        #endif
    }

    #if os(Linux)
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
            try sample.write(to: url)
            XCTAssertEqual(try rendition(worker, size: 384)?.height, 384)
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
