import AppKit

/// The image and the caption use the same space whether the tile is selected or not.
/// At very small zoom levels keep the compact badges over the image.
struct PhotoTileGeometry {
    let imageArea: CGRect
    let inset: CGFloat
    let compact: Bool

    init(_ bounds: CGRect) {
        let side = min(bounds.width, bounds.height)
        compact = side < 82
        inset = compact ? min(3, side / 4) : min(13, max(4, (side * 0.045).rounded()))
        let area = bounds.insetBy(dx: inset, dy: inset)
        imageArea = compact ? area : area.divided(atDistance: 18, from: .minYEdge).remainder
    }
}

enum PhotoTileFilename {
    static func label(
        _ filename: String, keepExtension: Bool = false, fits: (String) -> Bool
    ) -> (text: String, lineBreakMode: NSLineBreakMode) {
        if fits(filename) { return (filename, .byTruncatingMiddle) }

        let path = filename as NSString
        let stem = path.deletingPathExtension
        let ext = path.pathExtension
        let suffix = keepExtension && !ext.isEmpty ? "." + ext : ""

        if suffix.isEmpty, fits(stem) { return (stem, .byTruncatingMiddle) }

        let numbers = stem.matches(of: /\d+/)
        // Prefer a frame-sized number over a short edit or copy suffix.
        guard let number = numbers.last(where: { $0.output.count >= 3 }) ?? numbers.last else {
            return (stem + suffix, .byTruncatingMiddle)
        }

        let numberAndSuffix = stem[number.range.lowerBound...]
        let digits = String(number.output)
        if suffix.isEmpty {
            if fits(stem[..<number.range.upperBound] + "…") {
                return (stem, .byTruncatingTail)
            }
            for abbreviation in ["…" + numberAndSuffix, String(numberAndSuffix), "…" + digits + "…", digits] {
                if fits(abbreviation) { return (abbreviation, .byTruncatingMiddle) }
            }
            return (digits, .byTruncatingHead)
        }

        // Preserve the unique suffix and extension when adjacent photos share a stem.
        for abbreviation in ["…" + numberAndSuffix + suffix, String(numberAndSuffix) + suffix,
                             "…" + digits + "…" + suffix, digits + suffix] {
            if fits(abbreviation) { return (abbreviation, .byTruncatingMiddle) }
        }
        return (filename, .byTruncatingMiddle)
    }
}

final class PhotoTileOverlay: NSView {
    struct Metadata {
        let filename: String
        var keepExtension = false
        let rating: Int
        let tagged: Bool
        let label: NSColor?
        let focused: Bool
        let selected: Bool
    }

    private struct BadgeStyle {
        let filename: [NSAttributedString.Key: Any]
        let rating: [NSAttributedString.Key: Any]
        let background: NSColor?

        init(text: NSColor, background: NSColor? = nil) {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingMiddle
            filename = [.font: NSFont.systemFont(ofSize: 10), .foregroundColor: text, .paragraphStyle: paragraph]
            rating = [.font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular), .foregroundColor: text]
            self.background = background
        }

