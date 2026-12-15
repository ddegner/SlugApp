import AppKit
import ApplicationServices
import FrameReviewCore
import PDFKit

@MainActor
enum PrintNative {
    static func configure(_ info: NSPrintInfo, pageCount: Int) {
        info.jobDisposition = .spool
        info.scalingFactor = 1
        info.leftMargin = 0
        info.rightMargin = 0
        info.topMargin = 0
        info.bottomMargin = 0
        info.horizontalPagination = .clip
        info.verticalPagination = .clip
        info.isHorizontallyCentered = false
        info.isVerticallyCentered = false
        let attributes = info.dictionary()
        attributes[NSPrintInfo.AttributeKey.allPages] = true
        attributes[NSPrintInfo.AttributeKey.firstPage] = 1
        attributes[NSPrintInfo.AttributeKey.lastPage] = pageCount
        attributes[NSPrintInfo.AttributeKey.pagesAcross] = 1
        attributes[NSPrintInfo.AttributeKey.pagesDown] = 1
        PMSetPageRange(OpaquePointer(info.pmPrintSettings()), 1, UInt32(clamping: pageCount))
        info.updateFromPMPrintSettings()
    }

    static func chooseSettings(_ info: NSPrintInfo, in window: NSWindow, isRoll: Bool) async -> Bool {
        let panel = NSPrintPanel()
        panel.options = [.showsCopies, .showsPageRange, .showsPaperSize]
        if !isRoll { panel.options.insert(.showsOrientation) }
        panel.jobStyleHint = .photo
        let accepted = await withCheckedContinuation { continuation in
            panel.beginSheet(using: info, on: window) { result in
                continuation.resume(returning: result == .printed)
            }
        }
        withExtendedLifetime(panel) {}
        return accepted
    }

