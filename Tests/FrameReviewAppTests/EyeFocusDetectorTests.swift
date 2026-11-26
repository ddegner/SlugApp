import CoreGraphics
import Testing
@testable import FrameReviewApp

struct EyeFocusDetectorTests {
    @Test func plainImageDoesNotSupplyAnEyeAnchor() async throws {
        let canvas = try #require(CGContext(
            data: nil, width: 2_048, height: 768, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0
        ))
        canvas.setFillColor(gray: 0.4, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: 2_048, height: 768))
        let image = try #require(canvas.makeImage())

        #expect(try await EyeFocusDetector.locate(in: image) == nil)
    }
}
