import AppKit

enum FilmstripPosition: String, CaseIterable {
    case bottom, left

    var scrollsHorizontally: Bool { self == .bottom }

    func crossAxisExtent(of size: CGSize) -> CGFloat {
        (scrollsHorizontally ? size.height : size.width).rounded()
    }
}

struct OriginalAspectGeometry {
    struct ContactSheet: Equatable {
        let viewportWidth: CGFloat
        let columns: Int
        let side: CGFloat
        let horizontalGap: CGFloat

        var columnPitch: CGFloat { side + horizontalGap }
        var rowPitch: CGFloat { side + OriginalAspectGeometry.spacing }

        func x(of column: Int) -> CGFloat { horizontalGap + CGFloat(column) * columnPitch }
        func y(of row: Int) -> CGFloat { OriginalAspectGeometry.inset + CGFloat(row) * rowPitch }

        func column(nearestTo x: CGFloat) -> Int {
            let column = ((x - horizontalGap - side / 2) / columnPitch).rounded()
            return Int(min(CGFloat(columns - 1), max(0, column)))
        }

        func rows(for count: Int) -> Int { (count - 1) / columns + 1 }

        func frame(at index: Int) -> CGRect {
            CGRect(x: x(of: index % columns), y: y(of: index / columns), width: side, height: side)
        }

        func items(inRow index: Int, itemCount: Int) -> Range<Int> {
            let start = index * columns
            return start..<min(itemCount, start + columns)
        }
    }

    static let spacing: CGFloat = 6
    static let inset: CGFloat = 6
    static let filmstripNameHeight: CGFloat = 18
    static let fallbackRatio: CGFloat = 1.5
    private static let minimumTileWidth: CGFloat = 44

    private(set) var contentSize: CGSize = .zero
    private var filmstripFrames: [CGRect] = []
    private(set) var contactSheet: ContactSheet?
    private let filmstripPosition: FilmstripPosition?
    private let itemCount: Int

    var frames: [CGRect] {
        guard let contactSheet else { return filmstripFrames }
        return (0..<itemCount).map { contactSheet.frame(at: $0) }
    }

    init(itemCount: Int, viewportExtent: CGFloat, preferredWidth: CGFloat, filmstrip: Bool = false,
         filmstripPosition: FilmstripPosition = .bottom,
         aspectRatioAtIndex: (Int) -> CGFloat?) {
        self.filmstripPosition = filmstrip ? filmstripPosition : nil
        self.itemCount = viewportExtent.isFinite && viewportExtent > 0 ? max(0, itemCount) : 0
        guard self.itemCount > 0 else { return }
        if filmstrip {
            filmstripFrames.reserveCapacity(itemCount)
            buildFilmstrip(itemCount, crossAxisExtent: viewportExtent, position: filmstripPosition,
                           aspectRatioAtIndex: aspectRatioAtIndex)
        } else {
            let grid = ContactSheetZoomSizing(width: viewportExtent).grid(forPreference: preferredWidth)
            contactSheet = grid
            contentSize = CGSize(width: grid.viewportWidth,
                                 height: grid.y(of: grid.rows(for: self.itemCount) - 1) + grid.side + Self.inset)
        }
    }

    private static func ratio(_ proposed: CGFloat?) -> CGFloat {
        guard let proposed, proposed.isFinite, proposed > 0 else { return fallbackRatio }
        return min(3, max(0.5, proposed))
    }

