import Foundation
import Testing
@testable import FrameReviewApp

struct ArrangementDropTargetTests {
    private let tiles = [
        (index: 0, frame: CGRect(x: 6, y: 6, width: 78, height: 103)),
        (index: 1, frame: CGRect(x: 90, y: 6, width: 134, height: 103)),
        (index: 2, frame: CGRect(x: 6, y: 115, width: 100, height: 81)),
        (index: 3, frame: CGRect(x: 112, y: 115, width: 88, height: 81)),
    ]

    @Test func bothTileHalvesAndTheGutterUseTheSameSlot() throws {
        let rightOfFirst = try #require(target(x: 79, y: 20))
        let gutter = try #require(target(x: 87, y: 65))
        let leftOfSecond = try #require(target(x: 96, y: 72))
        #expect(rightOfFirst == gutter)
        #expect(leftOfSecond == gutter)
        #expect(gutter.boundary == 1)
        #expect(gutter.indicator == CGRect(x: 85.5, y: 10, width: 3, height: 95))
    }

    @Test func aRowBoundaryHasAnIndicatorAtEitherEdge() throws {
        let afterFirstRow = try #require(target(x: 227, y: 48))
        let beforeSecondRow = try #require(target(x: 4, y: 120))
        #expect(afterFirstRow.boundary == 2)
        #expect(beforeSecondRow.boundary == 2)
        #expect(afterFirstRow.indicator.midX == 227)
        #expect(beforeSecondRow.indicator.midX == 3)
        #expect(afterFirstRow.indicator.minY < beforeSecondRow.indicator.minY)
    }

    @Test func verticalDistanceChoosesTheRowAndTheTwoEndsRemainReachable() {
        #expect(target(x: 3, y: 7)?.boundary == 0)
        #expect(target(x: 217, y: 117)?.boundary == 4)
        #expect(target(x: 217, y: 111)?.boundary == 2)
        #expect(ArrangementDropTarget(point: .zero, tiles: []) == nil)
    }

    private func target(x: CGFloat, y: CGFloat) -> ArrangementDropTarget? {
        ArrangementDropTarget(point: CGPoint(x: x, y: y), tiles: tiles)
    }
}
