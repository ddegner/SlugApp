import Foundation

package struct SonyARWXMPLayout {
    package static let fileLimit = TIFFXMPDirectory.fileLimit
    private let directory: TIFFXMPDirectory

    package struct Edit {
        let referenceOffset: Int
        let reference: Data
        package let packet: Data
        let originalByteCount: Int

        package var outputByteCount: Int64 { Int64(originalByteCount + originalByteCount % 2 + packet.count) }

        package var appendedBytes: Data {
            guard originalByteCount % 2 != 0 else { return packet }
            var data = Data([0])
            data.append(packet)
            return data
        }

        package func apply(to buffer: UnsafeMutableRawBufferPointer, at offset: Int) {
            let start = max(offset, referenceOffset)
            let end = min(offset + buffer.count, referenceOffset + reference.count)
            guard start < end else { return }
            let target = UnsafeMutableRawBufferPointer(rebasing: buffer[(start - offset)..<(end - offset)])
            _ = reference.copyBytes(to: target, from: (start - referenceOffset)..<(end - referenceOffset))
        }

        package func verify(in file: any RandomAccessByteSource) throws {
            guard file.length == UInt64(outputByteCount),
                  try SonyARWXMPLayout(file).packet(in: file) == packet else {
                throw XMPStoreError.invalidPacket
            }
        }
    }

    package init(_ data: Data) throws {
        try self.init(byteCount: data.count) { range in
            data.withUnsafeBytes { Data($0[range]) }
        }
    }

    package init(_ file: any RandomAccessByteSource) throws {
        guard file.length <= UInt64(Self.fileLimit) else { throw XMPStoreError.arwTooLarge }
        // Most TIFF tables are near the start. Read distant ranges only as validation needs them.
        let header = try file.read(0..<min(file.length, 64 * 1024))
        try self.init(byteCount: Int(file.length)) { range in
            if range.upperBound <= header.count { return header.subdata(in: range) }
            return try file.read(UInt64(range.lowerBound)..<UInt64(range.upperBound))
        }
    }

    private init(byteCount: Int, readBytes: @escaping (Range<Int>) throws -> Data) throws {
        guard byteCount <= Self.fileLimit else { throw XMPStoreError.arwTooLarge }
        var reader = Reader(byteCount: byteCount, readBytes: readBytes)
        directory = try reader.read()
    }

    /// Some ARWs carry a camera JPEG that LibRaw cannot open. Follow only
    /// Sony's main IFD chain (preview, thumbnail, full preview), never sensor
    /// strips, MakerNotes or an unverified search for JPEG markers.
    package static func cameraJPEG(in data: Data) -> (range: Range<Int>, orientation: Int)? {
        func read(_ offset: Int, _ count: Int) -> Data? {
            guard offset >= 0, count <= data.count - offset else { return nil }
            return data.subdata(in: offset..<(offset + count))
        }
        guard let header = TIFFEditorial.directoryHeader(read), header.order == .little,
              let root = TIFFEditorial.directory(at: header.offset, order: .little, reading: read),
              case .present(_, 2, 5, let make) = TIFFEditorial.field(271, in: root.entries, order: .little),
              read(make, 5) == Data("SONY\0".utf8),
              case .present(_, 3, 1, let orientation) = TIFFEditorial.field(274, in: root.entries, order: .little),
              [1, 3, 6, 8].contains(orientation) else { return nil }

        var directory = root
        var best: Range<Int>?
        for index in 0..<3 {
            let entries = directory.entries
            if case .present(_, 4, 1, 1) = TIFFEditorial.field(254, in: entries, order: .little),
               case .present(_, 3, 1, let compression) = TIFFEditorial.field(259, in: entries, order: .little),
               compression == 6 || compression == 7,
               case .present(_, 4, 1, let start) = TIFFEditorial.field(513, in: entries, order: .little),
               case .present(_, 4, 1, let count) = TIFFEditorial.field(514, in: entries, order: .little),
               start >= 8, (5...16 << 20).contains(count), count <= data.count - start,
               read(start, 2) == Data([0xff, 0xd8]), read(start + count - 2, 2) == Data([0xff, 0xd9]),
               count > (best?.count ?? 0) {
                best = start..<(start + count)
            }
            guard index < 2 else { break }
            let next = entries.withUnsafeBytes { Int(header.order.uint32($0, at: $0.count - 4)) }
            guard let child = TIFFEditorial.directory(at: next, order: .little, reading: read) else { break }
            directory = child
        }
        return best.map { ($0, orientation) }
    }

    package func packet(in arw: Data) -> Data? {
        packet { arw.subdata(in: $0) }
    }

    package func packet(in file: any RandomAccessByteSource) throws -> Data? {
        try packet { try file.read(UInt64($0.lowerBound)..<UInt64($0.upperBound)) }
    }

    private func packet(read: (Range<Int>) throws -> Data) rethrows -> Data? {
        guard let range = directory.packetRange else { return nil }
        let payload = try read(range)
        guard !Self.isReservedPacket(payload) else { return nil }
        return TIFFXMPDirectory.packetData(in: payload, range: payload.indices)
    }

    /// An unused Sony XMP slot is zero-filled. Any nonzero content must parse.
    package static func isReservedPacket(_ payload: Data) -> Bool {
        payload.first == 0 && payload.allSatisfy { $0 == 0 }
    }

    package func edit(replacingPacket packet: Data, originalByteCount: Int) throws -> Edit {
        guard packet.count > 4, packet.count <= TIFFXMPDirectory.packetLimit else { throw XMPStoreError.tooLarge }
        guard let row = directory.packetEntry else { throw XMPStoreError.unsupportedARW }
        let packetOffset = originalByteCount + originalByteCount % 2
        guard packetOffset + packet.count <= Self.fileLimit else { throw XMPStoreError.arwTooLarge }

        // ImageIO's Sony thumbnail reader needs the original IFD0. Keep its row and type and update only the packet count and pointer.
        let reference = Data(directory.order.bytes(UInt32(packet.count)) + directory.order.bytes(UInt32(packetOffset)))
        return Edit(referenceOffset: row + 4, reference: reference, packet: packet, originalByteCount: originalByteCount)
    }

    package func replacingPacket(_ packet: Data, in arw: Data) throws -> Data {
        let edit = try edit(replacingPacket: packet, originalByteCount: arw.count)
        let fields = edit.referenceOffset..<(edit.referenceOffset + edit.reference.count)
        var output = Data()
        output.reserveCapacity(Int(edit.outputByteCount))
        output.append(arw)
        output.append(edit.appendedBytes)
        output.replaceSubrange(fields, with: edit.reference)

        try Task.checkCancellation()
        let readback = try Self(output)
        guard readback.packet(in: output) == packet,
              output.prefix(fields.lowerBound) == arw.prefix(fields.lowerBound),
              output[fields.upperBound..<arw.count] == arw[fields.upperBound..<arw.count] else {
            throw XMPStoreError.invalidPacket
        }
        return output
    }
}

