import CoreGraphics
import CoreText
import Foundation
import ImageIO

public struct PrintPhoto: Sendable {
    public let file: PhotoFile
    public let filename: String

    public init(file: PhotoFile, filename: String) {
        self.file = file
        self.filename = filename
    }

    public func request(_ representation: ReviewImageRepresentation, pixels: Int) -> ReviewImageRequest {
        ReviewImageRequest(url: file.url, revision: file.revision, isRAW: file.kind == .raw,
                           representation: representation, maximumPixelSize: pixels)
    }

    private func headerSize() -> CGSize? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(file.url as CFURL, options), CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), options)
                as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0 else { return nil }
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        return (5...8).contains(orientation) ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
    }

    @concurrent
    public func inspect(using media: MediaPipeline) async -> PhotoPrintLayout.Source {
        let unavailable = PhotoPrintLayout.Source(pixels: nil, filename: filename)
        guard file.isCurrent(), !Task.isCancelled else { return unavailable }
        let header = headerSize()
        if file.kind == .raster { return file.isCurrent() ? .init(pixels: header, filename: filename) : unavailable }

        // RAW sensor dimensions can include pixels outside the developed image. Measure its
        // aspect from the same non-draft decode used for output.
        let probe = request(.detail, pixels: 1_536)
        if let image = try? await media.image(for: probe, priority: .visible), file.isCurrent() {
            let width = CGFloat(image.image.width), height = CGFloat(image.image.height)
            let actualSide = max(width, height)
            let headerSide = header.map { max($0.width, $0.height) } ?? actualSide
            let factor = image.isNativeResolution ? 1 : max(1, headerSide / actualSide)
            return .init(pixels: CGSize(width: width * factor, height: height * factor), filename: filename)
        }
        guard !Task.isCancelled,
              let embedded = try? await media.image(for: request(.fit, pixels: 8_192), priority: .visible),
              embedded.source == .embeddedRAW, file.isCurrent() else { return unavailable }
        return .init(pixels: CGSize(width: embedded.image.width, height: embedded.image.height), filename: filename,
                     embeddedPreview: true)
    }

    public func preview(for source: PhotoPrintLayout.Source, pixels: Int) -> ReviewImageRequest {
        request(file.kind == .raw && !source.embeddedPreview ? .detail : .fit, pixels: pixels)
    }
}

public enum PrintPhotoFailure: LocalizedError {
    case unavailable(index: Int, filename: String)
    case couldNotCreatePDF
    case couldNotPrint

    public var errorDescription: String? {
        switch self {
        case let .unavailable(_, filename):
            "\(filename) is unavailable or changed. Recheck the folder in Review, then open Print Layout again."
        case .couldNotCreatePDF: "Couldn’t prepare the print PDF."
        case .couldNotPrint: "macOS couldn’t complete the print operation."
        }
    }
}

public enum PrintPhotoPDF {
    @concurrent
    public static func render(
        plan: PhotoPrintLayout.Plan, photos: [PrintPhoto], sources: [PhotoPrintLayout.Source], media: MediaPipeline
    ) async throws -> URL {
        guard plan.canPrint, let first = plan.pages.first, photos.count == sources.count else {
            throw PrintPhotoFailure.couldNotCreatePDF
        }
        let url = FileManager.default.temporaryDirectory.appending(path: "Slug-Print-\(UUID()).pdf")
        var box = CGRect(origin: .zero, size: first.size)
        guard let pdf = CGContext(url as CFURL, mediaBox: &box, nil) else { throw PrintPhotoFailure.couldNotCreatePDF }
        do {
            for page in plan.pages {
                try Task.checkCancellation()
                box = CGRect(origin: .zero, size: page.size)
                let boxData = Data(bytes: &box, count: MemoryLayout<CGRect>.size)
                pdf.beginPDFPage([kCGPDFContextMediaBox: boxData] as CFDictionary)
                for placement in page.placements {
                    let i = placement.sourceIndex
                    let photo = photos[i]
                    let source = sources[i]
                    let failure = PrintPhotoFailure.unavailable(index: i, filename: photo.filename)
                    try Task.checkCancellation()
                    guard photo.file.isCurrent(), let pixels = source.pixels else { throw failure }
                    let inches = max(placement.image.width, placement.image.height) / 72
                    let requested = Int(ceil(min(8_192, max(1, inches * PhotoPrintLayout.outputPPI))))
                    let image: ReviewImage
                    do {
                        image = try await media.image(
                            for: photo.request(source.embeddedPreview ? .fit : .detail,
                                               pixels: source.embeddedPreview ? 8_192 : requested),
                            priority: .preview
                        )
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        throw failure
                    }
                    let width = CGFloat(image.image.width), height = CGFloat(image.image.height)
                    let expectedAspect = pixels.width / pixels.height
                    // Allow a pixel of decode rounding, including for unusually narrow crop ratios.
                    guard photo.file.isCurrent(), source.embeddedPreview == (image.source == .embeddedRAW),
                          abs(width - height * expectedAspect) <= max(2, max(width, height) * 0.01) else { throw failure }
                    autoreleasepool {
                        draw(image.image, at: placement, pageHeight: page.size.height, in: pdf)
                        if let label = placement.label {
                            drawFilename(photo.filename, in: label, pageHeight: page.size.height, context: pdf)
                        }
                    }
                }
                pdf.endPDFPage()
            }
            pdf.closePDF()
            if let i = photos.firstIndex(where: { !$0.file.isCurrent() }) {
                throw PrintPhotoFailure.unavailable(index: i, filename: photos[i].filename)
            }
            return url
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    private static func draw(_ image: CGImage, at placement: PhotoPrintLayout.Placement, pageHeight: CGFloat, in context: CGContext) {
        let frame = pdfRect(placement.frame, pageHeight)
        let rect = pdfRect(placement.image, pageHeight)
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: frame)
        context.interpolationQuality = .high
        context.translateBy(x: rect.midX, y: rect.midY)
        context.rotate(by: -CGFloat(placement.clockwiseTurns) * .pi / 2)
        let swapsAxes = !placement.clockwiseTurns.isMultiple(of: 2)
        let width = swapsAxes ? rect.height : rect.width
        let height = swapsAxes ? rect.width : rect.height
        context.draw(image, in: CGRect(x: -width / 2, y: -height / 2, width: width, height: height))
    }

    private static func drawFilename(_ filename: String, in label: CGRect, pageHeight: CGFloat, context: CGContext) {
        let rect = pdfRect(label, pageHeight)
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 8, nil),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0.12, alpha: 1),
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: filename, attributes: attributes))
        let ellipsis = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: attributes))
        let text = CTLineCreateTruncatedLine(line, Double(rect.width), .middle, ellipsis) ?? line
        let width = CGFloat(CTLineGetTypographicBounds(text, nil, nil, nil))
        context.saveGState()
        context.clip(to: rect)
        context.textMatrix = .identity
        context.textPosition = CGPoint(x: rect.midX - width / 2, y: rect.minY + 3)
        CTLineDraw(text, context)
        context.restoreGState()
    }

    private static func pdfRect(_ rect: CGRect, _ pageHeight: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: pageHeight - rect.maxY, width: rect.width, height: rect.height)
    }
}
