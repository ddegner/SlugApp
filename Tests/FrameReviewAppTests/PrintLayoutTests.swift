import AppKit
import CoreGraphics
import FrameReviewCore
import ImageIO
import PDFKit
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewApp

@MainActor
struct PrintLayoutTests {
    @Test func pageTypesRestoreTheirPrinterAndMeasurementsAfterRelaunch() throws {
        let suite = testDefaultsDomain("Slug.PrintTests.\(UUID())")
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let media = MediaPipeline()
        let model = PrintLayoutModel(defaults: defaults, media: media)
        let sheet = PrintPrinterReference(id: "sheet", name: "Sheet Printer")
        let roll = PrintPrinterReference(id: "roll", name: "Roll Printer")
        #expect(model.type == .prints)
        model.change {
            $0.printer = sheet
            $0.layout.border = 18
        }
        model.selectType(.strip)
        model.change {
            $0.printer = roll
            $0.layout.orientation = .vertical
            $0.layout.gap = 7
            $0.layout.cutApart = true
        }
        #expect(model.type == .strip)
        model.selectType(.contactSheet)
        model.change {
            $0.printer = sheet
            $0.layout.columns = 1
        }
        model.selectType(.prints)
        #expect(model.settings.printer == sheet && model.settings.layout.border == 18)
        model.selectType(.strip)
        let reopened = PrintLayoutModel(defaults: defaults, media: media)
        #expect(reopened.type == .strip)
        #expect(reopened.settings.printer == roll && reopened.settings.layout.gap == 7)
        #expect(reopened.settings.layout.orientation == .vertical && reopened.settings.layout.cutApart)
        reopened.selectType(.contactSheet)
        #expect(reopened.settings.printer == sheet && reopened.settings.layout.columns == 1)
        #expect(reopened.settings.layout.border == 10 * PhotoPrintLayout.pointsPerMillimeter)
    }