private extension SonyARWXMPLayout {
    struct Field {
        let type: UInt16
        let count: Int
        let row: Int
        let range: Range<Int>
    }

    struct Directory {
        let entries: Range<Int>
        let next: Int
        let fields: [UInt16: Field]
    }

    struct CameraProfile {
        let model: String
        let firmware: String
        let stripSize: (width: Int, height: Int)
        let stripEncodings: Set<StripEncoding>
        var authorCopyright = false
        var gps = GPSLayout.none
        var extraEXIFTags: Set<UInt16> = []
        var fullPreviewSize: PreviewSize?
        var apsC: CropProfile?
        var lossless: LosslessProfile?
        var makerNoteFirstTag = 0x1003

        // Exact camera layouts checked against original camera RAW files.
        static let validated: [Self] = [
            Self(model: "ILCE-7M3", firmware: "1.00", stripSize: (6048, 4024),
                 stripEncodings: [.compressed12, .compressed14, .uncompressed14]),
            Self(model: "ILCE-7M4", firmware: "2.00", stripSize: (7040, 4688),
                 stripEncodings: [.compressed14, .uncompressed14],
                 extraEXIFTags: [37520, 37521, 37522, 42080], fullPreviewSize: PreviewSize(width: 7008, height: 4672)),
            Self(model: "ILCE-9", firmware: "1.00", stripSize: (6048, 4024),
                 stripEncodings: [.compressed14, .uncompressed14]),
            Self(model: "ILCE-9M2", firmware: "2.00", stripSize: (6048, 4024),
                 stripEncodings: [.compressed12, .compressed14, .uncompressed14], authorCopyright: true,
                 extraEXIFTags: [37520, 37521, 37522]),
            Self(model: "ILCE-1", firmware: "1.00", stripSize: (8672, 5784),
                 stripEncodings: [.compressed14, .uncompressed14], authorCopyright: true, gps: .void,
                 extraEXIFTags: [37520, 37521, 37522, 42033, 42080], fullPreviewSize: PreviewSize(width: 8640, height: 5760),
                 lossless: LosslessProfile(paddedSize: (8704, 6144), sensorSize: (8664, 5784))),
            Self(model: "ILCE-7RM5", firmware: "1.00", stripSize: (9600, 6376),
                 stripEncodings: [.compressed14],
                 extraEXIFTags: [37520, 37521, 37522, 42080], fullPreviewSize: PreviewSize(width: 9504, height: 6336),
                 apsC: CropProfile(stripSize: (6304, 4180), encodings: [.compressed14, .uncompressed14],
                                   fullPreviewSize: PreviewSize(width: 6240, height: 4160)),
                 lossless: LosslessProfile(paddedSize: (9728, 6656), sensorSize: (9568, 6376)),
                 makerNoteFirstTag: 0x2000),
            Self(model: "ILCE-7RM5", firmware: "3.00", stripSize: (9600, 6376),
                 stripEncodings: [.uncompressed14], gps: .optionalFix,
                 extraEXIFTags: [37520, 37521, 37522, 42080],
                 fullPreviewSize: PreviewSize(width: 9504, height: 6336, fourByThreeWidth: 8448),
                 apsC: CropProfile(stripSize: (6304, 4180), encodings: [.uncompressed14],
                                   fullPreviewSize: PreviewSize(width: 6240, height: 4160, fourByThreeWidth: 5552)),
                 makerNoteFirstTag: 0x2000),
        ]

