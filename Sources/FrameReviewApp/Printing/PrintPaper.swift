import AppKit
import ApplicationServices
import FrameReviewCore

struct PrintPaper: Identifiable, Equatable, Codable {
    let id: String
    let name: String
    let size: CGSize
    let imageable: CGRect
    var nativeName: String?

    static func standard(_ id: String, _ name: String, _ width: CGFloat, _ height: CGFloat) -> Self {
        let size = CGSize(width: width, height: height)
        return Self(id: id, name: name, size: size, imageable: CGRect(origin: .zero, size: size))
    }

    static let letter = standard("letter", "Letter", 612, 792)
    static let a4 = standard("a4", "A4", 210 * PhotoPrintLayout.pointsPerMillimeter, 297 * PhotoPrintLayout.pointsPerMillimeter)
    static let standardSheets = [
        letter, a4, standard("legal", "Legal", 612, 1008),
        standard("4x6", "4 × 6 in", 288, 432), standard("5x7", "5 × 7 in", 360, 504),
        standard("8x10", "8 × 10 in", 576, 720),
    ]
    static var localDefault: Self {
        let region = Locale.current.region?.identifier ?? ""
        return ["US", "CA", "MX", "PH"].contains(region) ? letter : a4
    }

    func geometry(landscape: Bool) -> PhotoPrintLayout.Paper {
        if landscape {
            let bounds = CGRect(x: imageable.minY, y: size.width - imageable.maxX,
                                width: imageable.height, height: imageable.width)
            return .sheet(size: CGSize(width: size.height, height: size.width), imageable: bounds)
        }
        return .sheet(size: size, imageable: imageable)
    }
}

struct PrintRoll: Equatable, Identifiable {
    let widthMM: Int
    var id: String { "roll-\(widthMM)" }
    var label: String { "\(widthMM) mm Roll" }
    var width: CGFloat { CGFloat(widthMM) * PhotoPrintLayout.pointsPerMillimeter }
    var sideMargin: CGFloat = 0
    var usesM04SDriver = false

    var geometry: PhotoPrintLayout.Paper {
        let mm = PhotoPrintLayout.pointsPerMillimeter
        return .roll(width: width, sideMargin: sideMargin, startMargin: 0, endMargin: 0,
                     minimumLength: 10 * mm, maximumLength: 5_548 * mm)
    }

    static let widths = [53, 80, 110]
}

struct PrintPrinter: Identifiable {
    let reference: PrintPrinterReference
    let papers: [PrintPaper]
    let defaultPaper: PrintPaper?
    let roll: PrintRoll?
    var id: String { reference.id }
    var name: String { reference.name }

    @MainActor static func installed() -> [Self] {
        NSPrinter.printerNames.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.compactMap { name -> Self? in
            guard let queue = NSPrinter(name: name) else { return nil }
            let info = NSPrintInfo(dictionary: [:])
            info.printer = queue
            guard let printer = info.corePrinter, let id = PMPrinterGetID(printer) else { return nil }
            var paperList: Unmanaged<CFArray>?
            let status = PMPrinterGetPaperList(printer, &paperList)
            let papers: [PrintPaper]
            if status == noErr, let list = paperList?.takeUnretainedValue() {
                papers = (0..<CFArrayGetCount(list)).compactMap { index in
                    guard let entry = CFArrayGetValueAtIndex(list, index) else { return nil }
                    return readPaper(OpaquePointer(entry), printer: printer)
                }
            } else {
                papers = []
            }
            let defaultPaper = papers.first { $0.nativeName == info.paperName?.rawValue || $0.id == info.paperName?.rawValue }
                ?? PrintPaper.read(from: info)
            return Self(reference: .init(id: id as String, name: name), papers: papers,
                        defaultPaper: defaultPaper, roll: m04sRoll(queue: queue, papers: papers))
        }
    }

