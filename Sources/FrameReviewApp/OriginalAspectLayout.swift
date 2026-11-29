import AppKit

enum FilmstripPosition: String, CaseIterable {
    case bottom, left

    var scrollsHorizontally: Bool { self == .bottom }

    func crossAxisExtent(of size: CGSize) -> CGFloat {
        (scrollsHorizontally ? size.height : size.width).rounded()
    }
}

struct OriginalAspectGeometry {
    private struct Row {
        let items: Range<Int>
        let maxY: CGFloat
    }

    static let spacing: CGFloat = 6
    static let inset: CGFloat = 6
    static let fallbackRatio: CGFloat = 1.5
    private static let minimumTileWidth: CGFloat = 44

    private(set) var frames: [CGRect] = []
    private(set) var contentSize: CGSize = .zero
    private var rows: [Row] = []
    private let filmstripPosition: FilmstripPosition?

    init(itemCount: Int, viewportExtent: CGFloat, preferredWidth: CGFloat, filmstrip: Bool,
         filmstripPosition: FilmstripPosition = .bottom,
         aspectRatioAtIndex: (Int) -> CGFloat?) {
        self.filmstripPosition = filmstrip ? filmstripPosition : nil
        guard itemCount > 0, viewportExtent.isFinite, viewportExtent > 0 else { return }
        frames.reserveCapacity(itemCount)
        if filmstrip {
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
            frames.append(frame)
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
        let columns = Int(min(CGFloat(count), capacity))
        var y = Self.inset

        for start in stride(from: 0, to: count, by: columns) {
            let rowCount = min(columns, count - start)
            for column in 0..<rowCount {
                let x = leading + CGFloat(column) * step
                frames.append(CGRect(x: x, y: y, width: side, height: side))
            }
            rows.append(Row(items: start..<(start + rowCount), maxY: y + side))
            y += step
        }
        contentSize = CGSize(width: width, height: y - Self.spacing + Self.inset)
    }

    func items(in rect: CGRect) -> [Int] {
        guard !frames.isEmpty, !rect.isEmpty else { return [] }
        var indices: [Int] = []
        if filmstripPosition == .left {
            appendMatches(in: frames.indices, rect: rect, minimum: \.minY, maximum: \.maxY, to: &indices)
        } else if filmstripPosition != nil {
            appendMatches(in: frames.indices, rect: rect, minimum: \.minX, maximum: \.maxX, to: &indices)
        } else {
            var rowIndex = firstIndex(in: rows.indices) { rows[$0].maxY > rect.minY }
            while rowIndex < rows.endIndex {
                let row = rows[rowIndex]
                guard frames[row.items.lowerBound].minY < rect.maxY else { break }
                appendMatches(in: row.items, rect: rect, minimum: \.minX, maximum: \.maxX, to: &indices)
                rowIndex += 1
            }
        }
        return indices
    }

    private func appendMatches(in items: Range<Int>, rect: CGRect, minimum: KeyPath<CGRect, CGFloat>,
                               maximum: KeyPath<CGRect, CGFloat>, to indices: inout [Int]) {
        let start = rect[keyPath: minimum]
        let end = rect[keyPath: maximum]
        var index = firstIndex(in: items) { frames[$0][keyPath: maximum] > start }
        while index < items.upperBound, frames[index][keyPath: minimum] < end {
            if frames[index].intersects(rect) { indices.append(index) }
            index += 1
        }
    }

    func verticalDestination(from index: Int, step: Int) -> Int? {
        guard filmstripPosition == nil, frames.indices.contains(index), step != 0 else { return nil }
        let current = firstIndex(in: rows.indices) { rows[$0].items.upperBound > index }
        let (destination, overflow) = current.addingReportingOverflow(step)
        guard !overflow, rows.indices.contains(destination) else { return nil }
        let candidates = rows[destination].items
        let x = frames[index].midX
        let right = firstIndex(in: candidates) { frames[$0].midX >= x }
        if right == candidates.lowerBound { return right }
        let left = right - 1
        if right == candidates.upperBound { return left }
        return x - frames[left].midX <= frames[right].midX - x ? left : right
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
        return geometry.items(in: rect).map { index in
            attributes(at: IndexPath(item: index, section: 0), frame: geometry.frames[index])
        }
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> NSCollectionViewLayoutAttributes? {
        rebuildIfNeeded()
        guard let frames = geometry?.frames, indexPath.section == 0, frames.indices.contains(indexPath.item) else { return nil }
        return attributes(at: indexPath, frame: frames[indexPath.item])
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
