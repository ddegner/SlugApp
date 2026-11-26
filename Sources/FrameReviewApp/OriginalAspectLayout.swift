import AppKit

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
    private let filmstrip: Bool

    init(itemCount: Int, viewportExtent: CGFloat, preferredWidth: CGFloat, filmstrip: Bool,
         aspectRatioAtIndex: (Int) -> CGFloat?) {
        self.filmstrip = filmstrip
        guard itemCount > 0, viewportExtent.isFinite, viewportExtent > 0 else { return }
        frames.reserveCapacity(itemCount)
        if filmstrip {
            buildFilmstrip(itemCount, height: viewportExtent, aspectRatioAtIndex: aspectRatioAtIndex)
        } else {
            buildContactSheet(itemCount, width: viewportExtent, preferredWidth: preferredWidth,
                              aspectRatioAtIndex: aspectRatioAtIndex)
        }
    }

    private static func ratio(_ proposed: CGFloat?) -> CGFloat {
        guard let proposed, proposed.isFinite, proposed > 0 else { return fallbackRatio }
        return min(3, max(0.5, proposed))
    }

    private mutating func buildFilmstrip(_ count: Int, height: CGFloat, aspectRatioAtIndex: (Int) -> CGFloat?) {
        let tileHeight = max(1, height - 2 * Self.inset)
        var x = Self.inset
        for index in 0..<count {
            let width = max(Self.minimumTileWidth, tileHeight * Self.ratio(aspectRatioAtIndex(index)))
            frames.append(CGRect(x: x, y: Self.inset, width: width, height: tileHeight))
            x += width + Self.spacing
        }
        contentSize = CGSize(width: x - Self.spacing + Self.inset, height: height)
    }

    private mutating func buildContactSheet(
        _ count: Int, width: CGFloat, preferredWidth: CGFloat, aspectRatioAtIndex: (Int) -> CGFloat?
    ) {
        let rowWidth = max(1, width - 2 * Self.inset)
        let minimumWidth = min(rowWidth, Self.minimumTileWidth)
        let targetHeight = max(48, preferredWidth / Self.fallbackRatio)
        var y = Self.inset
        var widths: [CGFloat] = []
        var naturalWidth: CGFloat = 0
        var narrowestWidth: CGFloat = .greatestFiniteMagnitude

        for index in 0..<count {
            let tileWidth = max(minimumWidth, Self.ratio(aspectRatioAtIndex(index)) * targetHeight)
            let combinedWidth = naturalWidth + Self.spacing * CGFloat(widths.count) + tileWidth
            if !widths.isEmpty, combinedWidth > rowWidth {
                let previousWidth = combinedWidth - Self.spacing - tileWidth
                let scaledWidth = rowWidth - Self.spacing * CGFloat(widths.count)
                let scaledMinimum = min(narrowestWidth, tileWidth) * scaledWidth / (naturalWidth + tileWidth)
                if rowWidth - previousWidth < combinedWidth - rowWidth || scaledMinimum < minimumWidth {
                    y = appendRow(widths, naturalWidth: naturalWidth, availableWidth: rowWidth,
                                  y: y, targetHeight: targetHeight, justify: true)
                    widths.removeAll(keepingCapacity: true)
                    naturalWidth = 0
                    narrowestWidth = .greatestFiniteMagnitude
                }
            }
            widths.append(tileWidth)
            naturalWidth += tileWidth
            narrowestWidth = min(narrowestWidth, tileWidth)
            if naturalWidth + Self.spacing * CGFloat(widths.count - 1) >= rowWidth {
                y = appendRow(widths, naturalWidth: naturalWidth, availableWidth: rowWidth,
                              y: y, targetHeight: targetHeight, justify: true)
                widths.removeAll(keepingCapacity: true)
                naturalWidth = 0
                narrowestWidth = .greatestFiniteMagnitude
            }
        }

        if !widths.isEmpty {
            y = appendRow(widths, naturalWidth: naturalWidth, availableWidth: rowWidth,
                          y: y, targetHeight: targetHeight, justify: false)
        }
        contentSize = CGSize(width: rowWidth + 2 * Self.inset, height: y - Self.spacing + Self.inset)
    }

    private mutating func appendRow(_ widths: [CGFloat], naturalWidth: CGFloat, availableWidth: CGFloat,
                                    y: CGFloat, targetHeight: CGFloat, justify: Bool) -> CGFloat {
        let startIndex = frames.count
        let gaps = Self.spacing * CGFloat(widths.count - 1)
        let scale = justify ? (availableWidth - gaps) / naturalWidth : 1
        let height = max(1, targetHeight * scale)
        var x = Self.inset
        for width in widths {
            let scaledWidth = width * scale
            frames.append(CGRect(x: x, y: y, width: scaledWidth, height: height))
            x += scaledWidth + Self.spacing
        }
        rows.append(Row(items: startIndex..<frames.count, maxY: y + height))
        return y + height + Self.spacing
    }

    func items(in rect: CGRect) -> [Int] {
        guard !frames.isEmpty, !rect.isEmpty else { return [] }
        var indices: [Int] = []
        if filmstrip {
            appendMatches(in: frames.indices, rect: rect, to: &indices)
        } else {
            var rowIndex = firstIndex(in: rows.indices) { rows[$0].maxY > rect.minY }
            while rowIndex < rows.endIndex {
                let row = rows[rowIndex]
                guard frames[row.items.lowerBound].minY < rect.maxY else { break }
                appendMatches(in: row.items, rect: rect, to: &indices)
                rowIndex += 1
            }
        }
        return indices
    }

    private func appendMatches(in items: Range<Int>, rect: CGRect, to indices: inout [Int]) {
        var index = firstIndex(in: items) { frames[$0].maxX > rect.minX }
        while index < items.upperBound, frames[index].minX < rect.maxX {
            if frames[index].intersects(rect) { indices.append(index) }
            index += 1
        }
    }

    func verticalDestination(from index: Int, step: Int) -> Int? {
        guard !filmstrip, frames.indices.contains(index), step != 0 else { return nil }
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
            if oldValue != preferredWidth, !filmstrip { invalidateGeometry() }
        }
    }
    var aspectRatioAtIndex: (Int) -> CGFloat? = { _ in nil }

    init(filmstrip: Bool) {
        self.filmstrip = filmstrip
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
                                          filmstrip: filmstrip, aspectRatioAtIndex: aspectRatioAtIndex)
        preparedCount = count
        preparedExtent = extent
    }

    private func relevantExtent(_ size: NSSize) -> CGFloat {
        (filmstrip ? size.height : size.width).rounded()
    }
}
