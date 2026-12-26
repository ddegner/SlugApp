import CoreGraphics
import Testing
@testable import FrameReviewCore

struct PhotoPrintLayoutTests {
    @Test func proofSheetStartsWithThreeColumnsAndFourRows() {
        let options = PhotoPrintLayout.Options(for: .contactSheet)
        #expect(options.columns == 3 && options.rows == 4)
        #expect(options.framing == .fit && options.orientation == .upright)
    }

    typealias Layout = PhotoPrintLayout
    private let mm = Layout.pointsPerMillimeter
    private let letter = Layout.Paper.sheet(size: CGSize(width: 612, height: 792),
                                            imageable: CGRect(x: 12, y: 12, width: 588, height: 768))

    private func source(_ width: CGFloat, _ height: CGFloat, _ name: String = "Frame.jpg") -> Layout.Source {
        .init(pixels: CGSize(width: width, height: height), filename: name)
    }

    private func roll(maximum: CGFloat = 5_548) -> Layout.Paper {
        .roll(width: 110 * mm, sideMargin: 3 * mm, startMargin: 0, endMargin: 0,
              minimumLength: 10 * mm, maximumLength: maximum * mm)
    }

    @Test func twoUpKeepsTheSuppliedOrderAcrossPagesAndFitsExactLandscapePrints() {
        let photographs = (1...6).map { source(3_000, 2_000, "Frame-\($0).jpg") }
        var options = Layout.Options(for: .contactSheet)
        options.columns = 1
        options.rows = 2
        let fit = Layout.resolve(.init(type: .contactSheet, paper: letter, options: options, sources: photographs))
        #expect(fit.canPrint)
        #expect(fit.pages.map { $0.placements.map(\.sourceIndex) } == [[0, 1], [2, 3], [4, 5]])
        #expect(fit.pages[0].placements[0].image.width > 432)
        options.exactSize = CGSize(width: 288, height: 432)
        let exact = Layout.resolve(.init(type: .contactSheet, paper: letter, options: options, sources: photographs))
        #expect(exact.canPrint)
        #expect(exact.pages.flatMap(\.placements).allSatisfy { $0.image.size == CGSize(width: 432, height: 288) })
        #expect(exact.pages[0].placements[1].frame.minY > exact.pages[0].placements[0].label!.maxY)
        let mixed = [source(2_000, 3_000), photographs[0]]
        let blocked = Layout.resolve(.init(type: .contactSheet, paper: letter, options: options, sources: mixed))
        #expect(!blocked.canPrint)
        #expect(blocked.blockingIssue?.sourceIndex == 0)
        #expect(blocked.blockingIssue?.issue == .outsidePrintableArea)
        #expect(blocked.pages[0].placements[0].issues.contains(.outsidePrintableArea))
        options.orientation = .horizontal
        let turned = Layout.resolve(.init(type: .contactSheet, paper: letter, options: options, sources: mixed))
        #expect(turned.canPrint)
        #expect(turned.blockingIssue == nil)
        #expect(turned.pages[0].placements.map(\.clockwiseTurns) == [1, 0])
    }

    @Test func sixRollLayoutsKeepTheSequenceAndExpectedLength() throws {
        let photos = [source(3_000, 2_000), source(2_000, 3_000), source(3_000, 2_000)]
        let cases: [(Layout.Direction, Layout.Orientation, CGFloat, [Int])] = [
            (.row, .upright, 386.6666667, [1, 1, 1]),
            (.row, .horizontal, 470, [1, 2, 1]),
            (.row, .vertical, 220, [2, 1, 2]),
            (.column, .upright, 303.3333333, [0, 0, 0]),
            (.column, .horizontal, 220, [0, 1, 0]),
            (.column, .vertical, 470, [1, 0, 1]),
        ]
        for (direction, orientation, length, turns) in cases {
            var options = Layout.Options(for: .strip)
            options.orientation = orientation
            options.direction = direction
            let result = Layout.resolve(.init(type: .strip, paper: roll(), options: options, sources: photos))
            let page = try #require(result.pages.first)
            #expect(result.canPrint && result.pages.count == 1)
            #expect(abs(page.size.height / mm - length) < 0.0001)
            #expect(page.placements.map(\.sourceIndex) == [0, 1, 2])
            #expect(page.placements.map(\.clockwiseTurns) == turns)
            #expect(abs(page.placements[0].frame.minY / mm - 5) < 0.0001)
            #expect(abs((page.size.height - page.placements[2].frame.maxY) / mm - 5) < 0.0001)
            #expect(page.placements.allSatisfy { abs($0.frame.width / mm - 100) < 0.0001 })
        }
    }

    @Test func rollBreaksStayBetweenPhotosAndCutGuidesBisectGaps() throws {
        let photos = (0..<5).map { _ in source(3_000, 2_000) }
        var options = Layout.Options(for: .strip)
        options.direction = .column
        options.cutApart = true
        let plan = Layout.resolve(.init(type: .strip, paper: roll(maximum: 190), options: options, sources: photos))
        #expect(plan.canPrint)
        #expect(plan.pages.map { $0.placements.map(\.sourceIndex) } == [[0, 1], [2, 3], [4]])
        let page = try #require(plan.pages.first)
        #expect(abs((page.placements[1].frame.minY - page.placements[0].frame.maxY) / mm - 10) < 0.0001)
        #expect(abs((page.horizontalCutGuides[0] - page.placements[0].frame.maxY) / mm - 5) < 0.0001)
        let panorama = Layout.resolve(.init(type: .strip, paper: roll(maximum: 190), options: options,
                                            sources: [source(100, 1_000)]))
        #expect(!panorama.canPrint)
        #expect(panorama.pages[0].placements[0].issues.contains(.tooLongForRoll))
    }

    @Test func fillAnchorsOnlyMoveTheImageAndWarnAtItsEffectiveResolution() {
        let photos = [source(600, 400), source(800, 800), .init(pixels: nil, filename: "Missing.jpg")]
        var options = Layout.Options(for: .prints)
        options.exactSize = CGSize(width: 360, height: 504)
        options.framing = .fill
        options.orientation = .vertical
        let a = Layout.resolve(.init(type: .prints, paper: letter, options: options, sources: photos))
        let b = Layout.resolve(.init(type: .prints, paper: letter, options: options, sources: photos,
                                     cropAnchors: [0: CGPoint(x: 0.9, y: 0.9)]))
        #expect(a.pages[0].placements[0].frame == b.pages[0].placements[0].frame)
        #expect(a.pages[0].placements[0].image != b.pages[0].placements[0].image)
        #expect(a.pages[0].placements[0].issues.contains(.cropped))
        #expect(a.pages[0].placements[0].issues.contains(.lowResolution(80)))
        #expect(a.pages[1].placements[0].clockwiseTurns == 0)
        #expect(!a.canPrint && a.pages[2].placements[0].issues.contains(.unavailable))
        #expect(a.blockingIssue?.sourceIndex == 2)
        #expect(a.blockingIssue?.issue == .unavailable)
    }
}
