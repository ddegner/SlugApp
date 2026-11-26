import Foundation
import FrameReviewCore
import ImageIO

enum CaptureInfoField: String, CaseIterable, Codable, Identifiable, Sendable {
    case captureDate, captureTime, shutterSpeed, aperture, iso, focalLength
    case dimensions, fileSize, camera, lens, exposureCompensation

    var id: String { rawValue }

    var title: String {
        switch self {
        case .captureDate: "Capture date"
        case .captureTime: "Capture time"
        case .shutterSpeed: "Shutter speed"
        case .aperture: "Aperture"
        case .iso: "ISO"
        case .focalLength: "Focal length"
        case .dimensions: "Dimensions"
        case .fileSize: "File size"
        case .camera: "Camera"
        case .lens: "Lens"
        case .exposureCompensation: "Exposure compensation"
        }
    }
}

struct CaptureInfo: Equatable, Sendable {
    private let values: [CaptureInfoField: String]
    static let empty = Self(values: [:])

    subscript(field: CaptureInfoField) -> String? { values[field] }

    static func read(for url: URL, includeImageFacts: Bool = true) async -> Self {
        await Reader.shared.read(url, includeImageFacts: includeImageFacts)
    }

    // Rapid arrow-key review can cancel queued reads without starting another
    // ImageIO job. The synchronous metadata inspection stays off the main actor.
    private actor Reader {
        static let shared = Reader()

        func read(_ url: URL, includeImageFacts: Bool) -> CaptureInfo {
            guard !Task.isCancelled, url.isFileURL,
                  let file = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  file.isRegularFile == true else { return .empty }

            var values: [CaptureInfoField: String] = [:]
            if let size = file.fileSize {
                values[.fileSize] = ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
            }

            if let clock = PhotoLibrary.originalCaptureText(for: url),
               let separator = clock.firstIndex(of: "T"),
               let date = CaptureInfo.formattedDate(clock[..<separator]) {
                values[.captureDate] = date
                let time = clock[clock.index(after: separator)...]
                values[.captureTime] = CaptureInfo.formattedTime(time)
            }
            guard !Task.isCancelled else { return .empty }
            guard includeImageFacts else { return CaptureInfo(values: values) }

            let options = [kCGImageSourceShouldCache: false] as CFDictionary
            if let source = CGImageSourceCreateWithURL(url as CFURL, options),
               CGImageSourceGetCount(source) > 0,
               let properties = CGImageSourceCopyPropertiesAtIndex(
                   source, CGImageSourceGetPrimaryImageIndex(source), options
               ) as? [CFString: Any] {
                CaptureInfo.addImageFacts(properties, to: &values)
            }

            return Task.isCancelled ? .empty : CaptureInfo(values: values)
        }
    }

    private static func addImageFacts(
        _ properties: [CFString: Any], to values: inout [CaptureInfoField: String]
    ) {
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let exifAux = properties[kCGImagePropertyExifAuxDictionary] as? [CFString: Any] ?? [:]
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        if let seconds = positiveNumber(exif[kCGImagePropertyExifExposureTime]) {
            values[.shutterSpeed] = formattedShutter(seconds)
        }
        if let aperture = positiveNumber(exif[kCGImagePropertyExifFNumber]) {
            values[.aperture] = "ƒ/" + decimal(aperture)
        }
        let iso = (exif[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber])?.first
        if let sensitivity = positiveNumber(iso)
            ?? positiveNumber(exif[kCGImagePropertyExifISOSpeed])
            ?? positiveNumber(exif[kCGImagePropertyExifStandardOutputSensitivity])
            ?? positiveNumber(exif[kCGImagePropertyExifRecommendedExposureIndex]) {
            values[.iso] = decimal(sensitivity, maximumFractionDigits: 0)
        }
        if let focalLength = positiveNumber(exif[kCGImagePropertyExifFocalLength]) {
            values[.focalLength] = decimal(focalLength) + " mm"
        }
        if let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
           let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0 {
            // Report the orientation-corrected image dimensions from ImageIO.
            // RAW sensor margins and the embedded JPEG may have different dimensions.
            let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
            values[.dimensions] = (5...8).contains(orientation) ? "\(height) × \(width)" : "\(width) × \(height)"
        }
        values[.camera] = cameraName(make: cleanText(tiff[kCGImagePropertyTIFFMake]),
                                     model: cleanText(tiff[kCGImagePropertyTIFFModel]))
        values[.lens] = cleanText(exif[kCGImagePropertyExifLensModel]) ?? cleanText(exifAux[kCGImagePropertyExifAuxLensModel])
        if let compensation = number(exif[kCGImagePropertyExifExposureBiasValue]) {
            let sign = compensation > 0 ? "+" : ""
            values[.exposureCompensation] = sign + decimal(compensation) + " EV"
        }
    }

    private static func number(_ value: Any?) -> Double? {
        guard let value = value as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
              value.doubleValue.isFinite else { return nil }
        return value.doubleValue
    }

    private static func positiveNumber(_ value: Any?) -> Double? {
        guard let number = number(value), number > 0 else { return nil }
        return number
    }

    private static func cleanText(_ value: Any?) -> String? {
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        return text
    }

    private static func cameraName(make: String?, model: String?) -> String? {
        guard let make, let model else { return model ?? make }
        if let brand = make.split(separator: " ").first,
           let match = model.range(of: brand, options: [.anchored, .caseInsensitive]),
           match.upperBound == model.endIndex || !model[match.upperBound].isLetter && !model[match.upperBound].isNumber {
            return model
        }
        return make + " " + model
    }

    private static func formattedDate(_ day: Substring) -> String? {
        // Use a fixed zone for the calendar components so the displayed day is
        // the one recorded in the camera, regardless of the Mac's time zone.
        let components = day.split(separator: "-").compactMap { Int($0) }
        guard components.count == 3 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        guard let date = calendar.date(from: DateComponents(year: components[0], month: components[1], day: components[2]))
        else { return nil }
        return date.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, calendar: calendar, timeZone: .gmt))
    }

    private static func formattedTime(_ time: Substring) -> String {
        guard let offset = time.firstIndex(where: { $0 == "+" || $0 == "-" }) else { return String(time) }
        return "\(time[..<offset]) \(time[offset...])"
    }

    private static func formattedShutter(_ seconds: Double) -> String {
        if seconds < 0.25 {
            let reciprocal = 1 / seconds
            let denominator = reciprocal.rounded()
            if denominator.isFinite, abs(reciprocal - denominator) <= 0.005 * reciprocal {
                return "1/\(decimal(denominator, maximumFractionDigits: 0)) s"
            }
        }
        return decimal(seconds, maximumFractionDigits: 4) + " s"
    }

    private static func decimal(_ number: Double, maximumFractionDigits: Int = 1) -> String {
        number.formatted(.number.grouping(.never).precision(.fractionLength(0...maximumFractionDigits)))
    }
}
