import CoreGraphics
import Foundation
import Observation

/// A row boundary and the two neighboring insertion points can all have the same
/// linear index. Keep the actual rows through drop, arrangement save and undo.
struct SurveyDrop: Equatable {
    let rows: [[String]]
    let indicator: CGRect
    let moving: Set<String>

    var makesRow: Bool { indicator.width > indicator.height }
}

/// Hit testing for one layout, including the empty slots reserved for the moving frames.
struct SurveyDrag {
    let ids: [String]
    let tiles: [CGRect]
    let moving: Set<String>
    private let ranges: [Range<Int>]
    let rows: [[String]]
    private let block: [String]
    let size: CGSize

    init?(ids: [String], tiles: [CGRect], size: CGSize, grabbed: String, selection: Set<String>) {
        guard ids.count > 1, ids.count == tiles.count, ids.contains(grabbed),
              !tiles.contains(where: \.isEmpty) else { return nil }
        self.ids = ids
        self.tiles = tiles
        self.size = size
        let group = selection.contains(grabbed) ? ids.filter(selection.contains) : []
        // After tagging the entire selection, a drag must still be able to move a single frame.
        block = group.isEmpty || group.count == ids.count ? [grabbed] : group
        moving = Set(block)
        var starts = [0]
        for i in tiles.indices.dropFirst() where tiles[i].minY != tiles[i - 1].minY { starts.append(i) }
        starts.append(ids.count)
        ranges = zip(starts, starts.dropFirst()).map { $0..<$1 }
        rows = ranges.map { Array(ids[$0]) }
    }

    func target(at point: CGPoint) -> SurveyDrop? {
        guard CGRect(origin: .zero, size: size).contains(point) else { return nil }
        for (row, range) in ranges.enumerated() {
            let frame = tiles[range.lowerBound]
            // Extend the space between rows a little into each photo, including at
            // the screen edges where the user shouldn't have to aim under the menu bar.
            let edge = Self.edge(for: frame)
            if point.y < frame.minY + edge { return newRow(at: row) }
            if point.y < frame.maxY - edge {
                let index = range.first { point.x < tiles[$0].midX } ?? range.upperBound
                return insert(at: index, in: row)
            }
        }
        return newRow(at: ranges.count)
    }

    private static func edge(for frame: CGRect) -> CGFloat { min(14, frame.height * 0.09) }

    /// After insertion the block is contiguous. Its cell extends to the centers of
    /// the two neighbors and to the bands that create rows above and below it.
    var insertionCell: CGRect {
        guard let i = ids.firstIndex(where: moving.contains),
              let range = ranges.first(where: { $0.contains(i) }) else { return .zero }
        let end = i + block.count
        let left = i == range.lowerBound ? 0 : tiles[i - 1].midX
        let right = end >= range.upperBound ? size.width : tiles[end].midX
        let frame = tiles[i], edge = Self.edge(for: frame)
        return CGRect(x: left, y: frame.minY + edge, width: right - left, height: frame.height - 2 * edge)
    }

    /// A fast drop can reach a visible gutter while the rows are still animating away from it.
    func gap(at y: CGFloat) -> SurveyDrop? {
        for row in ranges.indices.dropFirst() {
            let i = ranges[row].lowerBound
            if y >= tiles[i - 1].maxY - 5, y <= tiles[i].minY + 5 {
                return newRow(at: row)
            }
        }
        return nil
    }

    private func newRow(at row: Int) -> SurveyDrop? {
        let above = row == 0 ? nil : tiles[ranges[row - 1].lowerBound].maxY
        let below = row == ranges.count ? nil : tiles[ranges[row].lowerBound].minY
        let top = above ?? max(0, (below ?? 0) - 32)
        let bottom = below ?? min(size.height, top + 32)
        let y = (top + bottom) / 2
        let inset = min(24, size.width / 10)
        var groups = withoutBlock()
        groups.insert(block, at: row)
        return result(groups, line: CGRect(x: inset, y: y - 2, width: size.width - inset * 2, height: 4))
    }

