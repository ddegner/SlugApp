import CoreGraphics
import Foundation
import FrameReviewCore
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewApp

@MainActor
struct PreviewLoaderTests {
    @Test func committedCachedTargetIsImmediateAndAnOldViewCannotReplaceIt() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "FrameReview-Loader-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for index in 0..<2 {
            let context = try #require(CGContext(data: nil, width: 600, height: 400, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            context.setFillColor(CGColor(red: index == 0 ? 1 : 0, green: index == 0 ? 0 : 1, blue: 0, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 600, height: 400))
            let destination = try #require(CGImageDestinationCreateWithURL(root.appending(path: "Photo-\(index).jpg") as CFURL,
                UTType.jpeg.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
            try #require(CGImageDestinationFinalize(destination))
        }
        let tab = ReviewTab(lease: FolderLease(root))
        for try await batch in PhotoLibrary.scan(root) where batch.isComplete {
            tab.replaceCaptures(batch.captures, complete: true, marks: [:], ratings: [:])
        }
        let first = try #require(tab.visible.first), last = try #require(tab.visible.last)
        let media = MediaPipeline()
        let demand = PreviewRenditionDemand()
        let firstPlan = PreviewRequestPlan(capture: first, demand: demand)
        let lastPlan = PreviewRequestPlan(capture: last, demand: demand)
        let cached = try await media.image(for: lastPlan.primary, priority: .preview)
        let browsing = PreviewRequestPlan.browsingFit(for: lastPlan.fit)
        try #require(browsing != lastPlan.fit)
        #expect(media.peekCachedImage(for: browsing) == nil)
        let loader = PreviewLoader()
        tab.choose(first.id, extending: false, toggling: false)
        loader.accept(first, in: tab, using: media)
        tab.choose(last.id, extending: false, toggling: false)
        loader.accept(last, in: tab, using: media, isSteppingFit: true)
        // A cached full Fit is immediate even when this capture's browsing rendition is cold.
        #expect(loader.rendered?.captureID == last.id)
        #expect(loader.rendered?.request == lastPlan.fit)
        #expect(loader.rendered?.image.image === cached.image)
        #expect(loader.quickPreview == nil)
        loader.configure(capture: first, in: tab, demand: .init(fitPixels: 768), request: firstPlan.primary,
                         quick: firstPlan.quick, using: media, priority: .preview, isReference: false)
        _ = try await media.image(for: firstPlan.primary, priority: .preview)
        await Task.yield()
        #expect(loader.rendered?.captureID == last.id)
        tab.choose(first.id, extending: false, toggling: false)
        loader.accept(first, in: tab, using: media)
        #expect(loader.rendered?.request == firstPlan.primary, "A stale view must not change the next Fit size.")
        loader.suspend()
        #expect(loader.rendered == nil && loader.quickPreview == nil && loader.failure == nil)
    }
}
