import Foundation
import FrameReviewMetadata

extension ImageMetadataReaderVersion {
    var jpegHeaders: JPEGXMPLayout.HeaderVersion {
        rawValue >= Self.boundedJPEGAndHEIFXMP.rawValue ? .bounded : .original
    }
}

struct TIFFCaptureMetadata: Equatable {
    let original: String
    let subseconds: String?
    let offset: String?

    private static let rw2Header = PhysicalCameraClock.rw2Header

    static func read(from image: URL, version: ImageMetadataReaderVersion = .current) -> Self? {
        readWithProvenance(from: image, version: version).clock
    }

    static func readWithProvenance(
        from image: URL, version: ImageMetadataReaderVersion = .current
    ) -> (clock: Self?, hasPhysicalReader: Bool) {
        guard image.isFileURL else { return (nil, false) }
        if JPEGXMPLayout.hasJPEGExtension(image) {
            let data = try? JPEGXMPLayout.readHeaderExifTIFF(image, version: version.jpegHeaders)
            return (data.flatMap { readTIFF($0) }, true)
        }
        let fileExtension = image.pathExtension.lowercased()
        switch fileExtension {
        case "raf": return (RAFCameraJPEG.readClock(image), true)
        case "crw": return (CRWCaptureTime.read(image), true)
        case "x3f": return (X3FCaptureTime.read(image), true)
        default: break
        }
        if version != .original, let container = BMFFCaptureMetadata(image: image, version: version) {
            return (container.readClock(from: image, version: version), true)
        }
        guard mayContainClassicTIFF(image) else { return (nil, false) }
        return CaptureMetadataFile.readFile(image) { file in
            func reading(_ range: Range<Int>) -> Data? {
                try? file.read(UInt64(range.lowerBound)..<UInt64(range.upperBound))
            }
            guard let header = physicalHeader(
                for: image, size: Int(file.length), reading: reading
            ) else { return nil }
            return (parse(size: Int(file.length), knownHeader: header, reading: reading), true)
        } ?? (nil, false)
    }

    static func readTIFF(_ data: Data, standaloneExifDirectory: Bool = false) -> Self? {
        parse(size: data.count, standaloneExifDirectory: standaloneExifDirectory) { data.subdata(in: $0) }
    }

    typealias Attribution = ContainerAttribution

    static func attribution(inTIFF data: Data) -> Attribution {
        func read(_ offset: Int, _ count: Int) -> Data? {
            readBytes(offset, count, size: data.count) { range in
                let start = data.startIndex + range.lowerBound
                return Data(data[start..<(start + range.count)])
            }
        }
        guard let (order, offset) = TIFFEditorial.directoryHeader(read),
              let root = TIFFEditorial.directory(at: offset, order: order, reading: read) else { return Attribution() }
        return attribution(in: root, order: order, read: read)
    }

    private static func attribution(in root: TIFFEditorial.Directory, order: TIFFByteOrder, read: TIFFEditorial.ReadRange) -> Attribution {
        func ascii(_ tag: UInt16) -> String? {
            guard case .present(let row, 2, let count, let offset) = TIFFEditorial.field(tag, in: root.entries, order: order),
                  (2...8192).contains(count) else { return nil }
            let bytes: Data
            if count <= 4 {
                bytes = root.entries.subdata(in: (row + 8)..<(row + 8 + count))
            } else {
                guard offset >= 8, !root.range.overlaps(offset..<(offset + count)),
                      let value = read(offset, count) else { return nil }
                bytes = value
            }
            guard bytes.last == 0 else { return nil }
            let text = bytes.split(separator: 0).compactMap { String(bytes: $0, encoding: .ascii) }
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            return text.isEmpty ? nil : text.joined(separator: "\n")
        }
        return Attribution(caption: ascii(270), creator: ascii(315), copyright: ascii(33432))
    }