    private func insert(at index: Int, in row: Int) -> SurveyDrop? {
        let range = ranges[row]
        let frame = tiles[range.lowerBound]
        let x: CGFloat
        if index == range.lowerBound {
            x = frame.minX - min(12, frame.minX / 2)
        } else if index == range.upperBound {
            let right = tiles[index - 1].maxX
            x = right + min(12, (size.width - right) / 2)
        } else {
            x = (tiles[index - 1].maxX + tiles[index].minX) / 2
        }
        var groups = withoutBlock()
        let column = ids[range.lowerBound..<index].count { !moving.contains($0) }
        groups[row].insert(contentsOf: block, at: column)
        return result(groups, line: CGRect(x: x - 2, y: frame.minY, width: 4, height: frame.height))
    }

    private func withoutBlock() -> [[String]] {
        rows.map { row in row.filter { !moving.contains($0) } }
    }

    private func result(_ groups: [[String]], line: CGRect) -> SurveyDrop? {
        let rows = groups.filter { !$0.isEmpty }
        guard rows != self.rows else { return nil }
        return SurveyDrop(rows: rows, indicator: line, moving: moving)
    }
}

/// Reflow can move the destination past the hand. While the pointer is catching up,
/// keep that slot active. Reversing direction or passing the far side picks a new slot.
private struct SurveyLanding {
    let cell: CGRect
    var anchor: CGPoint

    mutating func hitPoint(_ point: CGPoint) -> CGPoint {
        let y = Self.follow(point.y, in: cell.minY...cell.maxY, anchor: &anchor.y)
        guard y >= cell.minY, y < cell.maxY else { return point }
        let x = Self.follow(point.x, in: cell.minX...cell.maxX, anchor: &anchor.x)
        return CGPoint(x: x, y: y)
    }

    private static func follow(_ value: CGFloat, in span: ClosedRange<CGFloat>, anchor: inout CGFloat) -> CGFloat {
        let slop = min(10, (span.upperBound - span.lowerBound) / 5)
        if value < span.lowerBound {
            anchor = max(anchor, value)
            return anchor - value < slop ? span.lowerBound : value
        }
        if value >= span.upperBound {
            anchor = min(anchor, value)
            return value - anchor < slop ? span.upperBound.nextDown : value
        }
        anchor = value
        return value
    }
}

/// A rehearsal of the drop. The folder, selection and undo stack stay untouched until mouse-up.
/// Only the lifted photos observe the pointer. The rest of the canvas observes slot changes.
@MainActor @Observable
final class SurveyLift {
    static let reflowDuration: TimeInterval = 0.19
    let source: SurveyDrag
    let grabbed: String
    let depth: [String: Int]
    private let grip: CGPoint
    private let start: CGPoint
    private let aspects: [String: CGFloat]
    private(set) var point: CGPoint
    private(set) var board: SurveyDrag
    private(set) var slots: [String: CGRect]
    private(set) var pendingRow: SurveyDrop?
    @ObservationIgnored private var pendingTask: Task<Void, Never>?
    @ObservationIgnored private var landing: SurveyLanding?
    @ObservationIgnored private var previous: (board: SurveyDrag, until: ContinuousClock.Instant)?

    init?(source: SurveyDrag, grabbed: String, start: CGPoint) {
        guard let i = source.ids.firstIndex(of: grabbed), source.moving.contains(grabbed) else { return nil }
        self.source = source
        self.grabbed = grabbed
        self.start = start
        point = start
        board = source
        let frame = source.tiles[i]
        grip = CGPoint(x: (start.x - frame.minX) / frame.width, y: (start.y - frame.minY) / frame.height)
        let stack = [grabbed] + source.ids.filter { $0 != grabbed && source.moving.contains($0) }
        depth = Dictionary(uniqueKeysWithValues: stack.enumerated().map { ($1, $0) })
        slots = Dictionary(uniqueKeysWithValues: zip(source.ids, source.tiles))
        aspects = Dictionary(uniqueKeysWithValues: zip(source.ids, source.tiles.map { $0.width / $0.height }))
    }

