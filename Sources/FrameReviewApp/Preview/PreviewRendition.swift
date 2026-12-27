import CoreGraphics

enum PreviewRendition {
    static func detailPixels(for size: CGSize, displayScale: CGFloat) -> Int {
        bucket(max(size.width, size.height) * displayScale, minimum: 256, maximum: PreviewRequestPlan.originalDetailPixels)
    }

    static func fitPixels(for size: CGSize, displayScale: CGFloat) -> Int {
        bucket(max(size.width, size.height) * displayScale, minimum: 768, maximum: 4800)
    }

    private static func bucket(_ pixels: CGFloat, minimum: Int, maximum: Int) -> Int {
        guard pixels.isFinite else { return pixels == .infinity ? maximum : minimum }
        // Bound before converting to Int, including the extended zoom range and malformed dimensions.
        let bounded = Int(ceil(min(CGFloat(maximum), max(CGFloat(minimum), pixels))))
        return min(maximum, ((bounded + 255) / 256) * 256)
    }
}