    static func mayContainClassicTIFF(_ image: URL) -> Bool {
        let ext = image.pathExtension.lowercased()
        if ext == "crw" || ext == "x3f" { return false }
        return PhotoFile.Kind.from(extension: ext)?.role == .raw || PhotoFile.Kind.isTIFFExtension(ext)
    }

    static func allowsOlympusMagic(for image: URL) -> Bool {
        image.pathExtension.lowercased() == "orf"
    }

    static func acceptsDirectoryMagic(_ magic: UInt16, allowsOlympusMagic: Bool) -> Bool {
        TIFFEditorial.acceptsDirectoryMagic(magic, allowsOlympusMagic: allowsOlympusMagic)
    }

    private static func packetBytes(_ data: Data, in image: URL, trimmingUTF8Padding: Bool) -> Data? {
        if image.pathExtension.lowercased() == "arw", SonyARWXMPLayout.isReservedPacket(data) { return nil }
        return trimmingUTF8Padding ? XMPPacket.removingUTF8Padding(data) : data
    }

    /// Probe only TIFF directories and the XMP packet. A manifest can be in a
    /// thumbnail IFD even when the main image has no provenance property.
    /// The writer still validates the actual file before any image exchange.
    static func hasContentCredentials(in image: URL) -> Bool {
        withEditorialDirectory(image) { header, root, read in
            guard let root else { return false }
            return TIFFEditorial.hasContentCredentials(header: header, root: root, read: read)
        } ?? false
    }

    static func readEditorialPacket(from image: URL, trimmingUTF8Padding: Bool = false) -> Data? {
        withEditorialDirectory(image) { header, root, read in
            let packet = root.flatMap { TIFFEditorial.editorialField(.xmp, root: $0, order: header.order, read: read)?.data }
            return packet.flatMap { packetBytes($0, in: image, trimmingUTF8Padding: trimmingUTF8Padding) }
        }
    }

    static func readEditorialPacketForInheritance(from image: URL) throws -> Data? {
        let result: Result<Data?, XMPStoreError>? = withEditorialDirectory(image) { header, root, read in
            guard let root else { return .failure(.invalidPacket) }
            if let packet = TIFFEditorial.editorialField(.xmp, root: root, order: header.order, read: read) {
                return .success(packetBytes(packet.data, in: image, trimmingUTF8Padding: true))
            }
            // A present tag must not be mistaken for an absent one when ImageIO can still read the photo.
            guard TIFFEditorial.field(TIFFEditorial.EditorialTag.xmp.rawValue, in: root.entries, order: header.order) == .absent else {
                return .failure(.invalidPacket)
            }
            return .success(nil)
        }
        try Task.checkCancellation()
        return try result?.get()
    }

    struct StoredRAWEditorial {
        let packet: Data?
        let hasXMPTag: Bool
        let legacy: JPEGIPTC.Metadata?
        let hasUnreadableIPTC: Bool
        let attribution: Attribution
    }

    static func usesStoredRAWEditorial(for fileExtension: String) -> Bool {
        ["cr2", "orf", "pef", "sr2", "srf"].contains(fileExtension)
    }

