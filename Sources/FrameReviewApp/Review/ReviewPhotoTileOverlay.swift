import AppKit

enum PhotoTileFilename {
    static func label(_ filename: String, fits: (String) -> Bool) -> (text: String, lineBreakMode: NSLineBreakMode) {
        if fits(filename) { return (filename, .byTruncatingMiddle) }

        let stem = (filename as NSString).deletingPathExtension
        if fits(stem) { return (stem, .byTruncatingMiddle) }

        let numbers = stem.matches(of: /\d+/)
        // Prefer a frame-sized number over a short edit or copy suffix.
        guard let number = numbers.last(where: { $0.output.count >= 3 }) ?? numbers.last else {
            return (stem, .byTruncatingMiddle)
        }

        if fits(stem[..<number.range.upperBound] + "…") {
            return (stem, .byTruncatingTail)
        }
        let numberAndSuffix = stem[number.range.lowerBound...]
        let digits = String(number.output)
        for abbreviation in ["…" + numberAndSuffix, String(numberAndSuffix), "…" + digits + "…", digits] {
            if fits(abbreviation) { return (abbreviation, .byTruncatingMiddle) }
        }
        return (digits, .byTruncatingHead)
    }
}

final class PhotoTileOverlay: NSView {
    struct Metadata {
        let filename: String
        let rating: Int
        let tagged: Bool
        let label: NSColor?
        let focused: Bool
        let selected: Bool
    }

    private struct BadgeStyle {
        let filename: [NSAttributedString.Key: Any]
        let rating: [NSAttributedString.Key: Any]
        let background: NSColor

