import CoreGraphics
import Foundation

/// Page geometry is in points, measured from the top left of the paper.
public enum PhotoPrintLayout {
    public static let pointsPerMillimeter: CGFloat = 72 / 25.4
    public static let outputPPI = 300.0
    public static let lowResolutionPPI = 200.0

    public enum PageType: String, CaseIterable, Codable, Sendable {
        case prints, contactSheet, strip
    }

    public enum Orientation: String, CaseIterable, Codable, Sendable {
        case upright, horizontal, vertical

        func turns(for size: CGSize) -> Int {
            switch self {
            case .upright: 0
            case .horizontal: size.width < size.height ? 1 : 0
            case .vertical: size.height < size.width ? 1 : 0
            }
        }
    }

    public enum Framing: String, CaseIterable, Codable, Sendable {
        case fit, fill
    }

    public enum Direction: String, CaseIterable, Codable, Sendable {
        case row, column
    }

    public struct Options: Equatable, Codable, Sendable {
        public var orientation = Orientation.upright
        public var framing = Framing.fit
        public var direction = Direction.row
        public var exactSize: CGSize?
        public var border = 5 * pointsPerMillimeter
        public var gap = 5 * pointsPerMillimeter
        public var cutApart = false
        public var columns = 3
        public var rows = 4
        public var showsFilenames = true

        public init(for type: PageType) {
            if type == .contactSheet { border = 10 * pointsPerMillimeter }
        }
    }

    public enum Paper: Equatable, Sendable {
        case sheet(size: CGSize, imageable: CGRect)
        case roll(width: CGFloat, sideMargin: CGFloat, startMargin: CGFloat, endMargin: CGFloat,
                  minimumLength: CGFloat, maximumLength: CGFloat)
    }

    public struct Source: Equatable, Sendable {
        public let pixels: CGSize?
        public let filename: String
        public var embeddedPreview: Bool

        public init(pixels: CGSize?, filename: String, embeddedPreview: Bool = false) {
            self.pixels = pixels
            self.filename = filename
            self.embeddedPreview = embeddedPreview
        }
    }

    public struct Request: Sendable {
        public let type: PageType
        public let paper: Paper
        public let options: Options
        public let sources: [Source]
        /// Anchor components range from zero to one in the displayed orientation.
        public let cropAnchors: [Int: CGPoint]

        public init(type: PageType, paper: Paper, options: Options, sources: [Source], cropAnchors: [Int: CGPoint] = [:]) {
            self.type = type
            self.paper = paper
            self.options = options
            self.sources = sources
            self.cropAnchors = cropAnchors
        }
    }

    public enum Issue: Equatable, Sendable {
        case unavailable, cropped, lowResolution(Int), outsidePrintableArea, embeddedPreview, noSpace, tooLongForRoll

        public var blocksPrinting: Bool {
            switch self {
            case .unavailable, .outsidePrintableArea, .noSpace, .tooLongForRoll: true
            default: false
            }
        }
    }

    public struct Placement: Equatable, Identifiable, Sendable {
        public let sourceIndex: Int
        public let frame: CGRect
        public let image: CGRect
        public let clockwiseTurns: Int
        public let label: CGRect?
        public let issues: [Issue]
        public var id: Int { sourceIndex }
    }

    public struct Page: Equatable, Sendable {
        public var size: CGSize
        public var placements: [Placement] = []
        public var horizontalCutGuides: [CGFloat] = []
        public var verticalCutGuides: [CGFloat] = []
    }

    public struct Plan: Equatable, Sendable {
        public var pages: [Page] = []
        public var issue: Issue?
        public var rollLength: CGFloat?

        public init(pages: [Page] = [], issue: Issue? = nil, rollLength: CGFloat? = nil) {
            self.pages = pages
            self.issue = issue
            self.rollLength = rollLength
        }

        public var blockingIssue: (issue: Issue, sourceIndex: Int?)? {
            if let issue, issue.blocksPrinting { return (issue, nil) }
            for page in pages {
                for placement in page.placements {
                    if let issue = placement.issues.first(where: \.blocksPrinting) {
                        return (issue, placement.sourceIndex)
                    }
                }
            }
            return nil
        }

        public var canPrint: Bool { !pages.isEmpty && blockingIssue == nil }
    }

