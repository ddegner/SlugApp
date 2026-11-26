import CoreGraphics
import Foundation
import Testing
@testable import FrameReviewApp

struct InspectorHistogramTests {
    @Test func rgbBinsShareThePeakAndExcludeTransparentPixels() throws {
        let image = try makeImage(width: 4, height: 1, pixels: [
            255, 0, 0, 255,
            0, 255, 0, 255,
            0, 0, 255, 255,
            0, 0, 0, 0
        ])
        let histogram = try #require(InspectorHistogram(image: image, source: .embeddedRAW))
        for channel in [histogram.red, histogram.green, histogram.blue] {
            #expect(channel.count == InspectorHistogram.binCount)
            #expect(channel[0] == 2)
            #expect(channel[63] == 1)
            #expect(channel.reduce(0, +) == 3)
        }
        #expect(histogram.sampleCount == 3)
        #expect(histogram.peak == 2)
        #expect(histogram.sourceLabel == "Camera preview RGB")
    }

    @Test func uniformLargeImageUsesABoundedAspectPreservingSample() throws {
        let width = 640
        let height = 480
        let pixel: [UInt8] = [64, 128, 196, 255]
        let pixels = Array(repeating: pixel, count: width * height).flatMap { $0 }
        let image = try makeImage(width: width, height: height, pixels: pixels)
        let histogram = try #require(InspectorHistogram(image: image, source: .raster))
        let sampledWidth = InspectorHistogram.maximumSampleSide
        let sampledCount = sampledWidth * sampledWidth * height / width
        #expect(histogram.sampleCount == sampledCount)
        #expect(histogram.peak == sampledCount)
        #expect(histogram.red[16] == sampledCount)
        #expect(histogram.green[32] == sampledCount)
        #expect(histogram.blue[49] == sampledCount)
        #expect(histogram.sourceLabel == "Image preview RGB")
    }

    @Test func fullyTransparentImageHasNoTonalReadout() throws {
        let image = try makeImage(width: 1, height: 1, pixels: [0, 0, 0, 0])
        #expect(InspectorHistogram(image: image, source: .raster) == nil)
    }

    private func makeImage(width: Int, height: Int, pixels: [UInt8]) throws -> CGImage {
        let provider = try #require(CGDataProvider(data: Data(pixels) as CFData))
        let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        return try #require(CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: [.byteOrder32Big, CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)],
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
    }
}