        var rootExtraTags: Set<UInt16> {
            var tags = authorCopyright ? DirectoryKind.authorTags : []
            if gps != .none { tags.insert(34853) }
            return tags
        }
    }

    enum GPSLayout {
        case none, void, optionalFix

        static let fixFields: [(tag: UInt16, type: UInt16, count: Int)] = [
            (1, 2, 2), (2, 5, 3), (3, 2, 2), (4, 5, 3), (7, 5, 3), (10, 2, 2), (29, 2, 11),
        ]
        static let fixTags = Set(fixFields.map(\.tag))
    }

    struct PreviewSize {
        let width: Int
        let height: Int
        var fourByThreeWidth: Int?

        func matches(width: Int, height: Int) -> Bool {
            height == self.height && (width == self.width || width == fourByThreeWidth)
        }
    }

    struct CropProfile {
        let stripSize: (width: Int, height: Int)
        let encodings: Set<StripEncoding>
        let fullPreviewSize: PreviewSize
    }

    struct LosslessProfile {
        let paddedSize: (width: Int, height: Int)
        let sensorSize: (width: UInt32, height: UInt32)
    }

    enum StripEncoding {
        case compressed12, compressed14, uncompressed14

        init(storage: (compression: Int, bits: Int, sonyType: Int)) throws {
            switch storage {
            case (32767, 12, 2): self = .compressed12
            case (32767, 14, 2): self = .compressed14
            case (1, 14, 0): self = .uncompressed14
            default: throw XMPStoreError.unsupportedARW
            }
        }

        var bytesPerPixel: Int { self == .uncompressed14 ? 2 : 1 }
    }

    enum DirectoryKind {
        case root, raw, thumbnail, fullPreview, exif, gps, interop, sr2, idc

        static let authorTags: Set<UInt16> = [315, 33432]
        static let losslessTags: Set<UInt16> = [322, 323, 324, 325, 28728]
        private static let thumbnailTags: Set<UInt16> = [254, 259, 270, 271, 272, 274, 282, 283, 296, 305, 306, 513, 514, 531]
        private static let fullPreviewTags: Set<UInt16> = [254, 256, 257, 258, 259, 262, 270, 274, 277, 284, 513, 514, 529, 530, 531, 532]
        private static let rootTags = thumbnailTags.union([318, 319, 330, 529, 700, 34665, 50341, 50740])
        private static let rawTags: Set<UInt16> = [
            254, 256, 257, 258, 259, 262, 273, 277, 278, 279, 282, 283, 284, 296, 33421, 33422,
            28672, 28673, 28688, 28689, 28704, 28721, 28722, 28724, 28725, 28726, 28727, 29456,
            29459, 29462, 29895, 29896, 50717, 50719, 50720,
        ]
        private static let exifTags: Set<UInt16> = [
            33434, 33437, 34850, 34855, 34864, 34866, 36864, 36867, 36868, 36880, 36881, 36882, 37121,
            37122, 37379, 37380, 37381, 37383, 37384, 37385, 37386, 37500, 37510, 40960, 40961, 40962,
            40963, 40965, 41728, 41729, 41985, 41986, 41987, 41988, 41989, 41990, 41992, 41993, 41994,
            42034, 42036, 42240,
        ]
        private static let sr2Tags: Set<UInt16> = [0x7200, 0x7201, 0x7202, 0x7220, 0x7221, 0x7240, 0x7241, 0x7250, 0x7251]

