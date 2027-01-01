import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewCore
@testable import FrameReviewMetadata

struct CameraPreviewTests {
    @Test(arguments: 1...8)
    func preservesSRGBAndAppliesCameraOrientationExactlyOnce(_ orientation: Int) throws {
        let request = browsingRequest()
        let reference = try jpeg(orientation: orientation)
        let source = try #require(CGImageSourceCreateWithData(reference as CFData, nil))
        let expected = try #require(CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1600
        ] as CFDictionary))
        for data in [reference, try jpeg()] {
            let preview = RawPreviewService.Result(cameraSRGB: true, jpeg: data, orientation: orientation,
                                                   width: 1600, height: 900)
            let image = try #require(CameraPreview.decode(preview, for: request))
            #expect(image.colorSpace?.name == CGColorSpace.sRGB)
            #expect(image.width == expected.width)
            #expect(image.height == expected.height)
            let errors = zip(try samples(image), try samples(expected)).map { abs(Int($0) - Int($1)) }
            #expect(errors.max() ?? 255 <= 3)
        }
    }

    @Test(arguments: 1...8)
    func fallbackJPEGUsesOneOrientationAndHonorsThePixelLimit(orientation: Int) throws {
        let context = CIContext(options: [.useSoftwareRenderer: true])
        let tagged = try jpeg(width: 64, height: 32, orientation: orientation)
        let untagged = try jpeg(width: 64, height: 32)
        let expected = try #require(RawPreviewService.decodeJPEG(
            tagged, fallbackOrientation: orientation == 6 ? 8 : 6, maximumPixelSize: 32, context: context
        ))
        let actual = try #require(RawPreviewService.decodeJPEG(
            untagged, fallbackOrientation: orientation, maximumPixelSize: 32, context: context
        ))
        let properties = try #require(RawPreviewService.jpegSource(tagged)?.1)
        let size = try #require(CaptureImageFacts.displaySize(in: properties))
        #expect(expected.width == Int(size.width) / 2 && expected.height == Int(size.height) / 2)
        #expect(actual.width == expected.width && actual.height == expected.height)

        // Use all four colors to distinguish mirrored images and opposite turns.
        let differences = zip(try samples(expected), try samples(actual)).map { abs(Int($0) - Int($1)) }
        #expect(differences.max() ?? 255 <= 3)
    }

    @Test func preservesTheCamerasOutputCropAndUsesTheOriginalForInspection() async throws {
        let primary = try jpeg(width: 2400, height: 1350, orientation: 6)
        let cropped = try jpeg(width: 1600, height: 900)
        let file = try fixture(indexed(primary, cropped))
        defer { try? FileManager.default.removeItem(at: file.url) }
        let pipeline = MediaPipeline()
        func load(_ kind: ReviewImageRepresentation, _ pixels: Int) async throws -> ReviewImage {
            let request = ReviewImageRequest(url: file.url, revision: file.revision, isRAW: false,
                                             representation: kind, maximumPixelSize: pixels)
            return try await pipeline.image(for: request, priority: .preview)
        }
        let first = try await load(.browsingFit, 2048)
        #expect(first.pixelWidth == 900 && first.pixelHeight == 1600)
        #expect(!first.isNativeResolution)
        let tile = try await load(.thumbnail, 384)
        #expect(tile.pixelWidth == 216 && tile.pixelHeight == 384)
        let fit = try await load(.fit, 2048)
        #expect(fit.pixelHeight == 2048 && fit.pixelWidth == 1152)
        #expect(!fit.isNativeResolution)
        let inspection = try await load(.detail, 3000)
        #expect(inspection.pixelWidth == 1350 && inspection.pixelHeight == 2400)
        #expect(inspection.isNativeResolution)
        let again = try await load(.browsingFit, 2048)
        #expect(again.image === first.image)
    }

    @Test func diskReplayPreservesCameraColorOrientationAndCacheIdentity() async throws {
        let file = try fixture(indexed(jpeg(width: 2400, height: 1350, orientation: 8), jpeg()))
        let cache = testTemporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer {
            try? FileManager.default.removeItem(at: cache)
            try? FileManager.default.removeItem(at: file.url)
        }
        let request = ReviewImageRequest(url: file.url, revision: file.revision, isRAW: false,
                                         representation: .browsingFit, maximumPixelSize: 2048)
        let first = try await MediaPipeline(cacheDirectory: cache).image(for: request, priority: .previewFitLookahead)
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            let files = try? FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil)
            if files?.contains(where: { $0.pathExtension == "tiff" }) == true { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try FileManager.default.removeItem(at: file.url)
        let second = MediaPipeline(cacheDirectory: cache)
        let replay = try await second.image(for: request, priority: .preview)
        #expect(replay.pixelWidth == 900 && replay.pixelHeight == 1600)
        #expect(try samples(replay.image) == samples(first.image))
        #expect(!replay.isNativeResolution)
        for kind in [ReviewImageRepresentation.fit, .detail] {
            let other = ReviewImageRequest(url: file.url, revision: file.revision, isRAW: false,
                                           representation: kind, maximumPixelSize: 2048)
            await #expect(throws: ReviewMediaError.imageUnavailable) {
                _ = try await second.image(for: other, priority: .preview)
            }
        }
    }

    @Test func mapsRecordedCropIntoTheOrientedPreviewWithoutCroppingTwice() {
        let sensor = CGRect(x: 12, y: 8, width: 5184, height: 3888)
        let crop = CGRect(x: 12, y: 492, width: 5184, height: 2920)
        func rect(_ width: Int, _ height: Int, _ orientation: Int) -> CGRect? {
            CameraPreview.cropRect(in: CGSize(width: width, height: height),
                                   sensor: sensor, crop: crop, orientation: orientation)
        }
        #expect(rect(1920, 1440, 1) == CGRect(x: 0, y: 179, width: 1920, height: 1082))
        #expect(rect(1440, 1920, 6) == CGRect(x: 179, y: 0, width: 1082, height: 1920))
        #expect(rect(384, 288, 1) == CGRect(x: 0, y: 36, width: 384, height: 216))
        #expect(rect(1920, 1082, 1) == nil)
        #expect(rect(1600, 1080, 1) == nil)
        let offset = CameraPreview.cropRect(in: CGSize(width: 300, height: 400),
            sensor: CGRect(x: 0, y: 0, width: 400, height: 300),
            crop: CGRect(x: 10, y: 20, width: 300, height: 200), orientation: 6)
        #expect(offset == CGRect(x: 80, y: 10, width: 200, height: 300))
    }

    @Test func uncertainColorOrientationAndBrokenIndexesFallBackToPrimaryPixels() async throws {
        let primary = try jpeg(width: 2000, height: 1000, orientation: 1)
        let good = try jpeg(height: 800)
        let badProfile = try jpeg(height: 800, space: CGColorSpace.displayP3)
        let cases = try [
            primary, indexed(primary, good.dropLast()), indexed(primary, jpeg(height: 800, orientation: 6)), indexed(primary, jpeg()),
            indexed(primary, badProfile), indexed(primary, jpeg(width: 640, height: 320)),
            indexed(primary, jpeg(width: 2400, height: 1200)), indexed(primary, good, offsetDelta: 20),
            indexed(primary, good, type: 0x0005_0000),
            indexed(jpeg(width: 2000, height: 1000, space: CGColorSpace.displayP3), good)
        ]
        for data in cases {
            let file = try fixture(data)
            defer { try? FileManager.default.removeItem(at: file.url) }
            let pipeline = MediaPipeline()
            let request = ReviewImageRequest(url: file.url, revision: file.revision, isRAW: false,
                                             representation: .browsingFit, maximumPixelSize: 2048)
            let image = try await pipeline.image(for: request, priority: .previewFitLookahead)
            #expect(image.pixelWidth == 1280 && image.pixelHeight == 640)
            #expect(image.source == .raster)
            #expect(!image.isNativeResolution)
        }
    }

    @Test func rawReplyRequiresAValidJPEGMatchingTheIndexAndAnActiveRequest() throws {
        let jpeg = try jpeg()
        var reply = RawPreviewService.Result(cameraSRGB: true, jpeg: jpeg, orientation: 1, width: 1600, height: 900)
        let request = browsingRequest()
        #expect(CameraPreview.decode(reply, for: request) != nil)
        reply.width = 1599
        #expect(CameraPreview.decode(reply, for: request) == nil)
        reply.width = 1600
        reply.orientation = 9
        #expect(CameraPreview.decode(reply, for: request) == nil)
        reply.orientation = 1
        reply.jpeg = Data([0xff, 0xd8, 0xff, 0xd9])
        #expect(CameraPreview.decode(reply, for: request) == nil)
        let file = try fixture(indexed(jpeg, jpeg))
        defer { try? FileManager.default.removeItem(at: file.url) }
        for active in [true, false] {
            let key = ReviewImageRequest(url: file.url, revision: active ? "changed" : file.revision, isRAW: false,
                                         representation: .browsingFit, maximumPixelSize: 2048)
            #expect(CameraPreview.image(for: key, interested: { active }) == nil)
        }
    }

    private func browsingRequest() -> ReviewImageRequest {
        ReviewImageRequest(url: URL(filePath: "/tmp/Preview.NEF"), revision: "fixture", isRAW: true,
                           representation: .browsingFit, maximumPixelSize: 2048)
    }

    private func fixture(_ bytes: Data) throws -> PhotoFile {
        let url = testTemporaryDirectory.appending(path: UUID().uuidString + ".jpg")
        try bytes.write(to: url)
        return try #require(PhotoFile(url: url, kind: .raster))
    }

    // A real MP Index, including offsets relative to its TIFF header.
    private func indexed(_ primary: Data, _ preview: Data, offsetDelta: Int = 0, type: UInt32 = 0x10002) throws -> Data {
        let end = primary.count + 90
        let order = TIFFByteOrder.big
        var payload = Data("MPF\0MM\0*\0\0\0\u{8}\0\u{3}".utf8)
        let tags: [(UInt16, UInt16, UInt32, UInt32)] = [
            (0xb000, 7, 4, 0x30313030), (0xb001, 4, 1, 2), (0xb002, 7, 32, 50)
        ]
        for (tag, format, count, value) in tags {
            payload.append(contentsOf: order.bytes(tag))
            payload.append(contentsOf: order.bytes(format))
            payload.append(contentsOf: order.bytes(count))
            payload.append(contentsOf: order.bytes(value))
        }
        let entries: [UInt32] = [0, 0x20030000, UInt32(end), 0, 0, type, UInt32(preview.count), UInt32(end - 10 + offsetDelta), 0]
        for word in entries { payload.append(contentsOf: order.bytes(word)) }
        return try JPEGTestFixture.inserting([JPEGTestFixture.segment(0xe2, payload: payload)], in: primary) + preview
    }

    private func jpeg(width: Int = 1600, height: Int = 900, orientation: Int? = nil,
                      space: CFString = CGColorSpace.sRGB) throws -> Data {
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: space)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let colors: [(CGFloat, CGFloat, CGFloat)] = [
            (0.9, 0.1, 0.3), (0.1, 0.7, 0.2), (0.2, 0.3, 0.8), (0.6, 0.5, 0.4)
        ]
        for (i, rgb) in colors.enumerated() {
            context.setFillColor(red: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1)
            context.fill(CGRect(x: i % 2 * width / 2, y: i / 2 * height / 2, width: width / 2, height: height / 2))
        }
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        var properties: [CFString: Any] = [kCGImagePropertyExifDictionary: [kCGImagePropertyExifColorSpace: 1]]
        properties[kCGImagePropertyOrientation] = orientation
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), properties as CFDictionary)
        try #require(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func samples(_ image: CGImage) throws -> [UInt8] {
        let context = try #require(CGContext(
            data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: 2, height: 2))
        let pixels = try #require(context.data?.assumingMemoryBound(to: UInt8.self))
        return (0..<16).filter { $0 % 4 != 3 }.map { pixels[$0] }
    }
}
