import Darwin
import Foundation

struct JPEGXMPLayout {
    static let fileLimit = 128 * 1024 * 1024
    private static let headerLimit = 16 * 1024 * 1024
    private static let identifier = Array("http://ns.adobe.com/xap/1.0/\0".utf8)
    private static let exifIdentifier = Array("Exif\0\0".utf8)
    private static let extendedIdentifier = Array("http://ns.adobe.com/xmp/extension/\0".utf8)
    private static let mpfIdentifier = Array("MPF\0".utf8)
    private static let gainMapIdentifier = Array("urn:iso:std:iso:ts:21496:-1".utf8)

    private let replacementRange: Range<Int>
    private let packetRange: Range<Int>?
    private let photoshop: [PhotoshopSegment]
    private let ambiguousIPTC: Bool

    private struct PhotoshopSegment {
        let whole: Range<Int>
        let payload: Range<Int>
    }

    static func hasJPEGExtension(_ url: URL) -> Bool {
        ["jpg", "jpeg"].contains(url.pathExtension.lowercased())
    }

    init(_ data: Data) throws {
        do { self = try data.withUnsafeBytes { try Self.parse($0) } }
        catch ParseError.incomplete { throw XMPStoreError.unsupportedJPEG }
    }

    private init(
        replacementRange: Range<Int>, packetRange: Range<Int>?, photoshop: [PhotoshopSegment], ambiguousIPTC: Bool
    ) {
        self.replacementRange = replacementRange
        self.packetRange = packetRange
        self.photoshop = photoshop
        self.ambiguousIPTC = ambiguousIPTC
    }

    enum HeaderVersion { case original, bounded }

    static func readHeaderPacket(_ url: URL, version: HeaderVersion = .bounded) throws -> Data? {
        try readHeader(url, purpose: .xmp, version: version)?.packet
    }

    static func readHeaderExifTIFF(_ url: URL, version: HeaderVersion = .bounded) throws -> Data? {
        try readHeader(url, purpose: .exif, version: version)?.packet
    }

    struct HeaderMetadata {
        let packet: Data?
        let legacy: XMPMetadata
        let legacyCreators: [String]
        let hasPhotoshopXMP: Bool
        let hasUnreadableLegacyMetadata: Bool
        let legacyOwnedDatasets: Set<UInt8>
        let legacyUnreadableDatasets: Set<UInt8>
        let legacyImageIORecordCounts: [UInt8: Int]

        var legacyEditorial: [IPTCField: IPTCValue] { legacy.iptc }
    }

    /// Reads the metadata before the first scan, where JPEG stores its standard XMP and IIM resources.
    static func readHeaderMetadata(
        _ url: URL, version: HeaderVersion = .bounded, includesAllLegacyFields: Bool = false,
        usesAuthoritativeLegacyFields: Bool = false, preservesSupplementalCategoryPositions: Bool = false,
        requiresUnambiguousMetadata: Bool = false
    ) throws -> HeaderMetadata? {
        guard let header = try readHeader(url, purpose: .xmpAndIPTC, version: version,
                                          rejectsExtendedXMP: requiresUnambiguousMetadata) else { return nil }
        let legacy = header.ambiguousIPTC ? nil
            : try? JPEGIPTC.metadata(in: header.photoshop, includesAllMappedFields: includesAllLegacyFields,
                                     usesAuthoritativeLegacyFields: usesAuthoritativeLegacyFields,
                                     preservesSupplementalCategoryPositions: preservesSupplementalCategoryPositions)
        if preservesSupplementalCategoryPositions, legacy == nil || legacy?.hasPhotoshopXMP == true {
            throw XMPStoreError.unsupportedJPEG
        }
        if requiresUnambiguousMetadata {
            guard !header.ambiguousIPTC else { throw XMPStoreError.unsupportedJPEG }
            let hasAlternateXMP = try legacy?.hasPhotoshopXMP ?? JPEGIPTC.containsPhotoshopXMP(in: header.photoshop)
            if hasAlternateXMP { throw XMPStoreError.unsupportedJPEG }
        }
        return HeaderMetadata(packet: header.packet, legacy: legacy?.fields ?? XMPMetadata(),
                              legacyCreators: legacy?.creators ?? [], hasPhotoshopXMP: legacy?.hasPhotoshopXMP ?? false,
                              hasUnreadableLegacyMetadata: legacy == nil,
                              legacyOwnedDatasets: legacy?.ownedDatasets ?? [],
                              legacyUnreadableDatasets: legacy?.unreadableDatasets ?? [],
                              legacyImageIORecordCounts: legacy?.imageIORecordCounts ?? [:])
    }

