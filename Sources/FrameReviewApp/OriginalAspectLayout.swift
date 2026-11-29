import AppKit

enum FilmstripPosition: String, CaseIterable {
    case bottom, left

    var scrollsHorizontally: Bool { self == .bottom }

    func crossAxisExtent(of size: CGSize) -> CGFloat {
        (scrollsHorizontally ? size.height : size.width).rounded()
    }
}

struct OriginalAspectGeometry {
    private struct ContactSheet {
        let columns: [CGFloat]
        let rows: [CGFloat]
        let side: CGFloat

        func frame(at index: Int) -> CGRect {
            CGRect(x: columns[index % columns.count], y: rows[index / columns.count], width: side, height: side)
        }

        func items(inRow index: Int, itemCount: Int) -> Range<Int> {
            let start = index * columns.count
            return start..<(start + min(columns.count, itemCount - start))
        }
    }

    static let spacing: CGFloat = 6
    static let inset: CGFloat = 6
    static let fallbackRatio: CGFloat = 1.5
    private static let minimumTileWidth: CGFloat = 44

    private(set) var contentSize: CGSize = .zero
    private var filmstripFrames: [CGRect] = []
    private var contactSheet: ContactSheet?
    private let filmstripPosition: FilmstripPosition?
    private let itemCount: Int

    var frames: [CGRect] {
        guard let contactSheet else { return filmstripFrames }
        return (0..<itemCount).map { contactSheet.frame(at: $0) }
    }

