import AppKit
import FrameReviewCore
import Observation

/// Membership comes exclusively from folder tags. Selection lives on ReviewTab and is shared with Contact Sheet.
@MainActor @Observable
final class SurveyState {
    private(set) var folderOrder: [PhotoCapture] = []
    private(set) var folderPosition: [String: Int] = [:]
    private(set) var frames: [PhotoCapture] = []
    private(set) var position: [String: Int] = [:]
    private(set) var layoutGeneration = 0
    private(set) var grouping = SurveyGrouping()
    var rowCounts: [Int]? { grouping.counts(for: frames) }

    func endSession() {
        grouping = SurveyGrouping()
        tiles = []
        isInspecting = false
    }

    var focus: String?
    var isInspecting = false
    @ObservationIgnored var tiles: [CGRect] = []
    @ObservationIgnored var cancelDrag: (() -> Void)?

    var focused: PhotoCapture? { focus.flatMap { position[$0] }.map { frames[$0] } }
    func update(_ photo: PhotoCapture) {
        if let index = folderPosition[photo.id] { folderOrder[index] = photo }
        if let index = position[photo.id] { frames[index] = photo }
    }

    func replace(_ order: [PhotoCapture], marks: [String: LocalMark]) {
        if folderOrder != order {
            folderOrder = order
            folderPosition = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1.id, $0) })
        }
        let next = order.filter { marks[$0.id]?.picked == true }
        guard frames != next else { return }
        let old = frames
        let index = focus.flatMap { position[$0] } ?? 0
        frames = next
        position = Dictionary(uniqueKeysWithValues: next.enumerated().map { ($1.id, $0) })
        tiles = []
        layoutGeneration &+= 1
        if let focus, position[focus] != nil { return }
        let successor = old.dropFirst(index).first { position[$0.id] != nil }
            ?? old.prefix(index).last { position[$0.id] != nil } ?? next.first
        focus = successor?.id
        if focus == nil { isInspecting = false }
    }

    func destination(_ delta: Int, acrossGroups: Bool = false, orientation: LightTableOrientation = .rows) -> String? {
        guard let i = focus.flatMap({ position[$0] }) else { return frames.first?.id }
        if acrossGroups, !isInspecting, tiles.count == frames.count {
            let orientedTiles = tiles.map(orientation.transpose)
            let origin = orientedTiles[i]
            let candidates = orientedTiles.indices.filter {
                delta > 0 ? orientedTiles[$0].midY > origin.maxY : orientedTiles[$0].midY < origin.minY
            }
            guard let closest = candidates.min(by: {
                abs(orientedTiles[$0].midY - origin.midY) < abs(orientedTiles[$1].midY - origin.midY)
            }) else { return focus }
            let group = orientedTiles[closest]
            let nearest = candidates.filter {
                orientedTiles[$0].minY < group.maxY && orientedTiles[$0].maxY > group.minY
            }.min {
                abs(orientedTiles[$0].midX - origin.midX) < abs(orientedTiles[$1].midX - origin.midX)
            }
            return frames[nearest ?? closest].id
        }
        return frames[min(max(0, i + delta), frames.count - 1)].id
    }
}

/// A grouping belongs to one open Survey. Only the sequence is stored in Arrangement.
@MainActor @Observable
final class SurveyGrouping {
    var rows: [[String]]?

    func counts(for frames: [PhotoCapture]) -> [Int]? {
        guard let rows, !frames.isEmpty else { return nil }
        var rowOf: [String: Int] = [:]
        for (i, row) in rows.enumerated() {
            for id in row { rowOf[id] = i }
        }
        // When tags change, collapse empty groups. New tags join their neighbors in folder order.
        let known = frames.compactMap { rowOf[$0.id] }
        guard let first = known.first, known.count > 1 || known.count == frames.count else { return nil }
        let forward = first <= (known.last ?? first)
        var current = first
        var counts = [0]
        for photo in frames {
            if let row = rowOf[photo.id], row != current {
                // A different sort can interleave the old groups. Fit that sequence automatically.
                guard forward ? row > current : row < current else { return nil }
                current = row
                counts.append(0)
            }
            counts[counts.count - 1] += 1
        }
        return counts
    }
}

/// Pick a grouping for the available space, then fit the photos by area.
enum SurveyLayout {
    static func frames(aspects: [CGFloat], in size: CGSize, rowCounts: [Int]? = nil,
                       orientation: LightTableOrientation = .rows) -> [CGRect] {
        let ratios = aspects.map { aspect in
            let ratio = orientation == .columns ? 1 / aspect : aspect
            if ratio.isFinite && ratio > 0 { return ratio }
            return orientation == .columns ? 1 / 1.5 : 1.5
        }
        return rowFrames(ratios: ratios, in: orientation.transpose(size), rowCounts: rowCounts)
            .map(orientation.transpose)
    }

