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

    func destination(_ delta: Int, vertical: Bool) -> String? {
        guard let i = focus.flatMap({ position[$0] }) else { return frames.first?.id }
        if vertical, !isInspecting, tiles.count == frames.count {
            let origin = tiles[i]
            let candidates = tiles.indices.filter {
                delta > 0 ? tiles[$0].midY > origin.maxY : tiles[$0].midY < origin.minY
            }
            let nearest = candidates.min {
                let a = tiles[$0], b = tiles[$1]
                return (abs(a.midY - origin.midY), abs(a.midX - origin.midX))
                     < (abs(b.midY - origin.midY), abs(b.midX - origin.midX))
            }
            return frames[nearest ?? i].id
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

/// At a fixed height, packing each row greedily uses the fewest rows possible.
/// This makes feasibility monotone, so a binary search can maximize the common height.
enum SurveyLayout {
    static func frames(aspects: [CGFloat], in size: CGSize, rowCounts: [Int]? = nil) -> [CGRect] {
        guard !aspects.isEmpty, size.width > 0, size.height > 0 else { return [] }
        let shortSide = min(size.width, size.height)
        // Leave a consistent matte around each photograph, shrinking it for large sets.
        let gap = min(24, max(12, shortSide * 0.022), shortSide / (6 * ceil(sqrt(CGFloat(aspects.count)))))
        let ratios = aspects.map { $0.isFinite && $0 > 0 ? $0 : 1.5 }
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

    // Give each row an equal share. Once a wide group runs out of width, redistribute
    // the space it cannot use between the other groups. Never wrap a deliberate row.
    private static func fitRows(_ counts: [Int], ratios: [CGFloat], in size: CGSize, gap: CGFloat) -> [CGRect] {
        let gap = min(gap, size.width / CGFloat(2 * (1 + (counts.max() ?? 1))),
                      size.height / CGFloat(2 * (1 + counts.count)))
        var offset = 0
        let lines = counts.map { count in
            defer { offset += count }
            return offset..<(offset + count)
        }
        var heights = lines.map { row in
            (size.width - CGFloat(row.count + 1) * gap) / ratios[row].reduce(0, +)
        }
        var available = size.height - CGFloat(counts.count + 1) * gap
        for (n, i) in heights.indices.sorted(by: { heights[$0] < heights[$1] }).enumerated() {
            heights[i] = min(heights[i], available / CGFloat(counts.count - n))
            available -= heights[i]
        }
        return place(lines, heights: heights, ratios: ratios, in: size, gap: gap)
    }

    private static func place(_ lines: [Range<Int>], heights: [CGFloat], ratios: [CGFloat],
                              in size: CGSize, gap: CGFloat) -> [CGRect] {
        var y = (size.height - heights.reduce(0, +) - CGFloat(lines.count - 1) * gap) / 2
        var result: [CGRect] = []
        for (row, height) in zip(lines, heights) {
            let w = ratios[row].reduce(0, +) * height + CGFloat(row.count - 1) * gap
            // Give every photo an equal share of unused width, half on either
            // side. A single photo stays centered and sparse rows span the display.
            let extra = max(0, size.width - w - gap * 2) / CGFloat(row.count)
            var x = gap + extra / 2
            for i in row {
                result.append(CGRect(x: x, y: y, width: ratios[i] * height, height: height))
                x += ratios[i] * height + gap + extra
            }
            y += height + gap
        }
        return result
    }
}
