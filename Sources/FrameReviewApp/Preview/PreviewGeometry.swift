import CoreGraphics

enum PreviewMagnification: Equatable {
    case belowFit(CGFloat)
    case fit
    case towardPixels(CGFloat)
    case pixels
    case beyondPixels(CGFloat)

    init(progress: Double) {
        if progress >= 1 { self = .pixels }
        else if progress > 0 { self = .towardPixels(CGFloat(progress)) }
        else { self = .fit }
    }

    var progress: Double {
        switch self {
        case .belowFit, .fit: 0
        case .towardPixels(let progress): Double(progress)
        case .pixels, .beyondPixels: 1
        }
    }

    var inspectsPixels: Bool {
        switch self {
        case .belowFit, .fit: false
        case .towardPixels, .pixels, .beyondPixels: true
        }
    }

    func stepped(by amount: Int) -> Self {
        guard amount != 0 else { return self }
        let increment = CGFloat(amount)
        switch self {
        case .belowFit(let scale):
            let next = scale * pow(2, increment)
            return next >= 1 ? .fit : .belowFit(max(next, 0.000_001))
        case .beyondPixels(let scale):
            let next = scale * pow(2, increment)
            return next <= 1 ? .pixels : .beyondPixels(min(next, 16_384))
        case .fit where amount < 0:
            return .belowFit(pow(2, increment))
        case .pixels where amount > 0:
            return .beyondPixels(pow(2, increment))
        default:
            return Self(progress: progress + Double(amount) * 0.25)
        }
    }

    func pinched(by amount: CGFloat, fitLongSide: CGFloat, actualLongSide: CGFloat) -> Self {
        guard amount.isFinite, amount != 0,
              fitLongSide.isFinite, fitLongSide > 0,
              actualLongSide.isFinite, actualLongSide > 0 else { return self }
        let distance = actualLongSide - fitLongSide
        // The slider's progress stops at Fit and 100%; a pinch starts at the displayed scale.
        let width = switch self {
        case .belowFit(let scale): fitLongSide * scale
        case .fit: fitLongSide
        case .towardPixels(let progress): fitLongSide + progress * distance
        case .pixels: actualLongSide
        case .beyondPixels(let scale): actualLongSide * scale
        }
        let next = min(max(width * max(0, 1 + amount), fitLongSide * 0.000_001), actualLongSide * 16_384)
        if next < min(fitLongSide, actualLongSide) { return .belowFit(next / fitLongSide) }
        if next > max(fitLongSide, actualLongSide) { return .beyondPixels(next / actualLongSide) }
        guard distance != 0 else { return .fit }
        return Self(progress: (next - fitLongSide) / distance)
    }
}

/// Image and document coordinates both start in the upper-left corner.
struct PreviewGeometry: Equatable {
    let viewport: CGSize
    let documentSize: CGSize
    let imageRect: CGRect
    private let pixelScale: CGFloat?
    private let anchorRect: CGRect

    init(viewport: CGSize, pixels: CGSize, backingScale: CGFloat, magnification: PreviewMagnification,
         cameraFrame: CGRect? = nil) {
        self.viewport = viewport

        let backing = backingScale > 0 ? backingScale : 1
        let fit = pixels.width > 0 && pixels.height > 0
            ? min(viewport.width / pixels.width, viewport.height / pixels.height) : 0
        let actual = 1 / backing
        pixelScale = magnification == .pixels ? backing : nil
        let scale = switch magnification {
        case .belowFit(let multiplier): fit * multiplier
        case .fit: fit
        case .towardPixels(let progress): fit + (actual - fit) * min(max(progress, 0), 1)
        case .pixels: actual
        case .beyondPixels(let multiplier): actual * multiplier
        }

        let imageSize = CGSize(width: pixels.width * scale, height: pixels.height * scale)
        documentSize = CGSize(
            width: max(viewport.width, imageSize.width),
            height: max(viewport.height, imageSize.height)
        )
        var imageOrigin = CGPoint(
            x: (documentSize.width - imageSize.width) / 2,
            y: (documentSize.height - imageSize.height) / 2
        )
        if let pixelScale {
            // A half-pixel translation would resample an otherwise pixel-sized image.
            imageOrigin.x = (imageOrigin.x * pixelScale).rounded(.down) / pixelScale
            imageOrigin.y = (imageOrigin.y * pixelScale).rounded(.down) / pixelScale
        }
        imageRect = CGRect(origin: imageOrigin, size: imageSize)
        // Anchor coordinates stay relative to the camera frame even when
        // full RAW pixels become available above or beside the crop.
        anchorRect = cameraFrame?.applying(CGAffineTransform(scaleX: imageSize.width, y: imageSize.height))
            .offsetBy(dx: imageOrigin.x, dy: imageOrigin.y) ?? imageRect
    }

    func imagePoint(at documentPoint: CGPoint) -> CGPoint {
        guard !anchorRect.isEmpty else { return CGPoint(x: 0.5, y: 0.5) }
        let x = min(max(documentPoint.x, imageRect.minX), imageRect.maxX)
        let y = min(max(documentPoint.y, imageRect.minY), imageRect.maxY)
        return CGPoint(x: (x - anchorRect.minX) / anchorRect.width, y: (y - anchorRect.minY) / anchorRect.height)
    }

    func scrollOrigin(for imagePoint: CGPoint, at viewportPoint: CGPoint) -> CGPoint {
        constrainedOrigin(CGPoint(
            x: anchorRect.minX + imagePoint.x * anchorRect.width - viewportPoint.x,
            y: anchorRect.minY + imagePoint.y * anchorRect.height - viewportPoint.y
        ))
    }

    func constrainedOrigin(_ origin: CGPoint) -> CGPoint {
        func constrain(_ value: CGFloat, maximum: CGFloat) -> CGFloat {
            let bounded = min(max(value, 0), maximum)
            guard let pixelScale else { return bounded }
            let pixel = (bounded * pixelScale).rounded()
            let lastPixel = (maximum * pixelScale).rounded(.down)
            return min(pixel, lastPixel) / pixelScale
        }

        return CGPoint(
            x: constrain(origin.x, maximum: documentSize.width - viewport.width),
            y: constrain(origin.y, maximum: documentSize.height - viewport.height)
        )
    }
}
