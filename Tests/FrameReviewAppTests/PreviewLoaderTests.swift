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

    @Test func coldConfigureLoadsRequestedRenditionDirectly() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "FrameReview-ColdConfigure-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let context = try #require(CGContext(data: nil, width: 1600, height: 1000, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 1600, height: 1000))
        let destination = try #require(CGImageDestinationCreateWithURL(root.appending(path: "Photo-0.jpg") as CFURL,
            UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        try #require(CGImageDestinationFinalize(destination))

        let tab = ReviewTab(lease: FolderLease(root))
        for try await batch in PhotoLibrary.scan(root) where batch.isComplete {
            tab.replaceCaptures(batch.captures, complete: true, marks: [:], ratings: [:])
        }
        let photo = try #require(tab.visible.first)
        tab.choose(photo.id, extending: false, toggling: false)

        let media = MediaPipeline()
        let demand = PreviewRenditionDemand()
        let plan = PreviewRequestPlan(capture: photo, demand: demand)
        let browsing = PreviewRequestPlan.browsingFit(for: plan.fit)
        try #require(browsing != plan.fit)

        let loader = PreviewLoader()
        loader.configure(capture: photo, in: tab, demand: demand, request: browsing, quick: nil,
                         using: media, priority: .preview, isReference: false)

        let deadline = ContinuousClock.now + .seconds(2)
        while loader.rendered?.request != browsing && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(loader.rendered?.request == browsing)
        #expect(media.peekCachedImage(for: plan.fit) == nil)
    }

    @Test func thumbnailLookaheadSkipsRequestWhenAnotherThumbnailSizeIsCached() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "FrameReview-LookaheadCache-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for index in 0..<2 {
            let context = try #require(CGContext(data: nil, width: 800, height: 600, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            context.setFillColor(CGColor(red: index == 0 ? 1 : 0, green: 0.4, blue: 0.6, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 800, height: 600))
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
        let firstQuick = PreviewRequestPlan(capture: first, demand: .init()).quick
        let lastQuick = PreviewRequestPlan(capture: last, demand: .init()).quick
        let largerThumb = reviewRequest(last, representation: .thumbnail, pixels: 512, pairedJPEG: true)
        _ = try await media.image(for: largerThumb, priority: .visible)
        try #require(media.peekCachedImage(for: lastQuick) == nil)
        try #require(media.peekCachedThumbnail(for: lastQuick) != nil)

        let lookahead = PreviewLookahead(.thumbnail)
        let work = PreviewLookaheadWork(
            scope: .init(tabID: tab.id, leaseID: ObjectIdentifier(tab.lease), layout: tab.layoutGeneration,
                         mode: .preview, prefersPairedJPEG: true, pixels: 384),
            position: 0, current: firstQuick, forward: [lastQuick], backward: [])
        lookahead.update(work, using: media, lease: tab.lease)
        try await Task.sleep(for: .milliseconds(80))
        #expect(media.peekCachedImage(for: lastQuick) == nil)
    }
}
