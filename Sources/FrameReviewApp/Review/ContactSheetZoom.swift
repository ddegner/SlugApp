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
    private let currentPhoto = NSView()
    private let caption = PhotoTileOverlay()
    private let mount = ContactSheetMounts(isZoomHighlight: true)
    private var highlightDismissal: Task<Void, Never>?
    private var image: CGImage?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.addSublayer(placeholders)
        currentPhoto.wantsLayer = true
        currentPhoto.layer?.contentsGravity = .resizeAspect
        for view in [currentPhoto, caption] {
            view.setAccessibilityElement(false)
            addSubview(view)
        }
        caption.layerContentsRedrawPolicy = .duringViewResize
        isHidden = true
        updateColors()
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    func begin(with metadata: PhotoTileOverlay.Metadata?) {
        clearZoomHighlight()
        caption.metadata = metadata
    }

    // Keep one mount under the restored tiles so it scrolls with the photo.
    func flashZoomHighlight(at index: Int, grid: OriginalAspectGeometry.ContactSheet, in mounts: ContactSheetMounts) {
        clearZoomHighlight()
        mount.showZoomTarget(index, grid: grid, in: mounts, tile: grid.frame(at: index))
        highlightDismissal = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(420)) }
            catch { return }
            self?.clearZoomHighlight()
        }
    }

    func clearZoomHighlight() {
        guard let highlightDismissal else { return }
        highlightDismissal.cancel()
        self.highlightDismissal = nil
        mount.removeFromSuperview()
    }

    func present(
        in clipFrame: CGRect, viewport: CGRect, grid: OriginalAspectGeometry.ContactSheet,
        items: [(indexPath: IndexPath, frame: CGRect)],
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
        var anchorFrame: CGRect?
        for item in items {
            // The collection is flipped. This view and its layers place the origin at the bottom.
            let rect = CGRect(x: item.frame.minX - viewport.minX, y: viewport.maxY - item.frame.maxY,
                              width: item.frame.width, height: item.frame.height)
            if item.indexPath == anchor {
                anchorFrame = rect
            } else {
                path.addRoundedRect(in: PhotoTileGeometry(rect).imageArea, cornerWidth: 4, cornerHeight: 4)
            }
        }

        placeholders.path = path
        if let anchor, let anchorFrame {
            mount.showZoomTarget(anchor.item, grid: grid, in: self, tile: anchorFrame)
            currentPhoto.frame = PhotoTileGeometry(anchorFrame).imageArea
            caption.frame = anchorFrame
        } else {
            mount.removeFromSuperview()
        }
        currentPhoto.isHidden = anchorFrame == nil
        caption.isHidden = anchorFrame == nil
        setPhoto(image)
        isHidden = false
    }

    func dismiss() {
        isHidden = true
        mount.removeFromSuperview()
        caption.metadata = nil
        setPhoto(nil)
    }

    func setPhoto(_ image: CGImage?) {
        guard self.image !== image else { return }
        self.image = image
        currentPhoto.layer?.contents = image
        currentPhoto.layer?.backgroundColor = image == nil ? placeholders.fillColor : nil
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let background = ReviewTheme.isDark(effectiveAppearance) ? ReviewTheme.canvas : NSColor.windowBackgroundColor
            layer?.backgroundColor = background.cgColor
            placeholders.fillColor = NSColor.labelColor.withAlphaComponent(0.075).cgColor
            currentPhoto.layer?.backgroundColor = image == nil ? placeholders.fillColor : nil
            caption.usesDarkTheme = ReviewTheme.isDark(effectiveAppearance)
        }
    }
}
