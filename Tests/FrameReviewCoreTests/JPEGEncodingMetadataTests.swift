import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import FrameReviewCore

@MainActor
final class JPEGEncodingMetadataTests: XCTestCase {
    func testHighDepthJPEGOrientsSamplesAndIgnoresAnOldUnrotatedCache() async throws {
        guard let path = ProcessInfo.processInfo.environment["FRAME_REVIEW_JPEG_ENCODING_FIXTURES"] else {
            throw XCTSkip("Generate the optional JPEG encoding fixtures with tools/compatibility/jpeg-fixtures.py")
        }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        let url = directory.appendingPathComponent("huffman-12bit-sequential.jpg")
        let sourceBytes = try Data(contentsOf: url)
        XCTAssertEqual(SHA256.hash(data: sourceBytes).map { String(format: "%02x", $0) }.joined(),
                       "afdb1e00f8abfbb5e7147be80d6a9c8a0cde42dce4e8703de7fcc544a5bb2739")
        let source = try XCTUnwrap(CGImageSourceCreateWithData(sourceBytes as CFData, nil))
        let plain = try XCTUnwrap(CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: false,
            kCGImageSourceThumbnailMaxPixelSize: 1600,
        ] as CFDictionary))
        XCTAssertEqual(plain.bitsPerComponent, 16)
        XCTAssertEqual(plain.width, 203)
        XCTAssertEqual(plain.height, 131)

        let cache = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: cache) }
        let file = try XCTUnwrap(PhotoFile(url: url, kind: .raster))
        let fit = ReviewImageRequest(url: url, revision: file.revision, isRAW: false, representation: .fit, maximumPixelSize: 1600)
        // Seed the unrotated 16-bit PNG from the prior cache format.
        let fields = [url.path, file.revision, "fit", "1600", "raster", ProcessInfo.processInfo.operatingSystemVersionString]
        let name = SHA256.hash(data: Data(fields.joined(separator: "\u{0}").utf8)).map { String(format: "%02x", $0) }.joined()
        let stale = cache.appendingPathComponent("frame-preview-v1-\(name).png")
        let writer = try XCTUnwrap(CGImageDestinationCreateWithURL(stale as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(writer, plain, nil)
        XCTAssertTrue(CGImageDestinationFinalize(writer))
        let oldCache = try Data(contentsOf: stale)

        let pipeline = MediaPipeline(cacheDirectory: cache)
        let requests = [
            ReviewImageRequest(url: url, revision: file.revision, isRAW: false, representation: .thumbnail, maximumPixelSize: 384),
            fit,
            ReviewImageRequest(url: url, revision: file.revision, isRAW: false, representation: .detail, maximumPixelSize: 1600),
        ]
        let ICC = try XCTUnwrap(plain.colorSpace?.copyICCData()) as Data
        XCTAssertEqual(SHA256.hash(data: ICC).map { String(format: "%02x", $0) }.joined(),
                       "2b3aa1645779a9e634744faf9b01e9102b0c9b88fd6deced7934df86b949af7e")
        for request in requests {
            let result = try await pipeline.image(for: request, priority: .preview).image
            XCTAssertEqual(result.bitsPerComponent, plain.bitsPerComponent)
            XCTAssertEqual(try XCTUnwrap(result.colorSpace?.copyICCData()) as Data, ICC)
            try assertClockwiseSamples(of: plain, in: result)
        }
        XCTAssertEqual(try Data(contentsOf: stale), oldCache)
    }

    private func assertClockwiseSamples(of plain: CGImage, in rotated: CGImage) throws {
        guard plain.width == rotated.height, plain.height == rotated.width,
              plain.bitsPerPixel == rotated.bitsPerPixel else { return XCTFail("Mismatched samples or dimensions") }
        let input = try XCTUnwrap(plain.dataProvider?.data) as Data
        let output = try XCTUnwrap(rotated.dataProvider?.data) as Data
        guard input.count == plain.bytesPerRow * plain.height,
              output.count == rotated.bytesPerRow * rotated.height else { return XCTFail("Missing decoded samples") }
        let pixelBytes = plain.bitsPerPixel / 8
        var unequal = 0
        for y in 0..<plain.height {
            for x in 0..<plain.width {
                let before = y * plain.bytesPerRow + x * pixelBytes
                let after = x * rotated.bytesPerRow + (plain.height - 1 - y) * pixelBytes
                if input[before..<(before + pixelBytes)] != output[after..<(after + pixelBytes)] { unequal += 1 }
            }
        }
        XCTAssertEqual(unequal, 0)
    }

    func testUnqualifiedJPEGCodingRequiresAnExplicitSidecarOnlySave() async throws {
        guard let path = ProcessInfo.processInfo.environment["FRAME_REVIEW_JPEG_ENCODING_FIXTURES"] else {
            throw XCTSkip("Generate the optional JPEG encoding fixtures with tools/compatibility/jpeg-fixtures.py")
        }
        let fixtures = URL(fileURLWithPath: path, isDirectory: true)
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let inputs = [
            ("huffman-12bit-sequential.jpg", "afdb1e00f8abfbb5e7147be80d6a9c8a0cde42dce4e8703de7fcc544a5bb2739"),
            ("huffman-12bit-gray.jpg", "a43702f47bcd3c64001f9b52d90c1ed4de0a16e0e71fcf77679b40c538fa203e"),
            ("huffman-lossless.jpg", "4a7cf5b6031271405dee4a991a96c1e20864683e3f5353d674feff468031f244"),
            ("arithmetic-sequential.jpg", "8d7ba564909146c64d441e99e5d64cf2cf95954741a7217a2590e1a7fcd914e8"),
        ]
        let store = XMPStore()
        for (name, expectedHash) in inputs {
            let original = try Data(contentsOf: fixtures.appendingPathComponent(name))
            let hash = SHA256.hash(data: original).map { String(format: "%02x", $0) }.joined()
            XCTAssertEqual(hash, expectedHash, name)
            let url = scratch.appendingPathComponent(name)
            try original.write(to: url)
            let image = try XCTUnwrap(PhotoFile(url: url, kind: .raster))
            let capture = PhotoCapture(id: url.path, files: [image], directory: scratch,
                                       storageStem: url.deletingPathExtension().lastPathComponent,
                                       hasAmbiguousCompanions: false)

            XCTAssertEqual(PhotoLibrary.captureDateCreatedText(for: url), "2020-08-20T15:17:12-04:00", name)
            let metadata = try await store.readReviewMetadata(for: capture)
            XCTAssertEqual(metadata.values.caption, "Original IPTC caption", name)
            XCTAssertEqual(metadata.values.keywords, ["original keyword"], name)

            let patch = XMPPatch(rating: .set(4), keywords: .replace([]))
            do {
                _ = try await store.planCaptureWrite(patch, to: capture, policy: .sidecarAndJPEG)
                XCTFail("Expected unsupported JPEG encoding for \(name)")
            } catch let error as XMPStoreError {
                XCTAssertEqual(error, .unsupportedJPEG, name)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: capture.sidecar.path), name)
            XCTAssertEqual(try Data(contentsOf: url), original, name)

            let plan = try await store.planCaptureWrite(patch, to: capture, policy: .sidecar)
            let saved = try await store.applyCaptureSidecar(plan)
            XCTAssertTrue(saved.projections.isEmpty, name)
            let sidecar = try await store.read(capture.sidecar)
            XCTAssertEqual(sidecar.metadata.rating, 4, name)
            XCTAssertTrue(sidecar.hasExplicitKeywords, name)
            XCTAssertTrue(sidecar.metadata.keywords.isEmpty, name)
            XCTAssertEqual(try Data(contentsOf: url), original, name)
        }
    }
}