    private static func readPaper(_ paper: PMPaper, printer: PMPrinter) -> PrintPaper? {
        var id: Unmanaged<CFString>?
        var ppdName: Unmanaged<CFString>?
        var name: Unmanaged<CFString>?
        var width = 0.0, height = 0.0
        var margins = PMPaperMargins()
        guard PMPaperGetID(paper, &id) == noErr, let id = id?.takeUnretainedValue() as String?,
              PMPaperGetWidth(paper, &width) == noErr, PMPaperGetHeight(paper, &height) == noErr,
              width > 0, height > 0, PMPaperGetMargins(paper, &margins) == noErr else { return nil }
        PMPaperGetPPDPaperName(paper, &ppdName)
        PMPaperCreateLocalizedName(paper, printer, &name)
        let bounds = CGRect(x: margins.left, y: margins.top,
                            width: width - margins.left - margins.right, height: height - margins.top - margins.bottom)
        return PrintPaper(id: id, name: name?.takeRetainedValue() as String? ?? id, size: CGSize(width: width, height: height),
                          imageable: bounds, nativeName: ppdName?.takeUnretainedValue() as String? ?? id)
    }

    @MainActor private static func m04sRoll(queue: NSPrinter, papers: [PrintPaper]) -> PrintRoll? {
        let namedM04S = [queue.name, queue.type.rawValue].contains { $0.localizedCaseInsensitiveContains("M04S") }
        let mm = PhotoPrintLayout.pointsPerMillimeter
        // The driver advertises the currently loaded width in its named 50/100/150 mm media.
        for width in PrintRoll.widths {
            let stock = papers.filter { abs($0.size.width / mm - CGFloat(width)) < 0.5 }
            let lengths = Set(stock.map { Int(($0.size.height / mm).rounded()) })
            guard lengths.isSuperset(of: [50, 100, 150]) || namedM04S && lengths.contains(100) else { continue }
            let margin = stock.map { max($0.imageable.minX, $0.size.width - $0.imageable.maxX) }.max() ?? 0
            return PrintRoll(widthMM: width, sideMargin: max(3 * mm, margin), usesM04SDriver: namedM04S)
        }
        return nil
    }
}

@MainActor
extension PrintPaper {
    static func read(from info: NSPrintInfo) -> Self? {
        let size = info.paperSize
        guard size.width > 0, size.height > 0 else { return nil }
        let bounds = info.topLeftImageableBounds
        let landscape = info.orientation == .landscape
        let portrait = landscape ? CGSize(width: size.height, height: size.width) : size
        let unrotated = landscape
            ? CGRect(x: size.height - bounds.maxY, y: bounds.minX, width: bounds.height, height: bounds.width)
            : bounds
        return Self(id: info.paperName?.rawValue ?? "custom", name: info.localizedPaperName ?? "Custom Paper",
                    size: portrait, imageable: unrotated, nativeName: info.paperName?.rawValue)
    }
}

@MainActor
extension NSPrintInfo {
    fileprivate var corePrinter: PMPrinter? {
        var printer: PMPrinter?
        guard PMSessionGetCurrentPrinter(OpaquePointer(pmPrintSession()), &printer) == noErr else { return nil }
        return printer
    }

    var queueID: String? { corePrinter.flatMap { PMPrinterGetID($0) as String? } }

    var topLeftImageableBounds: CGRect {
        let bounds = imageablePageBounds
        return CGRect(x: bounds.minX, y: paperSize.height - bounds.maxY, width: bounds.width, height: bounds.height)
    }

    func setRollPaper(size: CGSize, roll: PrintRoll) {
        orientation = .portrait
        var margins = PMPaperMargins()
        margins.left = roll.sideMargin
        margins.right = roll.sideMargin
        var custom: PMPaper?
        let label = "Slug \(roll.label)" as CFString
        guard PMPaperCreateCustom(corePrinter, "slug-photo-strip" as CFString, label,
                                  size.width, size.height, &margins, &custom) == noErr, let custom else {
            paperSize = size
            return
        }
        defer { PMRelease(UnsafeRawPointer(custom)) }
        var format: PMPageFormat?
        guard PMCreatePageFormatWithPMPaper(&format, custom) == noErr, let format else {
            paperSize = size
            return
        }
        defer { PMRelease(UnsafeRawPointer(format)) }
        if PMCopyPageFormat(format, OpaquePointer(pmPageFormat())) == noErr {
            updateFromPMPageFormat()
        } else {
            paperSize = size
        }
    }
}