    private static func rowFrames(ratios: [CGFloat], in size: CGSize, rowCounts: [Int]?) -> [CGRect] {
        guard !ratios.isEmpty, size.width > 0, size.height > 0 else { return [] }
        let shortSide = min(size.width, size.height)
        // Leave a consistent matte around each photograph, shrinking it for large sets.
        let gap = min(36, max(18, shortSide * 0.033), shortSide / (4 * ceil(sqrt(CGFloat(ratios.count)))))
        if let rowCounts, rowCounts.allSatisfy({ $0 > 0 }), rowCounts.reduce(0, +) == ratios.count {
            return fitRows(rowCounts, ratios: ratios, in: size, gap: gap)
        }
        let width = size.width - gap * 2, height = size.height - gap * 2
        func rows(_ h: CGFloat) -> [Range<Int>] {
            var start = 0, x: CGFloat = 0, result: [Range<Int>] = []
            for (i, ratio) in ratios.enumerated() {
                let w = h * ratio
                if i > start, x + w > width {
                    result.append(start..<i)
                    start = i
                    x = 0
                }
                x += w + gap
            }
            result.append(start..<ratios.count)
            return result
        }
        var lo: CGFloat = 0, hi = min(height, width / (ratios.max() ?? 1))
        for _ in 0..<24 {
            let h = (lo + hi) / 2
            if CGFloat(rows(h).count) * (h + gap) <= height + gap { lo = h } else { hi = h }
        }
        // Avoid an orphan at the bottom when the preceding row can give up a
        // photo without reducing the common height or changing the sequence.
        var lines = rows(lo)
        for i in lines.indices.dropFirst().reversed() {
            let left = lines[i - 1], right = lines[i]
            var split = right.lowerBound
            var a = ratios[left].reduce(0, +) * lo + CGFloat(left.count) * gap
            var b = ratios[right].reduce(0, +) * lo + CGFloat(right.count) * gap
            while split > left.lowerBound + 1 {
                let item = ratios[split - 1] * lo + gap
                guard b + item < a - 0.01 else { break }
                split -= 1
                a -= item
                b += item
            }
            lines[i - 1] = left.lowerBound..<split
            lines[i] = split..<right.upperBound
        }
        return fitRows(lines.map(\.count), ratios: ratios, in: size, gap: gap)
    }

    private static func fitRows(_ counts: [Int], ratios: [CGFloat], in size: CGSize, gap: CGFloat) -> [CGRect] {
        let gap = min(gap, size.width / CGFloat(2 * (1 + (counts.max() ?? 1))),
                      size.height / CGFloat(2 * (1 + counts.count)))
        var offset = 0
        let lines = counts.map { count in
            defer { offset += count }
            return offset..<(offset + count)
        }
        // Start with one unit of area per photo. Scaling both sides together keeps it uncropped.
        let unitSizes = ratios.map { ratio in
            let width = ratio.squareRoot()
            return CGSize(width: width, height: 1 / width)
        }
        let rowSizes = lines.map { row in
            unitSizes[row].reduce(into: CGSize.zero) { result, photo in
                result.width += photo.width
                result.height = max(result.height, photo.height)
            }
        }
        let widthLimits = zip(lines, rowSizes).map { row, dimensions in
            (size.width - CGFloat(row.count + 1) * gap) / dimensions.width
        }
        var remainingUnitHeight = rowSizes.reduce(0) { $0 + $1.height }
        var availableHeight = size.height - CGFloat(counts.count + 1) * gap
        let commonScale = min(widthLimits.min() ?? 0, availableHeight / remainingUnitHeight)
        // Once a group runs out of width, share its spare height without letting a photo dominate.
        let largestScale = commonScale * CGFloat(2).squareRoot()
        var scales = widthLimits
        for i in widthLimits.indices.sorted(by: { widthLimits[$0] < widthLimits[$1] }) {
            let height = rowSizes[i].height
            scales[i] = min(widthLimits[i], largestScale, availableHeight / remainingUnitHeight)
            availableHeight -= scales[i] * height
            remainingUnitHeight -= height
        }
        return place(lines, rowSizes: rowSizes, scales: scales, unitSizes: unitSizes, in: size, gap: gap)
    }

    private static func place(_ lines: [Range<Int>], rowSizes: [CGSize], scales: [CGFloat], unitSizes: [CGSize],
                              in size: CGSize, gap: CGFloat) -> [CGRect] {
        let heights = zip(rowSizes, scales).map { $0.height * $1 }
        var y = (size.height - heights.reduce(0, +) - CGFloat(lines.count - 1) * gap) / 2
        var result: [CGRect] = []
        for (line, row) in lines.enumerated() {
            let scale = scales[line], rowHeight = heights[line]
            let w = rowSizes[line].width * scale + CGFloat(row.count - 1) * gap
            // Give every photo an equal share of unused width, half on either
            // side. A single photo stays centered and sparse rows span the display.
            let extra = max(0, size.width - w - gap * 2) / CGFloat(row.count)
            var x = gap + extra / 2
            for i in row {
                let width = unitSizes[i].width * scale, height = unitSizes[i].height * scale
                result.append(CGRect(x: x, y: y + (rowHeight - height) / 2, width: width, height: height))
                x += width + gap + extra
            }
            y += rowHeight + gap
        }
        return result
    }
}
