import AppKit
import CoreGraphics
import Foundation
import SwiftUI
import Testing
@testable import FrameReviewApp
@testable import FrameReviewCore

struct InspectorHistogramTests {
    @MainActor
    @Test(arguments: [true, false])
    func pausedHistogramResumesForTheSamePhoto(hideDetails: Bool) async throws {
        let root = testTemporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let image = try makeImage(width: 1, height: 1, pixels: [64, 128, 196, 255])
        let data = try #require(NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [:]))
        try data.write(to: root.appending(path: "photo.jpg"))
        let photos = try await scanTestCaptures(in: root)
        let photo = try #require(photos.first)
        let request = PreviewRequestPlan.quickRequest(for: photo, pairedJPEG: true)
        let media = MediaPipeline()
        await media.handleMemoryPressure(.warning)
        let histogram = InspectorHistogramView(request: request, media: media, lease: FolderLease(root), compact: false)
        let host = NSHostingView(rootView: histogram.environment(\.reviewPaneIsVisible, true))
        let window = NSWindow(contentRect: NSRect(x: -2000, y: 0, width: 278, height: 110),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }

        func waitForWaiters(_ count: Int) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while await media.memoryPressureWaiterCount != count, ContinuousClock.now < deadline {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(10))
            }
            let waiting = await media.memoryPressureWaiterCount
            try #require(waiting == count)
        }
        try await waitForWaiters(1)
        #expect(media.peekCachedThumbnail(for: request) == nil)
        if hideDetails {
            host.rootView = histogram.environment(\.reviewPaneIsVisible, false)
            try await waitForWaiters(0)
        }
        await media.handleMemoryPressure(.normal)
        if hideDetails { host.rootView = histogram.environment(\.reviewPaneIsVisible, true) }
        let deadline = ContinuousClock.now + .seconds(3)
        while media.peekCachedThumbnail(for: request) == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(media.peekCachedThumbnail(for: request) != nil)
        try await waitForWaiters(0)
    }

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

    @MainActor
    @Test(arguments: [true, false])
    func displayedHistogramKeepsItsSizeAsDataArrives(compact: Bool) throws {
        let image = try makeImage(width: 1, height: 1, pixels: [64, 128, 196, 255])
        let histogram = try #require(InspectorHistogram(image: image, source: .raster))

        func height(for state: InspectorHistogramState) -> CGFloat {
            NSHostingView(rootView: InspectorHistogramGraph(state: state, compact: compact)
                .frame(width: 278)).fittingSize.height
        }

        let ready = height(for: .available(histogram))
        #expect(ready >= (compact ? 18 : 74))
        #expect(height(for: .paused) == ready)
        #expect(height(for: .loading) == ready)
        #expect(height(for: .unavailable) == ready)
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