    static func deliver(
        _ url: URL, plan: PhotoPrintLayout.Plan, info: NSPrintInfo, roll: PrintRoll?, window: NSWindow
    ) async throws -> String {
        #if FRAME_REVIEW_UI_TEST_HOST
        guard info.jobDisposition != .spool else { throw PrintPhotoFailure.couldNotPrint }
        #endif
        guard let document = PDFDocument(url: url), document.pageCount == plan.pages.count else {
            throw PrintPhotoFailure.couldNotCreatePDF
        }
        let range = pageRange(info, count: document.pageCount)
        if info.jobDisposition == .save, let target = info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] as? URL {
            let output = range.count == document.pageCount ? document : try extract(range, from: document)
            guard output.write(to: target) else { throw PrintPhotoFailure.couldNotCreatePDF }
            return "PDF saved"
        }
        if let roll, plan.pages.count > 1, info.jobDisposition == .spool {
            // A native print operation has one media size. Give each roll segment its own
            // custom size and carry over the options chosen in the panel.
            var segments: [(PDFDocument, NSPrintInfo)] = []
            for index in range {
                guard let segmentInfo = info.copy() as? NSPrintInfo else { throw PrintPhotoFailure.couldNotPrint }
                let size = plan.pages[index].size
                segmentInfo.setRollPaper(size: size, roll: roll)
                guard sizesMatch(segmentInfo.paperSize, size) else { throw PrintPhotoFailure.couldNotPrint }
                segmentInfo.dictionary()[NSPrintInfo.AttributeKey.allPages] = true
                segmentInfo.dictionary()[NSPrintInfo.AttributeKey.firstPage] = 1
                segmentInfo.dictionary()[NSPrintInfo.AttributeKey.lastPage] = 1
                PMSetPageRange(OpaquePointer(segmentInfo.pmPrintSettings()), 1, 1)
                segmentInfo.updateFromPMPrintSettings()
                segments.append((try extract(index..<(index + 1), from: document), segmentInfo))
            }
            for (i, segment) in segments.enumerated() {
                guard await run(segment.0, info: segment.1, window: window) else {
                    return "Sent \(i) of \(segments.count) roll pages to macOS."
                }
            }
            return "Sent to macOS"
        }
        guard await run(document, info: info, window: window) else { throw PrintPhotoFailure.couldNotPrint }
        return info.jobDisposition == .save ? "PDF saved" : info.jobDisposition == .preview ? "Opened in Preview" : "Sent to macOS"
    }

    private static func pageRange(_ info: NSPrintInfo, count: Int) -> Range<Int> {
        let attributes = info.dictionary()
        if attributes[NSPrintInfo.AttributeKey.allPages] as? Bool == true { return 0..<count }
        let first = min(count, max(1, attributes[NSPrintInfo.AttributeKey.firstPage] as? Int ?? 1))
        let last = max(first, min(count, attributes[NSPrintInfo.AttributeKey.lastPage] as? Int ?? count))
        return (first - 1)..<last
    }

    private static func extract(_ range: Range<Int>, from document: PDFDocument) throws -> PDFDocument {
        let result = PDFDocument()
        for index in range {
            guard let page = document.page(at: index)?.copy() as? PDFPage else { throw PrintPhotoFailure.couldNotCreatePDF }
            result.insert(page, at: result.pageCount)
        }
        return result
    }

    private static func run(_ document: PDFDocument, info: NSPrintInfo, window: NSWindow) async -> Bool {
        guard let operation = operation(for: document, info: info) else { return false }
        operation.showsPrintPanel = false
        operation.showsProgressPanel = true
        operation.jobTitle = "\(AppMetadata.displayName) Photos"
        let delegate = PrintOperationCompletion()
        let result = await withCheckedContinuation { continuation in
            delegate.completion = continuation
            operation.runModal(for: window, delegate: delegate,
                               didRun: #selector(PrintOperationCompletion.finished(_:success:context:)), contextInfo: nil)
        }
        withExtendedLifetime((delegate, operation, document)) {}
        return result
    }

    static func operation(for document: PDFDocument, info original: NSPrintInfo) -> NSPrintOperation? {
        guard let info = original.copy() as? NSPrintInfo else { return nil }
        let paper = CGRect(origin: .zero, size: info.paperSize)
        let imageable = info.imageablePageBounds.intersection(paper)
        guard !imageable.isEmpty else { return nil }

        // Match the print view to AppKit's hardware origin. Printing the full PDF through
        // PDFKit's default view places its left edge at the hardware margin a second time.
        info.leftMargin = imageable.minX
        info.rightMargin = paper.maxX - imageable.maxX
        info.topMargin = paper.maxY - imageable.maxY
        info.bottomMargin = imageable.minY
        return NSPrintOperation(view: PrintArtworkView(document: document, imageable: imageable), printInfo: info)
    }

    static func sizesMatch(_ a: CGSize, _ b: CGSize) -> Bool {
        abs(a.width - b.width) < 0.2 && abs(a.height - b.height) < 0.2
    }

    static func rectsMatch(_ a: CGRect, _ b: CGRect) -> Bool {
        sizesMatch(a.size, b.size) && abs(a.minX - b.minX) < 0.2 && abs(a.minY - b.minY) < 0.2
    }

    static func matches(_ a: PhotoPrintLayout.Plan, _ b: PhotoPrintLayout.Plan) -> Bool {
        guard a.pages.count == b.pages.count, a.canPrint == b.canPrint else { return false }
        return zip(a.pages, b.pages).allSatisfy { lhs, rhs in
            sizesMatch(lhs.size, rhs.size) && lhs.placements.count == rhs.placements.count
                && zip(lhs.placements, rhs.placements).allSatisfy { a, b in
                    a.sourceIndex == b.sourceIndex && a.clockwiseTurns == b.clockwiseTurns
                        && rectsMatch(a.frame, b.frame) && rectsMatch(a.image, b.image)
                        && (a.label == nil && b.label == nil || a.label.map { label in
                            b.label.map { rectsMatch(label, $0) } ?? false
                        } == true)
                }
        }
    }
}

@MainActor
private final class PrintArtworkView: NSView {
    let document: PDFDocument
    let imageable: CGRect

    init(document: PDFDocument, imageable: CGRect) {
        self.document = document
        self.imageable = imageable
        super.init(frame: CGRect(x: 0, y: 0, width: imageable.width, height: imageable.height * CGFloat(document.pageCount)))
    }

    required init?(coder: NSCoder) { nil }

    override func knowsPageRange(_ range: NSRangePointer) -> Bool {
        range.pointee = NSRange(location: 1, length: document.pageCount)
        return true
    }

    override func rectForPage(_ page: Int) -> NSRect {
        guard page > 0, page <= document.pageCount else { return .zero }
        return CGRect(x: 0, y: CGFloat(page - 1) * imageable.height, width: imageable.width, height: imageable.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let number = NSPrintOperation.current?.currentPage, number > 0,
              let page = document.page(at: number - 1), let context = NSGraphicsContext.current?.cgContext else { return }
        let rect = rectForPage(number)
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: rect.minX - imageable.minX, y: rect.minY - imageable.minY)
        if let ref = page.pageRef { context.drawPDFPage(ref) }
        else { page.draw(with: .mediaBox, to: context) }
    }
}

@MainActor
private final class PrintOperationCompletion: NSObject {
    var completion: CheckedContinuation<Bool, Never>?

    @objc func finished(_ operation: NSPrintOperation, success: Bool, context: UnsafeMutableRawPointer?) {
        completion?.resume(returning: success)
        completion = nil
    }
}