    private mutating func buildFilmstrip(
        _ count: Int, crossAxisExtent: CGFloat, position: FilmstripPosition, aspectRatioAtIndex: (Int) -> CGFloat?
    ) {
        let crossInset = min(Self.inset, max(0, (crossAxisExtent - 1) / 2))
        let tileExtent = crossAxisExtent - 2 * crossInset
        let horizontal = position.scrollsHorizontally
        // The filename has its own line. Only the photo area follows the aspect ratio.
        let photoHeight = max(1, tileExtent - Self.filmstripNameHeight)
        var origin = Self.inset
        for index in 0..<count {
            let ratio = Self.ratio(aspectRatioAtIndex(index))
            let length = horizontal ? max(Self.minimumTileWidth, photoHeight * ratio)
                : max(Self.minimumTileWidth, tileExtent / ratio) + Self.filmstripNameHeight
            let frame = horizontal
                ? CGRect(x: origin, y: crossInset, width: length, height: tileExtent)
                : CGRect(x: crossInset, y: origin, width: tileExtent, height: length)
            filmstripFrames.append(frame)
            origin += length + Self.spacing
        }
        let length = origin - Self.spacing + Self.inset
        contentSize = horizontal ? CGSize(width: length, height: crossAxisExtent)
            : CGSize(width: crossAxisExtent, height: length)
    }

    func frame(at index: Int) -> CGRect? {
        guard (0..<itemCount).contains(index) else { return nil }
        if let contactSheet { return contactSheet.frame(at: index) }
        return filmstripFrames[index]
    }

    func items(in rect: CGRect) -> [Int] {
        guard itemCount > 0, !rect.isEmpty else { return [] }
        var indices: [Int] = []
        if let contactSheet {
            let firstColumn = firstIndex(in: 0..<contactSheet.columns) { contactSheet.x(of: $0) + contactSheet.side > rect.minX }
            let lastColumn = firstIndex(in: firstColumn..<contactSheet.columns) { contactSheet.x(of: $0) >= rect.maxX }
            guard firstColumn < lastColumn else { return [] }
            let rows = contactSheet.rows(for: itemCount)
            var rowIndex = firstIndex(in: 0..<rows) { contactSheet.y(of: $0) + contactSheet.side > rect.minY }
            while rowIndex < rows, contactSheet.y(of: rowIndex) < rect.maxY {
                let row = contactSheet.items(inRow: rowIndex, itemCount: itemCount)
                let start = row.lowerBound + firstColumn
                let end = min(row.upperBound, row.lowerBound + lastColumn)
                if start < end { indices.append(contentsOf: start..<end) }
                rowIndex += 1
            }
        } else {
            let vertical = filmstripPosition == .left
            appendMatches(in: filmstripFrames.indices, rect: rect, minimum: vertical ? \.minY : \.minX,
                          maximum: vertical ? \.maxY : \.maxX, to: &indices)
        }
        return indices
    }

    private func appendMatches(in items: Range<Int>, rect: CGRect, minimum: KeyPath<CGRect, CGFloat>,
                               maximum: KeyPath<CGRect, CGFloat>, to indices: inout [Int]) {
        let start = rect[keyPath: minimum]
        let end = rect[keyPath: maximum]
        var index = firstIndex(in: items) { filmstripFrames[$0][keyPath: maximum] > start }
        while index < items.upperBound {
            let frame = filmstripFrames[index]
            guard frame[keyPath: minimum] < end else { break }
            if frame.intersects(rect) { indices.append(index) }
            index += 1
        }
    }

    func verticalDestination(from index: Int, step: Int) -> Int? {
        guard let contactSheet, (0..<itemCount).contains(index), step != 0 else { return nil }
        let columns = contactSheet.columns
        let current = index / columns
        let (destination, overflow) = current.addingReportingOverflow(step)
        guard !overflow, (0..<contactSheet.rows(for: itemCount)).contains(destination) else { return nil }
        let candidates = contactSheet.items(inRow: destination, itemCount: itemCount)
        return candidates.lowerBound + min(index % columns, candidates.count - 1)
    }

    private func firstIndex(in range: Range<Int>, matching predicate: (Int) -> Bool) -> Int {
        var lower = range.lowerBound
        var upper = range.upperBound
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if predicate(middle) { upper = middle }
            else { lower = middle + 1 }
        }
        return lower
    }
}

@MainActor
final class OriginalAspectLayout: NSCollectionViewLayout {
    private var geometry: OriginalAspectGeometry?
    private var preparedCount = 0
    private var preparedExtent: CGFloat = 0
    private var viewportExtent: CGFloat = 0
    private(set) var preferredWidth: CGFloat = 174
    var zoomPreviewAnchor: IndexPath? {
        didSet { if zoomPreviewAnchor != oldValue { invalidateLayout() } }
    }

