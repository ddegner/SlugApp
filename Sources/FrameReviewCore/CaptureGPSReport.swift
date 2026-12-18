import Foundation
import FrameReviewMetadata
import ImageIO

public struct GPSCoordinate: Hashable, Sendable {
    public let latitude: Double
    public let longitude: Double

    public init?(latitude: Double, longitude: Double) {
        guard (-90...90).contains(latitude), (-180...180).contains(longitude) else { return nil }
        self.latitude = latitude
        self.longitude = longitude == 180 ? -180 : longitude
    }

    fileprivate func agrees(with other: Self) -> Bool {
        // Ignore rounding differences of roughly a meter between EXIF and XMP.
        let longitudeDifference = abs(longitude - other.longitude)
        return abs(latitude - other.latitude) <= 0.00001
            && min(longitudeDifference, 360 - longitudeDifference) <= 0.00001
    }
}

public enum CaptureGPSAvailability: String, Sendable, Equatable {
    case embedded, sidecarOnly, missing, unavailable, conflict
}

/// Camera position and existing place metadata for one capture, without decoding pixels.
public struct CaptureGPSReport: Sendable, Equatable {
    public let availability: CaptureGPSAvailability
    public let coordinate: GPSCoordinate?
    /// Structured capture location or usable legacy place text already on the capture.
    public let hasExistingLocation: Bool
    public let hasExistingCity: Bool
    /// The first explicitly stored record in the selected read order, including an intentional clear.
    public let existingLocationCreated: [IPTCRecord]?
    public let existingLegacyLocation: [IPTCField: String]
    public let hasConflictingLocations: Bool
    /// False when enrichment could overwrite metadata we could not inspect reliably.
    public let canReadExistingLocation: Bool

    /// An empty array allows a new record. Nil means the existing records could not be reconciled.
    public var editableLocationCreated: [IPTCRecord]? {
        guard canReadExistingLocation, !hasConflictingLocations else { return nil }
        return existingLocationCreated ?? []
    }

    var templatePlace: CaptureTemplatePlace {
        CaptureTemplatePlace(records: existingLocationCreated, legacy: existingLegacyLocation,
                             isEditable: editableLocationCreated != nil)
    }

    public func savedPlaceValue(for field: IPTCField) -> String? { templatePlace.value(field) }

    public func preservesLocationClear(for field: IPTCField) -> Bool {
        existingLocationCreated?.isEmpty == true ||
            existingLegacyLocation[field]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true
    }

    /// Reads the editable IPTC Location Created records without extracting GPS coordinates.
    public static func readEditableLocationCreated(for capture: PhotoCapture, readOrder: MetadataReadOrder = .default) throws -> [IPTCRecord]? {
        try read(for: capture, includesGPS: false, readOrder: readOrder).editableLocationCreated
    }

    public static func read(for capture: PhotoCapture) throws -> Self { try read(for: capture, includesGPS: true) }

