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

    static func settingsPanel(isRoll: Bool) -> NSPrintPanel {
        let panel = NSPrintPanel()
        // With a paper picker, Last Used Settings can replace the strip's custom length with a fixed sheet.
        panel.options = [.showsCopies, .showsPageRange]
        if !isRoll { panel.options.formUnion([.showsPaperSize, .showsOrientation]) }
        panel.jobStyleHint = .photo
        return panel
    }

    static func chooseSettings(_ info: NSPrintInfo, in window: NSWindow, isRoll: Bool) async -> Bool {
        let panel = settingsPanel(isRoll: isRoll)
        defer { withExtendedLifetime(panel) {} }
        return await waitForSettings(in: window) { reply in
            panel.beginSheet(using: info, on: window) { reply($0 == .printed) }
        }
    }

    static func waitForSettings(in window: NSWindow, present: (@escaping (Bool) -> Void) -> Void) async -> Bool {
        guard !Task.isCancelled, window.attachedSheet == nil else { return false }
        // AppKit may reply after Quit. Cancellation ends this wait independently
        // of that reply, and can dismiss only the sheet we just presented.
        let (answers, reply) = AsyncStream.makeStream(of: Bool.self)
        present { accepted in
            reply.yield(accepted)
            reply.finish()
        }
        let sheet = window.attachedSheet
        var iterator = answers.makeAsyncIterator()
        let accepted = await iterator.next()
        if Task.isCancelled {
            if let sheet, sheet.sheetParent === window { window.endSheet(sheet, returnCode: .cancel) }
            return false
        }
        return accepted == true
    }

    static func applyStripDefaults(_ info: NSPrintInfo, roll: PrintRoll?) {
        guard info.jobDisposition == .spool, roll?.usesM04SDriver == true else { return }
        // Last Used Settings can discard options supplied before the panel opens.
        // Keep explicit driver choices, including the photographer's preferred dithering.
        let options = info.printSettings
        let defaults = [
            "m04s-rendering": "photo",
            "m04s-roll-length": "paper-size",
            "m04s-trim-blank-paper": "off",
            "fit-to-page": "false",
        ]
        for (key, value) in defaults where options[key] == nil { options[key] = value }
    }

    /// For a remote job, apply the panel range before reading any original.
    /// Each page keeps its placements and original source indices. Give the
    /// driver the resulting job as a whole so it never applies the range twice.
    static func requestedArtwork(_ approved: PhotoPrintLayout.Plan, info: NSPrintInfo) -> PhotoPrintLayout.Plan {
        let range = pageRange(info, count: approved.pages.count)
        guard range.count != approved.pages.count else { return approved }
        if info.jobDisposition != .save {
            let settings = OpaquePointer(info.pmPrintSettings())
            PMSetPageRange(settings, 1, UInt32(clamping: range.count))
            PMSetFirstPage(settings, 1, false)
            PMSetLastPage(settings, UInt32(clamping: range.count), false)
            info.updateFromPMPrintSettings()
        }
        let attributes = info.dictionary()
        attributes[NSPrintInfo.AttributeKey.allPages] = true
        attributes[NSPrintInfo.AttributeKey.firstPage] = 1
        attributes[NSPrintInfo.AttributeKey.lastPage] = range.count
        return PhotoPrintLayout.Plan(pages: Array(approved.pages[range]))
    }

    static func deliver(
        _ url: URL, plan: PhotoPrintLayout.Plan, info: NSPrintInfo, roll: PrintRoll?, window: NSWindow,
        accepted: (_ count: Int, _ total: Int, _ pdf: URL?) -> Void = { _, _, _ in }
    ) async throws {
        #if FRAME_REVIEW_UI_TEST_HOST
        guard info.jobDisposition != .spool else { throw PrintPhotoFailure.couldNotPrint }
        #endif
        let range = pageRange(info, count: plan.pages.count)
        if info.jobDisposition == .save {
            guard let target = info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] as? URL else {
                throw PrintPhotoFailure.couldNotCreatePDF
            }
            try await savePDF(url, count: plan.pages.count, range: range, to: target)
            accepted(1, 1, target)
            try Task.checkCancellation()
            return
        }
        applyStripDefaults(info, roll: roll)
        // One job handles a uniform roll. Validate every distinct length before the first handoff.
        let split = info.jobDisposition == .spool && roll != nil
            && range.contains { !sizesMatch(plan.pages[$0].size, info.paperSize) }
        let settings: [NSPrintInfo]
        if split, let roll {
            settings = try range.map { index in
                try Task.checkCancellation()
                guard let segment = info.copy() as? NSPrintInfo else { throw PrintPhotoFailure.couldNotPrint }
                let page = plan.pages[index]
                segment.setRollPaper(size: page.size, roll: roll)
                segment.dictionary()[NSPrintInfo.AttributeKey.allPages] = true
                segment.dictionary()[NSPrintInfo.AttributeKey.firstPage] = 1
                segment.dictionary()[NSPrintInfo.AttributeKey.lastPage] = 1
                PMSetPageRange(OpaquePointer(segment.pmPrintSettings()), 1, 1)
                segment.updateFromPMPrintSettings()
                if let issue = rollPageIssue(page, info: segment) { throw HandoffAdmissionError(reason: issue) }
                return segment
            }
        } else {
            settings = [info]
        }
        try await submit(url, count: plan.pages.count, split: split ? range : nil, accepted: accepted) { document, index in
            await run(document, info: settings[index], window: window)
        }
    }

    /// Prepare all artwork before macOS can accept any of it. A late Stop cannot erase a receipt.
    static func submit(
        _ url: URL, count: Int, split: Range<Int>?,
        accepted: (Int, Int, URL?) -> Void,
        send: (PDFDocument, Int) async -> Bool
    ) async throws {
        let documents = try await prepare(url, count: count, split: split)
        accepted(0, documents.count, nil)
        for (index, document) in documents.enumerated() {
            try Task.checkCancellation()
            guard await send(document, index) else { throw PrintPhotoFailure.couldNotPrint }
            accepted(index + 1, documents.count, nil)
        }
        try Task.checkCancellation()
    }

    @concurrent private static func prepare(_ url: URL, count: Int, split: Range<Int>?) async throws -> sending [PDFDocument] {
        try Task.checkCancellation()
        guard let document = PDFDocument(url: url), document.pageCount == count else {
            throw PrintPhotoFailure.couldNotCreatePDF
        }
        guard let split else { return [document] }
        guard !split.isEmpty, split.lowerBound >= 0, split.upperBound <= count else {
            throw PrintPhotoFailure.couldNotCreatePDF
        }
        return try split.map { index in
            try Task.checkCancellation()
            return try extract(index..<(index + 1), from: document)
        }
    }

    @concurrent static func savePDF(_ source: URL, count: Int, range: Range<Int>, to target: URL) async throws {
        try Task.checkCancellation()
        guard !range.isEmpty, range.lowerBound >= 0, range.upperBound <= count,
              let document = PDFDocument(url: source), document.pageCount == count else {
            throw PrintPhotoFailure.couldNotCreatePDF
        }
        let data: Data
        if range.count == count {
            // The approved PDF is already complete. Keep its graphics and page boxes intact.
            data = try Data(contentsOf: source, options: .mappedIfSafe)
        } else {
            guard let subset = try extract(range, from: document).dataRepresentation() else {
                throw PrintPhotoFailure.couldNotCreatePDF
            }
            data = subset
        }
        try Task.checkCancellation()
        try data.write(to: target, options: .atomic)
        guard let reopened = CGPDFDocument(target as CFURL), reopened.numberOfPages == range.count,
              (1...range.count).allSatisfy({ reopened.page(at: $0) != nil }) else {
            throw HandoffAdmissionError(reason: "Couldn’t confirm the saved PDF at \(target.path). Check the file before printing.")
        }
    }

    private static func pageRange(_ info: NSPrintInfo, count: Int) -> Range<Int> {
        let attributes = info.dictionary()
        if attributes[NSPrintInfo.AttributeKey.allPages] as? Bool == true { return 0..<count }
        let first = min(count, max(1, attributes[NSPrintInfo.AttributeKey.firstPage] as? Int ?? 1))
        let last = max(first, min(count, attributes[NSPrintInfo.AttributeKey.lastPage] as? Int ?? count))
        return (first - 1)..<last
    }

    nonisolated private static func extract(_ range: Range<Int>, from document: PDFDocument) throws -> PDFDocument {
        let result = PDFDocument()
        for index in range {
            try Task.checkCancellation()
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

    static func rollPageIssue(_ page: PhotoPrintLayout.Page, info: NSPrintInfo) -> String? {
        // paperSize is already oriented. AppKit calls a short strip landscape even when the feed is correct.
        guard sizesMatch(info.paperSize, page.size) else {
            let mm = PrintLengthUnit.millimeters
            return "The strip needs \(mm.dimension(page.size)), but macOS returned \(mm.dimension(info.paperSize)). "
                + "Check the printer’s roll settings or save as PDF."
        }
        let bounds = info.topLeftImageableBounds.insetBy(dx: -0.2, dy: -0.2)
        guard page.placements.allSatisfy({ bounds.contains($0.frame) }) else {
            return "The printer’s current margins don’t fit the strip. Enlarge the border to fit them."
        }
        return nil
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
