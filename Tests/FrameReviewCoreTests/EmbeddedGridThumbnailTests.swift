import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewCore
@testable import FrameReviewMetadata

struct EmbeddedGridThumbnailTests {
    @Test
    func showsAnOrientedEmbeddedImageBeforeTheFullGridRendition() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("portrait.jpg")
        let primary = try jpeg(width: 800, height: 400)
        let embedded = try jpeg(width: 160, height: 80)
        try JPEGTestFixture.inserting([exifThumbnail(embedded, orientation: .right)], in: primary).write(to: url)

        let pipeline = MediaPipeline(cacheDirectory: folder.appendingPathComponent("Cache"))
        let grid = request(url)
        let provisional = try #require(await pipeline.embeddedGridThumbnail(for: grid))
        #expect(provisional.pixelWidth == 80)
        #expect(provisional.pixelHeight == 160)
        #expect(pipeline.peekCachedImage(for: grid) == nil)
        #expect(await pipeline.embeddedGridThumbnail(for: request(url, representation: .fit)) == nil)
        #expect(await pipeline.embeddedGridThumbnail(for: request(url, isRAW: true)) == nil)

        let final = try await pipeline.image(for: grid, priority: .visible)
        #expect(final.pixelWidth == 192)
        #expect(final.pixelHeight == 384)
    }

    @Test(arguments: [CGImagePropertyOrientation.up, .right, .left])
    func trimsOnlyVerifiedPaddingAndHonorsTheChosenRevision(_ turn: CGImagePropertyOrientation) async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("padded.jpg")
        let primary = try jpeg(width: 900, height: 600)
        let pipeline = MediaPipeline()
        for padded in [false, true] {
            let tiny = try jpeg(width: 160, height: 120, padding: padded ? 7 : 0)
            let data = try JPEGTestFixture.inserting([exifThumbnail(tiny, orientation: turn)], in: primary)
            try data.write(to: url, options: .atomic)
            let grid = request(url)
            let preview = await pipeline.embeddedGridThumbnail(for: grid)
            if padded {
                let image = try #require(preview)
                #expect(image.pixelWidth == (turn == .up ? 160 : 106))
                #expect(image.pixelHeight == (turn == .up ? 106 : 160))
                #expect(pipeline.peekCachedGridThumbnail(for: grid) == nil)
                try data.write(to: url, options: .atomic)
                #expect(await pipeline.embeddedGridThumbnail(for: grid) == nil)
            } else {
                #expect(preview == nil)
            }
        }
    }

    @Test
    func skipsAbsentOrDifferentAspectEmbeddedImages() async throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let plain = folder.appendingPathComponent("plain.jpg")
        let cropped = folder.appendingPathComponent("cropped.jpg")
        let primary = try jpeg(width: 800, height: 400)
        try primary.write(to: plain)
        let embedded = try jpeg(width: 160, height: 120)
        try JPEGTestFixture.inserting([exifThumbnail(embedded, orientation: .up)], in: primary).write(to: cropped)

        let pipeline = MediaPipeline()
        for url in [plain, cropped] {
            let grid = request(url)
            #expect(await pipeline.embeddedGridThumbnail(for: grid) == nil)
            let final = try await pipeline.image(for: grid, priority: .visible)
            #expect(final.pixelWidth == 384)
            #expect(final.pixelHeight == 192)
        }
    }

    private func temporaryFolder() throws -> URL {
        let folder = testTemporaryDirectory
            .appendingPathComponent("FrameReviewEmbeddedGrid-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }

    private func request(
        _ url: URL, representation: ReviewImageRepresentation = .thumbnail, isRAW: Bool = false
    ) -> ReviewImageRequest {
        ReviewImageRequest(url: url, revision: PhotoFile(url: url, kind: .raster)?.revision ?? "", isRAW: isRAW,
                           representation: representation, maximumPixelSize: 384)
    }

    private func jpeg(width: Int, height: Int, padding: Int = 0) throws -> Data {
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1)
        context.fill(CGRect(x: 0, y: padding, width: width, height: height - 2 * padding))
        let image = try #require(context.makeImage())
        let bytes = NSMutableData()
        let encoder = try #require(CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(encoder, image, nil)
        try #require(CGImageDestinationFinalize(encoder))

        var data = Data(referencing: bytes)
        if let nativeExif = data.range(of: Data("Exif\0\0".utf8)) {
            let marker = nativeExif.lowerBound - 4
            try #require(marker >= 2 && data[marker..<(marker + 2)].elementsEqual([0xFF, 0xE1]))
            let length = Int(data[marker + 2]) << 8 | Int(data[marker + 3])
            data.removeSubrange(marker..<(marker + 2 + length))
        }
        return data
    }

    private func exifThumbnail(_ thumbnail: Data, orientation: CGImagePropertyOrientation) throws -> Data {
        let order = TIFFByteOrder.little
        func entry(_ tag: UInt16, _ type: UInt16, _ value: UInt32) -> [UInt8] {
            order.bytes(tag) + order.bytes(type) + order.bytes(UInt32(1)) + order.bytes(value)
        }
        var tiff = Data([0x49, 0x49, 42, 0, 8, 0, 0, 0])
        tiff.append(contentsOf: order.bytes(UInt16(1)))
        tiff.append(contentsOf: entry(0x0112, 3, orientation.rawValue))
        tiff.append(contentsOf: order.bytes(UInt32(26))) // IFD1 follows the orientation directory.
        tiff.append(contentsOf: order.bytes(UInt16(3)))
        tiff.append(contentsOf: entry(0x0103, 3, 6)) // JPEG compression.
        tiff.append(contentsOf: entry(0x0201, 4, 68)) // JPEG data follows IFD1.
        tiff.append(contentsOf: entry(0x0202, 4, UInt32(thumbnail.count)))
        tiff.append(contentsOf: order.bytes(UInt32(0)))
        tiff.append(thumbnail)
        return try JPEGTestFixture.segment(0xE1, payload: Data("Exif\0\0".utf8) + tiff)
    }
}