        init(text: NSColor, opacity: CGFloat = 0.58) {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingMiddle
            filename = [.font: NSFont.systemFont(ofSize: 10), .foregroundColor: text, .paragraphStyle: paragraph]
            rating = [.font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular), .foregroundColor: text]
            background = NSColor.black.withAlphaComponent(opacity)
        }
    }

    private static let lightBadge = BadgeStyle(text: .white)
    private static let activeBadge = BadgeStyle(text: ReviewTheme.activeText)
    // Keep subdued labels legible over bright photo pixels.
    private static let inactiveBadge = BadgeStyle(text: ReviewTheme.inactiveText, opacity: 0.68)
    private static let badgeHeight: CGFloat = 15
    private static let tagImage = NSImage(systemSymbolName: "tag", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 10, weight: .regular, scale: .small))?
        .withSymbolConfiguration(.init(paletteColors: [.white]))
    private static let unavailableImage = NSImage(systemSymbolName: "exclamationmark.circle", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 18, weight: .regular))?
        .withSymbolConfiguration(.init(hierarchicalColor: .secondaryLabelColor))

    private(set) var filenameHitFrame: NSRect?
    var metadata: Metadata? { didSet { needsDisplay = true } }
    var usesDarkTheme = false {
        didSet { if oldValue != usesDarkTheme { needsDisplay = true } }
    }
    var showsZoomHighlight = false {
        didSet { if oldValue != showsZoomHighlight { needsDisplay = true } }
    }

    var thumbnailUnavailable = false {
        didSet { if oldValue != thumbnailUnavailable { needsDisplay = true } }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        filenameHitFrame = nil
        guard let metadata, bounds.width > 12, bounds.height > 19 else { return }
        if showsZoomHighlight || (usesDarkTheme && metadata.selected) {
            drawSelectionBrackets(focused: showsZoomHighlight || metadata.focused)
        }
        if thumbnailUnavailable, let image = Self.unavailableImage {
            let frame = NSRect(x: bounds.midX - image.size.width / 2, y: bounds.midY - image.size.height / 2,
                               width: image.size.width, height: image.size.height)
            image.draw(in: frame)
        }
        let narrow = bounds.width < 72
        let inset: CGFloat
        if usesDarkTheme {
            inset = bounds.width < 82 ? 5 : (bounds.width < 148 ? 6 : 8)
        } else {
            inset = narrow ? 3 : 5
        }
        let available = bounds.width - 2 * inset
        guard available > 0 else { return }
        let right = bounds.maxX - inset
        let bottom = bounds.minY + inset
        let style: BadgeStyle = switch (usesDarkTheme, metadata.selected || metadata.focused) {
        case (false, _): Self.lightBadge
        case (true, true): Self.activeBadge
        case (true, false): Self.inactiveBadge
        }
        let showCurrent = metadata.focused && !metadata.selected

        let nameInsets: CGFloat = showCurrent ? 14 : 8
        let titleWidth = ceil((metadata.filename as NSString).size(withAttributes: style.filename).width)
        let marksWidth = drawMarks(metadata, right: right, bottom: bottom, available: available,
                                   filenameWidth: titleWidth + nameInsets, narrow: narrow, style: style)
        let nameWidth = available - (marksWidth > 0 ? marksWidth + 4 : 0)

        if nameWidth >= (showCurrent ? 40 : 35) {
            drawFilename(metadata.filename, at: CGPoint(x: bounds.minX + inset, y: bottom),
                         width: nameWidth, showCurrent: showCurrent, style: style)
        } else if available >= 29, bounds.height >= 39 {
            let top = bounds.maxY - inset - Self.badgeHeight
            drawFilename(metadata.filename, at: CGPoint(x: bounds.minX + inset, y: top),
                         width: available, showCurrent: showCurrent, style: style)
        }
    }

    private func drawSelectionBrackets(focused: Bool) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let width: CGFloat = focused ? 2 : 1.5
        let inset = 1 + width / 2
        let rectangle = bounds.insetBy(dx: inset, dy: inset)
        let arm = min(bounds.width < 148 ? 10 : 12, min(rectangle.width, rectangle.height) / 3)
        let radius = min(4, arm / 2)
        let path = CGMutablePath()
        let sides: [(CGFloat, CGFloat)] = [(rectangle.minX, 1), (rectangle.maxX, -1)]
        let ends: [(CGFloat, CGFloat)] = [(rectangle.minY, 1), (rectangle.maxY, -1)]
        for (x, dx) in sides {
            for (y, dy) in ends {
                let end = CGPoint(x: x + dx * arm, y: y)
                path.move(to: CGPoint(x: x, y: y + dy * arm))
                path.addArc(tangent1End: CGPoint(x: x, y: y), tangent2End: end, radius: radius)
                path.addLine(to: end)
            }
        }
        context.saveGState()
        context.setLineWidth(width + 1.5)
        context.setStrokeColor(NSColor.black.withAlphaComponent(0.72).cgColor)
        context.addPath(path)
        context.strokePath()
        context.setLineWidth(width)
        let color = showsZoomHighlight ? NSColor.controlAccentColor : ReviewTheme.brackets.withAlphaComponent(focused ? 1 : 0.82)
        context.setStrokeColor(color.cgColor)
        context.addPath(path)
        context.strokePath()
        context.restoreGState()
    }

    private func drawFilename(_ filename: String, at origin: CGPoint, width: CGFloat, showCurrent: Bool, style: BadgeStyle) {
        let leading: CGFloat = showCurrent ? 10 : 4
        let contentWidth = width - leading - 4
        let label = PhotoTileFilename.label(filename) {
            ceil(($0 as NSString).size(withAttributes: style.filename).width) <= contentWidth
        }
        let title = label.text as NSString
        let textWidth = ceil(title.size(withAttributes: style.filename).width)
        filenameHitFrame = NSRect(x: origin.x, y: origin.y, width: min(width, textWidth + 12), height: Self.badgeHeight)
        let rect = NSRect(origin: origin,
                          size: CGSize(width: min(textWidth + leading + 4, width), height: Self.badgeHeight))
        drawBackground(rect, color: style.background)
        if showCurrent {
            let marker = NSRect(x: rect.minX + 4, y: rect.midY - 3.5, width: 2, height: 7)
            NSColor.controlAccentColor.setFill()
            NSBezierPath(roundedRect: marker, xRadius: 1, yRadius: 1).fill()
        }
        let textRect = NSRect(x: rect.minX + leading, y: rect.minY + 1,
                              width: rect.width - leading - 4, height: rect.height - 2)
        var attributes = style.filename
        if label.lineBreakMode != .byTruncatingMiddle {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = label.lineBreakMode
            attributes[.paragraphStyle] = paragraph
        }
        title.draw(in: textRect, withAttributes: attributes)
    }

    private func drawMarks(_ metadata: Metadata, right: CGFloat, bottom: CGFloat, available: CGFloat,
                           filenameWidth: CGFloat, narrow: Bool, style: BadgeStyle) -> CGFloat {
        let (standardRating, compactRating): (String, String) = switch metadata.rating {
        case ..<0: ("Rejected", "×")
        case 0: ("", "")
        case let number: (String(repeating: "★", count: min(5, number)), "\(number)★")
        }
        let tagSide: CGFloat = narrow ? 8 : 10
        let swatchSide: CGFloat = narrow ? 7 : 8
        let tight = usesDarkTheme && available < 38
        let padding: CGFloat = tight ? 1 : (narrow ? 2 : 4)
        let spacing: CGFloat = tight ? 0 : (narrow ? 1 : 4)
        let symbolWidths = [metadata.tagged ? tagSide : 0, metadata.label == nil ? 0 : swatchSide].filter { $0 > 0 }
        func badgeWidth(_ rating: String) -> CGFloat {
            let ratingWidth = ceil((rating as NSString).size(withAttributes: style.rating).width)
            let widths = rating.isEmpty ? symbolWidths : symbolWidths + [ratingWidth]
            guard !widths.isEmpty else { return 0 }
            return 2 * padding + widths.reduce(0, +) + CGFloat(widths.count - 1) * spacing
        }

        let standardWidth = badgeWidth(standardRating)
        let needsCompact = bounds.width < 148 || standardWidth + 4 + filenameWidth > available
        let compactWidth = needsCompact ? badgeWidth(compactRating) : standardWidth
        let compact = bounds.width < 148 || compactWidth < standardWidth
        let naturalWidth = compact ? compactWidth : standardWidth
        guard naturalWidth > 0 else { return 0 }
        let rating = compact ? compactRating : standardRating
        let ratingAttributes = (compact ? metadata.rating > 0 : metadata.rating < 0) ? style.rating : Self.lightBadge.rating
        let rect = NSRect(x: right - min(available, naturalWidth), y: bottom,
                          width: min(available, naturalWidth), height: Self.badgeHeight)
        drawBackground(rect, color: style.background)
        var x = rect.minX + padding
        if metadata.tagged {
            Self.tagImage?.draw(in: NSRect(x: x, y: rect.midY - tagSide / 2, width: tagSide, height: tagSide))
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
            (rating as NSString).draw(at: CGPoint(x: x, y: rect.minY + 1), withAttributes: ratingAttributes)
        }
        return rect.width
    }

    private func drawBackground(_ rect: NSRect, color: NSColor) {
        color.setFill()
        NSBezierPath(roundedRect: rect, xRadius: 3, yRadius: 3).fill()
    }
}