    public static func read(for capture: PhotoCapture, includesGPS: Bool, readOrder: MetadataReadOrder = .default) throws -> Self {
        let (primary, paired, sidecar) = try readMetadata(for: capture, includesGPS: includesGPS)
        let images = [primary, paired].compactMap { $0 }
        let readings = images.map(\.gps) + [sidecar?.gps ?? .missing]
        let embedded = images.compactMap { $0.gps.coordinate }.first
        let jpegPrimary = JPEGXMPLayout.hasJPEGExtension(capture.primary.url)
        func layer(_ source: MetadataReadOrder.Source) -> GPSMetadata? {
            switch source {
            case .sidecar: sidecar
            case .jpeg: jpegPrimary ? primary : paired
            case .raw: jpegPrimary ? nil : primary
            }
        }
        let ordered = readOrder.sources.compactMap(layer)
        let coordinate = ordered.lazy.compactMap { $0.gps.coordinate }.first
        let availability: CaptureGPSAvailability
        if readings.contains(.conflict) || coordinate.map({ first in
            readings.compactMap(\.coordinate).contains { !first.agrees(with: $0) }
        }) == true {
            availability = .conflict
        } else if embedded != nil {
            availability = .embedded
        } else if coordinate != nil {
            availability = .sidecarOnly
        } else {
            availability = readings.contains(.unavailable) ? .unavailable : .missing
        }

        // Choose the displayed record independently of edit safety. Conflicting
        // embedded records still preclude automatic enrichment.
        let owner = readOrder.sources.first { layer($0)?.locationCreated != nil }
        let place = existingPlace(in: capture, images: images, ordered: ordered, sidecarWins: owner == .sidecar)
        var legacy: [IPTCField: String] = [:]
        for source in ordered {
            legacy.merge(source.legacyLocation) { first, _ in first }
            if source.locationCreated?.isEmpty == true { break }
        }
        let hasExistingPlace = IPTCValue.records(place.records ?? []).removingBlankTemplateEntries() != .records([])
            || legacy.values.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let hasLegacyCity = legacy[.city]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        let hasStructuredCity = (place.records ?? []).contains { record in
            guard case let .text(city) = record.fields[.locationCity] else { return false }
            return !city.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        return Self(availability: availability, coordinate: availability == .conflict ? nil : coordinate,
                    hasExistingLocation: hasExistingPlace, hasExistingCity: hasLegacyCity || hasStructuredCity,
                    existingLocationCreated: place.records, existingLegacyLocation: legacy,
                    hasConflictingLocations: place.conflicting, canReadExistingLocation: place.readable)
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

    private static func existingPlace(
        in capture: PhotoCapture, images: [GPSMetadata], ordered: [GPSMetadata], sidecarWins: Bool
    ) -> (records: [IPTCRecord]?, conflicting: Bool, readable: Bool) {
        let records = images.compactMap(\.locationCreated)
        let conflicting = !sidecarWins && records.count == 2 && records[0] != records[1]
        let owner = ordered.firstIndex { $0.locationCreated != nil }
        let readable = !capture.hasAmbiguousCompanions && ordered.prefix(owner.map { $0 + 1 } ?? ordered.count)
            .allSatisfy(\.locationReadable)
        return (ordered.lazy.compactMap(\.locationCreated).first, conflicting, readable)
    }
}

private enum GPSReading: Equatable {
    case missing, unavailable, conflict, found(GPSCoordinate)

    var coordinate: GPSCoordinate? {
        if case let .found(coordinate) = self { return coordinate }
        return nil
    }

    func combined(with other: Self) -> Self {
        if self == .conflict || other == .conflict { return .conflict }
        if let first = coordinate, let second = other.coordinate {
            return first.agrees(with: second) ? self : .conflict
        }
        if coordinate != nil { return self }
        if other.coordinate != nil { return other }
        return self == .unavailable || other == .unavailable ? .unavailable : .missing
    }
}

private struct GPSMetadata {
    private static let locationFields: [IPTCField] = [.sublocation, .city, .stateOrProvince, .country, .countryCode]
    private static let unavailable = Self(gps: .unavailable, locationReadable: false)

    var gps: GPSReading = .missing
    var locationCreated: [IPTCRecord]?
    var legacyLocation: [IPTCField: String] = [:]
    var locationReadable = true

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
        let readable = includesGPS ? properties != nil : source.map {
            CGImageSourceGetStatusAtIndex($0, index) == .statusComplete
        } ?? false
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
            let stored = try storedPacket(file.url)
            let packet = try stored.map { try XMPPacket($0) }
            if let packet, try !packet.referencesExtendedJPEGPacket() {
                result.locationReadable = true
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
            guard file.isCurrent(), let bytes = try XMPPacket.readFile(file.url) else { return .unavailable }
            var result = Self()
            result.apply(try XMPPacket(bytes), includesGPS: includesGPS)
            try Task.checkCancellation()
            return file.isCurrent() ? result : .unavailable
        } catch is CancellationError { throw CancellationError() }
        catch { return .unavailable }
    }

    private static func storedPacket(_ image: URL) throws -> Data? {
        if JPEGXMPLayout.hasJPEGExtension(image) { return try JPEGXMPLayout.readHeaderPacket(image) }
        if let container = BMFFCaptureMetadata(image: image) {
            return try container.storedEditorial(from: image, includesAttribution: false,
                                                 requiresReadablePacket: true)?.packet
        }
        // Some RAW formats do not use a classic TIFF framing. ImageIO handles them if supported.
        return TIFFCaptureMetadata.readEditorialPacket(from: image, trimmingUTF8Padding: true)
    }

    private mutating func apply(_ packet: XMPPacket, includesGPS: Bool) {
        do { locationCreated = try packet.templateRecords(.locationCreated) }
        catch {
            locationCreated = []
            locationReadable = false
        }
        if includesGPS { gps = gps.combined(with: Self.packetGPS(packet)) }
        for field in Self.locationFields {
            do {
                if let text = try packet.templateFieldValues(field, array: nil)?.first { legacyLocation[field] = text }
            } catch {
                legacyLocation[field] = ""
                locationReadable = false
            }
        }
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

    private static func packetGPS(_ packet: XMPPacket) -> GPSReading {
        func property(_ name: String) throws -> String? {
            try packet.templateValues(XMPProperty(prefix: "exif", namespace: "http://ns.adobe.com/exif/1.0/", name: name))?.first
        }
        do {
            let latitude = try property("GPSLatitude")
            let longitude = try property("GPSLongitude")
            guard latitude != nil || longitude != nil else { return .missing }
            guard let latitude, let longitude,
                  let lat = xmpCoordinate(latitude, positive: "N", negative: "S"),
                  let lon = xmpCoordinate(longitude, positive: "E", negative: "W"),
                  let coordinate = GPSCoordinate(latitude: lat, longitude: lon) else { return .unavailable }
            return .found(coordinate)
        } catch { return .unavailable }
    }

    private static func xmpCoordinate(_ value: String, positive: Character, negative: Character) -> Double? {
        var text = value.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        var hemisphere: Character?
        if let last = text.last, "NSEW".contains(last) {
            guard last == positive || last == negative else { return nil }
            hemisphere = text.removeLast()
        }
        let parts = text.split(separator: ",", omittingEmptySubsequences: false)
        let numbers = parts.compactMap { Double($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        guard (1...3).contains(parts.count), numbers.count == parts.count, numbers.allSatisfy(\.isFinite),
              let degrees = numbers.first, hemisphere != positive || degrees >= 0 else { return nil }
        let remainder = numbers.dropFirst()
        guard remainder.allSatisfy({ (0..<60).contains($0) }),
              numbers.count == 1 || (hemisphere != nil && degrees.rounded(.towardZero) == degrees),
              numbers.count != 3 || numbers[1].rounded(.towardZero) == numbers[1] else { return nil }
        let fraction = remainder.enumerated().reduce(0.0) { sum, item in
            sum + item.element / (item.offset == 0 ? 60 : 3600)
        }
        let sign: Double = hemisphere == negative || degrees.sign == .minus ? -1 : 1
        return sign * (abs(degrees) + fraction)
    }
}

/// Follows the camera GPS directory when ImageIO can't supply a coordinate.
private enum StoredGPS {
    private typealias Read = (Range<UInt64>) throws -> Data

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

    private static func canonGPS(in reader: BMFFCaptureReader, boxes: [BMFFCaptureReader.Box]) throws -> GPSReading? {
        guard let fileType = boxes.first, fileType.type == BMFFCaptureReader.code("ftyp"), fileType.payload.count >= 8,
              BMFFCaptureReader.uint32(try reader.read(fileType.payload.lowerBound..<(fileType.payload.lowerBound + 4)), at: 0)
                == BMFFCaptureReader.code("crx ") else { return nil }
        let movies = boxes.filter { $0.type == BMFFCaptureReader.code("moov") }
        guard movies.count == 1, let movie = movies.first else { return nil }
        let metadata = try reader.boxes(in: movie.payload).filter { $0.userType == BMFFCaptureMetadata.canonMetadataID }
        guard metadata.count == 1, let camera = metadata.first else { return nil }
        let directories = try reader.boxes(in: camera.payload).filter { $0.type == BMFFCaptureReader.code("CMT4") }
        guard let directory = directories.first else { return .missing }
        guard directories.count == 1, directory.payload.count <= 512 * 1024 else { return .unavailable }
        return try tiff(reader.read(directory.payload), isGPSDirectory: true) ?? .unavailable
    }

    private static func tiff(_ data: Data, isGPSDirectory: Bool = false) throws -> GPSReading? {
        try readTIFF(UInt64(data.count), reading: { range in
            let start = data.startIndex + Int(range.lowerBound)
            return Data(data[start..<(start + Int(range.count))])
        }, isGPSDirectory: isGPSDirectory)
    }

    private struct Entry {
        let type: UInt16
        let count: UInt32
        let offset: UInt64
        let firstByte: UInt8
        let secondByte: UInt8
    }

    private static func readTIFF(
        _ length: UInt64, reading read: Read, isGPSDirectory: Bool,
        allowsOlympusMagic: Bool = false,
        knownHeader: (order: TIFFByteOrder, root: UInt64)? = nil
    ) throws -> GPSReading? {
        let order: TIFFByteOrder
        let root: UInt64
        if let knownHeader {
            order = knownHeader.order
            root = knownHeader.root
        } else {
            guard length >= 8 else { return nil }
            let header = try read(0..<8)
            switch Array(header.prefix(2)) {
            case [0x49, 0x49]: order = .little
            case [0x4d, 0x4d]: order = .big
            default: return nil
            }
            let magic = header.withUnsafeBytes { order.uint16($0, at: 2) }
            guard TIFFCaptureMetadata.acceptsDirectoryMagic(magic, allowsOlympusMagic: allowsOlympusMagic) else { return nil }
            root = UInt64(header.withUnsafeBytes { order.uint32($0, at: 4) })
        }
        var gpsOffset = root
        if !isGPSDirectory {
            guard let entries = try directory(at: root, length: length, order: order, tags: [34853], reading: read) else {
                return .unavailable
            }
            guard let pointer = entries[34853] else { return .missing }
            guard pointer.type == 4, pointer.count == 1, pointer.offset != root else { return .unavailable }
            gpsOffset = pointer.offset
        }
        guard let entries = try directory(at: gpsOffset, length: length, order: order, tags: [1, 2, 3, 4], reading: read) else {
            return .unavailable
        }
        if entries.isEmpty { return .missing }
        func coordinate(_ tag: UInt16, _ referenceTag: UInt16, positive: UInt8, negative: UInt8) throws -> Double? {
            guard let value = entries[tag], value.type == 5, value.count == 3,
                  let reference = entries[referenceTag], reference.type == 2, reference.count == 2,
                  reference.secondByte == 0, reference.firstByte == positive || reference.firstByte == negative,
                  value.offset >= 8, value.offset + 24 <= length else { return nil }
            let data = try read(value.offset..<(value.offset + 24))
            let components: [Double] = data.withUnsafeBytes { bytes in
                [0, 8, 16].compactMap { position in
                    let denominator = order.uint32(bytes, at: position + 4)
                    guard denominator > 0 else { return nil }
                    return Double(order.uint32(bytes, at: position)) / Double(denominator)
                }
            }
            guard components.count == 3, (0..<60).contains(components[1]), (0..<60).contains(components[2]) else { return nil }
            let magnitude = components[0] + components[1] / 60 + components[2] / 3600
            return reference.firstByte == negative ? -magnitude : magnitude
        }
        guard let latitude = try coordinate(2, 1, positive: 78, negative: 83),
              let longitude = try coordinate(4, 3, positive: 69, negative: 87),
              let value = GPSCoordinate(latitude: latitude, longitude: longitude) else { return .unavailable }
        return .found(value)
    }

    private static func directory(at start: UInt64, length: UInt64, order: TIFFByteOrder, tags: Set<UInt16>,
                                  reading read: Read) throws -> [UInt16: Entry]? {
        guard start >= 8, start + 2 <= length else { return nil }
        let countBytes = try read(start..<(start + 2))
        let count = Int(countBytes.withUnsafeBytes { order.uint16($0, at: 0) })
        let end = start + 2 + UInt64(count * 12)
        guard count <= 4096, end <= length else { return nil }
        let rows = try read((start + 2)..<end)
        return rows.withUnsafeBytes { bytes in
            var entries: [UInt16: Entry] = [:]
            for position in stride(from: 0, to: count * 12, by: 12) {
                let tag = order.uint16(bytes, at: position)
                guard tags.contains(tag) else { continue }
                guard entries[tag] == nil else { return nil }
                entries[tag] = Entry(type: order.uint16(bytes, at: position + 2),
                                     count: order.uint32(bytes, at: position + 4),
                                     offset: UInt64(order.uint32(bytes, at: position + 8)),
                                     firstByte: bytes[position + 8], secondByte: bytes[position + 9])
            }
            return entries
        }
    }
}
