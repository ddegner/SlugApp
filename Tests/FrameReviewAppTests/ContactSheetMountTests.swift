import AppKit
import Testing
@testable import FrameReviewApp

@MainActor
struct ContactSheetMountTests {
    private let grid = ContactSheetZoomSizing(width: 944).grid(forPreference: 174)

    private func bracketCount(_ path: CGPath) -> Int {
        var count = 0
        path.applyWithBlock { if $0.pointee.type == .moveToPoint { count += 1 } }
        return count
    }

    @Test func adjacentSelectionsShareAnOversizedMount() throws {
        try #require(grid.columns == 5)
        for indices: Set<Int> in [[0], [0, 1, 2], [4, 9, 14], [0, 1, 5, 6]] {
            let paths = ContactSheetMounts.paths(grid: grid, rows: 0..<3, selected: indices)
            #expect(bracketCount(paths.brackets) == 4)
            let box = paths.fill.boundingBoxOfPath
            #expect(paths.fill.contains(CGPoint(x: box.midX, y: box.midY + 0.25)))
            for index in indices {
                #expect(box.contains(grid.frame(at: index).insetBy(dx: -2, dy: -2)))
            }
        }
    }

    @Test func gapsDiagonalsAndLineBreaksKeepSeparateCorners() {
        for indices: Set<Int> in [[0, 2], [0, 6], [4, 5], [4, 14]] {
            let paths = ContactSheetMounts.paths(grid: grid, rows: 0..<3, selected: indices)
            #expect(bracketCount(paths.brackets) == 8)
            let box = paths.fill.boundingBoxOfPath
            #expect(!paths.fill.contains(CGPoint(x: box.midX, y: box.midY)))
        }
        let ell = ContactSheetMounts.paths(grid: grid, rows: 0..<2, selected: [0, 1, 5])
        #expect(bracketCount(ell.brackets) == 5)
        let missing = grid.frame(at: 6)
        #expect(!ell.fill.contains(CGPoint(x: missing.midX, y: missing.midY)))
    }

    @Test func reflowJoinsNewNeighborsWithoutASelectionChange() throws {
        let mounts = ContactSheetMounts()
        let ids = (0..<10).map(String.init)
        let narrower = ContactSheetZoomSizing(width: 760).grid(forPreference: 174)
        try #require(grid.columns == 5 && narrower.columns == 4)
        let corners = try #require(mounts.layer?.sublayers?.last as? CAShapeLayer)
        for layout in [grid, narrower, grid] {
            let viewport = CGRect(x: 0, y: 0, width: layout.viewportWidth, height: 540)
            mounts.update(grid: layout, viewport: viewport, ids: ids, selection: ["0", "4"], force: false)
            let path = try #require(corners.path)
            #expect(bracketCount(path) == (layout.columns == 4 ? 4 : 8))
        }
    }

    @Test func scrollingDoesNotCapASelectionThatContinuesOffscreen() throws {
        let ids = (0..<10_000).map(String.init)
        let mounts = ContactSheetMounts()
        let selection = Set(ids)
        let layers = try #require(mounts.layer?.sublayers?.compactMap { $0 as? CAShapeLayer })
        try #require(layers.count == 2)
        for row in [0, 45, 1998] {
            let viewport = CGRect(x: 0, y: grid.y(of: row), width: grid.viewportWidth, height: 340)
            mounts.update(grid: grid, viewport: viewport, ids: ids, selection: selection, force: false)
            let fill = try #require(layers[0].path)
            let corners = try #require(layers[1].path)
            #expect(fill.boundingBoxOfPath.height <= 5 * grid.rowPitch)
            #expect(fill.boundingBoxOfPath.contains(CGPoint(x: viewport.midX, y: viewport.midY)))
            #expect(bracketCount(corners) == (row == 45 ? 0 : 2))
        }
    }

    @Test func photosShareACenterAndClearTheCaption() {
        for side: CGFloat in [96, 174, 442] {
            let geometry = PhotoTileGeometry(CGRect(x: 0, y: 0, width: side, height: side))
            let portrait = geometry.imageFrame(for: CGSize(width: 240, height: 360))
            let landscape = geometry.imageFrame(for: CGSize(width: 360, height: 240))
            #expect(abs(portrait.midY - landscape.midY) < 0.01)
            #expect(portrait.midX == landscape.midX)
            #expect(portrait.minY > 18)
            #expect(abs(portrait.width / portrait.height - 2 / 3) < 0.001)
            #expect(abs(landscape.width / landscape.height - 1.5) < 0.001)
        }
    }

    @Test func filenameHitTargetStaysPutWhenSelectingAndClearing() throws {
        let overlay = PhotoTileOverlay(frame: CGRect(x: 0, y: 0, width: 174, height: 174))
        let bitmap = try #require(overlay.bitmapImageRepForCachingDisplay(in: overlay.bounds))
        var targets = Set<CGRect>()
        for (selected, focused) in [(false, false), (false, true), (true, true), (true, false)] {
            overlay.metadata = .init(filename: "20261115_Editorial_1024.jpg", rating: 4, tagged: true,
                                     label: .red, focused: focused, selected: selected)
            overlay.cacheDisplay(in: overlay.bounds, to: bitmap)
            targets.insert(try #require(overlay.filenameHitFrame))
        }
        #expect(targets.count == 1)
    }

    @Test func filenameMeasurementsFollowTileReuseAndRatingChanges() throws {
        let overlay = PhotoTileOverlay(frame: CGRect(x: 0, y: 0, width: 174, height: 174))
        let bitmap = try #require(overlay.bitmapImageRepForCachingDisplay(in: overlay.bounds))
        func hit(_ name: String, rating: Int = 0) throws -> CGRect {
            overlay.metadata = .init(filename: name, rating: rating, tagged: false, label: nil,
                                     focused: false, selected: false)
            overlay.cacheDisplay(in: overlay.bounds, to: bitmap)
            return try #require(overlay.filenameHitFrame)
        }

        let short = try hit("É_2.jpg")
        let name = "20261216_Degner_Photo_1024.jpg"
        let long = try hit(name)
        let rated = try hit(name, rating: 5)
        #expect(short.width < long.width)
        #expect(rated.width < long.width)
        #expect(rated.minY == long.minY)
        #expect(try hit(name) == long)
        #expect(try hit("É_2.jpg") == short)
    }
}
