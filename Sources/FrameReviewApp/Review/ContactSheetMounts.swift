import AppKit

/// The sheet and its temporary zoom overlay have separate mounts. Only the
/// zoom overlay draws blue corners, so zooming never moves the current photo.
final class ContactSheetMounts: NSView {
    private let zoomTarget: Bool
    private let backing = CAShapeLayer()
    private let outline = CAShapeLayer()
    private let corners = CAShapeLayer()
    private var geometry: OriginalAspectGeometry.ContactSheet?
    private var rows = 0..<0
    private var selected: [Int] = []
    private var currentIndex: Int?

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    init(zoomTarget: Bool = false) {
        self.zoomTarget = zoomTarget
        super.init(frame: .zero)
        setAccessibilityElement(false)
        wantsLayer = true
        for shape in [backing, outline, corners] {
            shape.anchorPoint = .zero
            layer?.addSublayer(shape)
        }
        outline.fillColor = nil
        outline.lineWidth = 1.5
        corners.fillColor = nil
        corners.lineCap = .round
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(updateColors),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        updateColors()
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    @objc private func updateColors() {
        applyAppearance(dark: ReviewTheme.isDark(effectiveAppearance),
                        increasedContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast)
    }

    func applyAppearance(dark: Bool, increasedContrast contrast: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let edge: NSColor = dark ? .white : .black
        let style = ReviewTheme.photoCorners(dark: dark, increasedContrast: contrast)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            corners.strokeColor = (zoomTarget ? NSColor.systemBlue : style.color).cgColor
        }
        corners.lineWidth = style.width
        backing.fillColor = NSColor(white: dark ? (contrast ? 0.38 : 0.29) : (contrast ? 0.61 : 0.74), alpha: 1).cgColor
        outline.strokeColor = contrast ? edge.withAlphaComponent(0.85).cgColor : nil
        outline.path = contrast ? backing.path?.normalized(using: .winding) : nil
        CATransaction.commit()
    }

    func showZoomTarget(_ index: Int, grid: OriginalAspectGeometry.ContactSheet, in parent: NSView,
                        tile: CGRect, isSelected: Bool) {
        if superview !== parent { parent.addSubview(self, positioned: .below, relativeTo: nil) }
        let outset = OriginalAspectGeometry.spacing / 2
        let target = grid.frame(at: index)
        frame = tile.insetBy(dx: -outset, dy: -outset)
        let row = index / grid.columns
        let fill = isSelected ? Self.selectionPath(grid: grid, rows: row..<(row + 1), selected: [index]) : nil
        display(fill: fill, current: target, region: target.insetBy(dx: -outset, dy: -outset), position: .zero)
    }

    func update(grid: OriginalAspectGeometry.ContactSheet?, viewport: CGRect,
                ids: [String], selection: Set<String>, focus: String?, force: Bool) {
        guard let grid, focus != nil || !selection.isEmpty, !ids.isEmpty, !viewport.isEmpty else {
            if geometry != nil {
                geometry = nil
                selected.removeAll(keepingCapacity: true)
                currentIndex = nil
                display(fill: nil, current: nil, region: .zero, position: .zero)
            }
            return
        }
        let top = OriginalAspectGeometry.inset - OriginalAspectGeometry.spacing / 2
        let first = max(0, Int(floor((viewport.minY - top) / grid.rowPitch)) - 1)
        let end = min(grid.rows(for: ids.count), Int(ceil((viewport.maxY - top) / grid.rowPitch)) + 1)
        let range = first..<max(first, end)
        let resized = grid != geometry || range != rows
        guard resized || force else { return }

        // Include one neighbor above and below so scrolling never rounds the
        // middle of a selection at the edge of the viewport.
        let start = min(ids.count, max(0, first - 1) * grid.columns)
        let limit = min(ids.count, (range.upperBound + 1) * grid.columns)
        let indices = selection.isEmpty ? [] : (start..<limit).filter { selection.contains(ids[$0]) }
        let current = focus.flatMap { id in
            (start..<limit).first { ids[$0] == id && range.contains($0 / grid.columns) }
        }
        let redrawSelection = resized || indices != selected
        guard redrawSelection || current != currentIndex else { return }
        geometry = grid
        rows = range
        selected = indices
        currentIndex = current
        let region = CGRect(x: 0, y: top + CGFloat(first) * grid.rowPitch,
                            width: grid.viewportWidth, height: CGFloat(rows.count) * grid.rowPitch)
        var fill = backing.path
        if redrawSelection {
            fill = indices.isEmpty ? nil : Self.selectionPath(grid: grid, rows: rows, selected: Set(indices))
        }
        display(fill: fill, current: current.map { grid.frame(at: $0) }, region: region, position: region.origin)
    }

    private func display(fill: CGPath?, current: CGRect?, region: CGRect, position: CGPoint) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for shape in [backing, outline, corners] {
            shape.bounds = region
            shape.position = position
        }
        // The union is needed only for the contrast outline. Keep the original curves
        // for the fill and reuse both paths when only the current frame changes.
        if backing.path !== fill {
            backing.path = fill
            outline.path = outline.strokeColor == nil ? nil : fill?.normalized(using: .winding)
        }
        corners.path = current.map { Self.cornerPath(for: $0) }
        CATransaction.commit()
    }

    static func cornerPath(for tile: CGRect) -> CGPath {
        // Leave one point of the mount visible outside the stroke.
        let inset = 2 - OriginalAspectGeometry.spacing / 2
        let rect = tile.insetBy(dx: inset, dy: inset)
        // Keep most of each edge open, even on the smallest thumbnails.
        let arm = min(tile.width / 5, max(12, tile.width * 0.11), 20)
        return cornerPath(in: rect, arm: arm)
    }

    nonisolated static func cornerPath(in rect: CGRect, arm: CGFloat) -> CGPath {
        let path = CGMutablePath()
        let radius = min(5.5, arm / 2)

        func corner(_ x: CGFloat, _ y: CGFloat, _ dx: CGFloat, _ dy: CGFloat) {
            path.move(to: CGPoint(x: x + dx * arm, y: y))
            path.addLine(to: CGPoint(x: x + dx * radius, y: y))
            path.addQuadCurve(to: CGPoint(x: x, y: y + dy * radius), control: CGPoint(x: x, y: y))
            path.addLine(to: CGPoint(x: x, y: y + dy * arm))
        }

        corner(rect.minX, rect.minY, 1, 1)
        corner(rect.maxX, rect.minY, -1, 1)
        corner(rect.maxX, rect.maxY, -1, -1)
        corner(rect.minX, rect.maxY, 1, -1)
        return path
    }

    static func selectionPath(grid: OriginalAspectGeometry.ContactSheet, rows: Range<Int>,
                              selected: Set<Int>) -> CGPath {
        let fill = CGMutablePath()
        let radius = min(5.5, grid.side / 8)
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
        return fill
    }
}
