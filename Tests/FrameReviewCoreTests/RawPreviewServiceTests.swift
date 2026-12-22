import CoreImage
import Foundation
import ImageIO
import os
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewCore

@Suite(.serialized) struct RawPreviewServiceTests {
    @Test
    func fallbackFactsDeadlineExpiresWhileTheSingleWorkerIsBusy() async {
        let blocked = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        let neverRun = OSAllocatedUnfairLock(initialState: true)
        let first = Task {
            defer { blocked.continuation.finish() }
            return await RawPreviewService.runFactsRequest { _, _ in
                blocked.continuation.yield(())
                blocked.continuation.finish()
                guard release.wait(timeout: .now() + .seconds(3)) == .success else { return nil }
                return RawPreviewService.Result(model: "first")
            }
        }
        var starts = blocked.stream.makeAsyncIterator()
        let started: Void? = await starts.next()
        #expect(started != nil)
        let expired = await RawPreviewService.runFactsRequest(deadline: .now() + .milliseconds(40)) { _, _ in
            neverRun.withLock { $0 = false }
            return RawPreviewService.Result(model: "expired")
        }
        #expect(expired == nil)
        release.signal()
        #expect(await first.value?.model == "first")

        let healthy = await RawPreviewService.runFactsRequest { _, _ in RawPreviewService.Result(model: "healthy") }
        #expect(healthy?.model == "healthy")
        #expect(neverRun.withLock { $0 })
    }

    @Test
    func fallbackFactsCancellationFinishesTheCallerBeforeTheWorker() async {
        let blocked = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        let finished = OSAllocatedUnfairLock(initialState: false)
        let first = Task {
            defer { blocked.continuation.finish() }
            return await RawPreviewService.runFactsRequest { _, interested in
                blocked.continuation.yield(())
                blocked.continuation.finish()
                defer { finished.withLock { $0 = true } }
                guard release.wait(timeout: .now() + .seconds(3)) == .success, interested() else { return nil }
                return RawPreviewService.Result(model: "late")
            }
        }
        var starts = blocked.stream.makeAsyncIterator()
        let started: Void? = await starts.next()
        #expect(started != nil)
        first.cancel()
        #expect(await first.value == nil)
        #expect(!finished.withLock { $0 })
        release.signal()

        let healthy = await RawPreviewService.runFactsRequest { _, _ in RawPreviewService.Result(model: "healthy") }
        #expect(healthy?.model == "healthy")
        #expect(finished.withLock { $0 })
    }

    @Test
    func fallbackJPEGUsesOneOrientationAndHonorsThePixelLimit() throws {
        let context = CIContext(options: [.useSoftwareRenderer: true])
        let tagged = try makeImage(type: .jpeg, orientation: 6)
        let embedded = try #require(RawPreviewService.decodeJPEG(
            tagged, fallbackOrientation: 8, maximumPixelSize: 32, context: context
        ))
        #expect(embedded.width == 16)
        #expect(embedded.height == 32)

        let untagged = try makeImage(type: .jpeg)
        let actual = try #require(RawPreviewService.decodeJPEG(
            untagged, fallbackOrientation: 6, maximumPixelSize: 32, context: context
        ))
        #expect(actual.width == 16)
        #expect(actual.height == 32)
    }

    @Test
    func fallbackRejectsOtherImageContainersAndInvalidJPEGBytes() throws {
        let png = try makeImage(type: .png)
        let context = CIContext(options: [.useSoftwareRenderer: true])
        #expect(RawPreviewService.decodeJPEG(png, fallbackOrientation: 1, maximumPixelSize: 32, context: context) == nil)
        #expect(RawPreviewService.decodeJPEG(
            Data([0xff, 0xd8, 0xff, 0xd9]), fallbackOrientation: 1, maximumPixelSize: 32, context: context
        ) == nil)
    }

    @Test
    func quattroPreviewFactsRequireTheRecordedCameraIdentity() throws {
        let image = try makeImage(type: .jpeg, orientation: 6, metadata: [
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "SIGMA", kCGImagePropertyTIFFModel: "SIGMA dp0 Quattro"],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifFNumber: 6.3, kCGImagePropertyExifISOSpeedRatings: [100]]
        ])
        let properties = try #require(RawPreviewService.verifiedCameraJPEG(image, model: "dp0 Quattro"))
        let facts = CaptureImageFacts(properties: properties)
        #expect(facts.orientedPixelDimensions?.width == 32)
        #expect(facts.orientedPixelDimensions?.height == 64)
        #expect(facts.positiveISO == 100)
        #expect(facts.aperture?.double == 6.3)
        #expect(RawPreviewService.verifiedCameraJPEG(image, model: "dp2 Quattro") == nil)
        let wrongMake = try makeImage(type: .jpeg, metadata: [
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Other", kCGImagePropertyTIFFModel: "dp0 Quattro"]
        ])
        #expect(RawPreviewService.verifiedCameraJPEG(wrongMake, model: "dp0 Quattro") == nil)
        #expect(RawPreviewService.verifiedCameraJPEG(try makeImage(type: .jpeg), model: "dp0 Quattro") == nil)
    }

    private func makeImage(
        type: UTType, orientation: Int? = nil, metadata: [CFString: Any] = [:]
    ) throws -> Data {
        let context = try #require(CGContext(
            data: nil, width: 64, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        context.fill(CGRect(x: 32, y: 0, width: 32, height: 32))
        let image = try #require(context.makeImage())
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
        var options = metadata
        options[kCGImagePropertyOrientation] = orientation
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        try #require(CGImageDestinationFinalize(destination))
        return data as Data
    }
}