    private enum HeaderPurpose { case xmp, xmpAndIPTC, exif }

    private struct HeaderPackets {
        var packet: Data?
        var photoshop: [Data] = []
        var ambiguousIPTC = false
    }

    private static func readHeader(
        _ url: URL, purpose: HeaderPurpose, version: HeaderVersion, rejectsExtendedXMP: Bool = false
    ) throws -> HeaderPackets? {
        guard hasJPEGExtension(url) else { return nil }
        return try CaptureMetadataFile.withFile(url) { file in
            var reader = HeaderReader(file: file, limit: min(Int(file.length), version == .original ? headerLimit : fileLimit))
            return try scanHeader(&reader, purpose: purpose, version: version, rejectsExtendedXMP: rejectsExtendedXMP)
        }
    }

    private static func scanHeader(
        _ reader: inout HeaderReader, purpose: HeaderPurpose, version: HeaderVersion, rejectsExtendedXMP: Bool
    ) throws -> HeaderPackets? {
        guard let soi = try reader.read(at: 0, count: 2) else { return nil }
        guard soi[0] == 0xff, soi[1] == 0xd8 else { throw XMPStoreError.unsupportedJPEG }
        var offset = 2
        var markerBytes = 0
        var photoshopBytes = 0
        var seenFrame = false
        var header = HeaderPackets()
        let app1Identifier = purpose == .exif ? exifIdentifier : identifier

        while let prefix = try reader.byte(at: offset) {
            try Task.checkCancellation()
            guard prefix == 0xff else { throw XMPStoreError.unsupportedJPEG }
            var marker: UInt8
            repeat {
                offset += 1
                markerBytes += 1
                guard version == .original || markerBytes <= 128 * 1024 else { return nil }
                guard let byte = try reader.byte(at: offset) else { return nil }
                marker = byte
            } while marker == 0xff
            offset += 1

            // Old accepted recipes recognized SOS from the marker alone and limited the header to 16 MiB.
            if version == .original, marker == 0xda { return header }
            guard segmentMarker(marker), version != .original || marker != 0xc1 else {
                throw XMPStoreError.unsupportedJPEG
            }
            guard let lengthBytes = try reader.read(at: offset, count: 2) else { return nil }
            let length = Int(lengthBytes[0]) << 8 | Int(lengthBytes[1])
            guard length >= 2 else { throw XMPStoreError.unsupportedJPEG }
            guard length <= reader.limit - offset else { return nil }
            let payload = (offset + 2)..<(offset + length)
            switch marker {
            case 0xe1:
                if payload.count >= app1Identifier.count,
                   try reader.read(at: payload.lowerBound, count: app1Identifier.count)?.elementsEqual(app1Identifier) == true {
                    guard header.packet == nil else { throw XMPStoreError.unsupportedJPEG }
                    let start = payload.lowerBound + app1Identifier.count
                    header.packet = try reader.read(at: start, count: payload.upperBound - start)
                    if purpose != .exif, header.packet?.last == 0 { header.packet?.removeLast() }
                } else if rejectsExtendedXMP, payload.count >= extendedIdentifier.count,
                          try reader.read(at: payload.lowerBound, count: extendedIdentifier.count)?.elementsEqual(extendedIdentifier) == true {
                    throw XMPStoreError.unsupportedJPEG
                }
            case 0xed where purpose == .xmpAndIPTC && !header.ambiguousIPTC:
                let signature = JPEGIPTC.photoshopIdentifier
                if payload.count >= signature.count,
                   try reader.read(at: payload.lowerBound, count: signature.count)?.elementsEqual(signature) == true {
                    photoshopBytes += payload.count
                    if photoshopBytes > headerLimit {
                        header.ambiguousIPTC = true
                        header.photoshop.removeAll()
                    } else if let data = try reader.read(at: payload.lowerBound, count: payload.count) {
                        header.photoshop.append(data)
                    }
                } else if !payload.isEmpty, try reader.byte(at: payload.lowerBound) == 0x1c {
                    header.ambiguousIPTC = true
                    header.photoshop.removeAll()
                }
            case 0xc0...0xc2:
                guard !seenFrame, payload.count >= 6,
                      let fields = try reader.read(at: payload.lowerBound, count: 6),
                      fields.withUnsafeBytes({ validFrame($0.bindMemory(to: UInt8.self), at: 0, length: length) })
                else { throw XMPStoreError.unsupportedJPEG }
                seenFrame = true
            case 0xda:
                guard seenFrame, !payload.isEmpty, UInt64(payload.upperBound) < reader.file.length,
                      let components = try reader.byte(at: payload.lowerBound),
                      validScan(components: components, length: length) else { throw XMPStoreError.unsupportedJPEG }
                return header
            default:
                break
            }
            offset = payload.upperBound
        }
        return nil
    }

