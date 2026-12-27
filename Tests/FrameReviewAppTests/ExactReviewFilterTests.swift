import AppKit
import Foundation
import FrameReviewCore
import Testing
@testable import FrameReviewApp

@MainActor
struct ExactReviewFilterTests {
    @Test func legacyFiltersMigrateWithoutChangingTheirMembership() throws {
        let data = try sessionJSON(filters: ["minimumRating": 3, "label": "None"])
        let session = try JSONDecoder().decode(SavedReviewSession.self, from: data)
        #expect(session.enabledRatings == [3, 4, 5])
        #expect(session.enabledColors == [.none])
        #expect(session.query == "sample")
        #expect(session.reverse)

        let unrestricted = try JSONDecoder().decode(
            SavedReviewSession.self, from: sessionJSON(filters: ["minimumRating": 0])
        )
        #expect(unrestricted.enabledRatings == ReviewTab.allRatings)
        #expect(unrestricted.enabledColors == ReviewTab.allColors)
    }

    @Test func newEmptyGroupsTakePrecedenceAndRoundTrip() throws {
        let initial = try JSONDecoder().decode(
            SavedReviewSession.self,
            from: sessionJSON(filters: ["enabledRatings": [], "enabledColors": [], "minimumRating": 4, "label": "Red"])
        )
        #expect(initial.enabledRatings.isEmpty)
        #expect(initial.enabledColors.isEmpty)
        let encoded = try JSONEncoder().encode(initial)
        let object = try JSONSerialization.jsonObject(with: encoded)
        let schema = try #require(object as? [String: Any])
        #expect(schema["minimumRating"] == nil)
        #expect(schema["label"] == nil)
        #expect(try JSONDecoder().decode(SavedReviewSession.self, from: encoded) == initial)
    }

    @Test func keyboardCommandsNameExactChoicesAndPreserveBindings() {
        let f3 = String(UnicodeScalar(NSF3FunctionKey)!)
        let f9 = String(UnicodeScalar(NSF9FunctionKey)!)
        #expect(ReviewFilterCommand(key: f3, modifiers: [.command, .shift]) == .rating(3))
        #expect(ReviewFilterCommand(key: f3, modifiers: [.command, .control]) == .label(.amber))
        #expect(ReviewFilterCommand(key: f9, modifiers: [.command, .control]) == .label(.none))
        #expect(ReviewFilterCommand.rating(3).title == "3 Stars")
        #expect(ReviewFilterCommand.label(.none).title == "No Color")
        #expect(ReviewFilterCommand.allColors.title == "All Colors")
        #expect(ReviewFilterCommand.rating(0).functionKey == nil)
        #expect(ReviewFilterCommand.allRatings.functionKey == nil)
        #expect(ReviewFilterCommand.allColors.functionKey == nil)
    }

    @Test func visiblePhotosUseUnionWithinEachGroupAndIntersectionAcrossGroups() async throws {
        let folder = testTemporaryDirectory.appending(
            path: "frame-review-exact-filters-" + UUID().uuidString, directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let names = ["A-Red", "B-Purple", "C-Local", "D-Unlabeled", "E-Cleared", "F-Custom", "G-Unread", "H-Four"]
        for name in names { try Data([1]).write(to: folder.appending(path: "\(name).jpg")) }
        var captures: [PhotoCapture] = []
        for try await batch in PhotoLibrary.scan(folder) where batch.isComplete { captures = batch.captures }
        try #require(captures.count == names.count)
        let ids = captures.map(\.id)
        let marks: [String: LocalMark] = [
            ids[2]: LocalMark(picked: false, label: .red),
            ids[4]: LocalMark(picked: false, label: .red),
            ids[5]: LocalMark(picked: false, label: .red),
        ]
        let ratings = [ids[0]: 2, ids[1]: 5, ids[2]: 2, ids[3]: 0, ids[4]: 2, ids[5]: 2, ids[7]: 4]
        var labels = [ids[0]: "red", ids[1]: "ViOlEt", ids[4]: "", ids[5]: "Client green", ids[6]: "Red", ids[7]: "Red"]
            .mapValues { KnownLabel(portable: $0) }
        let tab = ReviewTab(lease: FolderLease(folder))
        tab.isLoading = false
        tab.replaceCaptures(captures, complete: true, marks: marks, ratings: ratings, labels: labels)
        #expect(tab.visible.map(\.id) == ids)

        tab.enabledRatings = [2, 5]
        tab.enabledColors = [.red, .violet]
        labels[ids[2]] = KnownLabel(portable: nil)
        tab.updateVisible(marks: marks, ratings: ratings, labels: labels)
        #expect(tab.visible.map(\.id) == [ids[0], ids[1], ids[2]])
        #expect(tab.filterSummary == "2 Stars, 5 Stars · Red, Purple")

        tab.enabledRatings = [0, 2]
        tab.enabledColors = [.none]
        labels[ids[3]] = KnownLabel(portable: nil)
        tab.updateVisible(marks: marks, ratings: ratings, labels: labels)
        #expect(tab.visible.map(\.id) == [ids[3], ids[4]])

        tab.enabledRatings = []
        tab.updateVisible(marks: marks, ratings: ratings, labels: labels)
        #expect(tab.visible.isEmpty)
        #expect(tab.hasRatingFilter)
        #expect(tab.ratingFilterSummary == "No Ratings Shown")
    }

    private func sessionJSON(filters: [String: Any]) throws -> Data {
        let base: [String: Any] = [
            "folderPath": "/tmp/Test", "scope": ReviewScope.all.rawValue, "sort": ReviewSort.filename.rawValue,
            "reverse": true, "query": "sample",
        ]
        return try JSONSerialization.data(withJSONObject: base.merging(filters) { _, filter in filter })
    }
}
