import CoreGraphics
import Foundation
import FrameReviewCore
import ImageIO
import Synchronization
import UniformTypeIdentifiers
import Testing
@testable import FrameReviewApp

struct EyeFocusDetectorTests {
    @Test func plainImageDoesNotSupplyAnEyeAnchor() async throws {
        let image = try plainImage()
        #expect(try await EyeFocusDetector.locate(in: image) == nil)
    }

    @Test func cancelledRequestStopsBeforeFaceDetection() async throws {
        let image = try plainImage()
        let request = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await EyeFocusDetector.locate(in: image)
        }
        await #expect(throws: CancellationError.self) { try await request.value }
    }

    private func plainImage() throws -> CGImage {
        let canvas = try #require(CGContext(
            data: nil, width: 2_048, height: 768, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0
        ))
        canvas.setFillColor(gray: 0.4, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: 2_048, height: 768))
        return try #require(canvas.makeImage())
    }
}

extension EyeFocusDetectorTests {
    @MainActor
    private func withPreview(_ test: (PhotoCapture, FolderLease, PreviewLoadedFrame, MediaPipeline) async throws -> Void) async throws {
        let root = testTemporaryDirectory.appending(path: "EyeFocus-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "Test.jpg")
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try plainImage(), nil)
        try #require(CGImageDestinationFinalize(destination))
        let photo = try #require(try PhotoLibrary.currentCapture(containing: url))
        let lease = FolderLease(root)
        let media = MediaPipeline()
        let request = reviewRequest(photo, representation: .fit, pixels: 2048, pairedJPEG: true)
        let image = try await media.image(for: request, priority: .preview)
        let frame = PreviewLoadedFrame(captureID: photo.id, request: request, image: image, leaseID: ObjectIdentifier(lease))
        try await test(photo, lease, frame, media)
    }

    @MainActor
    @Test(arguments: [true, false])
    func preparedResultIncludesNoEyeAndRunsOnlyOnce(hasEye: Bool) async throws {
        try await withPreview { photo, lease, frame, media in
            let input = EyeFocusInput(capture: photo, lease: lease, rendered: frame)
            let calls = Mutex(0)
            let answer = hasEye ? CGPoint(x: 0.3, y: 0.2) : nil
            let worker = EyeFocusPreparation { pixels in
                #expect(pixels === frame.image.image)
                calls.withLock { $0 += 1 }
                return answer
            }
            worker.prepare(input, using: media)
            let task = try #require(worker.prepared?.task)
            #expect(try await task.value == answer)
            worker.prepare(input, using: media)
            #expect(try await worker.locate(input, using: media) == answer)
            #expect(calls.withLock { $0 } == 1)
        }
    }

    @MainActor
    @Test func shortcutJoinsWorkAndCancellationStopsIt() async throws {
        try await withPreview { photo, lease, frame, media in
            let input = EyeFocusInput(capture: photo, lease: lease, rendered: frame)
            let calls = Mutex(0)
            let worker = EyeFocusPreparation { _ in
                calls.withLock { $0 += 1 }
                try await Task.sleep(for: .seconds(5))
                return nil
            }
            worker.prepare(input, using: media)
            let pending = try #require(worker.prepared?.task)
            let command = Task.immediate { try await worker.locate(input, using: media) }
            #expect(worker.prepared == nil)
            let deadline = ContinuousClock.now + .seconds(2)
            while calls.withLock({ $0 }) == 0 && ContinuousClock.now < deadline { await Task.yield() }
            command.cancel()
            await #expect(throws: CancellationError.self) { try await command.value }
            #expect(pending.isCancelled)
            #expect(calls.withLock { $0 } == 1)
        }
    }

    @MainActor
    @Test func differentLeaseRevisionAndCompanionCannotReuseAnEye() async throws {
        try await withPreview { photo, lease, frame, media in
            let input = EyeFocusInput(capture: photo, lease: lease, rendered: frame)
            let other = EyeFocusInput(capture: photo, lease: FolderLease(lease.url), rendered: frame)
            #expect(other.image == nil)
            #expect(other.key != input.key)

            let worker = EyeFocusPreparation { image in CGPoint(x: CGFloat(image.width), y: 0) }
            worker.prepare(input, using: media)
            let original = try #require(worker.prepared?.task)
            worker.prepare(other, using: media)
            #expect(original.isCancelled)
            #expect(try await worker.locate(other, using: media)?.x == 1536)
            #expect(media.peekCachedImage(for: other.key.request) == nil)

            let jpeg = photo.primary.url
            try Data(contentsOf: jpeg).write(to: jpeg, options: .atomic)
            let replacement = try #require(try PhotoLibrary.currentCapture(containing: jpeg))
            let revised = EyeFocusInput(capture: replacement, lease: lease, rendered: frame)
            #expect(revised.key.request.revision != input.key.request.revision)
            #expect(revised.image == nil)

            let raw = jpeg.deletingPathExtension().appendingPathExtension("ARW")
            try Data([0]).write(to: raw)
            let pair = try #require(try PhotoLibrary.currentCapture(containing: jpeg))
            try #require(pair.isPair)
            let pairedJPEG = PreviewLoadedFrame(captureID: pair.id,
                request: reviewRequest(pair, representation: .fit, pixels: 2048, pairedJPEG: true),
                image: frame.image, leaseID: ObjectIdentifier(lease))
            let paired = EyeFocusInput(capture: pair, lease: lease, rendered: pairedJPEG)
            #expect(paired.image == nil)
            #expect(paired.key.request.url == raw)
            #expect(paired.key.request.maximumPixelSize == 1536)
        }
    }