        func allows(_ tag: UInt16) -> Bool {
            switch self {
            case .root: Self.rootTags.contains(tag)
            case .raw: Self.rawTags.contains(tag)
            case .thumbnail: Self.thumbnailTags.contains(tag)
            case .fullPreview: Self.fullPreviewTags.contains(tag)
            case .exif: Self.exifTags.contains(tag)
            case .gps: tag == 0 || tag == 9 || tag == 18 || tag == 30
            case .interop: (1...2).contains(tag)
            case .sr2: Self.sr2Tags.contains(tag)
            case .idc: false
            }
        }
    }

    struct Reader {
        let byteCount: Int
        let readBytes: (Range<Int>) throws -> Data
        private let order: TIFFByteOrder = .little
        private let typeWidths = [0, 1, 1, 2, 4, 8, 1, 1, 2, 4, 8, 4, 8]
        private var occupied: [Range<Int>] = []

        init(byteCount: Int, readBytes: @escaping (Range<Int>) throws -> Data) {
            self.byteCount = byteCount
            self.readBytes = readBytes
        }

        mutating func read() throws -> TIFFXMPDirectory {
            guard byteCount >= 8, try readBytes(0..<4).elementsEqual([0x49, 0x49, 42, 0]) else {
                throw XMPStoreError.unsupportedARW
            }
            guard try number(at: 4) == 8 else { throw XMPStoreError.unsupportedARW }
            let root = try readDirectory(at: 8, kind: .root, extraTags: DirectoryKind.authorTags.union([34853]), hasNext: true)
            guard let packet = root.fields[TIFFXMPDirectory.xmpTag], packet.type == 1 || packet.type == 7,
                  (5...TIFFXMPDirectory.packetLimit).contains(packet.count), packet.range.lowerBound.isMultiple(of: 2),
                  try matches(root.fields[271], type: 2, bytes: "SONY\0".utf8),
                  let profile = try CameraProfile.validated.first(where: { profile in
                      try matches(root.fields[272], type: 2, bytes: (profile.model + "\0").utf8) &&
                          matches(root.fields[305], type: 2, bytes: (profile.model + " v" + profile.firmware + "\0").utf8)
                  }),
                  let privateData = root.fields[50740], privateData.type == 1, privateData.count == 4 else {
                throw XMPStoreError.unsupportedARW
            }
            let rootExtraTags = profile.rootExtraTags
            guard root.fields.keys.allSatisfy({ DirectoryKind.root.allows($0) || rootExtraTags.contains($0) }) else {
                throw XMPStoreError.unsupportedARW
            }

            try verifyJPEG(in: root)
            let raw = try readDirectory(at: long(root.fields[330]), kind: .raw,
                                        extraTags: profile.lossless == nil ? [] : DirectoryKind.losslessTags)
            let fullPreviewSize = try verifyRaw(in: raw, profile: profile)
            let thumbnail = try readDirectory(at: root.next, kind: .thumbnail,
                                              extraTags: profile.authorCopyright ? DirectoryKind.authorTags : [],
                                              hasNext: fullPreviewSize != nil)
            try verifyJPEG(in: thumbnail)
            if let size = fullPreviewSize {
                let fullPreview = try readDirectory(at: thumbnail.next, kind: .fullPreview)
                try verifyFullPreview(in: fullPreview, size: size)
            }
            let exif = try readDirectory(at: long(root.fields[34665]), kind: .exif, extraTags: profile.extraEXIFTags)
            try verifyMakerNote(in: exif, firstTag: profile.makerNoteFirstTag)
            if let interop = exif.fields[40965] {
                _ = try readDirectory(at: long(interop), kind: .interop)
            }
            if profile.gps == .void || root.fields[34853] != nil {
                let extraTags = profile.gps == .optionalFix ? GPSLayout.fixTags : []
                let gps = try readDirectory(at: long(root.fields[34853]), kind: .gps, extraTags: extraTags)
                try verifyGPS(in: gps, layout: profile.gps)
            }
            try verifySR2(at: number(at: privateData.range.lowerBound))

            occupied.sort { $0.lowerBound < $1.lowerBound }
            guard zip(occupied, occupied.dropFirst()).allSatisfy({ pair in pair.0.upperBound <= pair.1.lowerBound }) else {
                throw XMPStoreError.unsupportedARW
            }
            return TIFFXMPDirectory(order: order, entries: root.entries, packetEntry: packet.row, packetRange: packet.range)
        }