    var changed: Bool { board.rows != source.rows }

    /// Separate the short lift animation around the grab point from instantaneous pointer travel.
    func pickupFrame(_ tile: CGSize, depth: Int) -> CGRect {
        let scale = min(0.92, 340 / tile.width, 264 / tile.height)
        let width = tile.width * scale, height = tile.height * scale
        let offset = CGFloat(min(depth, 2)) * 9
        return CGRect(x: start.x - grip.x * width + offset,
                      y: start.y - grip.y * height - offset, width: width, height: height)
    }

    /// The cursor can reach every edge without carrying the photo off the display.
    func translation(of frame: CGRect) -> CGSize {
        CGSize(width: min(max(point.x - start.x, -frame.minX), source.size.width - frame.maxX),
               height: min(max(point.y - start.y, -frame.minY), source.size.height - frame.maxY))
    }

    func move(to pointer: CGPoint) {
        let next = CGPoint(x: min(max(0, pointer.x), source.size.width.nextDown),
                           y: min(max(0, pointer.y), source.size.height.nextDown))
        guard next != point else { return }
        point = next
        if hypot(point.x - start.x, point.y - start.y) < 9 {
            clearPending()
            if landing != nil {
                board = source
                slots = Dictionary(uniqueKeysWithValues: zip(source.ids, source.tiles))
                landing = nil
                previous = nil
            }
            return
        }
        // Don't gather a noncontiguous selection on a slight movement inside the grabbed frame.
        if landing == nil, let frame = slots[grabbed], frame.contains(point),
           abs(point.y - start.y) < 10 || (point.y > frame.minY + 14 && point.y < frame.maxY - 14) {
            clearPending()
            return
        }
        let target: SurveyDrop?
        if let previous, .now < previous.until, let gap = previous.board.gap(at: point.y) {
            target = gap.rows == board.rows ? nil : gap
        } else {
            let hit = landing?.hitPoint(point) ?? point
            target = landing?.cell.contains(hit) == true ? nil : board.target(at: hit)
        }
        if target == pendingRow { return }
        clearPending()
        guard let target else { return }
        // Let a quick crossing pass straight through the gutter. Pausing here or
        // releasing immediately creates a row. Screen edges respond immediately.
        if target.makesRow, let first = board.tiles.first, let last = board.tiles.last,
           target.indicator.midY > first.maxY, target.indicator.midY < last.minY {
            let deadline = ContinuousClock.now + .milliseconds(85)
            pendingRow = target
            pendingTask = Task { [weak self] in
                try? await Task.sleep(until: deadline, clock: .continuous)
                guard !Task.isCancelled else { return }
                self?.acceptPending()
            }
        } else {
            apply(target)
        }
    }

    func acceptPending() {
        if let pendingRow { apply(pendingRow) }
        clearPending()
    }

    func clearPending() {
        guard pendingRow != nil else { return }
        pendingTask?.cancel()
        pendingTask = nil
        pendingRow = nil
    }

    private func apply(_ target: SurveyDrop) {
        let ids = target.rows.flatMap { $0 }
        let tiles = SurveyLayout.frames(aspects: ids.compactMap { aspects[$0] }, in: source.size,
                                        rowCounts: target.rows.map(\.count))
        guard let next = SurveyDrag(ids: ids, tiles: tiles, size: source.size,
                                    grabbed: grabbed, selection: source.moving) else { return }
        let now = ContinuousClock.now
        if now >= (previous?.until ?? now) {
            previous = (board, now + .seconds(Self.reflowDuration))
        }
        landing = SurveyLanding(cell: next.insertionCell, anchor: point)
        board = next
        slots = Dictionary(uniqueKeysWithValues: zip(ids, tiles))
    }
}