    @Test func measurementEditingInterpretsUnitsAndFractions() {
        #expect(PrintLengthUnit.inches.parse("1 3/8") == 99)
        #expect(PrintLengthUnit.inches.parse("1/16") == PrintLengthUnit.inches.step)
        #expect(PrintLengthUnit.millimeters.parse("5,5", locale: Locale(identifier: "fr_FR"))
            == 5.5 * PhotoPrintLayout.pointsPerMillimeter)
        #expect(PrintLengthUnit.millimeters.parse("1/16") == nil)
        #expect(PrintLengthUnit.inches.parse("1/0") == nil)
        #expect(PrintLengthUnit.inches.parse("nan") == nil)
    }

    @Test func quitCanLeavePrintSettingsOpenOrStopWithoutWaitingForAppKit() async throws {
        _ = NSApplication.shared
        let root = testTemporaryDirectory.appending(path: UUID().uuidString)
        let workspace = testWorkspace(supportDirectory: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let window = NSWindow(contentRect: .zero, styleMask: [], backing: .buffered, defer: true)
        var reply: ((Bool) -> Void)?
        var accepted: Bool?
        await withCheckedContinuation { presented in
            workspace.printTask = Task {
                defer { workspace.printTask = nil }
                accepted = await PrintNative.waitForSettings(in: window) { callback in
                    reply = callback
                    presented.resume()
                }
            }
        }
        defer { workspace.printTask?.cancel() }
        let answer = try #require(reply)
        var prompts: [Workspace.QuitPrompt] = []
        let stay = await workspace.prepareToQuit { prompts.append($0); return false }.value
        #expect(!stay && !workspace.isQuitting && accepted == nil)
        let quit = await workspace.prepareToQuit { prompts.append($0); return true }.value
        #expect(quit && prompts == [.stopPrint(settingsOpen: false), .stopPrint(settingsOpen: false)])
        #expect(accepted == false && workspace.printTask == nil)
        answer(true)
        #expect(accepted == false)
    }

    @Test func onlySheetsOfferPaperSizeAndOrientationInThePrintPanel() {
        _ = NSApplication.shared
        let roll = PrintNative.settingsPanel(isRoll: true).options
        #expect(roll.contains([.showsCopies, .showsPageRange]))
        #expect(roll.isDisjoint(with: [.showsPaperSize, .showsOrientation, .showsPageSetupAccessory]))
        let sheet = PrintNative.settingsPanel(isRoll: false).options
        #expect(sheet.contains([.showsPaperSize, .showsOrientation, .showsCopies, .showsPageRange]))
    }

    @Test func m04sStripRequestsDitheredPhotosAtTheApprovedSize() throws {
        _ = NSApplication.shared
        let roll = PrintRoll(widthMM: 110, sideMargin: 3 * PhotoPrintLayout.pointsPerMillimeter, usesM04SDriver: true)
        let info = NSPrintInfo(dictionary: [:])
        PrintNative.configure(info, pageCount: 2)
        info.printSettings["m04s-dithering"] = "blue-noise"
        PrintNative.applyStripDefaults(info, roll: roll)
        let segment = try #require(info.copy() as? NSPrintInfo)
        let size = CGSize(width: roll.width, height: 76.65 * PhotoPrintLayout.pointsPerMillimeter)
        segment.setRollPaper(size: size, roll: roll)
        segment.updateFromPMPrintSettings()
        #expect(PrintNative.sizesMatch(segment.paperSize, size))
        #expect(segment.printSettings["m04s-rendering"] as? String == "photo")
        #expect(segment.printSettings["m04s-dithering"] as? String == "blue-noise")
        #expect(segment.printSettings["m04s-roll-length"] as? String == "paper-size")
        #expect(segment.printSettings["m04s-trim-blank-paper"] as? String == "off")
        #expect(segment.printSettings["fit-to-page"] as? String == "false")
    }

    @Test func stripDefaultsRespectDriverChoicesAndLeaveOtherDestinationsAlone() {
        _ = NSApplication.shared
        let m04s = PrintRoll(widthMM: 110, usesM04SDriver: true)
        let info = NSPrintInfo(dictionary: [:])
        PrintNative.configure(info, pageCount: 1)
        PrintNative.applyStripDefaults(info, roll: nil)
        PrintNative.applyStripDefaults(info, roll: PrintRoll(widthMM: 110))
        info.jobDisposition = .save
        PrintNative.applyStripDefaults(info, roll: m04s)
        #expect(info.printSettings["m04s-rendering"] == nil)
        #expect(info.printSettings["m04s-roll-length"] == nil)
        #expect(info.printSettings["m04s-trim-blank-paper"] == nil)
        #expect(info.printSettings["fit-to-page"] == nil)

        info.jobDisposition = .spool
        info.printSettings["m04s-rendering"] = "text"
        info.printSettings["m04s-roll-length"] = "auto"
        info.printSettings["m04s-trim-blank-paper"] = "on"
        PrintNative.applyStripDefaults(info, roll: m04s)
        #expect(info.printSettings["m04s-rendering"] as? String == "text")
        #expect(info.printSettings["m04s-roll-length"] as? String == "auto")
        #expect(info.printSettings["m04s-trim-blank-paper"] as? String == "on")
    }

    @Test func shortStripAcceptsItsActualSizeAndRejectsWrongPaperAndClipping() throws {
        _ = NSApplication.shared
        let mm = PhotoPrintLayout.pointsPerMillimeter
        let roll = PrintRoll(widthMM: 110, sideMargin: 3 * mm)
        let portrait = PhotoPrintLayout.Source(pixels: CGSize(width: 2_000, height: 3_000), filename: "Portrait.jpg")
        let plan = PhotoPrintLayout.resolve(.init(type: .strip, paper: roll.geometry, options: .init(for: .strip),
                                                 sources: [portrait]))
        let page = try #require(plan.pages.first)
        #expect(page.size.width > page.size.height)
        let info = NSPrintInfo(dictionary: [:])
        info.setRollPaper(size: page.size, roll: roll)
        PrintNative.configure(info, pageCount: 1)
        #expect(PrintNative.rollPageIssue(page, info: info) == nil)

        let fixed = CGSize(width: roll.width, height: 150 * mm)
        info.setRollPaper(size: fixed, roll: roll)
        let issue = try #require(PrintNative.rollPageIssue(page, info: info))
        #expect(issue.contains(PrintLengthUnit.millimeters.dimension(page.size)))
        #expect(issue.contains(PrintLengthUnit.millimeters.dimension(fixed)))

        info.setRollPaper(size: CGSize(width: page.size.height, height: page.size.width), roll: roll)
        #expect(PrintNative.rollPageIssue(page, info: info) != nil)
        info.setRollPaper(size: page.size, roll: PrintRoll(widthMM: 110, sideMargin: 6 * mm))
        #expect(PrintNative.rollPageIssue(page, info: info)?.contains("margins") == true)
    }

    @Test(arguments: [76.6666667, 150, 303.3333333])
    func nativePrintViewKeepsBordersAtThePaperEdge(lengthMM: Double) throws {
        _ = NSApplication.shared
        let root = testTemporaryDirectory.appending(path: "Slug-Native-Print-Test-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let input = root.appending(path: "Artwork.pdf")
        let output = root.appending(path: "Print-to-File.pdf")
        let roll = PrintRoll(widthMM: 110, sideMargin: 3 * PhotoPrintLayout.pointsPerMillimeter)
        let size = CGSize(width: roll.width, height: lengthMM * PhotoPrintLayout.pointsPerMillimeter)
        var box = CGRect(origin: .zero, size: size)
        let context = try #require(CGContext(input as CFURL, mediaBox: &box, nil))
        let border = 5 * PhotoPrintLayout.pointsPerMillimeter
        for _ in 0..<2 {
            context.beginPDFPage(nil)
            context.setFillColor(gray: 0, alpha: 1)
            context.fill(box.insetBy(dx: border, dy: border))
            context.endPDFPage()
        }
        context.closePDF()
        let info = NSPrintInfo(dictionary: [:])
        info.setRollPaper(size: size, roll: roll)
        PrintNative.configure(info, pageCount: 2)
        info.jobDisposition = .save
        info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = output
        let document = try #require(PDFDocument(url: input))
        let operation = try #require(PrintNative.operation(for: document, info: info))
        operation.showsPrintPanel = false
        operation.showsProgressPanel = false
        try #require(operation.printInfo.jobDisposition == .save)
        try #require(operation.run())
        let result = try #require(CGPDFDocument(output as CFURL))
        #expect(result.numberOfPages == 2)
        for index in 1...2 {
            let page = try #require(result.page(at: index))
            #expect(PrintNative.sizesMatch(page.getBoxRect(.mediaBox).size, size))
            let samples = try grayscale(page)
            let pad = PhotoPrintLayout.pointsPerMillimeter
            let mid = size.height / 2
            #expect(samples(border - pad, mid) > 240)
            #expect(samples(border + pad, mid) < 30)
            #expect(samples(size.width - border - pad, mid) < 30)
            #expect(samples(size.width - border + pad, mid) > 240)
            #expect(samples(size.width / 2, border - pad) > 240)
            #expect(samples(size.width / 2, border + pad) < 30)
            #expect(samples(size.width / 2, size.height - border - pad) < 30)
            #expect(samples(size.width / 2, size.height - border + pad) > 240)
        }
    }

    @Test(arguments: ["complete", "failure", "stop", "stopLast", "badRange"])
    func splitPrintSubmitsOnlyPreparedPagesAndKeepsPriorReceipts(_ mode: String) async throws {
        let url = testTemporaryDirectory.appending(path: "Print-Segments-\(UUID()).pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        var box = CGRect(x: 0, y: 0, width: 100, height: 100)
        let pdf = try #require(CGContext(url as CFURL, mediaBox: &box, nil))
        for height in [100, 200, 300] {
            box.size.height = CGFloat(height)
            let size = Data(bytes: &box, count: MemoryLayout<CGRect>.size)
            pdf.beginPDFPage([kCGPDFContextMediaBox: size] as CFDictionary)
            pdf.fill(box)
            pdf.endPDFPage()
        }
        pdf.closePDF()
        let task = Task {
            var receipts = [Int]()
            var pages = [CGFloat]()
            do {
                let selected = mode == "badRange" ? 1..<4 : 1..<3
                try await PrintNative.submit(url, count: 3, split: selected, accepted: { count, total, destination in
                    #expect(total == 2 && destination == nil)
                    receipts.append(count)
                }, send: { document, index in
                    #expect(document.pageCount == 1)
                    pages.append(document.page(at: 0)?.bounds(for: .mediaBox).height ?? 0)
                    if mode == "stop" || (mode == "stopLast" && index == 1) {
                        withUnsafeCurrentTask { $0?.cancel() }
                    }
                    return mode != "failure" || index == 0
                })
                #expect(mode == "complete")
            } catch is CancellationError {
                #expect(mode == "stop" || mode == "stopLast")
            } catch PrintPhotoFailure.couldNotPrint {
                #expect(mode == "failure")
            } catch PrintPhotoFailure.couldNotCreatePDF {
                #expect(mode == "badRange")
            }
            return (pages, receipts)
        }
        let (pages, receipts) = try await task.value
        #expect(pages == (mode == "badRange" ? [] : mode == "stop" ? [200] : [200, 300]))
        #expect(receipts == (mode == "badRange" ? [] : (mode == "complete" || mode == "stopLast") ? [0, 1, 2] : [0, 1]))
    }

    @Test func pdfContainsApprovedRollPageBoxesAndRejectsAChangedOriginal() async throws {
        let directory = testTemporaryDirectory.appending(path: "Slug-PDF-Test-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for (index, orientation) in [CGImagePropertyOrientation.up, .right, .up].enumerated() {
            try jpeg(at: directory.appending(path: "Photo-\(index).jpg"), orientation: orientation)
        }
        var captures: [PhotoCapture] = []
        for try await scan in PhotoLibrary.scan(directory) where scan.isComplete { captures = scan.captures }
        let photos = captures.sorted { $0.filename < $1.filename }.map { PrintPhoto(file: $0.primary, filename: $0.filename) }
        #expect(photos.count == 3)
        let media = MediaPipeline()
        var sources: [PhotoPrintLayout.Source] = []
        for photo in photos { sources.append(await photo.inspect(using: media)) }
        #expect(sources.map(\.pixels) == [CGSize(width: 600, height: 400), CGSize(width: 400, height: 600),
                                         CGSize(width: 600, height: 400)])
        var options = PhotoPrintLayout.Options(for: .strip)
        options.direction = .column
        options.cutApart = true
        let mm = PhotoPrintLayout.pointsPerMillimeter
        let roll = PhotoPrintLayout.Paper.roll(width: 110 * mm, sideMargin: 3 * mm, startMargin: 0, endMargin: 0,
                                              minimumLength: 10 * mm, maximumLength: 250 * mm)
        let plan = PhotoPrintLayout.resolve(.init(type: .strip, paper: roll, options: options, sources: sources))
        #expect(plan.pages.count == 2)
        let url = try await PrintPhotoPDF.render(plan: plan, photos: photos, sources: sources, media: media)
        defer { try? FileManager.default.removeItem(at: url) }
        let pdf = try #require(CGPDFDocument(url as CFURL))
        #expect(pdf.numberOfPages == plan.pages.count)
        for (index, page) in plan.pages.enumerated() {
            let mediaBox = try #require(pdf.page(at: index + 1)).getBoxRect(.mediaBox)
            #expect(abs(mediaBox.width - page.size.width) < 0.01)
            #expect(abs(mediaBox.height - page.size.height) < 0.01)
        }
        let saved = directory.appending(path: "Selected.pdf")
        try await PrintNative.savePDF(url, count: 2, range: 0..<2, to: saved)
        #expect(try Data(contentsOf: saved) == Data(contentsOf: url))
        try await PrintNative.savePDF(url, count: 2, range: 1..<2, to: saved)
        let subset = try #require(CGPDFDocument(saved as CFURL))
        #expect(subset.numberOfPages == 1)
        #expect(subset.page(at: 1)?.getBoxRect(.mediaBox) == pdf.page(at: 2)?.getBoxRect(.mediaBox))
        let first = try #require(pdf.page(at: 1))
        let page = plan.pages[0]
        let photosOnPage = page.placements
        let center = page.size.width / 2
        let pixels = try grayscale(first)
        let topBorder = pixels(center, 2 * mm)
        let printCenter = pixels(center, photosOnPage[0].frame.midY)
        let cut = pixels(center, page.horizontalCutGuides[0])
        let bottomBorder = pixels(center, page.size.height - 2 * mm)
        #expect(topBorder > 240)
        #expect(printCenter < 180)
        #expect(cut > 240)
        #expect(bottomBorder > 240)
        try jpeg(at: photos[1].file.url, orientation: .up)
        do {
            let unexpected = try await PrintPhotoPDF.render(plan: plan, photos: photos, sources: sources, media: media)
            try? FileManager.default.removeItem(at: unexpected)
            Issue.record("The output included a file that changed after layout.")
        } catch let failure as PrintPhotoFailure {
            guard case .unavailable(index: 1, filename: _) = failure else {
                Issue.record("Unexpected error \(failure)")
                return
            }
        }
    }

    private func grayscale(_ page: CGPDFPage) throws -> (CGFloat, CGFloat) -> UInt8 {
        let size = page.getBoxRect(.mediaBox).size
        let width = Int(size.width.rounded(.up)), height = Int(size.height.rounded(.up))
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                             space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.drawPDFPage(page)
        let samples = Data(bytes: try #require(context.data), count: width * height)
        return { x, y in samples[Int(y) * width + Int(x)] }
    }

    private func jpeg(at url: URL, orientation: CGImagePropertyOrientation) throws {
        let context = try #require(CGContext(data: nil, width: 600, height: 400, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 600, height: 400))
        let image = try #require(context.makeImage())
        let encoder = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(encoder, image, [kCGImagePropertyOrientation: orientation.rawValue] as CFDictionary)
        #expect(CGImageDestinationFinalize(encoder))
    }
}