        func filenameWidth(_ title: String) -> CGFloat {
            // Each candidate is a single line. Skip paragraph layout while finding one that fits.
            let text = NSAttributedString(string: title, attributes: filename)
            let line = CTLineCreateWithAttributedString(text)
            return ceil(CTLineGetTypographicBounds(line, nil, nil, nil))
        }
    }

    private static let compactBadge = BadgeStyle(text: .white, background: .black.withAlphaComponent(0.68))
    private static let lightBadge = BadgeStyle(text: .labelColor)
    private static let lightSecondaryBadge = BadgeStyle(text: ReviewTheme.gray(0x46))
    private static let activeBadge = BadgeStyle(text: ReviewTheme.activeText)
    private static let inactiveBadge = BadgeStyle(text: ReviewTheme.inactiveText)
    private static let badgeHeight: CGFloat = 15
    private static let tagSymbol = NSImage(systemSymbolName: "tag.fill", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 10, weight: .regular, scale: .small))?
        .withSymbolConfiguration(.init(paletteColors: [.labelColor]))
    private static let compactTag = tagSymbol?.withSymbolConfiguration(.init(paletteColors: [.white]))
    private static let unavailableImage = NSImage(systemSymbolName: "exclamationmark.circle", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 18, weight: .regular))?
        .withSymbolConfiguration(.init(hierarchicalColor: .secondaryLabelColor))

    private(set) var filenameHitFrame: NSRect?
    private var fullTitleWidth: CGFloat?
    private var fittedTitle: (width: CGFloat, text: NSString, textWidth: CGFloat, mode: NSLineBreakMode)?
    var metadata: Metadata? {
        didSet {
            if oldValue?.filename != metadata?.filename || oldValue?.keepExtension != metadata?.keepExtension {
                fullTitleWidth = nil
                fittedTitle = nil
                filenameHitFrame = nil
            }
            needsDisplay = true
        }
    }
    var usesDarkTheme = false {
        didSet { if oldValue != usesDarkTheme { needsDisplay = true } }
    }

    var thumbnailUnavailable = false {
        didSet { if oldValue != thumbnailUnavailable { needsDisplay = true } }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        filenameHitFrame = nil
        guard let metadata, bounds.width > 12, bounds.height > 19 else { return }
        let geometry = PhotoTileGeometry(bounds)
        if thumbnailUnavailable, let image = Self.unavailableImage {
            let frame = NSRect(x: geometry.imageArea.midX - image.size.width / 2, y: geometry.imageArea.midY - image.size.height / 2,
                               width: image.size.width, height: image.size.height)
            image.draw(in: frame)
        }
        let narrow = bounds.width < 72
        let inset = geometry.inset
        let available = bounds.width - 2 * inset
        guard available > 0 else { return }
        let right = bounds.maxX - inset
        let bottom = bounds.minY + max(3, inset - 3)
        let style: BadgeStyle = switch (geometry.compact, usesDarkTheme, metadata.selected || metadata.focused) {
        case (true, _, _): Self.compactBadge
        case (_, false, true): Self.lightBadge
        case (_, false, false): Self.lightSecondaryBadge
        case (_, true, true): Self.activeBadge
        case (_, true, false): Self.inactiveBadge
        }
        let marksWidth = drawMarks(metadata, right: right, bottom: bottom, available: available,
                                   narrow: narrow, style: style)
        let nameWidth = available - (marksWidth > 0 ? marksWidth + 4 : 0)

        if nameWidth >= (geometry.compact ? 35 : 20) {
            drawFilename(metadata.filename, keepExtension: metadata.keepExtension,
                         at: CGPoint(x: bounds.minX + inset, y: bottom), width: nameWidth, style: style)
        } else if available >= 29, bounds.height >= 39 {
            let top = bounds.maxY - inset - Self.badgeHeight
            drawFilename(metadata.filename, keepExtension: metadata.keepExtension,
                         at: CGPoint(x: bounds.minX + inset, y: top), width: available, style: style)
        }
    }

    static func ratingText(for rating: Int, tileWidth: CGFloat) -> String {
        let compact = tileWidth < 148
        return switch rating {
        case ..<0: compact ? "×" : "Rejected"
        case 0: ""
        case let number: compact ? "\(number)★" : String(repeating: "★", count: min(5, number))
        }
    }

    private func drawFilename(_ filename: String, keepExtension: Bool, at origin: CGPoint, width: CGFloat, style: BadgeStyle) {
        let padding: CGFloat = style.background == nil ? 1 : 4
        let contentWidth = width - 2 * padding
        if fittedTitle?.width != contentWidth {
            let fullWidth = fullTitleWidth ?? style.filenameWidth(filename)
            fullTitleWidth = fullWidth
            let label = PhotoTileFilename.label(filename, keepExtension: keepExtension) { candidate in
                if candidate == filename { return fullWidth <= contentWidth }
                return style.filenameWidth(candidate) <= contentWidth
            }
            let textWidth = label.text == filename ? fullWidth : style.filenameWidth(label.text)
            fittedTitle = (contentWidth, label.text as NSString, textWidth, label.lineBreakMode)
        }
        guard let label = fittedTitle else { return }
        filenameHitFrame = NSRect(x: origin.x, y: origin.y, width: min(width, label.textWidth + 12), height: Self.badgeHeight)
        let rect = NSRect(origin: origin,
                          size: CGSize(width: min(label.textWidth + 2 * padding, width), height: Self.badgeHeight))
        if let background = style.background { drawBackground(rect, color: background) }
        let textRect = rect.insetBy(dx: padding, dy: 1)
        var attributes = style.filename
        if label.mode != .byTruncatingMiddle {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = label.mode
            attributes[.paragraphStyle] = paragraph
        }
        label.text.draw(in: textRect, withAttributes: attributes)
    }

    private func drawMarks(_ metadata: Metadata, right: CGFloat, bottom: CGFloat, available: CGFloat,
                           narrow: Bool, style: BadgeStyle) -> CGFloat {
        guard metadata.tagged || metadata.label != nil || metadata.rating != 0 else { return 0 }
        let rating = Self.ratingText(for: metadata.rating, tileWidth: bounds.width)
        let tagSide: CGFloat = narrow ? 8 : 10
        let swatchSide: CGFloat = narrow ? 7 : 8
        let tight = available < 38
        let padding: CGFloat = tight || style.background == nil ? 1 : (narrow ? 2 : 4)
        let spacing: CGFloat = tight ? 0 : (available < 96 ? 1 : 4)
        let symbolWidths = [metadata.tagged ? tagSide : 0, metadata.label == nil ? 0 : swatchSide].filter { $0 > 0 }
        let ratingWidth = ceil((rating as NSString).size(withAttributes: style.rating).width)
        let widths = rating.isEmpty ? symbolWidths : symbolWidths + [ratingWidth]
        guard !widths.isEmpty else { return 0 }
        let naturalWidth = 2 * padding + widths.reduce(0, +) + CGFloat(widths.count - 1) * spacing
        guard naturalWidth > 0 else { return 0 }
        let rect = NSRect(x: right - min(available, naturalWidth), y: bottom,
                          width: min(available, naturalWidth), height: Self.badgeHeight)
        if let background = style.background { drawBackground(rect, color: background) }
        var x = rect.minX + padding
        if metadata.tagged {
            let tag = style.background == nil ? Self.tagSymbol : Self.compactTag
            tag?.draw(in: NSRect(x: x, y: rect.midY - tagSide / 2, width: tagSide, height: tagSide))
            x += tagSide + spacing
        }
        if let label = metadata.label {
            let swatch = NSBezierPath(
                roundedRect: NSRect(x: x, y: rect.midY - swatchSide / 2, width: swatchSide, height: swatchSide),
                xRadius: 1.5, yRadius: 1.5
            )
            label.setFill()
            swatch.fill()
            NSColor.white.withAlphaComponent(0.72).setStroke()
            swatch.lineWidth = 0.5
            swatch.stroke()
            x += swatchSide + spacing
        }
        if !rating.isEmpty {
            (rating as NSString).draw(at: CGPoint(x: x, y: rect.minY + 1), withAttributes: style.rating)
        }
        return rect.width
    }

    private func drawBackground(_ rect: NSRect, color: NSColor) {
        color.setFill()
        NSBezierPath(roundedRect: rect, xRadius: 3, yRadius: 3).fill()
    }
}
