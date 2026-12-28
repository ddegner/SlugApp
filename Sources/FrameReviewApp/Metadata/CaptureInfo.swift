import Foundation
import FrameReviewCore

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

    static func remote(_ bytes: Int64, facts: RemoteCameraFacts? = nil) -> Self {
        var values: [CaptureInfoField: String] = [.fileSize: ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)]
        if let facts {
            addClock(PhotoLibrary.originalCaptureText(for: facts), to: &values)
            addImageFacts(CaptureImageFacts(remote: facts), to: &values)
        }
        return Self(values: values)
    }

    subscript(field: CaptureInfoField) -> String? { values[field] }

    static func read(for url: URL, includeImageFacts: Bool = true) async -> Self {
        await Reader.shared.read(url, includeImageFacts: includeImageFacts)
    }

    // Rapid arrow-key review can cancel queued reads without starting another
    // ImageIO job. The synchronous metadata inspection stays off the main actor.
    private actor Reader {
        static let shared = Reader()

        func read(_ url: URL, includeImageFacts: Bool) async -> CaptureInfo {
            guard !Task.isCancelled, url.isFileURL,
                  let file = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  file.isRegularFile == true else { return .empty }

            var values: [CaptureInfoField: String] = [:]
            if let size = file.fileSize {
                values[.fileSize] = ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
            }

            CaptureInfo.addClock(PhotoLibrary.originalCaptureText(for: url), to: &values)
            guard !Task.isCancelled else { return .empty }
            guard includeImageFacts else { return CaptureInfo(values: values) }

            if let facts = await XMPStore.loadCameraFacts(for: url) {
                CaptureInfo.addImageFacts(facts, to: &values)
            }

            return Task.isCancelled ? .empty : CaptureInfo(values: values)
        }
    }

    private static func addClock(_ clock: String?, to values: inout [CaptureInfoField: String]) {
        guard let clock, let separator = clock.firstIndex(of: "T"),
              let date = formattedDate(clock[..<separator]) else { return }
        values[.captureDate] = date
        values[.captureTime] = formattedTime(clock[clock.index(after: separator)...])
    }

    private static func addImageFacts(
        _ facts: CaptureImageFacts, to values: inout [CaptureInfoField: String]
    ) {
        if let seconds = facts.exposureTime?.positive {
            values[.shutterSpeed] = formattedShutter(seconds)
        }
        if let aperture = facts.aperture?.positive {
            values[.aperture] = "ƒ/" + decimal(aperture)
        }
        if let sensitivity = facts.positiveISO {
            values[.iso] = decimal(sensitivity, maximumFractionDigits: 0)
        }
        if let focalLength = facts.focalLength?.positive {
            values[.focalLength] = decimal(focalLength) + " mm"
        }
        if let size = facts.orientedPixelDimensions {
            // Report the orientation-corrected image dimensions.
            // RAW sensor margins and the embedded JPEG may have different dimensions.
            values[.dimensions] = "\(size.width) × \(size.height)"
        }
        values[.camera] = cameraName(make: facts.make, model: facts.model)
        values[.lens] = facts.lens
        if let compensation = facts.exposureBias?.double {
            let sign = compensation > 0 ? "+" : ""
            values[.exposureCompensation] = sign + decimal(compensation) + " EV"
        }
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