        private mutating func readDirectory(
            at offset: Int, kind: DirectoryKind, extraTags: Set<UInt16> = [], hasNext: Bool = false
        ) throws -> Directory {
            try Task.checkCancellation()
            guard offset % 2 == 0 else { throw XMPStoreError.unsupportedARW }
            _ = try boundedRange(offset, length: 2)
            let count = try short(at: offset)
            guard kind == .idc ? count == 0 : (1...128).contains(count) else { throw XMPStoreError.unsupportedARW }
            let table = try boundedRange(offset, length: 6 + count * 12)
            occupied.append(table)
            let entries = (offset + 2)..<(table.upperBound - 4)
            let tableBytes = try readBytes(table)
            return try tableBytes.withUnsafeBytes { bytes in
                let next = Int(order.uint32(bytes, at: entries.upperBound - offset))
                guard hasNext == (next != 0) else { throw XMPStoreError.unsupportedARW }
                var fields: [UInt16: Field] = [:]
                var previousTag: UInt16?
                for row in stride(from: entries.lowerBound, to: entries.upperBound, by: 12) {
                    let local = row - offset
                    let tag = order.uint16(bytes, at: local)
                    let type = order.uint16(bytes, at: local + 2)
                    let elements = Int(order.uint32(bytes, at: local + 4))
                    // Sony's camera SubIFD uses a non-numeric order for some strip and CFA tags.
                    guard kind.allows(tag) || extraTags.contains(tag), fields[tag] == nil,
                          kind == .raw || previousTag.map({ $0 < tag }) ?? true,
                          type > 0, Int(type) < typeWidths.count, elements > 0 else {
                        throw XMPStoreError.unsupportedARW
                    }
                    previousTag = tag
                    let length = elements * typeWidths[Int(type)]
                    let start = length <= 4 ? row + 8 : Int(order.uint32(bytes, at: local + 8))
                    let range = try boundedRange(start, length: length)
                    if length > 4 { occupied.append(range) }
                    fields[tag] = Field(type: type, count: elements, row: row, range: range)
                }
                return Directory(entries: entries, next: next, fields: fields)
            }
        }

        private mutating func verifyJPEG(in directory: Directory, compression: Int = 6) throws {
            let tags = directory.fields
            guard try long(tags[254]) == 1, try short(tags[259]) == compression else { throw XMPStoreError.unsupportedARW }
            let image = try boundedRange(long(tags[513]), length: long(tags[514]))
            guard image.count > 4, try readBytes(image.prefix(2)).elementsEqual([0xff, 0xd8]),
                  try readBytes(image.suffix(2)).elementsEqual([0xff, 0xd9]) else {
                throw XMPStoreError.unsupportedARW
            }
            occupied.append(image)
        }

        private mutating func verifyFullPreview(in directory: Directory, size: PreviewSize) throws {
            let tags = directory.fields
            guard try size.matches(width: short(tags[256]), height: short(tags[257])),
                  try matches(tags[258], type: 3, bytes: [8, 0, 8, 0, 8, 0]),
                  try short(tags[262]) == 6, try short(tags[277]) == 3, try short(tags[284]) == 1 else {
                throw XMPStoreError.unsupportedARW
            }
            try verifyJPEG(in: directory, compression: 7)
        }

