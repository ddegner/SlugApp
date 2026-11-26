import CoreGraphics
import Testing
@testable import FrameReviewApp

struct OriginalAspectLayoutTests {
    @Test func thumbnailPinchAccumulatesInputUntilTheSliderChanges() {
        var pinch = ContactSheetThumbnailPinch(width: 176)
        #expect(pinch.resize(by: 0.02, displayedWidth: 176) == nil)
        #expect(pinch.resize(by: 0.02, displayedWidth: 176) == 190)
        #expect(pinch.resize(by: 0.02, displayedWidth: 190) == nil)
        #expect(pinch.resize(by: 0.06, displayedWidth: 190) == 204)
        #expect(pinch.resize(by: 0, displayedWidth: 204) == nil)
    }

    @Test func thumbnailPinchClampsAndCanReverseAtBothSliderLimits() {
        let range = ReviewPreferences.thumbnailSizeRange
        var pinch = ContactSheetThumbnailPinch(width: 176)
        #expect(pinch.resize(by: 5, displayedWidth: 176) == range.upperBound)
        #expect(pinch.resize(by: 0.1, displayedWidth: range.upperBound) == nil)
        #expect(pinch.resize(by: -0.1, displayedWidth: range.upperBound) == 288)
        #expect(pinch.resize(by: -5, displayedWidth: 288) == range.lowerBound)
        #expect(pinch.resize(by: -0.1, displayedWidth: range.lowerBound) == nil)
        #expect(pinch.resize(by: 0.08, displayedWidth: range.lowerBound) == 120)
        #expect(pinch.resize(by: .infinity, displayedWidth: 120) == nil)

        var existingDefault = ContactSheetThumbnailPinch(width: 174)
        #expect(existingDefault.resize(by: 0.001, displayedWidth: 174) == nil)
    }

    @Test func completeRowsAreJustifiedAndTheLastRowKeepsItsNaturalSize() {
        let geometry = OriginalAspectGeometry(itemCount: 3, viewportExtent: 300, preferredWidth: 174, filmstrip: false) { _ in nil }
        let frames = geometry.frames
        #expect(frames.count == 3)
        #expect(frames[0].minY == frames[1].minY)
        #expect(frames[2].minY > frames[1].maxY)
        #expect(abs(frames[1].maxX - 294) < 0.01)
        #expect(frames[2].width == 174)
        #expect(geometry.contentSize == CGSize(width: 300, height: frames[2].maxY + 6))
    }

    @Test func filmstripUsesOneHeightAndOriginalRatiosWithBoundedExtremes() {
        let ratios: [CGFloat] = [1.5, 2.0 / 3.0, .nan, 100, 0.01]
        let geometry = OriginalAspectGeometry(itemCount: 5, viewportExtent: 112, preferredWidth: 174, filmstrip: true) { ratios[$0] }
        let frames = geometry.frames
        #expect(frames.map(\.height) == Array(repeating: 100, count: 5))
        #expect(frames[0].width == 150)
        #expect(abs(frames[1].width - 200.0 / 3.0) < 0.01)
        #expect(frames[2].width == 150)
        #expect(frames[3].width == 300)
        #expect(frames[4].width == 50)
        #expect(geometry.items(in: frames[2].insetBy(dx: 1, dy: 1)) == [2])
        #expect(geometry.verticalDestination(from: 2, step: 1) == nil)
    }

    @Test func verticalArrowsChooseTheClosestTileCenterInAnAdjacentRow() throws {
        let ratios: [CGFloat] = [2.2, 0.6, 1.4, 0.7, 1.8, 1.5, 0.6, 1.5, 1.2]
        let geometry = OriginalAspectGeometry(itemCount: ratios.count, viewportExtent: 470, preferredWidth: 174, filmstrip: false) { ratios[$0] }
        let frames = geometry.frames
        let source = 1
        let next = try #require(frames.indices.first { frames[$0].minY > frames[source].minY })
        let expected = frames.indices.filter { frames[$0].minY == frames[next].minY }.min {
            abs(frames[$0].midX - frames[source].midX) < abs(frames[$1].midX - frames[source].midX)
        }
        #expect(geometry.verticalDestination(from: source, step: 1) == expected)
        #expect(geometry.verticalDestination(from: 0, step: -1) == nil)
        #expect(geometry.verticalDestination(from: frames.count - 1, step: 1) == nil)
    }

    @Test func largeAndResizedGeometryReturnsExactlyTheVisibleItems() {
        let ratios: [CGFloat] = [1.5, 0.6, 1, 2, 0.9, 3.5]
        for width: CGFloat in [610, 1000] {
            let geometry = OriginalAspectGeometry(itemCount: 10_000, viewportExtent: width, preferredWidth: 174, filmstrip: false) {
                ratios[$0 % ratios.count]
            }
            #expect(geometry.frames.count == 10_000)
            #expect(geometry.contentSize.width == width)
            for item in [0, 125, 5115, 9999] {
                let viewport = CGRect(x: 13, y: geometry.frames[item].midY, width: width / 2, height: 650)
                let expected = geometry.frames.indices.filter {
                    let overlap = geometry.frames[$0].intersection(viewport)
                    return !overlap.isEmpty
                }
                #expect(geometry.items(in: viewport) == expected)
            }
        }
        let empty = OriginalAspectGeometry(itemCount: 0, viewportExtent: 600, preferredWidth: 174, filmstrip: false) { _ in nil }
        #expect(empty.items(in: CGRect(x: 0, y: 0, width: 600, height: 600)).isEmpty)
    }
}