    private struct HeaderReader {
        let file: CaptureMetadataFile
        let limit: Int
        private var window = Data()
        private var start = 0

        init(file: CaptureMetadataFile, limit: Int) {
            self.file = file
            self.limit = limit
        }

        mutating func byte(at offset: Int) throws -> UInt8? {
            guard offset < limit else { return nil }
            try advanceWindow(toContain: offset, count: 1)
            return window[offset - start]
        }

        mutating func read(at offset: Int, count: Int) throws -> Data? {
            guard offset <= limit, count <= limit - offset else { return nil }
            if count == 0 { return Data() }
            if count > 1024 {
                return try file.read(UInt64(offset)..<UInt64(offset + count))
            }
            try advanceWindow(toContain: offset, count: count)
            let index = offset - start
            return window.subdata(in: index..<(index + count))
        }

        private mutating func advanceWindow(toContain offset: Int, count: Int) throws {
            if offset < start || count > window.count - (offset - start) {
                window = try file.read(UInt64(offset)..<UInt64(min(offset + 1024, limit)))
                start = offset
            }
        }
    }

    private static func segmentMarker(_ marker: UInt8) -> Bool {
        switch marker {
        case 0xc0...0xc2, 0xc4, 0xda, 0xdb, 0xdd, 0xe0...0xef, 0xfe: true
        default: false
        }
    }

    private static func validFrame(_ bytes: UnsafeBufferPointer<UInt8>, at first: Int, length: Int) -> Bool {
        let components = Int(bytes[first + 5])
        return bytes[first] == 8 && components > 0 && length == 8 + 3 * components
            && (bytes[first + 1] != 0 || bytes[first + 2] != 0)
            && (bytes[first + 3] != 0 || bytes[first + 4] != 0)
    }

    private static func validScan(components: UInt8, length: Int) -> Bool {
        components > 0 && length == 6 + 2 * Int(components)
    }

    func packet(in jpeg: Data) -> Data? {
        guard let packetRange else { return nil }
        // Some writers, including ImageIO, include a C-string terminator after UTF-8 XMP.
        let end = hasPacketTerminator(in: jpeg) ? packetRange.upperBound - 1 : packetRange.upperBound
        return jpeg.subdata(in: packetRange.lowerBound..<end)
    }

    private func hasPacketTerminator(in jpeg: Data) -> Bool {
        guard let packetRange, !packetRange.isEmpty else { return false }
        return jpeg[packetRange.upperBound - 1] == 0
    }

    func legacyCreators(in jpeg: Data) throws -> [String] {
        guard !ambiguousIPTC else { return [] }
        return try JPEGIPTC.metadata(in: photoshop.map { jpeg.subdata(in: $0.payload) }, includesAllMappedFields: true).creators
    }