    override init() { super.init() }

    required init?(coder: NSCoder) { nil }

    var thumbnailGrid: OriginalAspectGeometry.ContactSheet? {
        rebuildIfNeeded()
        return geometry?.contactSheet
    }

    var thumbnailSide: CGFloat? { thumbnailGrid?.side }

    @discardableResult
    func setPreferredWidth(_ width: CGFloat) -> Bool {
        guard preferredWidth != width else { return false }
        preferredWidth = width
        guard let grid = geometry?.contactSheet,
              ContactSheetZoomSizing(width: grid.viewportWidth).side(forPreference: width) != grid.side else { return false }
        invalidateGeometry()
        return true
    }

    func invalidateGeometry() {
        geometry = nil
        invalidateLayout()
    }

    func updateViewportSize(_ size: NSSize) {
        let extent = size.width
        guard extent != viewportExtent else { return }
        viewportExtent = extent
        invalidateLayout()
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: NSRect) -> Bool {
        guard let collectionView else { return false }
        return newBounds.width != collectionView.bounds.width
    }

    override func prepare() {
        super.prepare()
        rebuildIfNeeded()
    }

    override var collectionViewContentSize: NSSize {
        rebuildIfNeeded()
        return geometry?.contentSize ?? .zero
    }

    override func layoutAttributesForElements(in rect: NSRect) -> [NSCollectionViewLayoutAttributes] {
        rebuildIfNeeded()
        guard let geometry else { return [] }
        if let anchor = zoomPreviewAnchor {
            // The preview draws the other tiles. Keep the native current photo available for focus.
            guard let frame = geometry.frame(at: anchor.item), frame.intersects(rect) else { return [] }
            return [attributes(at: anchor, frame: frame)]
        }
        return geometry.items(in: rect).compactMap { index in
            guard let frame = geometry.frame(at: index) else { return nil }
            return attributes(at: IndexPath(item: index, section: 0), frame: frame)
        }
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> NSCollectionViewLayoutAttributes? {
        guard let frame = frame(at: indexPath) else { return nil }
        return attributes(at: indexPath, frame: frame)
    }

    func frame(at indexPath: IndexPath) -> CGRect? {
        rebuildIfNeeded()
        guard indexPath.section == 0 else { return nil }
        return geometry?.frame(at: indexPath.item)
    }

    func itemFrames(in rect: CGRect) -> [(indexPath: IndexPath, frame: CGRect)] {
        rebuildIfNeeded()
        guard let geometry else { return [] }
        return geometry.items(in: rect).compactMap { index in
            guard let frame = geometry.frame(at: index) else { return nil }
            return (IndexPath(item: index, section: 0), frame)
        }
    }

    func verticalDestination(from index: Int, step: Int) -> Int? {
        rebuildIfNeeded()
        return geometry?.verticalDestination(from: index, step: step)
    }

    private func attributes(at indexPath: IndexPath, frame: CGRect) -> NSCollectionViewLayoutAttributes {
        let attributes = NSCollectionViewLayoutAttributes(forItemWith: indexPath)
        attributes.frame = frame
        return attributes
    }

    private func rebuildIfNeeded() {
        guard let collectionView else { return }
        let count = collectionView.numberOfSections > 0 ? collectionView.numberOfItems(inSection: 0) : 0
        let measuredExtent = collectionView.enclosingScrollView?.contentView.bounds.width ?? collectionView.bounds.width
        let extent = max(1, measuredExtent > 0 ? measuredExtent : viewportExtent)
        guard geometry == nil || count != preparedCount || extent != preparedExtent else { return }
        geometry = OriginalAspectGeometry(itemCount: count, viewportExtent: extent, preferredWidth: preferredWidth,
                                          aspectRatioAtIndex: { _ in nil })
        preparedCount = count
        preparedExtent = extent
    }
}