    @MainActor
    @Test(arguments: [true, false])
    func zoomRejectsTheOldFileRevisionBeforeTheFolderRefreshes(prepared: Bool) async throws {
        try await withPreview { photo, lease, frame, media in
            let input = EyeFocusInput(capture: photo, lease: lease, rendered: frame)
            let point = CGPoint(x: 0.2, y: 0.8)
            let worker = EyeFocusPreparation { _ in point }
            if prepared {
                worker.prepare(input, using: media)
                let work = try #require(worker.prepared?.task)
                #expect(try await work.value == point)
            }

            let url = photo.primary.url
            try Data(contentsOf: url).write(to: url, options: .atomic)
            try #require(!photo.primary.isCurrent())
            await #expect(throws: ReviewMediaError.imageUnavailable) {
                try await worker.locate(input, using: media)
            }

            let replacement = try #require(try PhotoLibrary.currentCapture(containing: url))
            let refreshed = EyeFocusInput(capture: replacement, lease: lease, rendered: frame)
            #expect(try await worker.locate(refreshed, using: media) == point)
        }
    }

    @MainActor
    @Test func croppedDetailFrameFallsBackToPrimaryFitPreview() async throws {
        try await withPreview { photo, lease, frame, _ in
            let detailRequest = reviewRequest(photo, representation: .detail, pixels: 8192, pairedJPEG: false)
            let croppedImage = ReviewImage(
                image: frame.image.image, source: frame.image.source, isNativeResolution: true,
                cameraFrame: CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8)
            )
            let croppedDetail = PreviewLoadedFrame(
                captureID: photo.id, request: detailRequest, image: croppedImage, leaseID: ObjectIdentifier(lease)
            )
            let input = EyeFocusInput(capture: photo, lease: lease, rendered: croppedDetail)
            #expect(input.image == nil)
            #expect(input.key.request.representation == .fit)
            #expect(input.key.request.maximumPixelSize == 1536)
        }
    }

    @MainActor
    @Test func sessionFitAndInteractionsClearPendingEyeZoom() async throws {
        try await withPreview { photo, lease, _, _ in
            let session = PreviewSession()
            let request = EyeZoomRequest(
                capture: photo, leaseID: ObjectIdentifier(lease), navigation: 1,
                magnification: .fit, anchor: .center
            )
            session.eyeZoomRequest = request
            session.eyeZoomStatus = "No eye found"
            session.fit()
            #expect(session.eyeZoomRequest == nil)
            #expect(session.eyeZoomStatus == nil)

            session.eyeZoomRequest = request
            let geometry = PreviewGeometry(viewport: CGSize(width: 400, height: 300),
                                           pixels: CGSize(width: 800, height: 600),
                                           backingScale: 2, magnification: .fit)
            session.candidate.beginPinch(zoom: .fit, geometry: geometry, location: CGPoint(x: 200, y: 150))
            #expect(session.candidate.isInteracting)
            session.cancelInteractions()
            #expect(!session.candidate.isInteracting)
            #expect(session.eyeZoomRequest == nil)
        }
    }

    @MainActor
    @Test func failedPreparationLeavesTheForegroundCommandAvailable() async throws {
        try await withPreview { photo, lease, _, media in
            let input = EyeFocusInput(capture: photo, lease: lease, rendered: nil)
            let worker = EyeFocusPreparation { _ in CGPoint(x: 0.4, y: 0.2) }
            await media.handleMemoryPressure(.critical)
            worker.prepare(input, using: media)
            let pending = try #require(worker.prepared?.task)
            await #expect(throws: CancellationError.self) { try await pending.value }
            #expect(try await worker.locate(input, using: media) == CGPoint(x: 0.4, y: 0.2))
        }
    }
}