        private func verifyGPS(in directory: Directory, layout: GPSLayout) throws {
            let tags = directory.fields
            guard try matches(tags[0], type: 1, bytes: [2, 3, 0, 0]),
                  try matches(tags[18], type: 2, bytes: "WGS-84\0".utf8),
                  let status = tags[9], status.type == 2, status.count == 2, tags[30]?.type == 3, tags[30]?.count == 1 else {
                throw XMPStoreError.unsupportedARW
            }
            if tags.count == 4, try matches(status, type: 2, bytes: "V\0".utf8), try short(tags[30]) == 0 { return }
            // Validate the recorded fix's fields and storage ranges without interpreting coordinates.
            guard layout == .optionalFix, tags.count == 4 + GPSLayout.fixFields.count,
                  GPSLayout.fixFields.allSatisfy({ tags[$0.tag]?.type == $0.type && tags[$0.tag]?.count == $0.count }) else {
                throw XMPStoreError.unsupportedARW
            }
        }

        private mutating func verifyRaw(
            in directory: Directory, profile: CameraProfile
        ) throws -> PreviewSize? {
            let tags = directory.fields
            let width = try short(tags[256]), height = try short(tags[257])
            guard try long(tags[254]) == 0,
                  try short(tags[262]) == 32803, try short(tags[277]) == 1, try short(tags[278]) == height,
                  try short(tags[284]) == 1, try short(tags[28673]) == 1, try long(tags[28704]) == 0,
                  try matches(tags[33421], type: 3, bytes: [0x02, 0, 0x02, 0]),
                  try matches(tags[33422], type: 1, bytes: [0, 1, 1, 2]) else {
                throw XMPStoreError.unsupportedARW
            }
            let storage = try (short(tags[259]), short(tags[258]), short(tags[28672]))
            if storage == (7, 14, 4), let lossless = profile.lossless {
                guard width == lossless.paddedSize.width, height == lossless.paddedSize.height else {
                    throw XMPStoreError.unsupportedARW
                }
                try verifyLossless(tags, profile: lossless)
                return profile.fullPreviewSize
            }
            let encoding = try StripEncoding(storage: storage)
            let fullPreviewSize: PreviewSize?
            if (width, height) == profile.stripSize, profile.stripEncodings.contains(encoding) {
                fullPreviewSize = profile.fullPreviewSize
            } else if let crop = profile.apsC, (width, height) == crop.stripSize, crop.encodings.contains(encoding) {
                fullPreviewSize = crop.fullPreviewSize
            } else {
                throw XMPStoreError.unsupportedARW
            }
            let expectedSize = width * height * encoding.bytesPerPixel
            guard DirectoryKind.losslessTags.isDisjoint(with: tags.keys), try long(tags[279]) == expectedSize else {
                throw XMPStoreError.unsupportedARW
            }
            occupied.append(try boundedRange(long(tags[273]), length: expectedSize))
            return fullPreviewSize
        }

        private mutating func verifyLossless(_ tags: [UInt16: Field], profile: LosslessProfile) throws {
            let tileSize = 512
            let tileCount = (profile.paddedSize.width / tileSize) * (profile.paddedSize.height / tileSize)
            let sensorSize = order.bytes(profile.sensorSize.width) + order.bytes(profile.sensorSize.height)
            guard try short(tags[322]) == tileSize, try short(tags[323]) == tileSize,
                  let offsets = tags[324], offsets.type == 4, offsets.count == tileCount,
                  let lengths = tags[325], lengths.type == 4, lengths.count == tileCount,
                  try matches(tags[28728], type: 4, bytes: sensorSize) else {
                throw XMPStoreError.unsupportedARW
            }
            let image = try boundedRange(long(tags[273]), length: long(tags[279]))
            // Every camera tile starts with a 14-bit lossless JPEG frame for four 256×256 components.
            let frame: [UInt8] = [
                0xff, 0xd8, 0xff, 0xc3, 0, 20, 14, 1, 0, 1, 0, 4,
                1, 0x11, 0, 2, 0x11, 0, 3, 0x11, 0, 4, 0x11, 0,
            ]
            var tiles: [Range<Int>] = []
            tiles.reserveCapacity(tileCount)
            for index in 0..<tileCount {
                let offset = try number(at: offsets.range.lowerBound + 4 * index)
                let length = try number(at: lengths.range.lowerBound + 4 * index)
                let tile = try boundedRange(offset, length: length)
                guard tile.count >= frame.count + 2, tile.lowerBound >= image.lowerBound,
                      tile.upperBound <= image.upperBound, try readBytes(tile.prefix(frame.count)).elementsEqual(frame),
                      try hasLosslessTileEnd(tile, headerLength: frame.count) else {
                    throw XMPStoreError.unsupportedARW
                }
                tiles.append(tile)
            }
            // TIFF orders tiles by image position. Physical ranges must partition the whole strip.
            tiles.sort { $0.lowerBound < $1.lowerBound }
            guard tiles.first?.lowerBound == image.lowerBound, tiles.last?.upperBound == image.upperBound,
                  zip(tiles, tiles.dropFirst()).allSatisfy({ $0.upperBound == $1.lowerBound }) else {
                throw XMPStoreError.unsupportedARW
            }
            occupied.append(image)
        }

