import Foundation
import ImageIO

/// Camera facts from the file's primary image, before display or sort formatting.
public struct CaptureImageFacts: Sendable {
    public struct Number: Sendable {
        public let double: Double
        public let decimal: Decimal?
        public var positive: Double? { double > 0 ? double : nil }

        fileprivate init?(_ raw: Any?) {
            guard let value = raw as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
                  value.doubleValue.isFinite else { return nil }
            double = value.doubleValue
            let decimal = value.decimalValue
            self.decimal = decimal.isNaN ? nil : decimal
        }
    }

    public let width: Decimal?
    public let height: Decimal?
    public let swapsDimensions: Bool
    public let orientedPixelDimensions: (width: Int, height: Int)?
    public let exposureTime: Number?
    public let aperture: Number?
    public let focalLength: Number?
    public let exposureBias: Number?
    public let iso: Decimal?
    public let positiveISO: Double?
    public let make: String?
    public let model: String?
    public let lens: String?
    public let serial: String?

    fileprivate init(properties: [CFString: Any]) {
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let auxiliary = properties[kCGImagePropertyExifAuxDictionary] as? [CFString: Any] ?? [:]
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]

        let pixelWidth = properties[kCGImagePropertyPixelWidth]
        let pixelHeight = properties[kCGImagePropertyPixelHeight]
        width = Number(pixelWidth)?.decimal
        height = Number(pixelHeight)?.decimal
        swapsDimensions = (5...8).contains(properties[kCGImagePropertyOrientation] as? Int ?? 1)
        if let width = pixelWidth as? Int, width > 0, let height = pixelHeight as? Int, height > 0 {
            orientedPixelDimensions = swapsDimensions ? (height, width) : (width, height)
        } else {
            orientedPixelDimensions = nil
        }

        exposureTime = Number(exif[kCGImagePropertyExifExposureTime])
        aperture = Number(exif[kCGImagePropertyExifFNumber])
        focalLength = Number(exif[kCGImagePropertyExifFocalLength])
        exposureBias = Number(exif[kCGImagePropertyExifExposureBiasValue])
        let legacyISO = (exif[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber])?.first
        let sensitivities = [legacyISO, exif[kCGImagePropertyExifISOSpeed],
                             exif[kCGImagePropertyExifStandardOutputSensitivity],
                             exif[kCGImagePropertyExifRecommendedExposureIndex]].compactMap(Number.init)
        iso = sensitivities.lazy.compactMap(\.decimal).first
        positiveISO = sensitivities.lazy.compactMap(\.positive).first

        make = Self.text(tiff[kCGImagePropertyTIFFMake])
        model = Self.text(tiff[kCGImagePropertyTIFFModel])
        lens = Self.text(exif[kCGImagePropertyExifLensModel]) ?? Self.text(auxiliary[kCGImagePropertyExifAuxLensModel])
        serial = Self.text(exif[kCGImagePropertyExifBodySerialNumber]) ?? Self.text(auxiliary[kCGImagePropertyExifAuxSerialNumber])
    }

    private static func text(_ raw: Any?) -> String? {
        guard let value = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        return value
    }
}

extension XMPStore {
    public static func readCameraFacts(for image: URL) -> CaptureImageFacts? {
        guard !Task.isCancelled else { return nil }
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(image as CFURL, options),
              CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), options)
                as? [CFString: Any], !Task.isCancelled else { return nil }
        return CaptureImageFacts(properties: properties)
    }
}
