import Foundation
import Testing
@testable import FrameReviewApp

struct SurveyDragTests {
    private let size = CGSize(width: 1200, height: 800)
    private let ids = ["a", "b", "c", "d", "e", "f"]

    private func drag(_ id: String, selected: Set<String> = [], counts: [Int] = [3, 3]) throws -> SurveyDrag {
        let tiles = SurveyLayout.frames(aspects: Array(repeating: 1.5, count: ids.count), in: size, rowCounts: counts)
        return try #require(SurveyDrag(ids: ids, tiles: tiles, size: size, grabbed: id, selection: selected))
    }

    @Test(arguments: LightTableOrientation.allCases)
    func oneBoundaryOffersThreeDistinctDrops(_ orientation: LightTableOrientation) throws {
        let canvas = orientation.transpose(size)
        let aspect: CGFloat = orientation == .columns ? 2.0 / 3 : 1.5
        let tiles = SurveyLayout.frames(aspects: Array(repeating: aspect, count: ids.count), in: canvas,
                                        rowCounts: [3, 3], orientation: orientation)
        let move = try #require(SurveyDrag(ids: ids, tiles: tiles, size: canvas, grabbed: "a",
                                           selection: [], orientation: orientation))
        let last = orientation.transpose(tiles[2]), next = orientation.transpose(tiles[3])
        let end = try #require(move.target(at: orientation.transpose(CGPoint(x: size.width - 5, y: last.midY))))
        let beginning = try #require(move.target(at: orientation.transpose(CGPoint(x: 5, y: next.midY))))
        let between = try #require(move.target(at: orientation.transpose(CGPoint(x: 600, y: (last.maxY + next.minY) / 2))))
        #expect(end.rows == [["b", "c", "a"], ["d", "e", "f"]])
        #expect(beginning.rows == [["b", "c"], ["a", "d", "e", "f"]])
        #expect(between.rows == [["b", "c"], ["a"], ["d", "e", "f"]])
        #expect(!end.createsGroup && !beginning.createsGroup && between.createsGroup)
        let divider = orientation.transpose(between.indicator)
        #expect(divider.minY > last.maxY && divider.maxY < next.minY)
        #expect(orientation.transpose(end.indicator).minX > last.maxX)
        #expect(orientation.transpose(beginning.indicator).maxX < next.minX)
    }

    @Test func dropAcrossTheBreakCanChangeOnlyTheGrouping() throws {
        let move = try drag("d")
        let end = try #require(move.target(at: CGPoint(x: size.width - 1, y: move.tiles[0].midY)))
        #expect(end.rows == [["a", "b", "c", "d"], ["e", "f"]])
        #expect(end.rows.flatMap { $0 } == ids)
        let moveBack = try drag("d", counts: [4, 2])
        let beginning = try #require(moveBack.target(at: CGPoint(x: 1, y: moveBack.tiles[5].midY)))
        #expect(beginning.rows == [["a", "b", "c"], ["d", "e", "f"]])
    }

    @Test func edgesCreateRowsAndSinglePhotoRowsCanBeMerged() throws {
        let move = try drag("c")
        for x in [1.0, 600, 1199] {
            let first = try #require(move.target(at: CGPoint(x: x, y: 1)))
            let last = try #require(move.target(at: CGPoint(x: x, y: size.height - 1)))
            #expect(first.rows == [["c"], ["a", "b"], ["d", "e", "f"]])
            #expect(last.rows == [["a", "b"], ["d", "e", "f"], ["c"]])
            #expect(first.createsGroup && last.createsGroup)
        }
        let merge = try drag("a", counts: [1, 2, 3])
        let joined = try #require(merge.target(at: CGPoint(x: 1, y: merge.tiles[1].midY)))
        #expect(joined.rows == [["a", "b", "c"], ["d", "e", "f"]])
        #expect(merge.target(at: .zero) == nil)
    }

    @Test func groupMovesInSurveyOrderWithoutTouchingOtherSelectedFrames() throws {
        let move = try drag("e", selected: ["e", "b", "untagged"])
        let pair = try #require(move.target(at: CGPoint(x: 92, y: 795)))
        #expect(pair.rows == [["a", "c"], ["d", "f"], ["b", "e"]])
        #expect(pair.moving == ["b", "e"])
        let insert = try #require(move.target(at: CGPoint(x: move.tiles[2].maxX, y: move.tiles[2].midY)))
        #expect(insert.rows == [["a", "c", "b", "e"], ["d", "f"]])
        #expect(try drag("d", selected: Set(ids)).moving == ["d"])
        #expect(try drag("a", selected: ["b", "c"]).moving == ["a"])
    }

    @Test func neutralDropsDoNothingAndAWholeGutterSharesOneTarget() throws {
        let move = try drag("b")
        for x in [move.tiles[1].minX, move.tiles[1].midX, move.tiles[1].maxX] {
            #expect(move.target(at: CGPoint(x: x, y: move.tiles[1].midY)) == nil)
        }
        #expect(move.target(at: CGPoint(x: -1, y: 400)) == nil)
        let a = move.tiles[3], b = move.tiles[4]
        let atGap = try #require(move.target(at: CGPoint(x: (a.maxX + b.minX) / 2, y: a.midY)))
        for x in [a.maxX - 8, a.maxX, b.minX, b.minX + 8] {
            #expect(move.target(at: CGPoint(x: x, y: a.midY)) == atGap)
        }
        #expect(atGap.rows == [["a", "c"], ["d", "b", "e", "f"]])
    }

    @Test(arguments: LightTableOrientation.allCases)
    func manualGroupsSurviveResizingAndMixedOrientations(_ orientation: LightTableOrientation) throws {
        for counts in [[4, 2], [1, 4, 1], [6], [1, 1, 1, 1, 1, 1], [2, 3, 1]] {
            for canvas in [size, CGSize(width: 500, height: 960), CGSize(width: 2280, height: 780)] {
                let ratios: [CGFloat] = [0.66, 1.7, 1.5, 0.75, 1.5, 1.4]
                let tiles = SurveyLayout.frames(aspects: ratios, in: canvas, rowCounts: counts, orientation: orientation)
                try #require(tiles.count == ratios.count)
                let rowTiles = tiles.map(orientation.transpose)
                let rowSize = orientation.transpose(canvas)
                var start = 0
                var previousBottom: CGFloat = 0
                for count in counts {
                    let line = rowTiles[start..<(start + count)]
                    #expect(line.allSatisfy { abs($0.midY - rowTiles[start].midY) < 0.001 })
                    #expect(abs(rowTiles[start].minX + rowTiles[start + count - 1].maxX - rowSize.width) < 0.001)
                    #expect(line.allSatisfy { $0.minY > previousBottom })
                    previousBottom = line.map(\.maxY).max() ?? 0
                    start += count
                }
                for (i, tile) in tiles.enumerated() {
                    #expect(CGRect(origin: .zero, size: canvas).contains(tile))
                    #expect(abs(tile.width / tile.height - ratios[i]) < 0.001)
                    #expect(!tiles.prefix(i).contains { $0.intersects(tile) })
                }
                let drag = try #require(SurveyDrag(ids: ids, tiles: tiles, size: canvas, grabbed: "a",
                                                   selection: [], orientation: orientation))
                #expect(drag.rows.map(\.count) == counts)
            }
        }
    }

    @Test(arguments: LightTableOrientation.allCases)
    func sparseGroupsUseSpareRoomWithoutOversizingTheirPhotos(_ orientation: LightTableOrientation) throws {
        let ratios: [CGFloat] = [1.5, 1.5, 4.0 / 3, 0.75, 16.0 / 9, 0.67]
        let aspects = orientation == .columns ? ratios.map { 1 / $0 } : ratios
        let canvas = orientation.transpose(CGSize(width: 1620, height: 3840))
        let tiles = SurveyLayout.frames(aspects: aspects, in: canvas, rowCounts: [3, 2, 1], orientation: orientation)
        let areas = tiles.map { $0.width * $0.height }
        let smallest = try #require(areas.min())
        let largest = try #require(areas.max())
        #expect(areas.prefix(3).allSatisfy { abs($0 / smallest - 1) < 0.0001 })
        #expect(abs(largest / smallest - 2) < 0.0001)
    }

    @Test func sparseRowsSpreadAcrossTheDisplayAndKeepASingletonCentered() {
        let canvas = CGSize(width: 2200, height: 1000)
        let tiles = SurveyLayout.frames(aspects: Array(repeating: 1.5, count: 6), in: canvas, rowCounts: [3, 2, 1])
        #expect(tiles[0].midX < canvas.width * 0.2)
        #expect(tiles[2].midX > canvas.width * 0.8)
        #expect(abs(tiles[3].midX - canvas.width / 4) < 12)
        #expect(abs(tiles[4].midX - canvas.width * 3 / 4) < 12)
        #expect(abs(tiles[5].midX - canvas.width / 2) < 0.01)
    }

    @Test func automaticRowsRebalanceForTheDisplayBeforeAnyDrag() {
        let aspects: [CGFloat] = Array(repeating: 1.5, count: 6)
        let wide = SurveyLayout.frames(aspects: aspects, in: CGSize(width: 1920, height: 1000))
        let tall = SurveyLayout.frames(aspects: aspects, in: CGSize(width: 1000, height: 1200))
        #expect(Set(wide.map(\.minY)).count == 2)
        #expect(Set(tall.map(\.minY)).count == 3)
        let seven = SurveyLayout.frames(aspects: aspects + [1.5], in: CGSize(width: 1440, height: 900))
        #expect(seven[5].minY == seven[6].minY)
    }
}

