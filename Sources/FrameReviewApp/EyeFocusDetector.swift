import CoreGraphics
import Vision

enum EyeFocusDetector {
    private static let maximumSampleSide = 1_792

    /// Returns the eye location in the viewer's upper-left normalized coordinate space.
    static func locate(in image: CGImage) async throws -> CGPoint? {
        let worker = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            guard let sample = detectionImage(image) else { throw DetectionError.sampleUnavailable }
            try Task.checkCancellation()

            let faces = try await DetectFaceLandmarksRequest().perform(on: sample, orientation: .up)
            try Task.checkCancellation()

            let imageSize = CGSize(width: sample.width, height: sample.height)
            return faces.sorted(by: precedes).lazy.compactMap { eye(in: $0, imageSize: imageSize) }.first
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private static func detectionImage(_ image: CGImage) -> CGImage? {
        let largestSide = max(image.width, image.height)
        guard largestSide > maximumSampleSide else { return image }
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }

        let scale = Double(maximumSampleSide) / Double(largestSide)
        let width = max(1, Int((Double(image.width) * scale).rounded()))
        let height = max(1, Int((Double(image.height) * scale).rounded()))
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: 0, space: colorSpace, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }

        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    private static func precedes(_ lhs: FaceObservation, _ rhs: FaceObservation) -> Bool {
        let left = lhs.boundingBox.cgRect
        let right = rhs.boundingBox.cgRect
        let leftArea = left.width * left.height
        let rightArea = right.width * right.height
        if leftArea != rightArea { return leftArea > rightArea }
        if left.minX != right.minX { return left.minX < right.minX }
        return left.maxY > right.maxY
    }

    private static func eye(in face: FaceObservation, imageSize: CGSize) -> CGPoint? {
        guard let landmarks = face.landmarks else { return nil }

        let first = center(of: landmarks.leftPupil, imageSize: imageSize)
            ?? center(of: landmarks.leftEye, imageSize: imageSize)
        let second = center(of: landmarks.rightPupil, imageSize: imageSize)
            ?? center(of: landmarks.rightEye, imageSize: imageSize)
        return [first, second].compactMap { $0 }.min { $0.x < $1.x }
    }

    private static func center(of region: FaceObservation.Landmarks2D.Region, imageSize: CGSize) -> CGPoint? {
        let points = region.pointsInImageCoordinates(imageSize, origin: .upperLeft)
        guard !points.isEmpty else { return nil }

        let total = points.reduce(into: CGPoint.zero) { total, point in
            total.x += point.x
            total.y += point.y
        }
        let count = CGFloat(points.count)
        let x = total.x / (count * imageSize.width)
        let y = total.y / (count * imageSize.height)
        guard (0...1).contains(x), (0...1).contains(y) else { return nil }
        return CGPoint(x: x, y: y)
    }

    private enum DetectionError: Error {
        case sampleUnavailable
    }
}
