import Foundation
import FrameReviewMetadata
import ImageIO

public typealias GPSCoordinate = FrameReviewMetadata.GPSCoordinate
public typealias CaptureGPSAvailability = FrameReviewMetadata.CaptureGPSAvailability
public typealias CaptureGPSReport = FrameReviewMetadata.CaptureGPSReport

extension CaptureGPSReport {
    /// Reads the editable IPTC Location Created records without extracting GPS coordinates.
    public static func readEditableLocationCreated(for capture: PhotoCapture, readOrder: MetadataReadOrder = .default) throws -> [IPTCRecord]? {
        try read(for: capture, includesGPS: false, readOrder: readOrder).editableLocationCreated
    }

    public static func read(for capture: PhotoCapture) throws -> Self { try read(for: capture, includesGPS: true) }

    public static func read(for capture: PhotoCapture, includesGPS: Bool, readOrder: MetadataReadOrder = .default) throws -> Self {
        let (primary, paired, sidecar) = try readMetadata(for: capture, includesGPS: includesGPS)
        return combining(primary: primary, paired: paired, sidecar: sidecar, role: capture.primary.role,
                         order: readOrder.resolved(for: capture), ambiguous: capture.hasAmbiguousCompanions)
    }

    private static func readMetadata(
        for capture: PhotoCapture, includesGPS: Bool
    ) throws -> (primary: GPSMetadata, paired: GPSMetadata?, sidecar: GPSMetadata?) {
        try Task.checkCancellation()
        let primary = try GPSMetadata.image(capture.primary, includesGPS: includesGPS)
        let paired = try capture.raster.flatMap { raster in
            raster.url != capture.primary.url ? try GPSMetadata.image(raster, includesGPS: includesGPS) : nil
        }
        let sidecar = try capture.files.first { $0.kind == .xmp }.flatMap {
            capture.hasAmbiguousCompanions ? nil : try GPSMetadata.sidecar($0, includesGPS: includesGPS)
        }
        try Task.checkCancellation()
        return (primary, paired, sidecar)
    }
}

private extension GPSMetadata {
    static func image(_ file: PhotoFile, includesGPS: Bool) throws -> Self {
        try Task.checkCancellation()
        guard file.isCurrent() else { return .unavailable }
        let imageOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        let source = CGImageSourceCreateWithURL(file.url as CFURL, imageOptions)
        let index = source.map(CGImageSourceGetPrimaryImageIndex) ?? 0
        let properties = source.flatMap {
            CGImageSourceCopyPropertiesAtIndex($0, index, imageOptions) as? [CFString: Any]
        }
        let nativeGPS = includesGPS ? properties.map(imageGPS) : nil
        let readable = properties != nil && (includesGPS || source.map {
            CGImageSourceGetStatusAtIndex($0, index) == .statusComplete
        } == true)
        var result = Self(gps: nativeGPS ?? (includesGPS ? .unavailable : .missing), locationReadable: readable)
        let iptc = properties?[kCGImagePropertyIPTCDictionary] as? [String: Any] ?? [:]
        for field in locationFields {
            if let key = field.imageIOKey, let value = iptc[key] as? String {
                result.legacyLocation[field] = value
            }
        }

        if includesGPS, nativeGPS?.coordinate == nil {
            do {
                if let storedGPS = try StoredGPS.read(file.url) {
                    result.gps = nativeGPS?.combined(with: storedGPS) ?? storedGPS
                }
            } catch is CancellationError { throw CancellationError() }
            catch { result.gps = .unavailable }
        }

        do {
            let packet = try XMPStore.storedImagePacket(file.url)
            if let packet, try !packet.referencesExtendedJPEGPacket() {
                // XMP can supply a place even when we couldn't check the image's legacy IPTC.
                result.apply(packet, includesGPS: includesGPS)
            } else if let source, let native = CGImageSourceCopyMetadataAtIndex(source, index, imageOptions),
                      let bytes = CGImageMetadataCreateXMPData(native, nil) {
                result.apply(try XMPPacket(bytes as Data), includesGPS: includesGPS)
            } else if packet != nil {
                result.gps = result.gps.combined(with: .unavailable)
                result.locationReadable = false
            }
        } catch is CancellationError { throw CancellationError() }
        catch {
            result.gps = result.gps.combined(with: .unavailable)
            result.locationReadable = false
        }

        try Task.checkCancellation()
        return file.isCurrent() ? result : .unavailable
    }

    static func sidecar(_ file: PhotoFile, includesGPS: Bool) throws -> Self {
        try Task.checkCancellation()
        do {
            guard file.isCurrent(), let bytes = try XMPStore.copySidecarData(at: file.url) else { return .unavailable }
            var result = Self()
            result.apply(try XMPPacket(bytes), includesGPS: includesGPS)
            try Task.checkCancellation()
            return file.isCurrent() ? result : .unavailable
        } catch is CancellationError { throw CancellationError() }
        catch { return .unavailable }
    }

    private static func imageGPS(_ properties: [CFString: Any]) -> GPSReading {
        guard let gps = properties[kCGImagePropertyGPSDictionary] as? [CFString: Any] else { return .missing }
        let latitude = gps[kCGImagePropertyGPSLatitude]
        let longitude = gps[kCGImagePropertyGPSLongitude]
        let northSouth = gps[kCGImagePropertyGPSLatitudeRef]
        let eastWest = gps[kCGImagePropertyGPSLongitudeRef]
        guard latitude != nil || longitude != nil else { return .missing }
        guard let lat = imageCoordinate(latitude, reference: northSouth, positive: "N", negative: "S"),
              let lon = imageCoordinate(longitude, reference: eastWest, positive: "E", negative: "W"),
              let coordinate = GPSCoordinate(latitude: lat, longitude: lon) else { return .unavailable }
        return .found(coordinate)
    }

    private static func imageCoordinate(_ raw: Any?, reference: Any?, positive: String, negative: String) -> Double? {
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite else { return nil }
        let value = number.doubleValue
        guard let reference else { return value }
        switch (reference as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() {
        case positive: return value >= 0 ? value : nil
        case negative: return -abs(value)
        default: return nil
        }
    }
}

private extension StoredGPS {
    static func read(_ image: URL) throws -> GPSReading? {
        if JPEGXMPLayout.hasJPEGExtension(image) {
            return try JPEGXMPLayout.readHeaderExifTIFF(image).flatMap { try tiff($0) }
        }
        if let container = BMFFCaptureMetadata(image: image) {
            return try BMFFCaptureReader.withFile(image) { reader in
                let boxes = try reader.boxes(in: 0..<reader.length)
                switch container {
                case .heif, .avif:
                    guard let data = try HEIFCaptureMetadata.exifTIFF(in: reader, boxes: boxes) else { return .missing }
                    return try tiff(data) ?? .unavailable
                case .canonRAW:
                    return try canonGPS(in: reader, boxes: boxes)
                }
            }
        }
        guard TIFFCaptureMetadata.mayContainClassicTIFF(image) else { return nil }
        return try CaptureMetadataFile.withFile(image) { file in
            guard let header = TIFFCaptureMetadata.physicalHeader(
                for: image, size: Int(file.length),
                reading: { try? file.read(UInt64($0.lowerBound)..<UInt64($0.upperBound)) }
            ) else { return nil }
            return try readTIFF(file.length, reading: file.read, isGPSDirectory: false,
                                knownHeader: (header.order, UInt64(header.offset)))
        }
    }
}
