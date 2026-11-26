import Foundation
import Testing
@testable import FrameReviewApp

struct ReviewArrangementTests {
    @Test func initialOrderSurvivesPersistenceAndAnIncompleteScan() throws {
        let captures = [capture("C"), capture("A"), capture("B")]
        let arrangement = ReviewArrangement(captures: captures)
        let data = try JSONEncoder().encode(arrangement)
        var reopened = try JSONDecoder().decode(ReviewArrangement.self, from: data)

        #expect(reopened.orderedIDs(in: [capture("A"), capture("D")]) == ["A", "D"])
        #expect(reopened == arrangement)
        #expect(reopened.reconcile(with: captures.reversed() + [capture("D")]) == ["C", "A", "B", "D"])
        #expect(reopened.reconcile(with: [capture("A"), capture("B"), capture("D"), capture("E")])
            == ["A", "B", "D", "E"])
        #expect(reopened.reconcile(with: [capture("A"), capture("B"), capture("C"), capture("D"), capture("E")])
            == ["C", "A", "B", "D", "E"])
    }

    @Test func renameAndCompanionArrivalPreserveIdentityButReplacementAppends() {
        let original = Capture(id: "original", imageIdentities: ["stable-raster"])
        var arrangement = ReviewArrangement(captures: [capture("C"), original, capture("A")])
        let renamed = Capture(id: "renamed", imageIdentities: ["stable-raster", "new-raw"])
        let replacement = capture("original")
        #expect(arrangement.reconcile(with: [capture("A"), replacement, capture("C"), renamed])
            == ["C", "renamed", "A", "original"])
        let rawOnly = Capture(id: "renamed", imageIdentities: ["new-raw"])
        #expect(arrangement.reconcile(with: [capture("A"), replacement, capture("C"), rawOnly])
            == ["C", "renamed", "A", "original"])
    }

    @Test func preservesAFormerSlotIfAnAbsentPhotoReturnsBesideItsReplacement() {
        let absent = Capture(id: "A", imageIdentities: ["old"])
        let replacement = Capture(id: "A", imageIdentities: ["replacement"])
        let returned = Capture(id: "renamed", imageIdentities: ["old"])
        var arrangement = ReviewArrangement(captures: [absent, capture("B")])

        #expect(arrangement.reconcile(with: [replacement, capture("B")]) == ["B", "A"])
        #expect(arrangement.reconcile(with: [replacement, capture("B"), returned]) == ["renamed", "B", "A"])
    }

    @Test func splitsDoNotInheritAnAmbiguousPriorPosition() {
        let paired = Capture(id: "paired", imageIdentities: ["raw", "raster"])
        let raw = Capture(id: "split-raw", imageIdentities: ["raw"])
        let raster = Capture(id: "split-raster", imageIdentities: ["raster"])
        var arrangement = ReviewArrangement(captures: [paired, capture("C")])

        #expect(arrangement.reconcile(with: [raw, raster, capture("C")]) == ["C", "split-raw", "split-raster"])
        #expect(arrangement.reconcile(with: [raster, raw, capture("C")]) == ["C", "split-raw", "split-raster"])
    }

    @Test func movesSelectedFramesTogetherWithAFilter() {
        let captures = ["A", "X", "B", "Y", "C", "Z", "D", "W"].map(capture)
        var arrangement = ReviewArrangement(captures: captures)

        #expect(arrangement.move(["B", "D", "Y"], to: 1, visible: ["A", "B", "C", "D"],
                                 captures: captures, reversed: false) == ["A", "X", "Y", "B", "D", "C", "Z", "W"])
        #expect(arrangement.orderedIDs(in: captures) == ["A", "X", "Y", "B", "D", "C", "Z", "W"])
    }

    @Test func reverseDropUsesTheDisplayedEdgeAndPreservesTheSelectedOrder() {
        let captures = ["A", "X", "B", "Y", "C", "Z", "D", "W"].map(capture)
        var arrangement = ReviewArrangement(captures: captures)

        let moved = arrangement.move(["A", "C"], to: 0, visible: ["D", "C", "B", "A"],
                                     captures: captures, reversed: true)
        #expect(moved == ["X", "B", "Y", "Z", "D", "A", "C", "W"])
        #expect(moved?.reversed().filter(["A", "B", "C", "D"].contains) == ["C", "A", "D", "B"])
    }

    @Test func unchangedOrStaleDropDoesNotRewriteHiddenOrder() {
        let captures = ["A", "X", "B", "Y", "C"].map(capture)
        var arrangement = ReviewArrangement(captures: captures)
        let original = arrangement

        #expect(arrangement.move(["B"], to: 1, visible: ["A", "B", "C"],
                                 captures: captures, reversed: false) == nil)
        #expect(arrangement.move(["B"], to: 0, visible: ["C", "A", "B"],
                                 captures: captures, reversed: false) == nil)
        #expect(arrangement.move(["B"], to: 4, visible: ["A", "B", "C"],
                                 captures: captures, reversed: false) == nil)
        #expect(arrangement == original)
    }

    private typealias Capture = ReviewArrangement.Capture

    private func capture(_ id: String) -> Capture {
        Capture(id: id, imageIdentities: [id])
    }
}
