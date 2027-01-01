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

    // Headers describe stored pixels. A decoded ReviewImage is already upright.
    static func swapsAxes(_ orientation: Int?) -> Bool {
        (5...8).contains(orientation ?? 1)
    }

    static func displaySize(in properties: [CFString: Any]) -> CGSize? {
        guard let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0 else { return nil }
        return swapsAxes(properties[kCGImagePropertyOrientation] as? Int)
            ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
    }

    public init(remote: RemoteCameraFacts) {
        width = remote.width.map { Decimal($0) }
        height = remote.height.map { Decimal($0) }
        swapsDimensions = Self.swapsAxes(remote.orientation)
        if let w = remote.width, let h = remote.height, w > 0, h > 0 {
            orientedPixelDimensions = swapsDimensions ? (h, w) : (w, h)
        } else {
            orientedPixelDimensions = nil
        }
        exposureTime = Number(remote.exposureTime)
        aperture = Number(remote.aperture)
        focalLength = Number(remote.focalLength)
        exposureBias = Number(remote.exposureBias)
        iso = Number(remote.iso)?.decimal
        positiveISO = Number(remote.iso)?.positive
        make = Self.text(remote.make)
        model = Self.text(remote.model)
        lens = Self.text(remote.lens)
        serial = Self.text(remote.serial)
    }

    init(properties: [CFString: Any], fallback: RawPreviewService.Result? = nil) {
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let auxiliary = properties[kCGImagePropertyExifAuxDictionary] as? [CFString: Any] ?? [:]
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]

        let pixelWidth = properties[kCGImagePropertyPixelWidth] ?? fallback.flatMap(\.width).map { $0 as Any }
        let pixelHeight = properties[kCGImagePropertyPixelHeight] ?? fallback.flatMap(\.height).map { $0 as Any }
        width = Number(pixelWidth)?.decimal
        height = Number(pixelHeight)?.decimal
        swapsDimensions = Self.swapsAxes(properties[kCGImagePropertyOrientation] as? Int ?? fallback?.orientation)
        if let width = pixelWidth as? Int, width > 0, let height = pixelHeight as? Int, height > 0 {
            orientedPixelDimensions = swapsDimensions ? (height, width) : (width, height)
        } else {
            orientedPixelDimensions = nil
        }

        exposureTime = Number(exif[kCGImagePropertyExifExposureTime]) ?? Number(fallback?.shutter)
        aperture = Number(exif[kCGImagePropertyExifFNumber]) ?? Number(fallback?.aperture)
        focalLength = Number(exif[kCGImagePropertyExifFocalLength]) ?? Number(fallback?.focalLength)
        exposureBias = Number(exif[kCGImagePropertyExifExposureBiasValue])
        let legacyISO = (exif[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber])?.first
        let sensitivities = [legacyISO, exif[kCGImagePropertyExifISOSpeed],
                             exif[kCGImagePropertyExifStandardOutputSensitivity],
                             exif[kCGImagePropertyExifRecommendedExposureIndex]].compactMap(Number.init)
        iso = sensitivities.lazy.compactMap(\.decimal).first ?? Number(fallback?.iso)?.decimal
        positiveISO = sensitivities.lazy.compactMap(\.positive).first ?? fallback?.iso

        make = Self.text(tiff[kCGImagePropertyTIFFMake]) ?? fallback?.make
        model = Self.text(tiff[kCGImagePropertyTIFFModel]) ?? fallback?.model
        lens = Self.text(exif[kCGImagePropertyExifLensModel]) ?? Self.text(auxiliary[kCGImagePropertyExifAuxLensModel])
            ?? fallback?.lens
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
        let properties = cameraFactProperties(for: image)
        guard !Task.isCancelled else { return nil }
        let apple = properties.map { CaptureImageFacts(properties: $0) }
        if let file = rawCameraFactSource(for: image, apple: apple),
           let fallback = RawPreviewService.read(file, preview: false) {
            return CaptureImageFacts(properties: properties ?? [:], fallback: fallback)
        }
        return apple
    }

    public nonisolated(nonsending) static func loadCameraFacts(for image: URL) async -> CaptureImageFacts? {
        guard !Task.isCancelled else { return nil }
        let properties = cameraFactProperties(for: image)
        guard !Task.isCancelled else { return nil }
        let apple = properties.map { CaptureImageFacts(properties: $0) }
        guard let file = rawCameraFactSource(for: image, apple: apple) else { return apple }
        let fallback = await RawPreviewService.readFacts(file)
        guard !Task.isCancelled else { return nil }
        return fallback.map { CaptureImageFacts(properties: properties ?? [:], fallback: $0) } ?? apple
    }

    private static func cameraFactProperties(for image: URL) -> [CFString: Any]? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(image as CFURL, options),
              CGImageSourceGetCount(source) > 0 else { return nil }
        return CGImageSourceCopyPropertiesAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), options) as? [CFString: Any]
    }

    private static func rawCameraFactSource(for image: URL, apple: CaptureImageFacts?) -> PhotoFile? {
        guard RawPreviewService.supports(image),
              apple?.orientedPixelDimensions == nil || apple?.make == nil || apple?.model == nil
                || apple?.exposureTime == nil || apple?.aperture == nil || apple?.focalLength == nil
                || apple?.positiveISO == nil else { return nil }
        return PhotoFile(url: image, kind: .raw)
    }
}
