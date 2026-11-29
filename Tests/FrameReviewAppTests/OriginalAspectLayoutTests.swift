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
        #expect(pinch.resize(by: -0.1, displayedWidth: range.upperBound) == 400)
        #expect(pinch.resize(by: -5, displayedWidth: 400) == range.lowerBound)
        #expect(pinch.resize(by: -0.1, displayedWidth: range.lowerBound) == nil)
        #expect(pinch.resize(by: 0.25, displayedWidth: range.lowerBound) == 50)
        #expect(pinch.resize(by: .infinity, displayedWidth: 50) == nil)

        var existingDefault = ContactSheetThumbnailPinch(width: 174)
        #expect(existingDefault.resize(by: 0.001, displayedWidth: 174) == nil)
    }

    @Test func contactSheetKeepsEqualSquaresWithoutReadingImageDimensions() {
        let unloaded = OriginalAspectGeometry(itemCount: 3, viewportExtent: 374, preferredWidth: 174, filmstrip: false) { _ in nil }
        let ratios: [CGFloat] = [0.3, 2.4, 1]
        var aspectReads = 0
        let loaded = OriginalAspectGeometry(itemCount: ratios.count, viewportExtent: 374, preferredWidth: 174, filmstrip: false) {
            aspectReads += 1
            return ratios[$0]
        }
        #expect(aspectReads == 0)
        #expect(loaded.frames == unloaded.frames)
        #expect(loaded.frames == [
            CGRect(x: 6, y: 6, width: 178, height: 178),
            CGRect(x: 190, y: 6, width: 178, height: 178),
            CGRect(x: 6, y: 190, width: 178, height: 178)
        ])
        #expect(loaded.contentSize == CGSize(width: 374, height: 374))
    }

    @Test(arguments: [CGFloat(610), 737, 890, 1000.5])
    func contactSheetMatchesOuterGuttersAndAlignsIncompleteRows(_ width: CGFloat) throws {
        let full = OriginalAspectGeometry(itemCount: 12, viewportExtent: width, preferredWidth: 174, filmstrip: false) { _ in nil }
        let row = full.frames.prefix { $0.minY == OriginalAspectGeometry.inset }
        let first = try #require(row.first)
        let last = try #require(row.last)
        let sparse = OriginalAspectGeometry(itemCount: 1, viewportExtent: width, preferredWidth: 174, filmstrip: false) { _ in nil }
        let growing = OriginalAspectGeometry(itemCount: row.count + 1, viewportExtent: width, preferredWidth: 174, filmstrip: false) { _ in nil }
        let next = try #require(growing.frames.last)
        let gutter = OriginalAspectGeometry.spacing

        #expect(first.minX == gutter && first.minY == gutter)
        #expect(abs(width - last.maxX - gutter) < 1e-6)
        for (left, right) in zip(row, row.dropFirst()) {
            #expect(abs(right.minX - left.maxX - gutter) < 1e-6)
        }
        #expect(full.frames.allSatisfy { $0.size == CGSize(width: first.width, height: first.width) })
        #expect(sparse.frames == Array(full.frames.prefix(1)))
        #expect(growing.frames == Array(full.frames.prefix(row.count + 1)))
        #expect(next.minX == first.minX)
        #expect(abs(next.minY - first.maxY - gutter) < 1e-6)
        #expect(abs(growing.contentSize.height - next.maxY - gutter) < 1e-6)
    }

    @Test func contactSheetPreservesTheDensityForExistingSizes() {
        let standard = OriginalAspectGeometry.contactSheetColumns(width: 890, preferredWidth: 174)
        let larger = OriginalAspectGeometry.contactSheetColumns(width: 890, preferredWidth: 210)

        #expect(standard.capacity == 5)
        #expect(abs(standard.side - 170.8) < 1e-6)
        #expect(larger.capacity == 4 && larger.side > standard.side)
    }

    @Test(arguments: [CGFloat(320), 890, 1_600, 2_800])
    func contactSheetCanUseTwentyColumnsOrOne(_ width: CGFloat) {
        let sizes = ReviewPreferences.thumbnailSizeRange
        let smallest = OriginalAspectGeometry.contactSheetColumns(width: width, preferredWidth: sizes.lowerBound)
        let largest = OriginalAspectGeometry.contactSheetColumns(width: width, preferredWidth: sizes.upperBound)
        #expect(smallest.capacity == 20)
        #expect(smallest.side > 0)
        #expect(largest.capacity == 1)
        #expect(largest.side == width - 2 * OriginalAspectGeometry.inset)
    }

    @Test func contactSheetClampsSquaresToTheViewportAndKeepsEarlierPositionsWhileScanning() {
        let width: CGFloat = 120
        let initial = OriginalAspectGeometry(itemCount: 2, viewportExtent: width, preferredWidth: 300, filmstrip: false) { _ in nil }
        let later = OriginalAspectGeometry(itemCount: 5, viewportExtent: width, preferredWidth: 300, filmstrip: false) { _ in nil }
        #expect(initial.frames == Array(later.frames.prefix(initial.frames.count)))
        #expect(later.frames.allSatisfy { $0.width == 108 && $0.height == 108 && $0.minX == 6 })
        #expect(later.contentSize.width == width)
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

    @Test func leftFilmstripUsesOneWidthAndMeetsTheViewportAlongTheVerticalAxis() {
        let ratios: [CGFloat] = [1.5, 2.0 / 3.0, .nan, 100, 0.01]
        let geometry = OriginalAspectGeometry(itemCount: 5, viewportExtent: 144, preferredWidth: 174,
                                               filmstrip: true, filmstripPosition: .left) { ratios[$0] }
        let frames = geometry.frames
        #expect(geometry.contentSize.width == 144)
        #expect(frames.map(\.width) == Array(repeating: 132, count: 5))
        #expect(frames.map(\.height) == [88, 198, 88, 44, 264])
        #expect(frames.allSatisfy { $0.minX == 6 })
        #expect(geometry.contentSize.height == frames[4].maxY + 6)
        #expect(geometry.items(in: frames[2].insetBy(dx: 1, dy: 1)) == [2])
        #expect(geometry.items(in: CGRect(x: 0, y: frames[1].maxY, width: 144, height: 6)).isEmpty)
    }

    @Test func resizedFilmstripsFindOnlyViewportIntersectionsNearTheEnd() {
        let ratios: [CGFloat] = [1.5, 0.6, 1, 2, 0.9, 3.5]
        for position in FilmstripPosition.allCases {
            for extent: CGFloat in [84, 188] {
                let geometry = OriginalAspectGeometry(itemCount: 10_000, viewportExtent: extent, preferredWidth: 174,
                                                       filmstrip: true, filmstripPosition: position) { ratios[$0 % ratios.count] }
                let anchor = geometry.frames[9_945]
                let viewport = position == .bottom
                    ? CGRect(x: anchor.midX, y: 0, width: 540, height: extent)
                    : CGRect(x: 0, y: anchor.midY, width: extent, height: 460)
                let expected = geometry.frames.indices.filter { !geometry.frames[$0].intersection(viewport).isEmpty }
                #expect(!expected.isEmpty)
                #expect(geometry.items(in: viewport) == expected)
            }
        }
    }

    @Test func verticalArrowsChooseTheClosestTileCenterInAnAdjacentRow() throws {
        let ratios: [CGFloat] = [2.2, 0.6, 1.4, 0.7, 1.8, 1.5, 0.6, 1.5, 1.2]
        let geometry = OriginalAspectGeometry(itemCount: ratios.count, viewportExtent: 430, preferredWidth: 174, filmstrip: false) { ratios[$0] }
        let frames = geometry.frames
        let source = 1
        let next = try #require(frames.indices.first { frames[$0].minY > frames[source].minY })
        let expected = frames.indices.filter { frames[$0].minY == frames[next].minY }.min {
            abs(frames[$0].midX - frames[source].midX) < abs(frames[$1].midX - frames[source].midX)
        }
        #expect(geometry.verticalDestination(from: source, step: 1) == expected)
        #expect(geometry.verticalDestination(from: 7, step: 1) == 8)
        #expect(geometry.verticalDestination(from: 0, step: -1) == nil)
        #expect(geometry.verticalDestination(from: frames.count - 1, step: 1) == nil)
    }

    @Test func largeAndResizedGeometryReturnsExactlyTheVisibleItems() {
        let ratios: [CGFloat] = [1.5, 0.6, 1, 2, 0.9, 3.5]
        for width: CGFloat in [610, 1000] {
            let geometry = OriginalAspectGeometry(itemCount: 10_000, viewportExtent: width, preferredWidth: 174, filmstrip: false) {
                ratios[$0 % ratios.count]
            }
            let frames = geometry.frames
            #expect(frames.count == 10_000)
            #expect(geometry.contentSize.width == width)
            for item in [0, 125, 5115, 9999] {
                let viewport = CGRect(x: 13, y: frames[item].midY, width: width / 2, height: 650)
                let expected = frames.indices.filter {
                    let overlap = frames[$0].intersection(viewport)
                    return !overlap.isEmpty
                }
                #expect(geometry.items(in: viewport) == expected)
            }
        }
        let empty = OriginalAspectGeometry(itemCount: 0, viewportExtent: 600, preferredWidth: 174, filmstrip: false) { _ in nil }
        #expect(empty.items(in: CGRect(x: 0, y: 0, width: 600, height: 600)).isEmpty)
    }
}