        private func hasLosslessTileEnd(_ tile: Range<Int>, headerLength: Int) throws -> Bool {
            let tailStart = max(tile.lowerBound + headerLength, tile.upperBound - 17)
            let tail = try readBytes(tailStart..<tile.upperBound)
            // Sony pads the EOI with up to fifteen 0xff bytes.
            guard let end = tail.lastIndex(where: { $0 != 0xff }), end > tail.startIndex else { return false }
            return tail[end - 1] == 0xff && tail[end] == 0xd9
        }

        private func verifyMakerNote(in directory: Directory, firstTag: Int) throws {
            guard let note = directory.fields[37500], note.type == 7, note.count >= 18 else {
                throw XMPStoreError.unsupportedARW
            }
            let count = try short(at: note.range.lowerBound)
            guard (1...128).contains(count), 2 + count * 12 <= note.count,
                  try short(at: note.range.lowerBound + 2) == firstTag else { throw XMPStoreError.unsupportedARW }
            let start = note.range.lowerBound + 2
            let end = start + count * 12
            var tags = Set<UInt16>()
            for row in stride(from: start, to: end, by: 12) {
                let tag = UInt16(try short(at: row))
                let type = try short(at: row + 2)
                let count = try number(at: row + 4)
                guard tag != TIFFXMPDirectory.xmpTag, tag != 52545, tags.insert(tag).inserted,
                      [1, 2, 3, 4, 5, 7, 8, 9, 10].contains(type), count > 0 else {
                    throw XMPStoreError.unsupportedARW
                }
                let length = count * typeWidths[type]
                if length > 4 {
                    let offset = try number(at: row + 8)
                    // The documented camera fixtures place the first value immediately after the table.
                    guard offset >= end, offset <= note.range.upperBound,
                          length <= note.range.upperBound - offset else { throw XMPStoreError.unsupportedARW }
                }
            }
        }

        private mutating func verifySR2(at offset: Int) throws {
            let directory = try readDirectory(at: offset, kind: .sr2)
            let tags = directory.fields
            let encrypted = try boundedRange(long(tags[0x7200]), length: long(tags[0x7201]))
            guard !encrypted.isEmpty, encrypted.lowerBound == directory.entries.upperBound + 4,
                  try matches(tags[0x7221], type: 7, bytes: [0x11, 0x22, 0x33, 0x44]) else {
                throw XMPStoreError.unsupportedARW
            }
            occupied.append(encrypted)
            _ = try readDirectory(at: long(tags[0x7240]), kind: .idc)
        }

        private func boundedRange(_ offset: Int, length: Int) throws -> Range<Int> {
            guard offset >= 8, offset <= byteCount, length <= byteCount - offset else {
                throw XMPStoreError.unsupportedARW
            }
            return offset..<(offset + length)
        }

        private func matches(_ field: Field?, type: UInt16, bytes expected: some Collection<UInt8>) throws -> Bool {
            guard let field, field.type == type, field.range.count == expected.count else { return false }
            return try readBytes(field.range).elementsEqual(expected)
        }

        private func short(_ field: Field?) throws -> Int {
            guard let field, field.type == 3, field.count == 1 else { throw XMPStoreError.unsupportedARW }
            return try short(at: field.range.lowerBound)
        }

        private func long(_ field: Field?) throws -> Int {
            guard let field, field.type == 4, field.count == 1 else { throw XMPStoreError.unsupportedARW }
            return try number(at: field.range.lowerBound)
        }

        private func short(at offset: Int) throws -> Int {
            try readBytes(offset..<(offset + 2)).withUnsafeBytes { Int(order.uint16($0, at: 0)) }
        }

        private func number(at offset: Int) throws -> Int {
            try readBytes(offset..<(offset + 4)).withUnsafeBytes { Int(order.uint32($0, at: 0)) }
        }
    }
}
