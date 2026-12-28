import Foundation

struct ReviewArrangement: Codable, Equatable, Sendable {
    struct Capture: Equatable, Sendable {
        let id: String
        let imageIdentities: Set<String>
    }

    private struct Entry: Codable, Equatable, Sendable {
        let id: String
        let imageIdentities: [String]

        init(_ capture: Capture) {
            id = capture.id
            imageIdentities = capture.imageIdentities.sorted()
        }
    }

    private struct ResolvedEntry {
        let entry: Entry
        let currentID: String?
    }

    private var entries: [Entry]

    var historyOrder: [String] { entries.map(\.id) }

    func rebindingHistoryIdentities(from current: ReviewArrangement?, appendingAfter expected: ReviewArrangement?) -> Self {
        guard let current else { return self }
        let observed = Dictionary(current.entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var result = self
        result.entries = entries.map { observed[$0.id] ?? $0 }
        if let expected { result.entries.append(contentsOf: current.entries.dropFirst(expected.entries.count)) }
        return result
    }

    var historyByteCount: Int {
        entries.reduce(0) { bytes, entry in
            bytes + 128 + entry.id.utf8.count + entry.imageIdentities.reduce(0) { $0 + $1.utf8.count }
        }
    }

    init(captures: [Capture]) {
        entries = captures.map(Entry.init).filter { !$0.imageIdentities.isEmpty }
    }

    func orderedIDs(in captures: [Capture]) -> [String] {
        resolve(captures).compactMap(\.currentID)
    }

    @discardableResult
    mutating func reconcile(with captures: [Capture]) -> [String] {
        let resolved = resolve(captures)
        remember(resolved)
        return resolved.compactMap(\.currentID)
    }

    @discardableResult
    mutating func replaceVerifiedImage(in captureID: String, from original: String, to published: String) -> Bool {
        guard original != published else { return false }
        let matches = entries.indices.filter { entries[$0].imageIdentities.contains(original) }
        let sameCapture = matches.filter { entries[$0].id == captureID }
        let candidates = sameCapture.isEmpty ? matches : sameCapture
        guard candidates.count == 1, let index = candidates.first,
              !entries.contains(where: { $0.imageIdentities.contains(published) }) else { return false }
        var images = Set(entries[index].imageIdentities)
        images.remove(original)
        images.insert(published)
        entries[index] = Entry(Capture(id: captureID, imageIdentities: images))
        return true
    }

    /// A single receipt can replace both images in thousands of pairs. Keep
    /// the entry IDs used by Undo and walk the saved order only once.
    mutating func replaceVerifiedImages(_ replacements: [String: String]) -> Bool {
        var changed = false
        for index in entries.indices {
            let entry = entries[index]
            guard entry.imageIdentities.contains(where: { replacements[$0] != nil }) else { continue }
            let images = Set(entry.imageIdentities.map { replacements[$0] ?? $0 })
            entries[index] = Entry(Capture(id: entry.id, imageIdentities: images))
            changed = true
        }
        return changed
    }

    /// The destination is a boundary in the current visible list, including its two ends.
    /// Returns the new forward order when the move changes what is displayed.
    mutating func move(
        _ ids: Set<String>, to destination: Int, visible visibleIDs: [String],
        captures: [Capture], reversed: Bool
    ) -> [String]? {
        guard (0...visibleIDs.count).contains(destination) else { return nil }
        let visible = Set(visibleIDs)
        let moving = ids.intersection(visible)
        guard !moving.isEmpty, moving.count < visible.count else { return nil }
        let resolved = resolve(captures)
        let displayed = reversed ? Array(resolved.reversed()) : resolved
        guard displayed.compactMap(\.currentID).filter(visible.contains) == visibleIDs else { return nil }

        let moves: (ResolvedEntry) -> Bool = { $0.currentID.map(moving.contains) == true }
        let moved = displayed.filter(moves)
        guard moved.allSatisfy({ !$0.entry.imageIdentities.isEmpty }) else { return nil }
        var remaining = displayed.filter { !moves($0) }
        if let next = visibleIDs.dropFirst(destination).first(where: { !moving.contains($0) }),
           let index = remaining.firstIndex(where: { $0.currentID == next }) {
            remaining.insert(contentsOf: moved, at: index)
        } else if let previous = visibleIDs.prefix(destination).last(where: { !moving.contains($0) }),
                  let index = remaining.firstIndex(where: { $0.currentID == previous }) {
            remaining.insert(contentsOf: moved, at: index + 1)
        }
        guard remaining.compactMap(\.currentID).filter(visible.contains) != visibleIDs else { return nil }
        let forward = reversed ? Array(remaining.reversed()) : remaining
        remember(forward)
        return forward.compactMap(\.currentID)
    }

    /// Permute just the surveyed slots. Even temporarily unavailable photos keep their places.
    mutating func arrangeSurvey(_ order: [String], captures: [Capture], reversed: Bool) -> [String]? {
        let members = Set(order)
        guard members.count == order.count, !members.isEmpty else { return nil }
        var resolved = resolve(captures)
        var slots: [Int] = []
        var entries: [String: ResolvedEntry] = [:]
        for (index, item) in resolved.enumerated() {
            guard let id = item.currentID, members.contains(id) else { continue }
            guard !item.entry.imageIdentities.isEmpty else { return nil }
            slots.append(index)
            entries[id] = item
        }
        guard slots.count == order.count, entries.count == order.count else { return nil }
        for (slot, id) in zip(slots, reversed ? Array(order.reversed()) : order) {
            guard let item = entries[id] else { return nil }
            resolved[slot] = item
        }
        remember(resolved)
        return resolved.compactMap(\.currentID)
    }

    private mutating func remember(_ resolved: [ResolvedEntry]) {
        let next = resolved.map(\.entry).filter { !$0.imageIdentities.isEmpty }
        if entries != next { entries = next }
    }

    private func resolve(_ captures: [Capture]) -> [ResolvedEntry] {
        let ambiguous = -1
        var byID = [String: Int](minimumCapacity: captures.count)
        for index in captures.indices { byID[captures[index].id] = index }
        var exactEntries = [Int?](repeating: nil, count: captures.count)
        for (index, entry) in entries.enumerated() {
            // A matching path must still share a physical image. A replacement has a new identity.
            guard let current = byID[entry.id],
                  entry.imageIdentities.contains(where: captures[current].imageIdentities.contains) else { continue }
            exactEntries[current] = exactEntries[current] == nil ? index : ambiguous
        }
        var currentByEntry = [Int?](repeating: nil, count: entries.count)
        var assigned = [Bool](repeating: false, count: captures.count)
        for index in captures.indices {
            guard let previous = exactEntries[index], previous != ambiguous else { continue }
            currentByEntry[previous] = index
            assigned[index] = true
        }

        // An unambiguous shared image also identifies renamed or newly paired captures.
        var remainingByImage = [String: Int]()
        for index in entries.indices where currentByEntry[index] == nil {
            for identity in entries[index].imageIdentities {
                remainingByImage[identity] = remainingByImage[identity] == nil ? index : ambiguous
            }
        }
        var candidates = [Int: Int]()
        var claims = [Int: Int]()
        for index in captures.indices where !assigned[index] {
            var matches = Set(captures[index].imageIdentities.compactMap { remainingByImage[$0] })
            let hasAmbiguousMatch = matches.remove(ambiguous) != nil
            for match in matches { claims[match, default: 0] += 1 }
            if !hasAmbiguousMatch, matches.count == 1, let match = matches.first { candidates[index] = match }
        }
        for (index, candidate) in candidates where claims[candidate] == 1 {
            currentByEntry[candidate] = index
            assigned[index] = true
        }

        let presentImages = currentByEntry.contains(nil) ? Set(captures.flatMap(\.imageIdentities)) : []
        var ordered = entries.indices.compactMap { index -> ResolvedEntry? in
            let previous = entries[index]
            if let current = currentByEntry[index] {
                let capture = captures[current]
                let sameIdentity = previous.id == capture.id && previous.imageIdentities.count == capture.imageIdentities.count
                    && previous.imageIdentities.allSatisfy(capture.imageIdentities.contains)
                return ResolvedEntry(entry: sameIdentity ? previous : Entry(capture), currentID: capture.id)
            }
            let absentImages = Set(previous.imageIdentities).subtracting(presentImages)
            guard !absentImages.isEmpty else { return nil }
            return ResolvedEntry(entry: Entry(Capture(id: previous.id, imageIdentities: absentImages)), currentID: nil)
        }
        ordered.append(contentsOf: captures.indices.lazy.filter { !assigned[$0] }.map { index in
            ResolvedEntry(entry: Entry(captures[index]), currentID: captures[index].id)
        })
        return ordered
    }
}
