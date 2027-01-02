import Foundation

package struct JPEGXMPLayout {
    static let fileLimit = 128 * 1024 * 1024
    private static let headerLimit = 16 * 1024 * 1024
    private static let identifier = Array("http://ns.adobe.com/xap/1.0/\0".utf8)
    private static let exifIdentifier = Array("Exif\0\0".utf8)
    private static let mpfIdentifier = Array("MPF\0".utf8)

    private let replacementRange: Range<Int>
    private let packetRange: Range<Int>?
    private let packetPadding: Int
    private let extendedRanges: [Range<Int>]
    private let combinedPacket: Data?
    private let photoshop: [PhotoshopSegment]
    private let ambiguousIPTC: Bool
    private let mpIndex: JPEGMPFIndex?
    private let hasOpaqueMetadata: Bool
    private let usesBaselineCoding: Bool
    private let qualifiedWrites: QualifiedWrites
    private let hdr: JPEGHDRMetadata?
    private let isoPayload: Data?

    private struct PhotoshopSegment {
        let whole: Range<Int>
        let payload: Range<Int>
    }

    struct QualifiedWrites: OptionSet, Sendable {
        let rawValue: UInt8

        static let extendedXMP = Self(rawValue: 1 << 0)
        static let relocatedMPF = Self(rawValue: 1 << 1)
        static let hdrGainMap = Self(rawValue: 1 << 2)
        static let namedFixedPositionMPF = Self(rawValue: 1 << 3)

        static var enabled: Self {
            var writes: Self = []
            #if FRAME_REVIEW_QUALIFY_EXTENDED_JPEG_XMP
            writes.insert(.extendedXMP)
            #endif
            #if FRAME_REVIEW_QUALIFY_MPF_JPEG_EMBEDDING
            writes.insert(.relocatedMPF)
            #endif
            #if FRAME_REVIEW_QUALIFY_HDR_JPEG_EMBEDDING
            writes.insert(.hdrGainMap)
            #endif
            #if FRAME_REVIEW_QUALIFY_NAMED_MPF_JPEG_EMBEDDING
            writes.insert(.namedFixedPositionMPF)
            #endif
            return writes
        }
    }

    package init(_ data: Data) throws {
        try self.init(data, qualifiedWrites: .enabled)
    }

    init(_ data: Data, qualifiedWrites: QualifiedWrites) throws {
        guard data.count <= Self.fileLimit else { throw XMPStoreError.jpegTooLarge }
        do {
            self = try data.withUnsafeBytes {
                try Self.parse($0, qualifiedWrites: qualifiedWrites)
            }
        }
        catch ParseError.incomplete {
            throw XMPStoreError.malformedJPEG
        }
    }

    private init(
        replacementRange: Range<Int>, packetRange: Range<Int>?, packetPadding: Int,
        extendedRanges: [Range<Int>], combinedPacket: Data?,
        photoshop: [PhotoshopSegment], ambiguousIPTC: Bool, mpIndex: JPEGMPFIndex?, hasOpaqueMetadata: Bool,
        usesBaselineCoding: Bool,
        qualifiedWrites: QualifiedWrites, hdr: JPEGHDRMetadata?, isoPayload: Data?
    ) {
        self.replacementRange = replacementRange
        self.packetRange = packetRange
        self.packetPadding = packetPadding
        self.extendedRanges = extendedRanges
        self.combinedPacket = combinedPacket
        self.photoshop = photoshop
        self.ambiguousIPTC = ambiguousIPTC
        self.mpIndex = mpIndex
        self.hasOpaqueMetadata = hasOpaqueMetadata
        self.usesBaselineCoding = usesBaselineCoding
        self.qualifiedWrites = qualifiedWrites
        self.hdr = hdr
        self.isoPayload = isoPayload
    }

    package enum HeaderVersion { case original, bounded }

    package struct HeaderMetadata {
        package let packet: Data?
        package let legacy: XMPMetadata
        package let legacyCreators: [String]
        package let hasPhotoshopXMP: Bool
        package let hasUnreadableLegacyMetadata: Bool
        package let legacyOwnedDatasets: Set<UInt8>
        package let legacyUnreadableDatasets: Set<UInt8>
        package let legacyImageIORecordCounts: [UInt8: Int]

        package var legacyEditorial: [IPTCField: IPTCValue] { legacy.iptc }
    }

    /// Reads the metadata before the first scan, where JPEG stores its standard XMP and IIM resources.
    package static func readHeaderMetadata(
        _ file: any RandomAccessByteSource, version: HeaderVersion = .bounded, includesAllLegacyFields: Bool = false,
        usesAuthoritativeLegacyFields: Bool = false, preservesSupplementalCategoryPositions: Bool = false,
        requiresUnambiguousMetadata: Bool = false, forReview: Bool = false
    ) throws -> HeaderMetadata? {
        guard let header = try readHeader(file, purpose: .xmpAndIPTC, version: version) else { return nil }
        let legacy = header.ambiguousIPTC && !forReview ? nil
            : try? JPEGIPTC.metadata(in: header.photoshop, includesAllMappedFields: includesAllLegacyFields,
                                     usesAuthoritativeLegacyFields: usesAuthoritativeLegacyFields,
                                     preservesSupplementalCategoryPositions: preservesSupplementalCategoryPositions,
                                     forReview: forReview)
        if forReview {
            if legacy?.hasPhotoshopXMP == true { throw XMPStoreError.ambiguousJPEGXMP }
        } else {
            if preservesSupplementalCategoryPositions, legacy == nil || legacy?.hasPhotoshopXMP == true {
                throw XMPStoreError.unsupportedJPEG
            }
            if requiresUnambiguousMetadata {
                guard !header.ambiguousIPTC else { throw XMPStoreError.unsupportedJPEG }
                let hasAlternateXMP = try legacy?.hasPhotoshopXMP ?? JPEGIPTC.containsPhotoshopXMP(in: header.photoshop)
                if hasAlternateXMP { throw XMPStoreError.unsupportedJPEG }
            }
        }
        let unreadableIPTC = header.ambiguousIPTC || legacy == nil || legacy?.isUnreadable == true
        let readable = unreadableIPTC ? nil : legacy
        return HeaderMetadata(packet: header.packet, legacy: readable?.fields ?? XMPMetadata(),
                              legacyCreators: readable?.creators ?? [], hasPhotoshopXMP: legacy?.hasPhotoshopXMP ?? false,
                              hasUnreadableLegacyMetadata: unreadableIPTC,
                              legacyOwnedDatasets: readable?.ownedDatasets ?? [],
                              legacyUnreadableDatasets: readable?.unreadableDatasets ?? [],
                              legacyImageIORecordCounts: readable?.imageIORecordCounts ?? [:])
    }

    package enum HeaderPurpose { case xmp, xmpAndIPTC, exif, cameraPreview }

    package struct HeaderPackets {
        package var packet: Data?
        package var photoshop: [Data] = []
        package var ambiguousIPTC = false
        var width: Int?
        var height: Int?
        fileprivate var mpf: Range<Int>?
        var scanStart = 0
    }

    /// Only the MP Index and its explicitly identified Full HD thumbnail are
    /// needed. Never search compressed data for JPEG signatures or read a gain map.
    package static func cameraPreview(in file: any RandomAccessByteSource, maximumBytes: Int) throws -> Data? {
        var reader = HeaderReader(file: file, limit: Int(min(file.length, 1024 * 1024)))
        guard let header = try scanHeader(&reader, purpose: .cameraPreview, version: .bounded),
              let payload = header.mpf, let length = Int(exactly: file.length),
              !JPEGHDRMetadata.hasSignal(in: header.packet), !JPEGHDRMetadata.hasAppleLegacySignal(in: header.packet)
        else { return nil }
        let bytes = try file.read(0..<UInt64(payload.upperBound))
        let index = try bytes.withUnsafeBytes {
            try JPEGMPFIndex($0, payload: payload, primaryEnd: nil, hasHDRGainMap: false, fileLength: length)
        }
        let candidates = index.previews.filter { $0.type == 0x0001_0002 }
        guard candidates.count == 1, let range = candidates.first?.range, range.count <= maximumBytes,
              index.primaryEnd >= header.scanStart + 2,
              try file.read(UInt64(index.primaryEnd - 2)..<UInt64(index.primaryEnd)).elementsEqual([0xff, 0xd9])
        else { return nil }
        return try file.read(UInt64(range.lowerBound)..<UInt64(range.upperBound))
    }

    package static func readHeader(
        _ file: any RandomAccessByteSource, purpose: HeaderPurpose, version: HeaderVersion,
        maximumBytes: Int = .max
    ) throws -> HeaderPackets? {
        var reader = HeaderReader(file: file, limit: min(maximumBytes, Int(min(file.length, UInt64(version == .original ? headerLimit : fileLimit)))))
        return try scanHeader(&reader, purpose: purpose, version: version)
    }

    package static func hasJPEGSignature(_ data: Data) -> Bool {
        data.starts(with: [0xff, 0xd8])
    }

    private static func scanHeader(
        _ reader: inout HeaderReader, purpose: HeaderPurpose, version: HeaderVersion
    ) throws -> HeaderPackets? {
        guard let soi = try reader.read(at: 0, count: 2) else { return nil }
        guard hasJPEGSignature(soi) else { throw XMPStoreError.unsupportedJPEG }
        var offset = 2
        var markerBytes = 0
        var photoshopBytes = 0
        var extendedBytes = 0
        var extendedPackets: [Data] = []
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
            if version == .original, marker == 0xda {
                if purpose != .exif {
                    header.packet = try JPEGExtendedXMP.merge(standard: header.packet, payloads: extendedPackets)
                }
                return header
            }
            // The metadata reader only needs to validate the header through the first scan.
            guard segmentMarker(marker) || (version == .bounded && (marker == 0xc3 || marker == 0xc9 || marker == 0xcc)),
                  version != .original || marker != 0xc1 else {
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
                    if purpose != .exif, let packet = header.packet {
                        let padding = version == .bounded ? trailingPacketPadding(packet) : (packet.last == 0 ? 1 : 0)
                        if padding > 0 { header.packet = packet.dropLast(padding) }
                    }
                } else if purpose != .exif, payload.count >= JPEGExtendedXMP.identifier.count,
                          try reader.read(at: payload.lowerBound, count: JPEGExtendedXMP.identifier.count) == JPEGExtendedXMP.identifier {
                    extendedBytes += payload.count
                    guard extendedPackets.count < JPEGExtendedXMP.maximumChunkCount,
                          extendedBytes <= JPEGExtendedXMP.packetLimit + JPEGExtendedXMP.maximumChunkCount * 80,
                          let chunk = try reader.read(at: payload.lowerBound, count: payload.count)
                    else { throw XMPStoreError.invalidExtendedJPEGXMP }
                    extendedPackets.append(chunk)
                }
            case 0xe2 where purpose == .cameraPreview:
                let count = min(payload.count, JPEGHDRMetadata.isoIdentifier.count)
                guard let prefix = try reader.read(at: payload.lowerBound, count: count),
                      prefix != JPEGHDRMetadata.isoIdentifier else { return nil }
                if prefix.starts(with: mpfIdentifier) {
                    guard header.mpf == nil else { return nil }
                    header.mpf = payload
                }
            case 0xed where purpose == .xmpAndIPTC && photoshopBytes <= headerLimit:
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
                }
            case 0xc0...0xc3, 0xc9:
                guard !seenFrame, payload.count >= 6,
                      let fields = try reader.read(at: payload.lowerBound, count: 6),
                      fields.withUnsafeBytes({
                          validFrame($0.bindMemory(to: UInt8.self), at: 0, length: length,
                                     allows12Bit: version == .bounded && marker == 0xc1)
                      })
                else { throw XMPStoreError.unsupportedJPEG }
                if purpose == .cameraPreview, marker != 0xc0 { return nil }
                header.height = Int(fields[1]) << 8 | Int(fields[2])
                header.width = Int(fields[3]) << 8 | Int(fields[4])
                seenFrame = true
            case 0xda:
                header.scanStart = payload.upperBound
                guard seenFrame, !payload.isEmpty, UInt64(payload.upperBound) < reader.file.length,
                      let components = try reader.byte(at: payload.lowerBound),
                      validScan(components: components, length: length) else { throw XMPStoreError.unsupportedJPEG }
                if purpose != .exif {
                    header.packet = try JPEGExtendedXMP.merge(standard: header.packet, payloads: extendedPackets)
                }
                return header
            default:
                break
            }
            offset = payload.upperBound
        }
        return nil
    }

    private struct HeaderReader {
        let file: any RandomAccessByteSource
        let limit: Int
        private var window = Data()
        private var start = 0

        init(file: any RandomAccessByteSource, limit: Int) {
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

    private static func validFrame(_ bytes: UnsafeBufferPointer<UInt8>, at first: Int, length: Int,
                                   allows12Bit: Bool = false) -> Bool {
        let precision = bytes[first]
        let components = Int(bytes[first + 5])
        return (precision == 8 || (allows12Bit && precision == 12)) && components > 0 && length == 8 + 3 * components
            && (bytes[first + 1] != 0 || bytes[first + 2] != 0)
            && (bytes[first + 3] != 0 || bytes[first + 4] != 0)
    }

    private static func validScan(components: UInt8, length: Int) -> Bool {
        components > 0 && length == 6 + 2 * Int(components)
    }

    private static func isSelfContainedAppSegment(_ marker: UInt8, payload: Slice<UnsafeBufferPointer<UInt8>>) -> Bool {
        switch marker {
        case 0xe0: payload.starts(with: "JFIF\0".utf8) || payload.starts(with: "JFXX\0".utf8)
        case 0xe2: payload.starts(with: "ICC_PROFILE\0".utf8)
        case 0xee: payload.starts(with: "Adobe".utf8)
        default: false
        }
    }

    package func packet(in jpeg: Data) -> Data? {
        if let combinedPacket { return combinedPacket }
        return standardPacket(in: jpeg)
    }

    private func standardPacket(in jpeg: Data) -> Data? {
        guard let packetRange else { return nil }
        return jpeg.subdata(in: packetRange.lowerBound..<(packetRange.upperBound - packetPadding))
    }

    private static func trailingPacketPadding(_ packet: Data) -> Int {
        guard packet.last == 0 else { return 0 }
        guard packet.count > 1, packet[packet.endIndex - 2] == 0 else { return 1 }
        // Some camera JPEGs have multiple trailing NUL bytes after the UTF-8 packet.
        let content = XMPPacket.removingUTF8Padding(packet)
        let count = packet.count - content.count
        guard count > 1, String(data: content, encoding: .utf8) != nil else {
            return 1  // Keep the existing single-terminator behavior for other packets.
        }
        return count
    }

    func legacyCreators(in jpeg: Data) throws -> [String] {
        guard !ambiguousIPTC else { return [] }
        return try JPEGIPTC.metadata(in: photoshop.map { jpeg.subdata(in: $0.payload) }, includesAllMappedFields: true).creators
    }

    var allowsNamedFixedPositionWrite: Bool {
        guard qualifiedWrites.contains(.namedFixedPositionMPF), usesBaselineCoding, hdr == nil, extendedRanges.isEmpty,
              packetRange != nil, let mpIndex, !mpIndex.previews.isEmpty, mpIndex.declaredPrimarySize == mpIndex.primaryEnd
        else { return false }
        return hasOpaqueMetadata || mpIndex.hasUnindexedTrailerBytes
    }

    func verifyNamedFixedPositionRewrite(in written: Data, replacing original: Data, layout: Self) throws {
        guard allowsNamedFixedPositionWrite, layout.allowsNamedFixedPositionWrite,
              replacementRange == layout.replacementRange, original.count == written.count,
              original[..<replacementRange.lowerBound] == written[..<replacementRange.lowerBound],
              original[replacementRange.upperBound...] == written[replacementRange.upperBound...]
        else { throw XMPStoreError.invalidPacket }
    }

    func requiresStagedVerification(replacingWith packet: Data?) -> Bool {
        if hdr != nil || !extendedRanges.isEmpty || packetPadding > 1 { return true }
        if let mpIndex, !hasOpaqueMetadata, !mpIndex.hasUnindexedTrailerBytes { return true }
        guard let packet else { return false }
        return packet.count + Self.identifier.count + 2 + packetPadding > Int(UInt16.max)
    }

    /// An absent packet preserves existing XMP values. Empty legacy values clear the corresponding datasets.
    func replacingMetadata(
        _ packet: Data?, legacyFields: [UInt8: JPEGIPTC.FieldEdit], writesMissingFields: Bool = false,
        in jpeg: Data, namedImageSubject: String? = nil
    ) throws -> Data? {
        var edits: [MetadataEdit] = []
        var reconciledIPTC = JPEGIPTC.Reconciliation()
        if packet != nil || !legacyFields.isEmpty {
            if !legacyFields.isEmpty, ambiguousIPTC { throw XMPStoreError.unsupportedJPEG }
            reconciledIPTC = try JPEGIPTC.replacing(
                legacyFields, writesMissingFields: writesMissingFields, in: photoshop.map { jpeg.subdata(in: $0.payload) }
            )
            for (index, payload) in reconciledIPTC.existing {
                edits.append(MetadataEdit(originalRange: photoshop[index].whole, segment: Self.app13(payload)))
            }
            if let payload = reconciledIPTC.added {
                let position = photoshop.last?.whole.upperBound ?? replacementRange.upperBound
                edits.append(MetadataEdit(originalRange: position..<position, segment: Self.app13(payload)))
            }
        }
        guard packet != nil || !edits.isEmpty else { return nil }
        if let namedImageSubject {
            guard allowsNamedFixedPositionWrite else { throw XMPStoreError.unsupportedNamedJPEGXMPSubject }
            guard packet != nil, edits.isEmpty else { throw XMPStoreError.multiPictureJPEGFixedOffsets }
            let original = try XMPPacket(self.packet(in: jpeg), jpegSubjectPolicy: .singleUUID)
            guard original.namedImageSubject == namedImageSubject else { throw XMPStoreError.invalidPacket }
        }
        if hdr != nil, !qualifiedWrites.contains(.hdrGainMap) {
            throw XMPStoreError.unqualifiedJPEGLayout("Android Ultra HDR")
        }
        if !extendedRanges.isEmpty, !qualifiedWrites.contains(.extendedXMP) {
            throw XMPStoreError.unqualifiedJPEGLayout("Extended XMP")
        }
        var replacement = packet
        let keepsOffsets = mpIndex.map { hasOpaqueMetadata || $0.hasUnindexedTrailerBytes } ?? false
        let keepsExtension = keepsOffsets && !extendedRanges.isEmpty
        if keepsOffsets {
            // Camera MakerNotes and opaque trailers can point across JPEG segments. Keep their positions fixed.
            if keepsExtension {
                guard hdr != nil, let standard = standardPacket(in: jpeg) else {
                    throw XMPStoreError.multiPictureJPEGFixedOffsets
                }
                replacement = try packet.map {
                    try JPEGExtendedXMP.replacingStandard(standard, payloads: extendedRanges.map { range in
                        jpeg.subdata(in: (range.lowerBound + 4)..<range.upperBound)
                    }, with: $0)
                }
            }
            replacement = try fixedPositionPacket(replacement, with: edits, in: jpeg)
        }
        var packaged = false
        if let replacement {
            if keepsExtension {
                edits.append(try xmpEdit(replacement))
            } else {
                packaged = try appendXMPEdits(replacement, to: &edits, canExtend: !keepsOffsets && hdr == nil)
            }
        }
        let delta = edits.reduce(0) { $0 + $1.delta }
        guard !keepsOffsets || delta == 0 else { throw XMPStoreError.invalidPacket }
        let outputSize = jpeg.count + delta
        guard outputSize <= Self.fileLimit else { throw XMPStoreError.jpegTooLarge }
        // Keep the camera's original length field in fixed-position files. The qualified
        // Pixel HDR layout is the exception because both descriptors validate its true boundary.
        let declaredPrimarySize = mpIndex.map { index in
            keepsOffsets && hdr == nil ? index.declaredPrimarySize : index.primaryEnd + delta
        }
        if let mpIndex, let declaredPrimarySize {
            let movesCleanMetadata = !keepsOffsets && edits.contains { $0.delta != 0 }
            let changes = try indexEdits(mpIndex, declaredPrimarySize: declaredPrimarySize, movingBy: delta, with: edits)
            if hdr == nil, (movesCleanMetadata || !changes.isEmpty),
               !qualifiedWrites.contains(.relocatedMPF) {
                throw XMPStoreError.unqualifiedJPEGLayout("resizing an MPF thumbnail index")
            }
            if (movesCleanMetadata || delta != 0), !usesBaselineCoding {
                throw XMPStoreError.multiPictureJPEG
            }
            edits.append(contentsOf: changes)
        }
        edits.sort {
            ($0.originalRange.lowerBound, $0.originalRange.upperBound) < ($1.originalRange.lowerBound, $1.originalRange.upperBound)
        }

        var output = Data()
        output.reserveCapacity(outputSize)
        var offset = 0
        for edit in edits {
            guard edit.originalRange.lowerBound >= offset else { throw XMPStoreError.invalidPacket }
            output.append(jpeg[offset..<edit.originalRange.lowerBound])
            output.append(edit.segment)
            offset = edit.originalRange.upperBound
        }
        output.append(jpeg[offset...])

        let readback = try Self(output, qualifiedWrites: qualifiedWrites)
        guard readback.packetPadding == packetPadding else { throw XMPStoreError.invalidPacket }
        let expectedPacket = (keepsExtension ? packet : replacement) ?? self.packet(in: jpeg)
        let actualPacket = readback.packet(in: output)
        if packaged || keepsExtension {
            guard let expectedPacket, let actualPacket, try JPEGExtendedXMP.equivalent(expectedPacket, actualPacket)
            else { throw XMPStoreError.jpegXMPRepackagingChangesMetadata }
        } else if actualPacket != expectedPacket {
            throw XMPStoreError.invalidPacket
        }
        guard readback.photoshop.count == photoshop.count + (reconciledIPTC.added == nil ? 0 : 1),
              reconciledIPTC.existing.allSatisfy({ output[readback.photoshop[$0.key].payload] == $0.value })
        else { throw XMPStoreError.invalidPacket }
        if let added = reconciledIPTC.added, let last = readback.photoshop.last, output[last.payload] != added {
            throw XMPStoreError.invalidPacket
        }
        guard readback.hdr == hdr else { throw XMPStoreError.unsupportedHDRJPEG }
        if let mpIndex, let declaredPrimarySize {
            guard let rewritten = readback.mpIndex, rewritten.declaredPrimarySize == declaredPrimarySize,
                  rewritten.primaryEnd == mpIndex.primaryEnd + delta,
                  rewritten.previews.map(\.range) == mpIndex.previews.map({ ($0.range.lowerBound + delta)..<($0.range.upperBound + delta) })
            else { throw XMPStoreError.invalidPacket }
        }
        if let namedImageSubject {
            let verified = try XMPPacket(actualPacket, jpegSubjectPolicy: .singleUUID)
            guard verified.namedImageSubject == namedImageSubject else { throw XMPStoreError.invalidPacket }
            try verifyNamedFixedPositionRewrite(in: output, replacing: jpeg, layout: readback)
        } else {
            try Self.verifyUneditedBytes(original: jpeg, output: output, edits: edits)
        }
        return output
    }

    private struct MetadataEdit {
        let originalRange: Range<Int>
        let segment: Data

        var delta: Int { segment.count - originalRange.count }
    }

    private func appendXMPEdits(_ packet: Data, to edits: inout [MetadataEdit], canExtend: Bool) throws -> Bool {
        guard packet.count <= JPEGExtendedXMP.packetLimit else { throw XMPStoreError.embeddedPacketTooLarge }
        if packet.count + Self.identifier.count + 2 + packetPadding <= Int(UInt16.max) {
            edits.append(try xmpEdit(packet))
            edits.append(contentsOf: extendedRanges.map { MetadataEdit(originalRange: $0, segment: Data()) })
            return false
        }
        guard canExtend else { throw XMPStoreError.embeddedPacketTooLarge }
        guard qualifiedWrites.contains(.extendedXMP) else { throw XMPStoreError.unqualifiedJPEGLayout("Extended XMP") }
        let xmp = try AdobeJPEGXMP.package(packet)
        var segments = try xmpEdit(xmp.standard).segment
        switch (xmp.extended, xmp.digest) {
        case let (extended?, digest?):
            guard xmp.standard.count + extended.count <= JPEGExtendedXMP.packetLimit
            else { throw XMPStoreError.embeddedPacketTooLarge }
            for payload in try JPEGExtendedXMP.payloads(extended: extended, linkDigest: digest) {
                segments.append(try Self.app1(payload))
            }
        case (nil, nil): break
        default: throw XMPStoreError.invalidExtendedJPEGXMP
        }
        edits.append(MetadataEdit(originalRange: replacementRange, segment: segments))
        edits.append(contentsOf: extendedRanges.map { MetadataEdit(originalRange: $0, segment: Data()) })
        return true
    }

    private func indexEdits(_ index: JPEGMPFIndex, declaredPrimarySize: Int, movingBy delta: Int,
                            with edits: [MetadataEdit]) throws -> [MetadataEdit] {
        let baseShift = edits.filter { $0.originalRange.upperBound <= index.base }.reduce(0) { $0 + $1.delta }
        var changes: [MetadataEdit] = []
        if declaredPrimarySize != index.declaredPrimarySize {
            changes.append(MetadataEdit(originalRange: index.primarySizeField,
                                        segment: Data(index.order.bytes(UInt32(declaredPrimarySize)))))
        }
        if delta != baseShift {
            for preview in index.previews {
                let position = preview.range.lowerBound + delta - (index.base + baseShift)
                guard let value = UInt32(exactly: position) else { throw XMPStoreError.multiPictureJPEG }
                changes.append(MetadataEdit(originalRange: preview.offsetField, segment: Data(index.order.bytes(value))))
            }
        }
        return changes
    }

    private func fixedPositionPacket(_ packet: Data?, with edits: [MetadataEdit], in jpeg: Data) throws -> Data? {
        let resized = edits.filter { $0.delta != 0 }
        guard packet != nil || !resized.isEmpty else { return nil }
        guard let original = standardPacket(in: jpeg) else { throw XMPStoreError.multiPictureJPEGFixedOffsets }
        let candidate = packet ?? original

        // An adjacent APP13 change can borrow XMP padding without shifting any other segment.
        let sorted = edits.sorted { $0.originalRange.lowerBound < $1.originalRange.lowerBound }
        var start = replacementRange.lowerBound
        var end = replacementRange.upperBound
        for edit in sorted.reversed() where edit.originalRange.upperBound == start {
            start = edit.originalRange.lowerBound
        }
        for edit in sorted where edit.originalRange.lowerBound == end {
            end = edit.originalRange.upperBound
        }
        guard resized.allSatisfy({ $0.originalRange.lowerBound >= start && $0.originalRange.upperBound <= end })
        else { throw XMPStoreError.multiPictureJPEGFixedOffsets }
        let length = original.count - resized.reduce(0) { $0 + $1.delta }
        guard length >= 0, length + 2 + Self.identifier.count + packetPadding <= Int(UInt16.max)
        else { throw XMPStoreError.multiPictureJPEGFixedOffsets }
        if candidate.count == length, !candidate.starts(with: "<?xml ".utf8) { return candidate }
        return try Self.paddedUTF8Packet(candidate, length: length)
    }

    private static func paddedUTF8Packet(_ packet: Data, length: Int) throws -> Data {
        guard !packet.prefix(4).contains(0), String(data: packet, encoding: .utf8) != nil else {
            throw XMPStoreError.multiPictureJPEGFixedOffsets
        }
        let whitespace: Set<UInt8> = [0x09, 0x0a, 0x0d, 0x20]
        var start = packet.startIndex
        var end = packet.endIndex
        while end > packet.startIndex, whitespace.contains(packet[end - 1]) { end -= 1 }

        // The JPEG XMP identifier is followed directly by the packet wrapper when present.
        let instructionEnd = Data("?>".utf8)
        if packet.starts(with: "<?xml ".utf8), let declaration = packet.range(of: instructionEnd) {
            var next = declaration.upperBound
            while next < end, whitespace.contains(packet[next]) { next += 1 }
            if packet[next..<end].starts(with: "<?xpacket begin=".utf8) { start = next }
        }

        // Adobe packet wrappers keep their reserved whitespace immediately before the closing PI.
        let terminator = Data("<?xpacket end=".utf8)
        let closing = packet.range(of: terminator, options: .backwards, in: start..<end)
        let suffixStart = closing.flatMap { wrapper in
            packet.range(of: instructionEnd, in: wrapper.upperBound..<end)?.upperBound == end
                ? wrapper.lowerBound : nil
        } ?? end
        var contentEnd = suffixStart
        while contentEnd > start, whitespace.contains(packet[contentEnd - 1]) { contentEnd -= 1 }
        let padding = length - (contentEnd - start) - (end - suffixStart)
        guard padding >= 0 else { throw XMPStoreError.multiPictureJPEGFixedOffsets }
        var output = Data(packet[start..<contentEnd])
        output.append(Data(repeating: 0x20, count: padding))
        output.append(packet[suffixStart..<end])
        return output
    }

    private func xmpEdit(_ packet: Data) throws -> MetadataEdit {
        var payload = Data(Self.identifier)
        payload.append(packet)
        if packetPadding > 0 { payload.append(Data(repeating: 0, count: packetPadding)) }
        return MetadataEdit(originalRange: replacementRange, segment: try Self.app1(payload))
    }

    private static func app1(_ payload: Data) throws -> Data {
        let length = 2 + payload.count
        guard length <= Int(UInt16.max) else { throw XMPStoreError.embeddedPacketTooLarge }
        var segment = Data([0xff, 0xe1, UInt8(length >> 8), UInt8(length & 0xff)])
        segment.append(payload)
        return segment
    }

    private static func app13(_ payload: Data) -> Data {
        let length = 2 + payload.count
        return Data([0xff, 0xed, UInt8(length >> 8), UInt8(length & 0xff)]) + payload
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

    private static func parse(
        _ raw: UnsafeRawBufferPointer, qualifiedWrites: QualifiedWrites,
        isIndexedPreview: Bool = false, isHDRPreview: Bool = false
    ) throws -> Self {
        let bytes = raw.bindMemory(to: UInt8.self)
        guard bytes.count >= 2 else { throw ParseError.incomplete }
        guard bytes[0] == 0xff, bytes[1] == 0xd8 else {
            throw XMPStoreError.malformedJPEG
        }

        var offset = 2
        var insertion = offset
        var standardSegment: Range<Int>?
        var standardPacket: Range<Int>?
        var extendedSegments: [Range<Int>] = []
        var extendedPayloads: [Range<Int>] = []
        var extendedPayloadSize = 0
        var photoshop: [PhotoshopSegment] = []
        var ambiguousIPTC = false
        var mpPayload: Range<Int>?
        var isoPayload: Data?
        var hasOpaqueMetadata = false
        var seenFrame = false
        var usesBaselineCoding = false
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
            guard bytes[offset] == 0xff else {
                throw XMPStoreError.malformedJPEG
            }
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
                guard seenFrame, scanCount > 0 else { throw XMPStoreError.unsupportedJPEG }
                if isIndexedPreview, offset != bytes.count { throw XMPStoreError.unindexedJPEGTrailingData }
                let stored = standardPacket.map { Data(raw[$0]) }
                let padding = stored.map(trailingPacketPadding) ?? 0
                let standard = padding > 0 ? stored?.dropLast(padding) : stored
                let merged = try JPEGExtendedXMP.merge(standard: standard, payloads: extendedPayloads.map { Data(raw[$0]) })
                if JPEGHDRMetadata.hasAppleLegacySignal(in: merged) { throw XMPStoreError.unsupportedHDRJPEG }
                let hasHDRGainMap = !isIndexedPreview && (isoPayload != nil || JPEGHDRMetadata.hasSignal(in: merged))
                if hasHDRGainMap, mpPayload == nil { throw XMPStoreError.unsupportedHDRJPEG }
                guard mpPayload != nil || offset == bytes.count else {
                    throw XMPStoreError.unindexedJPEGTrailingData
                }
                let mpIndex: JPEGMPFIndex?
                do {
                    mpIndex = try mpPayload.map {
                        try JPEGMPFIndex(raw, payload: $0, primaryEnd: offset,
                                         hasHDRGainMap: hasHDRGainMap)
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    if hasHDRGainMap { throw XMPStoreError.unsupportedHDRJPEG }
                    if let mpPayload, try hasHDRSignalInRejectedMPF(raw, payload: mpPayload, primaryEnd: offset) {
                        throw XMPStoreError.unsupportedHDRJPEG
                    }
                    throw error
                }
                var hdr: JPEGHDRMetadata?
                if let mpIndex {
                    for preview in mpIndex.previews {
                        do {
                            let previewBytes = UnsafeRawBufferPointer(rebasing: raw[preview.range])
                            let layout = try parse(previewBytes, qualifiedWrites: [], isIndexedPreview: true, isHDRPreview: hasHDRGainMap)
                            hasOpaqueMetadata = hasOpaqueMetadata || layout.hasOpaqueMetadata
                            usesBaselineCoding = usesBaselineCoding && layout.usesBaselineCoding
                            if hasHDRGainMap {
                                guard let merged, let auxiliary = layout.combinedPacket else { throw XMPStoreError.unsupportedHDRJPEG }
                                hdr = try JPEGHDRMetadata(primary: merged, auxiliary: auxiliary, auxiliaryLength: preview.range.count,
                                                          primaryISO: isoPayload, auxiliaryISO: layout.isoPayload)
                            }
                        } catch XMPStoreError.protectedJPEG {
                            throw XMPStoreError.protectedJPEG
                        } catch XMPStoreError.unsupportedHDRJPEG {
                            throw XMPStoreError.unsupportedHDRJPEG
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            if hasHDRGainMap { throw XMPStoreError.unsupportedHDRJPEG }
                            throw XMPStoreError.multiPictureJPEG
                        }
                    }
                    if mpIndex.declaredPrimarySize != mpIndex.primaryEnd {
                        if hasHDRGainMap {
                            // The pinned Pixel capture has a stale primary length. Both descriptors still
                            // locate the entire second JPEG, and its private metadata stays in place.
                            guard hasOpaqueMetadata, !extendedSegments.isEmpty else { throw XMPStoreError.unsupportedHDRJPEG }
                        } else if !hasOpaqueMetadata, !mpIndex.hasUnindexedTrailerBytes {
                            throw XMPStoreError.multiPictureJPEG
                        }
                    }
                    // Unclassified MPF payload bytes may hold proprietary file offsets.
                    hasOpaqueMetadata = hasOpaqueMetadata || mpIndex.hasOpaquePayload
                }
                return Self(replacementRange: standardSegment ?? (insertion..<insertion), packetRange: standardPacket,
                            packetPadding: padding,
                            extendedRanges: extendedSegments, combinedPacket: !extendedSegments.isEmpty || isHDRPreview ? merged : nil,
                            photoshop: photoshop, ambiguousIPTC: ambiguousIPTC, mpIndex: mpIndex, hasOpaqueMetadata: hasOpaqueMetadata,
                            usesBaselineCoding: usesBaselineCoding,
                            qualifiedWrites: qualifiedWrites, hdr: hdr, isoPayload: isoPayload)
            }
            let applicationMarker = (0xe0...0xef).contains(marker)
            guard segmentMarker(marker) else { throw XMPStoreError.unsupportedJPEG }
            guard offset + 2 <= bytes.count else { throw ParseError.incomplete }
            let length = Int(bytes[offset]) << 8 | Int(bytes[offset + 1])
            guard length >= 2 else { throw XMPStoreError.malformedJPEG }
            let end = offset + length
            guard end <= bytes.count else { throw ParseError.incomplete }
            let payload = (offset + 2)..<end

            switch marker {
            case 0xe0...0xef where isIndexedPreview && !isHDRPreview:
                if marker == 0xeb { throw XMPStoreError.protectedJPEG }
                guard marker != 0xe2 || (!bytes[payload].starts(with: JPEGHDRMetadata.isoIdentifier) && !bytes[payload].starts(with: mpfIdentifier))
                else { throw XMPStoreError.multiPictureJPEG }
                if marker == 0xe1, bytes[payload].starts(with: identifier) {
                    let packet = Data(raw[(payload.lowerBound + identifier.count)..<payload.upperBound])
                    if JPEGHDRMetadata.hasAppleLegacySignal(in: packet) || JPEGHDRMetadata.hasSignal(in: packet) {
                        throw XMPStoreError.unsupportedHDRJPEG
                    }
                }
                // Preview metadata can also point across pictures.
                hasOpaqueMetadata = hasOpaqueMetadata || !isSelfContainedAppSegment(marker, payload: bytes[payload])
            case 0xe0, 0xee:
                hasOpaqueMetadata = hasOpaqueMetadata || !isSelfContainedAppSegment(marker, payload: bytes[payload])
            case 0xe1:
                if bytes[payload].starts(with: identifier) {
                    guard standardSegment == nil, scanCount == 0 else {
                        throw XMPStoreError.ambiguousJPEGXMP
                    }
                    standardSegment = markerStart..<end
                    standardPacket = (payload.lowerBound + identifier.count)..<end
                } else if bytes[payload].starts(with: JPEGExtendedXMP.identifier) {
                    extendedPayloadSize += payload.count
                    guard !isIndexedPreview, scanCount == 0, extendedSegments.count < JPEGExtendedXMP.maximumChunkCount,
                          extendedPayloadSize <= JPEGExtendedXMP.packetLimit + JPEGExtendedXMP.maximumChunkCount * 80
                    else { throw XMPStoreError.invalidExtendedJPEGXMP }
                    extendedSegments.append(markerStart..<end)
                    extendedPayloads.append(payload)
                } else {
                    hasOpaqueMetadata = true
                }
            case 0xe2:
                if bytes[payload].starts(with: mpfIdentifier) {
                    guard !isIndexedPreview, mpPayload == nil, scanCount == 0 else { throw XMPStoreError.multiPictureJPEG }
                    mpPayload = payload
                } else if bytes[payload].starts(with: JPEGHDRMetadata.isoIdentifier) {
                    guard isoPayload == nil, scanCount == 0 else {
                        // An invalid auxiliary JPEG cannot establish the diagnostic for a rejected index.
                        throw isIndexedPreview ? XMPStoreError.malformedJPEG : XMPStoreError.unsupportedHDRJPEG
                    }
                    isoPayload = Data(raw[(payload.lowerBound + JPEGHDRMetadata.isoIdentifier.count)..<end])
                } else if !isSelfContainedAppSegment(marker, payload: bytes[payload]) {
                    hasOpaqueMetadata = true
                }
            case 0xeb:
                // JPEG Universal Metadata Box and other APP11 schemes can bind to the entire asset.
                throw XMPStoreError.protectedJPEG
            case 0xed:
                if bytes[payload].starts(with: JPEGIPTC.photoshopIdentifier) {
                    if scanCount != 0 { ambiguousIPTC = true }
                    photoshop.append(PhotoshopSegment(whole: markerStart..<end, payload: payload))
                } else {
                    // A bare IIM stream can compete with the Photoshop representation.
                    ambiguousIPTC = ambiguousIPTC || bytes[payload].first == 0x1c
                    hasOpaqueMetadata = true
                }
            case 0xe3...0xea, 0xec, 0xef:
                hasOpaqueMetadata = true
            case 0xc0...0xc2:
                guard !seenFrame, payload.count >= 6,
                      validFrame(bytes, at: payload.lowerBound, length: length) else {
                    throw XMPStoreError.unsupportedJPEG
                }
                seenFrame = true
                usesBaselineCoding = marker == 0xc0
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

    // Some cameras store gain-map descriptors only in a second JPEG marked Undefined in MPF.
    // Inspect it solely to explain a refusal, after validating both image boundaries.
    private static func hasHDRSignalInRejectedMPF(
        _ raw: UnsafeRawBufferPointer, payload: Range<Int>, primaryEnd: Int
    ) throws -> Bool {
        do {
            let index = try JPEGMPFIndex(raw, payload: payload, primaryEnd: primaryEnd, hasHDRGainMap: true)
            guard index.declaredPrimarySize == primaryEnd, let preview = index.previews.first else { return false }
            let auxiliary = try parse(UnsafeRawBufferPointer(rebasing: raw[preview.range]), qualifiedWrites: [],
                                      isIndexedPreview: true, isHDRPreview: true)
            return auxiliary.isoPayload != nil || JPEGHDRMetadata.hasSignal(in: auxiliary.combinedPacket)
        } catch XMPStoreError.unsupportedHDRJPEG {
            return true
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return false
        }
    }
}