    init(itemCount: Int, viewportExtent: CGFloat, preferredWidth: CGFloat, filmstrip: Bool,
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
            buildContactSheet(itemCount, width: viewportExtent, preferredWidth: preferredWidth)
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
        var origin = Self.inset
        for index in 0..<count {
            let ratio = Self.ratio(aspectRatioAtIndex(index))
            let length = max(Self.minimumTileWidth, horizontal ? tileExtent * ratio : tileExtent / ratio)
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

    static func contactSheetColumns(width: CGFloat, preferredWidth: CGFloat) -> (capacity: CGFloat, side: CGFloat, inset: CGFloat) {
        let horizontalInset = min(Self.inset, max(0, (width - 1) / 2))
        let rowWidth = width - 2 * horizontalInset
        let requestedWidth = preferredWidth.isFinite ? preferredWidth : Self.minimumTileWidth
        let widthWithGutter = rowWidth + Self.spacing
        let maximumColumns = (widthWithGutter / (Self.minimumTileWidth + Self.spacing)).rounded(.down)
        let legacySizes = 106.0...300.0
        let supportedSizes = ReviewPreferences.thumbnailSizeRange
        // Preserve the density of saved sizes and extend both ends to fixed column counts.
        let capacity: CGFloat
        func fittedColumns(at size: CGFloat) -> CGFloat {
            let preferred = (widthWithGutter / (size + Self.spacing)).rounded()
            return max(1, min(20, maximumColumns, preferred))
        }
        if requestedWidth < legacySizes.lowerBound {
            let baseline = fittedColumns(at: legacySizes.lowerBound)
            let narrowest = max(1, min(20, (widthWithGutter / (Self.spacing + 1)).rounded(.down)))
            let fraction = min(1, (legacySizes.lowerBound - requestedWidth) / (legacySizes.lowerBound - supportedSizes.lowerBound))
            capacity = (baseline + (narrowest - baseline) * fraction).rounded()
        } else if requestedWidth > legacySizes.upperBound {
            let baseline = fittedColumns(at: legacySizes.upperBound)
            let fraction = min(1, (requestedWidth - legacySizes.upperBound) / (supportedSizes.upperBound - legacySizes.upperBound))
            capacity = (baseline + (1 - baseline) * fraction).rounded()
        } else {
            capacity = fittedColumns(at: requestedWidth)
        }
        return (capacity, widthWithGutter / capacity - Self.spacing, horizontalInset)
    }

    private mutating func buildContactSheet(_ count: Int, width: CGFloat, preferredWidth: CGFloat) {
        // Density depends on the viewport so arrivals keep their places, including in incomplete rows.
        let (capacity, side, leading) = Self.contactSheetColumns(width: width, preferredWidth: preferredWidth)
        let step = side + Self.spacing
        let columnCount = Int(min(CGFloat(count), capacity))
        let columns = (0..<columnCount).map { leading + CGFloat($0) * step }
        var rows: [CGFloat] = []
        rows.reserveCapacity((count - 1) / columnCount + 1)
        var y = Self.inset

        // Keep the same cumulative row positions at fractional widths.
        for _ in stride(from: 0, to: count, by: columnCount) {
            rows.append(y)
            y += step
        }
        contactSheet = ContactSheet(columns: columns, rows: rows, side: side)
        contentSize = CGSize(width: width, height: y - Self.spacing + Self.inset)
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
            let columns = contactSheet.columns
            let firstColumn = firstIndex(in: columns.indices) { columns[$0] + contactSheet.side > rect.minX }
            let lastColumn = firstIndex(in: firstColumn..<columns.endIndex) { columns[$0] >= rect.maxX }
            guard firstColumn < lastColumn else { return [] }
            var rowIndex = firstIndex(in: contactSheet.rows.indices) {
                contactSheet.rows[$0] + contactSheet.side > rect.minY
            }
            while rowIndex < contactSheet.rows.endIndex, contactSheet.rows[rowIndex] < rect.maxY {
                let row = contactSheet.items(inRow: rowIndex, itemCount: itemCount)
                let start = row.lowerBound + firstColumn
                let end = min(row.lowerBound + lastColumn, row.upperBound)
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
        let columns = contactSheet.columns.count
        let current = index / columns
        let (destination, overflow) = current.addingReportingOverflow(step)
        guard !overflow, contactSheet.rows.indices.contains(destination) else { return nil }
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
    private let filmstrip: Bool
    private var geometry: OriginalAspectGeometry?
    private var preparedCount = 0
    private var preparedExtent: CGFloat = 0
    private var viewportExtent: CGFloat = 0

    var preferredWidth: CGFloat = 174 {
        didSet {
            guard oldValue != preferredWidth, !filmstrip, geometry != nil else { return }
            let previous = OriginalAspectGeometry.contactSheetColumns(width: preparedExtent, preferredWidth: oldValue)
            let updated = OriginalAspectGeometry.contactSheetColumns(width: preparedExtent, preferredWidth: preferredWidth)
            if previous.capacity != updated.capacity { invalidateGeometry() }
        }
    }
    var aspectRatioAtIndex: (Int) -> CGFloat? = { _ in nil }
    var filmstripPosition: FilmstripPosition {
        didSet {
            guard filmstrip, oldValue != filmstripPosition else { return }
            viewportExtent = 0
            invalidateGeometry()
        }
    }

    init(filmstrip: Bool, filmstripPosition: FilmstripPosition = .bottom) {
        self.filmstrip = filmstrip
        self.filmstripPosition = filmstripPosition
        super.init()
    }

    required init?(coder: NSCoder) { nil }

    func invalidateGeometry() {
        geometry = nil
        invalidateLayout()
    }

    func updateViewportSize(_ size: NSSize) {
        let extent = relevantExtent(size)
        guard extent != viewportExtent else { return }
        viewportExtent = extent
        invalidateLayout()
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: NSRect) -> Bool {
        guard let collectionView else { return false }
        return relevantExtent(newBounds.size) != relevantExtent(collectionView.bounds.size)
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
        let measuredExtent = relevantExtent(collectionView.enclosingScrollView?.contentView.bounds.size ?? collectionView.bounds.size)
        let extent = max(1, measuredExtent > 0 ? measuredExtent : viewportExtent)
        guard geometry == nil || count != preparedCount || extent != preparedExtent else { return }
        geometry = OriginalAspectGeometry(itemCount: count, viewportExtent: extent, preferredWidth: preferredWidth,
                                          filmstrip: filmstrip, filmstripPosition: filmstripPosition,
                                          aspectRatioAtIndex: aspectRatioAtIndex)
        preparedCount = count
        preparedExtent = extent
    }

    private func relevantExtent(_ size: NSSize) -> CGFloat {
        filmstrip ? filmstripPosition.crossAxisExtent(of: size) : size.width
    }
}
