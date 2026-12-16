import AppKit

struct ContactSheetZoomSizing {
    let width: CGFloat
    private var minimumGap: CGFloat { min(12, width / 10) }
    private static let keyboardZoomFactor = 1.2

    static func keyboardSize(from size: Double, by steps: Int) -> Double {
        clampedPreference(size * pow(keyboardZoomFactor, Double(steps)))
    }

    private static func clampedPreference(_ size: Double) -> Double {
        let range = ReviewPreferences.thumbnailSizeRange
        return min(range.upperBound, max(range.lowerBound, size))
    }

    func side(forPreference size: Double) -> CGFloat {
        // Keep one complete tile visible in a pane narrower than the chosen size.
        min(CGFloat(Self.clampedPreference(size)), width - 2 * minimumGap)
    }

    func grid(forPreference size: Double) -> OriginalAspectGeometry.ContactSheet {
        let side = side(forPreference: size)
        let columns = max(1, Int((width - minimumGap) / (side + minimumGap)))
        let gap = (width - CGFloat(columns) * side) / CGFloat(columns + 1)
        return .init(viewportWidth: width, columns: columns, side: side, horizontalGap: gap)
    }
}

/// Draws the visible grid with a single path and the photo being tracked.
final class ContactSheetZoomOverlay: NSView {
    private let placeholders = CAShapeLayer()
    private let currentPhoto = CALayer()
    private var image: CGImage?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.addSublayer(placeholders)
        layer?.addSublayer(currentPhoto)
        currentPhoto.contentsGravity = .resizeAspect
        currentPhoto.cornerRadius = 4
        currentPhoto.masksToBounds = true
        currentPhoto.borderWidth = 2
        currentPhoto.actions = ["contents": NSNull()]
        isHidden = true
        updateColors()
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    func present(
        in clipFrame: CGRect, viewport: CGRect, items: [(indexPath: IndexPath, frame: CGRect)],
        anchor: IndexPath?, image: CGImage?
    ) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        if frame != clipFrame {
            frame = clipFrame
            placeholders.frame = bounds
        }
        let path = CGMutablePath()
        var photoFrame: CGRect?
        for item in items {
            // The collection is flipped. This view and its layers place the origin at the bottom.
            let rect = CGRect(x: item.frame.minX - viewport.minX, y: viewport.maxY - item.frame.maxY,
                              width: item.frame.width, height: item.frame.height)
            let imageArea = PhotoTileGeometry(rect).imageArea
            if item.indexPath == anchor {
                photoFrame = imageArea
            } else {
                path.addRoundedRect(in: imageArea, cornerWidth: 4, cornerHeight: 4)
            }
        }

        placeholders.path = path
        currentPhoto.frame = photoFrame ?? .zero
        currentPhoto.isHidden = photoFrame == nil
        setPhoto(image)
        isHidden = false
    }

    func dismiss() {
        isHidden = true
        setPhoto(nil)
    }

    func setPhoto(_ image: CGImage?) {
        guard self.image !== image else { return }
        self.image = image
        currentPhoto.contents = image
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let background = ReviewTheme.isDark(effectiveAppearance) ? ReviewTheme.canvas : NSColor.windowBackgroundColor
            layer?.backgroundColor = background.cgColor
            placeholders.fillColor = NSColor.labelColor.withAlphaComponent(0.075).cgColor
            currentPhoto.backgroundColor = placeholders.fillColor
            currentPhoto.borderColor = NSColor.controlAccentColor.cgColor
        }
    }
}