    static func readStoredRAWEditorial(from image: URL) -> StoredRAWEditorial? {
        guard usesStoredRAWEditorial(for: image.pathExtension.lowercased()) else { return nil }
        return withEditorialDirectory(image) { header, root, read in
            guard let root else { return nil }
            let xmp = TIFFEditorial.editorialField(.xmp, root: root, order: header.order, read: read)?.data
            let hasXMP = TIFFEditorial.field(TIFFEditorial.EditorialTag.xmp.rawValue, in: root.entries, order: header.order) != .absent
            let hasIIM = TIFFEditorial.field(TIFFEditorial.EditorialTag.iptc.rawValue, in: root.entries, order: header.order) != .absent
            let hasResources = TIFFEditorial.field(TIFFEditorial.EditorialTag.photoshop.rawValue, in: root.entries, order: header.order) != .absent
            let legacy: JPEGIPTC.Metadata?
            do {
                let direct = try TIFFEditorial.editorialField(.iptc, root: root, order: header.order, read: read).map { field in
                    let wordEncoded = field.type == 4
                    return try JPEGIPTC.metadata(inIIM: restoringIIMByteOrder(field.data, wordEncoded: wordEncoded),
                        includesAllMappedFields: true, trailingZeroPadding: wordEncoded ? 3 : 0, usesAuthoritativeLegacyFields: true,
                        preservesSupplementalCategoryPositions: true)
                }
                let resources = try TIFFEditorial.editorialField(.photoshop, root: root, order: header.order, read: read).map { field in
                    try JPEGIPTC.metadata(in: [Data(JPEGIPTC.photoshopIdentifier) + field.data],
                        includesAllMappedFields: true, usesAuthoritativeLegacyFields: true,
                        preservesSupplementalCategoryPositions: true)
                }
                let competingIPTC = if let direct, let resources, !resources.ownedDatasets.isEmpty || !resources.imageIORecordCounts.isEmpty {
                    direct.fields != resources.fields || direct.creators != resources.creators
                        || direct.ownedDatasets != resources.ownedDatasets || direct.unreadableDatasets != resources.unreadableDatasets
                        || direct.imageIORecordCounts != resources.imageIORecordCounts
                } else { false }
                if (hasIIM && direct == nil) || (hasResources && resources == nil) || competingIPTC {
                    legacy = nil
                } else {
                    legacy = direct ?? resources
                }
            } catch {
                legacy = nil
            }
            return StoredRAWEditorial(packet: xmp.map(XMPPacket.removingUTF8Padding), hasXMPTag: hasXMP, legacy: legacy,
                                      hasUnreadableIPTC: (hasIIM || hasResources) && legacy == nil,
                                      attribution: attribution(in: root, order: header.order, read: read))
        }
    }

    // A result with no value distinguishes a recognized TIFF without an editorial date.
    struct EditorialDate {
        let value: IPTCValue?
    }

    static func readEditorialDate(from image: URL, xmpDate: (Data) -> IPTCValue?) -> EditorialDate? {
        withEditorialDirectory(image) { header, root, read in
            guard let root else { return EditorialDate(value: nil) }
            let packet = TIFFEditorial.editorialField(.xmp, root: root, order: header.order, read: read)?.data
            if let packet, let date = xmpDate(XMPPacket.removingUTF8Padding(packet)) { return EditorialDate(value: date) }

            let direct: IPTCValue?
            if let iim = TIFFEditorial.editorialField(.iptc, root: root, order: header.order, read: read) {
                let data = restoringIIMByteOrder(iim.data, wordEncoded: iim.type == 4)
                direct = (try? JPEGIPTC.editorialFields(inIIM: data, wordPadding: iim.type == 4))?[.dateCreated]
            } else {
                direct = nil
            }
            let photoshop = TIFFEditorial.editorialField(.photoshop, root: root, order: header.order, read: read)?.data
            let resourceDate = photoshop.flatMap {
                (try? JPEGIPTC.editorialFields(in: [Data(JPEGIPTC.photoshopIdentifier) + $0]))?[.dateCreated]
            }
            if let direct, let resourceDate, direct != resourceDate { return EditorialDate(value: nil) }
            return EditorialDate(value: direct ?? resourceDate)
        }
    }