    /// An absent packet keeps its APP1 segment unchanged. Empty legacy values clear the corresponding datasets.
    func replacingMetadata(_ packet: Data?, legacyFields: [UInt8: JPEGIPTC.FieldEdit], in jpeg: Data) throws -> Data? {
        var edits: [MetadataEdit] = []
        if let packet { edits.append(try xmpEdit(packet, in: jpeg)) }
        var reconciledIPTC: [Int: Data] = [:]
        if packet != nil || !legacyFields.isEmpty {
            if !legacyFields.isEmpty, ambiguousIPTC { throw XMPStoreError.unsupportedJPEG }
            reconciledIPTC = try JPEGIPTC.replacing(legacyFields, in: photoshop.map { jpeg.subdata(in: $0.payload) })
            for (index, payload) in reconciledIPTC {
                let length = payload.count + 2
                let segment = Data([0xff, 0xed, UInt8(length >> 8), UInt8(length & 0xff)]) + payload
                edits.append(MetadataEdit(originalRange: photoshop[index].whole, segment: segment))
            }
        }
        guard !edits.isEmpty else { return nil }
        edits.sort { $0.originalRange.lowerBound < $1.originalRange.lowerBound }
        let outputSize = edits.reduce(jpeg.count) { $0 - $1.originalRange.count + $1.segment.count }
        guard outputSize <= Self.fileLimit else { throw XMPStoreError.jpegTooLarge }

        var output = Data()
        output.reserveCapacity(outputSize)
        var offset = 0
        for edit in edits {
            output.append(jpeg[offset..<edit.originalRange.lowerBound])
            output.append(edit.segment)
            offset = edit.originalRange.upperBound
        }
        output.append(jpeg[offset...])

        let readback = try Self(output)
        let expectedPacket = packet ?? self.packet(in: jpeg)
        guard readback.packet(in: output) == expectedPacket, readback.photoshop.count == photoshop.count,
              reconciledIPTC.allSatisfy({ output[readback.photoshop[$0.key].payload] == $0.value })
        else { throw XMPStoreError.invalidPacket }
        try Self.verifyUneditedBytes(original: jpeg, output: output, edits: edits)
        return output
    }

    private struct MetadataEdit {
        let originalRange: Range<Int>
        let segment: Data
    }

    private func xmpEdit(_ packet: Data, in jpeg: Data) throws -> MetadataEdit {
        let terminatesPacket = hasPacketTerminator(in: jpeg)
        let length = 2 + Self.identifier.count + packet.count + (terminatesPacket ? 1 : 0)
        guard length <= Int(UInt16.max) else { throw XMPStoreError.embeddedPacketTooLarge }
        var segment = Data([0xff, 0xe1, UInt8(length >> 8), UInt8(length & 0xff)])
        segment.append(contentsOf: Self.identifier)
        segment.append(packet)
        if terminatesPacket { segment.append(0) }
        return MetadataEdit(originalRange: replacementRange, segment: segment)
    }

    private static func verifyUneditedBytes(original: Data, output: Data, edits: [MetadataEdit]) throws {
        var originalOffset = 0
        var outputOffset = 0
        for edit in edits {
            let unchanged = edit.originalRange.lowerBound - originalOffset
            let editStart = outputOffset + unchanged
            guard original[originalOffset..<edit.originalRange.lowerBound] == output[outputOffset..<editStart] else {
                throw XMPStoreError.invalidPacket
            }
            originalOffset = edit.originalRange.upperBound
            outputOffset = editStart + edit.segment.count
        }
        guard original[originalOffset...] == output[outputOffset...] else {
            throw XMPStoreError.invalidPacket
        }
    }

    private enum ParseError: Error { case incomplete }

