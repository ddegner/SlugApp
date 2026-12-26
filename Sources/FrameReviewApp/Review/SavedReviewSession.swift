import AppKit
import Darwin
import Foundation
import FrameReviewCore
import Observation
import OSLog

struct ReviewPosition: Codable, Equatable {
    var captureID: String
    let index: Int

    func following(_ remapID: (String) -> String?) -> Self? {
        remapID(captureID).map { Self(captureID: $0, index: index) }
    }
}

struct SavedReviewSession: Codable, Equatable {
    let folderPath: String
    let scope: ReviewScope
    let sort: ReviewSort
    let customSortSlot: Int?
    let reverse: Bool
    let enabledRatings: Set<Int>
    let enabledColors: Set<LocalLabel>
    let query: String
    let position: ReviewPosition?
    let selectedIDs: Set<String>?
    let findSelectsMatches: Bool
    let referenceID: String?
    let viewportY: Double?
    var images: [String: ReviewImageReference] = [:]

    private enum CodingKeys: String, CodingKey {
        case folderPath, scope, sort, reverse, enabledRatings, enabledColors, query, position, selectedIDs, customSortSlot
        case minimumRating, label, findSelectsMatches, referenceID, viewportY, images
    }

    init(
        folderPath: String, scope: ReviewScope, sort: ReviewSort, reverse: Bool,
        enabledRatings: Set<Int>, enabledColors: Set<LocalLabel>, query: String,
        position: ReviewPosition?, selectedIDs: Set<String>?, customSortSlot: Int? = nil,
        findSelectsMatches: Bool = false, referenceID: String? = nil, viewportY: Double? = nil
    ) {
        self.folderPath = folderPath
        self.scope = scope
        self.sort = sort
        self.customSortSlot = customSortSlot
        self.reverse = reverse
        self.enabledRatings = enabledRatings.intersection(ReviewTab.allRatings)
        self.enabledColors = enabledColors
        self.query = query
        self.position = position
        self.selectedIDs = selectedIDs
        self.findSelectsMatches = findSelectsMatches
        self.referenceID = referenceID
        self.viewportY = viewportY.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let ratings: Set<Int>
        if let stored = try values.decodeIfPresent(Set<Int>.self, forKey: .enabledRatings) {
            ratings = stored
        } else {
            let minimum = try values.decodeIfPresent(Int.self, forKey: .minimumRating) ?? 0
            ratings = Set(min(5, max(0, minimum))...5)
        }
        let colors: Set<LocalLabel>
        if let stored = try values.decodeIfPresent(Set<LocalLabel>.self, forKey: .enabledColors) {
            colors = stored
        } else if let label = try values.decodeIfPresent(LocalLabel.self, forKey: .label) {
            colors = [label]
        } else {
            colors = ReviewTab.allColors
        }
        try self.init(
            folderPath: values.decode(String.self, forKey: .folderPath),
            scope: values.decode(ReviewScope.self, forKey: .scope),
            sort: values.decode(ReviewSort.self, forKey: .sort),
            reverse: values.decode(Bool.self, forKey: .reverse),
            enabledRatings: ratings, enabledColors: colors,
            query: values.decode(String.self, forKey: .query),
            position: values.decodeIfPresent(ReviewPosition.self, forKey: .position),
            selectedIDs: values.decodeIfPresent(Set<String>.self, forKey: .selectedIDs),
            customSortSlot: values.decodeIfPresent(Int.self, forKey: .customSortSlot),
            findSelectsMatches: values.decodeIfPresent(Bool.self, forKey: .findSelectsMatches) ?? false,
            referenceID: values.decodeIfPresent(String.self, forKey: .referenceID),
            viewportY: values.decodeIfPresent(Double.self, forKey: .viewportY)
        )
        images = try values.decodeIfPresent([String: ReviewImageReference].self, forKey: .images) ?? [:]
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(folderPath, forKey: .folderPath)
        try values.encode(scope, forKey: .scope)
        try values.encode(sort, forKey: .sort)
        try values.encodeIfPresent(customSortSlot, forKey: .customSortSlot)
        try values.encode(reverse, forKey: .reverse)
        try values.encode(enabledRatings.sorted(), forKey: .enabledRatings)
        try values.encode(LocalLabel.allCases.filter(enabledColors.contains), forKey: .enabledColors)
        try values.encode(query, forKey: .query)
        try values.encodeIfPresent(position, forKey: .position)
        try values.encodeIfPresent(selectedIDs, forKey: .selectedIDs)
        if findSelectsMatches { try values.encode(true, forKey: .findSelectsMatches) }
        try values.encodeIfPresent(referenceID, forKey: .referenceID)
        try values.encodeIfPresent(viewportY, forKey: .viewportY)
        if !images.isEmpty { try values.encode(images, forKey: .images) }
    }
}