@MainActor
extension SurveyDragTests {
    private func lift(_ id: String, selected: Set<String> = [], grip: CGPoint = CGPoint(x: 0.5, y: 0.5)) throws -> SurveyLift {
        let source = try drag(id, selected: selected)
        let tile = source.tiles[try #require(ids.firstIndex(of: id))]
        let start = CGPoint(x: tile.minX + tile.width * grip.x, y: tile.minY + tile.height * grip.y)
        return try #require(SurveyLift(source: source, grabbed: id, start: start))
    }

    @Test func movingAcrossPhotosRearrangesThemBeforeRelease() throws {
        let lift = try lift("a")
        let b = lift.source.tiles[1], c = lift.source.tiles[2]
        lift.move(to: CGPoint(x: b.midX + 20, y: b.midY))
        #expect(lift.board.rows == [["b", "a", "c"], ["d", "e", "f"]])
        #expect(lift.slots["b"] == lift.source.tiles[0])
        #expect(lift.slots["a"] == b)
        lift.move(to: CGPoint(x: c.maxX, y: c.midY))
        #expect(lift.board.rows == [["b", "c", "a"], ["d", "e", "f"]])
        lift.move(to: CGPoint(x: 1, y: c.midY))
        #expect(!lift.changed)
        #expect(lift.source.ids == ids)
    }

    @Test func movingBetweenRowsReflowsEveryFrameAndLeavesTheDestinationOpen() throws {
        let lift = try lift("b")
        lift.move(to: CGPoint(x: 1199, y: 610))
        #expect(lift.board.rows == [["a", "c"], ["d", "e", "f", "b"]])
        let fitted = SurveyLayout.frames(aspects: Array(repeating: 1.5, count: 6), in: size, rowCounts: [2, 4])
        #expect(lift.board.tiles == fitted)
        for (i, id) in ids.enumerated() {
            #expect(lift.slots[id] != lift.source.tiles[i])
        }
        lift.move(to: CGPoint(x: 1100, y: size.height))
        #expect(lift.board.rows == [["a", "c"], ["d", "e", "f"], ["b"]])
        lift.move(to: CGPoint(x: 80, y: -5))
        #expect(lift.board.rows == [["b"], ["a", "c"], ["d", "e", "f"]])
        let visible = try #require(lift.slots["e"])
        lift.move(to: CGPoint(x: visible.minX, y: visible.midY))
        #expect(lift.board.rows == [["a", "c"], ["d", "b", "e", "f"]])
    }

    @Test func aCornerGripStaysUnderThePointerAndAStackKeepsFolderOrder() throws {
        let grip = CGPoint(x: 0.87, y: 0.17)
        let lift = try lift("e", selected: ["b", "e", "filtered"], grip: grip)
        let source = lift.source.tiles[4]
        lift.move(to: CGPoint(x: lift.point.x + 9, y: lift.point.y - 1))
        #expect(!lift.changed)
        #expect(lift.depth == ["e": 0, "b": 1])
        lift.move(to: CGPoint(x: 820, y: 80))
        let pickup = lift.pickupFrame(source.size, depth: 0)
        let movement = lift.translation(of: pickup)
        let frame = pickup.offsetBy(dx: movement.width, dy: movement.height)
        #expect(abs(frame.minX + frame.width * grip.x - lift.point.x) < 0.001)
        #expect(abs(frame.minY + frame.height * grip.y - lift.point.y) < 0.001)
        #expect(abs(frame.width / frame.height - 1.5) < 0.0001)
        #expect(lift.board.rows == [["b", "e"], ["a", "c"], ["d", "f"]])
        let settled = lift.board.rows
        lift.move(to: CGPoint(x: 820, y: 3))
        for i in 0..<20 {
            lift.move(to: CGPoint(x: 820 + (i % 8), y: 5))
            #expect(lift.board.rows == settled)
        }
    }

    @Test func crossingAGutterPausingAndDroppingThereHaveSeparateOutcomes() async throws {
        let cross = try lift("a")
        let gap = CGPoint(x: 590, y: size.height / 2)
        cross.move(to: gap)
        #expect(cross.pendingRow != nil && !cross.changed)
        cross.move(to: CGPoint(x: 30, y: 630))
        #expect(cross.pendingRow == nil)
        let pause = try lift("c")
        pause.move(to: gap)
        let release = try lift("c")
        release.move(to: gap)
        release.acceptPending()
        #expect(release.board.rows == [["a", "b"], ["c"], ["d", "e", "f"]])
        let cancel = try lift("b")
        cancel.move(to: gap)
        cancel.clearPending()
        let deadline = ContinuousClock.now + .seconds(2)
        while pause.pendingRow != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(cross.board.rows == [["b", "c"], ["a", "d", "e", "f"]])
        #expect(pause.board.rows == release.board.rows)
        #expect(pause.pendingRow == nil)
        #expect(!cancel.changed)
    }

    @Test(arguments: LightTableOrientation.allCases)
    func aStraightDragDoesNotBounceBetweenGroupsAsTheyResize(_ orientation: LightTableOrientation) throws {
        // Drag through the next mixed-size group to the edge, then reverse direction.
        let size = CGSize(width: 1280, height: 800)
        let aspects: [CGFloat] = [4.0/3, 1.5, 1.5, 0.75, 16.0/9, 0.67]
        let canvas = orientation.transpose(size)
        let ratios = orientation == .columns ? aspects.map { 1 / $0 } : aspects
        let tiles = SurveyLayout.frames(aspects: ratios, in: canvas, rowCounts: [4, 2], orientation: orientation)
        let source = try #require(SurveyDrag(ids: ids, tiles: tiles, size: canvas, grabbed: "c",
                                             selection: [], orientation: orientation))
        let start = orientation.transpose(CGPoint(x: tiles[2].midX, y: tiles[2].midY))
        for steps in [25, 49, 95, 160] {
            let lift = try #require(SurveyLift(source: source, grabbed: "c", start: orientation.transpose(start)))
            var positions = [0]
            func move(_ i: Int) throws {
                let t = (1 - cos(.pi * Double(i) / Double(steps))) / 2
                lift.move(to: orientation.transpose(
                    CGPoint(x: start.x + t * (550 - start.x), y: start.y + t * (size.height - 2 - start.y))
                ))
                let row = try #require(lift.board.rows.firstIndex { $0.contains("c") })
                if positions.last != row { positions.append(row) }
            }
            for i in 1...steps { try move(i) }
            #expect(positions == [0, 1, 2])
            for i in (0..<steps).reversed() { try move(i) }
            #expect(positions == [0, 1, 2, 1, 0])
        }
    }

    @Test func reachingTheScreenEdgesKeepsTheWholePhotoInSight() throws {
        let lift = try lift("d", grip: CGPoint(x: 0.05, y: 0.88))
        let frame = lift.pickupFrame(lift.source.tiles[3].size, depth: 0)
        for x in [0.0, 600.0, 1200.0] {
            for y in [0.0, 400.0, 800.0] {
                lift.move(to: CGPoint(x: x, y: y))
                let travel = lift.translation(of: frame)
                let held = frame.offsetBy(dx: travel.width, dy: travel.height)
                #expect(CGRect(origin: .zero, size: size).insetBy(dx: -0.001, dy: -0.001).contains(held))
                #expect(held.insetBy(dx: -0.001, dy: -0.001).contains(lift.point))
            }
        }
        lift.clearPending()
    }

    @Test func returningToTheGripRestoresAllOriginalSlotsIncludingASeparatedGroup() throws {
        let lift = try lift("b", selected: ["b", "e"])
        let start = lift.point, slots = lift.slots
        lift.move(to: CGPoint(x: 177, y: 1))
        #expect(lift.changed)
        lift.move(to: start)
        #expect(!lift.changed && lift.pendingRow == nil)
        #expect(lift.slots == slots)
        #expect(lift.board.ids == ids)
    }

    @Test func leavingTheGutterBeforeTheDelayCancelsTheProposedRow() async throws {
        let lift = try lift("b")
        let start = lift.point
        lift.move(to: CGPoint(x: 600, y: size.height / 2))
        #expect(lift.pendingRow != nil)
        lift.move(to: start)
        #expect(lift.pendingRow == nil)
        try await Task.sleep(for: .milliseconds(140))
        #expect(!lift.changed)
    }

    @Test func quickDropIntoAGapStillWorksAsTheSourceRowCollapses() async throws {
        let aspects: [CGFloat] = [1.5, 1.333, 1.5, 0.75, 1.777, 0.667]
        let tiles = SurveyLayout.frames(aspects: aspects, in: size, rowCounts: [1, 3, 2])
        let source = try #require(SurveyDrag(ids: ids, tiles: tiles, size: size, grabbed: "a", selection: []))
        let start = CGPoint(x: tiles[0].midX, y: tiles[0].midY)
        let bottom = try #require(tiles[1...3].map(\.maxY).max())
        let top = try #require(tiles[4...5].map(\.minY).min())
        let gap = CGPoint(x: 550, y: (bottom + top) / 2)
        func crossMiddle() throws -> SurveyLift {
            let lift = try #require(SurveyLift(source: source, grabbed: "a", start: start))
            lift.move(to: CGPoint(x: 550, y: tiles[2].midY))
            #expect(lift.board.rows.count == 2)
            return lift
        }
        let fast = try crossMiddle()
        fast.move(to: gap)
        fast.acceptPending()
        #expect(fast.board.rows == [["b", "c", "d"], ["a"], ["e", "f"]])
        let slow = try crossMiddle()
        try await Task.sleep(for: .milliseconds(280))
        slow.move(to: gap)
        slow.acceptPending()
        #expect(slow.board.rows == [["b", "c", "d"], ["e", "a", "f"]])
    }
}
