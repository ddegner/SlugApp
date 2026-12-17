import AppKit

/// Lives under the collection's reusable items and scrolls with them. Each run fills
/// the horizontal gutter. Consecutive rows meet halfway through the vertical gutter.
final class ContactSheetMounts: NSView {
    private let backing = CAShapeLayer()
    private let corners = CAShapeLayer()
    private let isZoomHighlight: Bool
    private var geometry: OriginalAspectGeometry.ContactSheet?
    private var rows = 0..<0
    private var selected: [Int] = []

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    init(isZoomHighlight: Bool = false) {
        self.isZoomHighlight = isZoomHighlight
        super.init(frame: .zero)
        setAccessibilityElement(false)
        wantsLayer = true
        for shape in [backing, corners] {
            shape.anchorPoint = .zero
            layer?.addSublayer(shape)
        }
        corners.fillColor = nil
        corners.lineWidth = 1.5
        corners.lineCap = .round
        updateColors()
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        let dark = ReviewTheme.isDark(effectiveAppearance)
        backing.fillColor = (dark ? NSColor(srgbRed: 0.176, green: 0.196, blue: 0.220, alpha: 1)
                                  : NSColor(srgbRed: 0.808, green: 0.827, blue: 0.851, alpha: 1)).cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let normal = dark ? ReviewTheme.brackets : NSColor(white: 0.32, alpha: 1)
            corners.strokeColor = (isZoomHighlight ? NSColor.controlAccentColor : normal).cgColor
        }
    }

    /// Use the same four outer corners as an isolated selection, even inside a group.
    func showZoomTarget(_ index: Int, grid: OriginalAspectGeometry.ContactSheet, in parent: NSView, tile: CGRect) {
        if superview !== parent { parent.addSubview(self, positioned: .below, relativeTo: nil) }
        let outset = OriginalAspectGeometry.spacing / 2
        let region = grid.frame(at: index).insetBy(dx: -outset, dy: -outset)
        frame = tile.insetBy(dx: -outset, dy: -outset)
        let row = index / grid.columns
        displayMounts(grid: grid, rows: row..<(row + 1), selected: [index], region: region, position: .zero)
    }

    func update(grid: OriginalAspectGeometry.ContactSheet?, viewport: CGRect,
                ids: [String], selection: Set<String>, force: Bool) {
        guard let grid, !selection.isEmpty, !ids.isEmpty, !viewport.isEmpty else {
            if geometry != nil {
                geometry = nil
                selected.removeAll(keepingCapacity: true)
                backing.path = nil
                corners.path = nil
            }
            return
        }
        let top = OriginalAspectGeometry.inset - OriginalAspectGeometry.spacing / 2
        let first = max(0, Int(floor((viewport.minY - top) / grid.rowPitch)) - 1)
        let end = min(grid.rows(for: ids.count), Int(ceil((viewport.maxY - top) / grid.rowPitch)) + 1)
        let range = first..<max(first, end)
        let resized = grid != geometry || range != rows
        guard resized || force else { return }

        // Include one neighbor above and below the drawing range, so scrolling
        // never introduces corners at the edge of the viewport.
        let start = min(ids.count, max(0, first - 1) * grid.columns)
        let limit = min(ids.count, (range.upperBound + 1) * grid.columns)
        let indices = (start..<limit).filter { selection.contains(ids[$0]) }
        guard resized || indices != selected else { return }
        geometry = grid
        rows = range
        selected = indices
        let region = CGRect(x: 0, y: top + CGFloat(first) * grid.rowPitch,
                            width: grid.viewportWidth, height: CGFloat(rows.count) * grid.rowPitch)
        displayMounts(grid: grid, rows: rows, selected: Set(indices), region: region, position: region.origin)
    }

    private func displayMounts(grid: OriginalAspectGeometry.ContactSheet, rows: Range<Int>,
                               selected: Set<Int>, region: CGRect, position: CGPoint) {
        let paths = Self.paths(grid: grid, rows: rows, selected: selected)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for shape in [backing, corners] {
            shape.bounds = region
            shape.position = position
        }
        backing.path = paths.fill
        corners.path = paths.brackets
        CATransaction.commit()
    }

    static func paths(grid: OriginalAspectGeometry.ContactSheet, rows: Range<Int>,
                      selected: Set<Int>) -> (fill: CGPath, brackets: CGPath) {
        let fill = CGMutablePath()
        let brackets = CGMutablePath()
        let radius = min(5.5, grid.side / 8)
        let arm = min(18, max(9, grid.side * 0.08), grid.side / 3)
        let outset = OriginalAspectGeometry.spacing / 2

        // Round only exposed corners. A step in the outline can have a square
        // inside bend, but no line or bracket between two selected photos.
        func turn(_ x: CGFloat, _ y: CGFloat, _ dx: CGFloat, _ dy: CGFloat, exposed: Bool) {
            let vertex = CGPoint(x: x, y: y)
            guard exposed else { fill.addLine(to: vertex); return }
            let horizontal = CGPoint(x: x + dx * radius, y: y)
            let vertical = CGPoint(x: x, y: y + dy * radius)
            let verticalFirst = dx == dy
            fill.addLine(to: verticalFirst ? vertical : horizontal)
            fill.addQuadCurve(to: verticalFirst ? horizontal : vertical, control: vertex)
            let x = x + dx * 0.75, y = y + dy * 0.75
            brackets.move(to: CGPoint(x: x + dx * arm, y: y))
            brackets.addLine(to: CGPoint(x: x + dx * radius, y: y))
            brackets.addQuadCurve(to: CGPoint(x: x, y: y + dy * radius), control: CGPoint(x: x, y: y))
            brackets.addLine(to: CGPoint(x: x, y: y + dy * arm))
        }

        for row in rows {
            let end = (row + 1) * grid.columns
            var index = row * grid.columns
            while index < end {
                guard selected.contains(index) else { index += 1; continue }
                let first = index
                while index + 1 < end, selected.contains(index + 1) { index += 1 }
                let last = index
                let left = grid.frame(at: first).minX - outset
                let right = grid.frame(at: last).maxX + outset
                let top = grid.y(of: row) - outset
                let bottom = grid.y(of: row + 1) - outset
                fill.move(to: CGPoint(x: left, y: (top + bottom) / 2))
                turn(left, top, 1, 1, exposed: !selected.contains(first - grid.columns))
                turn(right, top, -1, 1, exposed: !selected.contains(last - grid.columns))
                turn(right, bottom, -1, -1, exposed: !selected.contains(last + grid.columns))
                turn(left, bottom, 1, -1, exposed: !selected.contains(first + grid.columns))
                fill.closeSubpath()
                index += 1
            }
        }
        return (fill, brackets)
    }
}
