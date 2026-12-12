import CoreGraphics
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