    public static func resolve(_ request: Request) -> Plan {
        guard !request.sources.isEmpty else { return Plan() }
        switch request.paper {
        case let .sheet(size, imageable):
            return sheets(request, size: size, imageable: imageable)
        case let .roll(width, side, start, end, minimum, maximum):
            return roll(request, width: width, side: side, start: start, end: end, minimum: minimum, maximum: maximum)
        }
    }

    private struct PlacedSource {
        let source: Source
        let turns: Int
        let widthToHeight: CGFloat

        init(_ source: Source, orientation: Orientation) {
            let size = source.pixels ?? CGSize(width: 1, height: 1)
            self.source = source
            turns = orientation.turns(for: size)
            widthToHeight = turns == 0 ? size.width / size.height : size.height / size.width
        }

        func placement(
            _ index: Int, in frame: CGRect, fill: Bool = false, anchor: CGPoint? = nil,
            label: CGRect? = nil, outside: Bool = false, rotateRow: Bool = false, tooLong: Bool = false
        ) -> Placement {
            let ratio = rotateRow ? 1 / widthToHeight : widthToHeight
            let fittedWidth = fill ? max(frame.width, frame.height * ratio) : min(frame.width, frame.height * ratio)
            let size = CGSize(width: fittedWidth, height: fittedWidth / ratio)
            let anchor = fill ? anchor ?? CGPoint(x: 0.5, y: 0.5) : CGPoint(x: 0.5, y: 0.5)
            let image = CGRect(x: frame.minX + (frame.width - size.width) * min(1, max(0, anchor.x)),
                               y: frame.minY + (frame.height - size.height) * min(1, max(0, anchor.y)),
                               width: size.width, height: size.height)
            var issues: [Issue] = []
            if let pixels = source.pixels {
                let ppi = max(pixels.width, pixels.height) / max(size.width, size.height) * 72
                if ppi < lowResolutionPPI { issues.append(.lowResolution(Int(ppi.rounded(.down)))) }
            } else {
                issues.append(.unavailable)
            }
            if outside { issues.append(.outsidePrintableArea) }
            if tooLong { issues.append(.tooLongForRoll) }
            if size.width - frame.width > 0.01 || size.height - frame.height > 0.01 { issues.append(.cropped) }
            if source.embeddedPreview { issues.append(.embeddedPreview) }
            return Placement(sourceIndex: index, frame: frame, image: image,
                             clockwiseTurns: turns + (rotateRow ? 1 : 0), label: label, issues: issues)
        }
    }

    private static func sheets(_ request: Request, size: CGSize, imageable: CGRect) -> Plan {
        let options = request.options
        let page = CGRect(origin: .zero, size: size)
        let area = page.insetBy(dx: options.border, dy: options.border).intersection(imageable)
        guard options.border * 2 < min(size.width, size.height), !area.isEmpty else {
            return Plan(pages: [Page(size: size)], issue: .noSpace)
        }
        if request.type == .strip { return sheetStrip(request, size: size, area: area) }

        let isGrid = request.type == .contactSheet
        let columns = isGrid ? min(10, max(1, options.columns)) : 1
        let rows = isGrid ? min(10, max(1, options.rows)) : 1
        let gap = isGrid ? options.gap : 0
        let labelHeight: CGFloat = isGrid && options.showsFilenames ? 13 : 0
        let cellWidth = (area.width - CGFloat(columns - 1) * gap) / CGFloat(columns)
        let cellHeight = (area.height - CGFloat(rows - 1) * gap) / CGFloat(rows)
        guard cellWidth >= 1, cellHeight - labelHeight >= 1 else {
            return Plan(pages: [Page(size: size)], issue: .noSpace)
        }
        let perPage = columns * rows
        var pages: [Page] = []
        for (index, source) in request.sources.enumerated() {
            let slot = index % perPage
            if slot == 0 { pages.append(Page(size: size)) }
            let x = area.minX + CGFloat(slot % columns) * (cellWidth + gap)
            let y = area.minY + CGFloat(slot / columns) * (cellHeight + gap)
            let cell = CGRect(x: x, y: y, width: cellWidth, height: cellHeight - labelHeight)
            let photo = PlacedSource(source, orientation: options.orientation)
            var frame = cell
            var exceedsCell = false
            if let exact = options.exactSize {
                let landscape = photo.widthToHeight == 1
                    ? options.orientation == .horizontal || options.orientation == .upright && cell.width > cell.height
                    : photo.widthToHeight > 1
                let width = landscape ? max(exact.width, exact.height) : min(exact.width, exact.height)
                let height = landscape ? min(exact.width, exact.height) : max(exact.width, exact.height)
                exceedsCell = width - cell.width > 0.01 || height - cell.height > 0.01
                let scale = min(1, cell.width / width, cell.height / height)
                frame = CGRect(x: cell.midX - width * scale / 2, y: cell.midY - height * scale / 2,
                               width: width * scale, height: height * scale)
            }
            let label = labelHeight > 0
                ? CGRect(x: x, y: frame.maxY, width: cellWidth, height: labelHeight) : nil
            let placement = photo.placement(index, in: frame, fill: options.framing == .fill,
                                            anchor: request.cropAnchors[index], label: label, outside: exceedsCell)
            pages[pages.count - 1].placements.append(placement)
        }
        return Plan(pages: pages)
    }