    private static func restoringIIMByteOrder(_ data: Data, wordEncoded: Bool) -> Data {
        guard wordEncoded, data.first != 0x1c, data.count >= 4, data[3] == 0x1c else { return data }
        var restored = data
        restored.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            for start in stride(from: 0, to: bytes.count, by: 4) {
                bytes.swapAt(start, start + 3)
                bytes.swapAt(start + 1, start + 2)
            }
        }
        return restored
    }

    /// Panasonic can store the entire sensor picture in the JPEG and
    /// describe the photographer's smaller frame separately in IFD0.
    static func rw2Framing(_ url: URL) -> (sensor: CGRect, crop: CGRect, orientation: Int)? {
        guard url.pathExtension.lowercased() == "rw2" else { return nil }
        return withEditorialDirectory(url) { header, root, read in
            guard let root, header.offset == rw2Header.count,
                  read(0, rw2Header.count)?.elementsEqual(rw2Header) == true else { return nil }
            func short(_ tag: UInt16) -> Int? {
                guard case .present(_, 3, 1, let value) = TIFFEditorial.field(tag, in: root.entries, order: header.order),
                      value <= UInt16.max else { return nil }
                return value
            }
            func rect(_ tag: UInt16) -> CGRect? {
                guard let y = short(tag), let x = short(tag + 1), let bottom = short(tag + 2),
                      let right = short(tag + 3), bottom > y, right > x else { return nil }
                return CGRect(x: x, y: y, width: right - x, height: bottom - y)
            }
            guard let sensor = rect(0x04), let crop = rect(0x2f), sensor.contains(crop), sensor != crop,
                  let orientation = short(0x112), (1...8).contains(orientation) else { return nil }
            return (sensor, crop, orientation)
        }
    }

    private static func withEditorialDirectory<Value>(
        _ image: URL, extract: (TIFFEditorial.Header, TIFFEditorial.Directory?, TIFFEditorial.ReadRange) -> Value?
    ) -> Value? {
        guard mayContainClassicTIFF(image) else { return nil }
        return CaptureMetadataFile.readFile(image) { file in
            let size = Int(file.length)
            func readRange(_ range: Range<Int>) -> Data? {
                try? file.read(UInt64(range.lowerBound)..<UInt64(range.upperBound))
            }
            func read(_ offset: Int, _ count: Int) -> Data? {
                readBytes(offset, count, size: size, reading: readRange)
            }
            guard let header = physicalHeader(for: image, size: size, reading: readRange) else { return nil }
            let root = TIFFEditorial.directory(at: header.offset, order: header.order, reading: read)
            return extract(header, root, read)
        }
    }

    static func physicalHeader(for image: URL, size: Int, reading: (Range<Int>) -> Data?) -> TIFFEditorial.Header? {
        if image.pathExtension.lowercased() == "rw2",
           size >= rw2Header.count,
           reading(0..<rw2Header.count)?.elementsEqual(rw2Header) == true {
            // Panasonic places IFD0 at byte 24 and keeps the TIFF offsets file-relative.
            return (.little, rw2Header.count)
        }
        return TIFFEditorial.directoryHeader(
            { readBytes($0, $1, size: size, reading: reading) },
            allowsOlympusMagic: allowsOlympusMagic(for: image)
        )
    }

    private static func readBytes(
        _ offset: Int, _ count: Int, size: Int, reading: (Range<Int>) -> Data?
    ) -> Data? {
        guard !Task.isCancelled, offset >= 0, offset <= size, count <= size - offset,
              let data = reading(offset..<(offset + count)), data.count == count else { return nil }
        return data
    }

    private static func parse(
        size: Int, standaloneExifDirectory: Bool = false, knownHeader: TIFFEditorial.Header? = nil, reading: (Range<Int>) -> Data?
    ) -> Self? {
        func read(_ offset: Int, _ count: Int) -> Data? {
            readBytes(offset, count, size: size, reading: reading)
        }
        guard let (order, rootOffset) = knownHeader ?? TIFFEditorial.directoryHeader(read),
              let first = TIFFEditorial.directory(at: rootOffset, order: order, reading: read) else { return nil }
        guard let exif = PhysicalCameraClock.exifDirectory(first, order: order, standalone: standaloneExifDirectory, read: read),
              let clock = PhysicalCameraClock.read(root: standaloneExifDirectory ? nil : first, exif: exif, order: order, read: read)
        else { return nil }
        return Self(original: clock.original, subseconds: clock.subseconds, offset: clock.offset)
    }
}