    private static func parse(_ raw: UnsafeRawBufferPointer) throws -> Self {
        let bytes = raw.bindMemory(to: UInt8.self)
        guard bytes.count >= 2 else { throw ParseError.incomplete }
        guard bytes[0] == 0xff, bytes[1] == 0xd8 else { throw XMPStoreError.unsupportedJPEG }

        var offset = 2
        var insertion = offset
        var standardSegment: Range<Int>?
        var standardPacket: Range<Int>?
        var photoshop: [PhotoshopSegment] = []
        var ambiguousIPTC = false
        var seenFrame = false
        var scanning = false
        var scanCount = 0

        while offset < bytes.count {
            if scanning {
                guard let start = bytes.baseAddress,
                      let next = memchr(start.advanced(by: offset), 0xff, bytes.count - offset) else {
                    throw ParseError.incomplete
                }
                offset = start.distance(to: next.assumingMemoryBound(to: UInt8.self))
            }
            guard bytes[offset] == 0xff else { throw XMPStoreError.unsupportedJPEG }
            let markerPrefix = offset
            repeat { offset += 1 } while offset < bytes.count && bytes[offset] == 0xff
            guard offset < bytes.count else { throw ParseError.incomplete }
            let markerStart = offset - 1
            let marker = bytes[offset]
            offset += 1

            if scanning && (marker == 0 || (0xd0...0xd7).contains(marker)) { continue }
            scanning = false
            try Task.checkCancellation()
            if marker == 0xd9 {
                guard seenFrame, scanCount > 0, offset == bytes.count else { throw XMPStoreError.unsupportedJPEG }
                return Self(replacementRange: standardSegment ?? (insertion..<insertion), packetRange: standardPacket,
                            photoshop: photoshop, ambiguousIPTC: ambiguousIPTC)
            }
            let applicationMarker = (0xe0...0xef).contains(marker)
            guard segmentMarker(marker) else { throw XMPStoreError.unsupportedJPEG }
            guard offset + 2 <= bytes.count else { throw ParseError.incomplete }
            let length = Int(bytes[offset]) << 8 | Int(bytes[offset + 1])
            guard length >= 2 else { throw XMPStoreError.unsupportedJPEG }
            let end = offset + length
            guard end <= bytes.count else { throw ParseError.incomplete }
            let payload = (offset + 2)..<end

            switch marker {
            case 0xe1:
                if bytes[payload].starts(with: identifier) {
                    guard standardSegment == nil, scanCount == 0 else { throw XMPStoreError.unsupportedJPEG }
                    standardSegment = markerStart..<end
                    standardPacket = (payload.lowerBound + identifier.count)..<end
                } else if bytes[payload].starts(with: extendedIdentifier) {
                    throw XMPStoreError.unsupportedJPEG
                }
            case 0xe2:
                guard !bytes[payload].starts(with: mpfIdentifier),
                      !bytes[payload].starts(with: gainMapIdentifier) else { throw XMPStoreError.unsupportedJPEG }
            case 0xeb:
                // JPEG Universal Metadata Box and other APP11 schemes can bind to the entire asset.
                throw XMPStoreError.unsupportedJPEG
            case 0xed:
                if bytes[payload].starts(with: JPEGIPTC.photoshopIdentifier) {
                    if scanCount != 0 { ambiguousIPTC = true }
                    photoshop.append(PhotoshopSegment(whole: markerStart..<end, payload: payload))
                } else if bytes[payload].first == 0x1c {
                    // A bare IIM stream can compete with the Photoshop representation.
                    ambiguousIPTC = true
                }
            case 0xc0...0xc2:
                guard !seenFrame, payload.count >= 6, validFrame(bytes, at: payload.lowerBound, length: length) else {
                    throw XMPStoreError.unsupportedJPEG
                }
                seenFrame = true
            case 0xda:
                guard seenFrame, !payload.isEmpty, validScan(components: bytes[payload.lowerBound], length: length)
                else { throw XMPStoreError.unsupportedJPEG }
                scanCount += 1
                scanning = true
            default:
                break
            }
            if markerPrefix == insertion, applicationMarker || marker == 0xfe {
                insertion = end
            }
            offset = end
        }
        throw ParseError.incomplete
    }
}
