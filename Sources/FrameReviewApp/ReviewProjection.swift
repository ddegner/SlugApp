import Foundation
import FrameReviewCore

struct ReviewProjection {
    struct Filters {
        let scope: ReviewScope
        let selectedIDs: Set<String>
        let ratings: Set<Int>
        let colors: Set<LocalLabel>
    }

    struct FindCounts: Equatable {
        var missing = 0
        var ambiguous = 0
        var filtered = 0
    }

    static let allRatings = Set(0...5)
    static let allColors = Set(LocalLabel.allCases)

    let captures: [PhotoCapture]
    let findCounts: FindCounts

    static func calculate(
        _ captures: [PhotoCapture], filters: Filters, marks: [String: LocalMark], ratings: [String: Int],
        labels: [String: String], knownLabelIDs: Set<String>, query: FilenameFindQuery, names: [FilenameFindNames]?,
        sort: ReviewSort, dates: [String: Date], orderedIDs: [String], reverse: Bool
    ) -> Self {
        let filtersRatings = filters.ratings != allRatings
        let filtersColors = filters.colors != allColors
        var counts = FindCounts()
        var foundReferences = Set<Int>()
        var visibleReferenceCounts = Array(repeating: 0, count: query.referenceCount)
        var filtered = captures
        if query.isEmpty && (filters.ratings.isEmpty || filters.colors.isEmpty) {
            filtered = []
        } else if filters.scope != .all || filtersRatings || filtersColors || !query.isEmpty {
            filtered = captures.enumerated().compactMap { index, capture in
                let id = capture.id
                let inScope = (!filters.scope.filtersByTag || (marks[id]?.picked == true) == (filters.scope == .picks))
                    && (filters.scope != .selected || filters.selectedIDs.contains(id))
                    && (!filtersRatings || matchesRating(ratings[id], in: filters.ratings))
                    && (!filtersColors || matchesColor(labels[id], local: marks[id]?.label ?? .none,
                                                      isKnown: knownLabelIDs.contains(id), in: filters.colors))
                guard let names else { return inScope ? capture : nil }
                let filename = names[index]
                if query.referenceCount > 0 {
                    let references = query.matchingReferenceIndices(filename)
                    guard !references.isEmpty else { return nil }
                    foundReferences.formUnion(references)
                    if inScope {
                        for reference in references { visibleReferenceCounts[reference] += 1 }
                    }
                } else if !query.matches(filename) { return nil }
                if !inScope { counts.filtered += 1 }
                return inScope ? capture : nil
            }
        }
        counts.missing = query.referenceCount - foundReferences.count
        counts.ambiguous = visibleReferenceCounts.count { $0 > 1 }

        switch sort {
        case .filename: break
        case .captured, .modified:
            filtered.sort { lhs, rhs in
                let a = sort == .captured ? dates[lhs.id] ?? lhs.primary.created ?? lhs.primary.modified : lhs.primary.modified
                let b = sort == .captured ? dates[rhs.id] ?? rhs.primary.created ?? rhs.primary.modified : rhs.primary.modified
                if a == b { return lhs.filename.localizedStandardCompare(rhs.filename) == .orderedAscending }
                return (a ?? .distantPast) < (b ?? .distantPast)
            }
        case .colorClass:
            filtered = LocalLabel.capturesByClass(filtered, labels: labels, marks: marks)
        case .rating:
            filtered.sort { lhs, rhs in
                let a = ratings[lhs.id] ?? 0
                let b = ratings[rhs.id] ?? 0
                if a == b { return lhs.filename.localizedStandardCompare(rhs.filename) == .orderedAscending }
                return a > b
            }
        case .arrangement, .custom:
            filtered = orderCaptures(filtered, by: orderedIDs)
        }
        if reverse { filtered.reverse() }
        return Self(captures: filtered, findCounts: counts)
    }

    static func matchesRating(_ rating: Int?, in enabled: Set<Int>) -> Bool {
        rating.map(enabled.contains) == true
    }

    static func matchesColor(_ portable: String?, local: LocalLabel, isKnown: Bool, in enabled: Set<LocalLabel>) -> Bool {
        if let portable { return LocalLabel.matchingPortableLabel(portable).map(enabled.contains) == true }
        return isKnown && enabled.contains(local)
    }

    private static func orderCaptures(_ captures: [PhotoCapture], by ids: [String]) -> [PhotoCapture] {
        guard !captures.isEmpty, !ids.isEmpty else { return captures }
        var remaining = [String: PhotoCapture](minimumCapacity: captures.count)
        for capture in captures { remaining[capture.id] = capture }
        let ordered = ids.compactMap { remaining.removeValue(forKey: $0) }
        return remaining.isEmpty ? ordered : ordered + captures.filter { remaining[$0.id] != nil }
    }
}