    private static func sheetStrip(_ request: Request, size: CGSize, area: CGRect) -> Plan {
        let options = request.options
        let photos = request.sources.map { PlacedSource($0, orientation: options.orientation) }
        let row = options.direction == .row
        let gap = options.cutApart ? 2 * options.border : options.gap
        let sum = photos.reduce(CGFloat.zero) { $0 + (row ? $1.widthToHeight : 1 / $1.widthToHeight) }
        let span = row ? area.width : area.height
        let usable = span - CGFloat(photos.count - 1) * gap
        let cross = min(row ? area.height : area.width, usable / sum)
        guard cross >= 1 else { return Plan(pages: [Page(size: size)], issue: .noSpace) }
        var position = (row ? area.minX : area.minY) + (usable - cross * sum) / 2
        let placements = photos.enumerated().map { index, photo in
            let length = cross * (row ? photo.widthToHeight : 1 / photo.widthToHeight)
            let frame = row
                ? CGRect(x: position, y: area.midY - cross / 2, width: length, height: cross)
                : CGRect(x: area.midX - cross / 2, y: position, width: cross, height: length)
            position += length + gap
            return photo.placement(index, in: frame)
        }
        let guides: [CGFloat] = options.cutApart && gap > 0
            ? placements.dropLast().map { (row ? $0.frame.maxX : $0.frame.maxY) + gap / 2 } : []
        var page = Page(size: size, placements: placements)
        if row { page.verticalCutGuides = guides }
        else { page.horizontalCutGuides = guides }
        return Plan(pages: [page])
    }

    private static func roll(
        _ request: Request, width: CGFloat, side: CGFloat, start: CGFloat, end: CGFloat, minimum: CGFloat, maximum: CGFloat
    ) -> Plan {
        let options = request.options
        let edge = max(side, options.border)
        let top = max(start, options.border)
        let bottom = max(end, options.border)
        let gap = options.cutApart ? 2 * edge : options.gap
        let cross = width - 2 * edge
        let capacity = maximum - top - bottom
        guard cross >= 1, capacity >= 1, minimum <= maximum else {
            return Plan(pages: [Page(size: CGSize(width: width, height: minimum))], issue: .noSpace)
        }

        let row = options.direction == .row
        var pages: [Page] = []
        var page = Page(size: CGSize(width: width, height: minimum))
        var offset = top
        for (index, source) in request.sources.enumerated() {
            let photo = PlacedSource(source, orientation: options.orientation)
            let length = cross * (row ? photo.widthToHeight : 1 / photo.widthToHeight)
            let fitsAlone = length <= capacity + 0.0001
            if !page.placements.isEmpty, offset + gap + length + bottom > maximum + 0.0001 {
                pages.append(page)
                page = Page(size: CGSize(width: width, height: minimum))
                offset = top
            }
            if !page.placements.isEmpty {
                if options.cutApart, gap > 0 { page.horizontalCutGuides.append(offset + gap / 2) }
                offset += gap
            }
            let frame = CGRect(x: edge, y: offset, width: cross, height: min(length, capacity))
            page.placements.append(photo.placement(index, in: frame, rotateRow: row, tooLong: !fitsAlone))
            offset = frame.maxY
            page.size.height = max(minimum, min(maximum, offset + bottom))
        }
        pages.append(page)
        return Plan(pages: pages, rollLength: pages.reduce(0) { $0 + $1.size.height })
    }
}
