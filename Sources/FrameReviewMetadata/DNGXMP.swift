import Foundation

package struct DNGXMPLayout {
    static let fileLimit = TIFFXMPDirectory.fileLimit
    private let directory: TIFFXMPDirectory

    init(_ data: Data) throws {
        guard data.count <= Self.fileLimit else { throw XMPStoreError.dngTooLarge }
        directory = try ClassicTIFFDirectory.read(data, as: .dng)
    }

    func packet(in dng: Data) -> Data? {
        directory.packet(in: dng)
    }

    func replacingPacket(_ packet: Data, in dng: Data) throws -> Data {
        let output = try directory.appendingPacket(packet, to: dng, unsupported: .unsupportedDNG, tooLarge: .dngTooLarge)
        let readback = try Self(output)
        guard readback.packet(in: output) == packet else {
            throw XMPStoreError.invalidPacket
        }
        return output
    }
}

enum ClassicTIFFDirectory {
    enum Format {
        case tiff, dng, nikon

        var unsupported: XMPStoreError {
            switch self {
            case .tiff: .unsupportedTIFF
            case .dng: .unsupportedDNG
            case .nikon: .unsupportedNEF
            }
        }
    }

    private static let maxExternalRanges = 65_536
    private static let versionTag: UInt16 = 50706
    private static let backwardVersionTag: UInt16 = 50707
    private static let contentCredentialsTag = TIFFXMPDirectory.contentCredentialsTag
    private static let nikonNEFInfoTag: UInt16 = 0xc7d5
    private static let directoryPointers = TIFFXMPDirectory.directoryPointers
    private static let typeWidths = [0, 1, 1, 2, 4, 8, 1, 1, 2, 4, 8, 4, 8, 4]

    static func read(_ data: Data, as format: Format) throws -> TIFFXMPDirectory {
        guard data.count >= 8 else { throw format.unsupported }
        return try data.withUnsafeBytes { try parse($0, as: format) }
    }

    private struct Field {
        let type: UInt16
        let count: Int
        let data: Range<Int>
    }

    private static func parse(_ bytes: UnsafeRawBufferPointer, as format: Format) throws -> TIFFXMPDirectory {
        let unsupported = format.unsupported
        let order: TIFFByteOrder
        switch (bytes[0], bytes[1]) {
        case (0x49, 0x49): order = .little
        case (0x4d, 0x4d): order = .big
        default: throw unsupported
        }
        guard order.uint16(bytes, at: 2) == 42 else { throw unsupported }
        let first = Int(order.uint32(bytes, at: 4))
        var pending = [first]
        var tables: [Range<Int>] = []
        var externalData: [Range<Int>] = []
        var firstEntries = 0..<0
        var xmpEntry: Int?
        var packetRange: Range<Int>?
        var hasRawData = false
        var hasRasterData = false
        var nikonExifDirectory: Int?
        var hasNikonMakerNote = false

        func checked(_ start: Int, _ length: Int) throws -> Range<Int> {
            guard start >= 8, length >= 0, start <= bytes.count, length <= bytes.count - start else {
                throw unsupported
            }
            return start..<(start + length)
        }

        func unsignedValues(_ field: Field, body: (Int) throws -> Void) throws {
            guard [3, 4, 13].contains(field.type), field.count <= 262_144 else {
                throw unsupported
            }
            let width = typeWidths[Int(field.type)]
            for position in stride(from: field.data.lowerBound, to: field.data.upperBound, by: width) {
                let value = width == 2 ? Int(order.uint16(bytes, at: position)) : Int(order.uint32(bytes, at: position))
                try body(value)
            }
        }

        func versionIsSupported(_ field: Field) -> Bool {
            guard field.type == 1, field.count == 4 else { return false }
            let version = bytes[field.data]
            return version.first == 1 && ![1, 7, 1, 0].lexicographicallyPrecedes(version)
        }

        while let offset = pending.popLast() {
            try Task.checkCancellation()
            guard tables.count < 128, offset % 2 == 0 else { throw unsupported }
            _ = try checked(offset, 2)
            let count = Int(order.uint16(bytes, at: offset))
            guard count > 0, count <= 4096 else { throw unsupported }
            let table = try checked(offset, 2 + count * 12 + 4)
            guard !tables.contains(where: { $0.overlaps(table) }) else { throw unsupported }
            tables.append(table)
            let entries = (offset + 2)..<(table.upperBound - 4)
            let isFirst = offset == first
            if isFirst { firstEntries = entries }
            var previousTag: UInt16?
            var fields: [UInt16: Field] = [:]
            for row in stride(from: entries.lowerBound, to: entries.upperBound, by: 12) {
                let tag = order.uint16(bytes, at: row)
                let type = order.uint16(bytes, at: row + 2)
                let elements = Int(order.uint32(bytes, at: row + 4))
                if format == .tiff, tag == contentCredentialsTag { throw XMPStoreError.protectedTIFF }
                guard previousTag.map({ $0 < tag }) ?? true, tag != contentCredentialsTag,
                      type > 0, Int(type) < typeWidths.count, elements > 0 else {
                    throw unsupported
                }
                previousTag = tag
                let length = elements * typeWidths[Int(type)]
                let value = row + 8
                let range: Range<Int>
                if length > 4 {
                    guard externalData.count < maxExternalRanges else { throw unsupported }
                    range = try checked(Int(order.uint32(bytes, at: value)), length)
                    if format != .nikon || tag != TIFFXMPDirectory.xmpTag { externalData.append(range) }
                } else {
                    range = value..<(value + length)
                }
                let field = Field(type: type, count: elements, data: range)
                fields[tag] = field
                if isFirst, xmpEntry == nil, tag >= TIFFXMPDirectory.xmpTag { xmpEntry = row }
                if tag == TIFFXMPDirectory.xmpTag {
                    guard isFirst, (type == 1 || type == 7), elements <= TIFFXMPDirectory.packetLimit else {
                        throw unsupported
                    }
                    packetRange = range
                }
                if directoryPointers.contains(tag) || type == 13 {
                    guard (type == 4 || type == 13), elements <= 128 else { throw unsupported }
                    try unsignedValues(field) { pointer in
                        guard pending.count < 128, pointer != 0 else { throw unsupported }
                        pending.append(pointer)
                    }
                }
            }

            if isFirst, format == .dng {
                guard let version = fields[versionTag], versionIsSupported(version),
                      fields[backwardVersionTag].map(versionIsSupported) ?? true else {
                    throw unsupported
                }
            }
            if isFirst, format == .nikon {
                guard first == 8, fields[versionTag] == nil,
                      let make = fields[271], make.type == 2,
                      bytes[make.data].elementsEqual("NIKON CORPORATION\0".utf8),
                      let model = fields[272], model.type == 2, model.count <= 32,
                      let expectedCapacity = nikonPacketCapacities[String(decoding: bytes[model.data], as: UTF8.self)],
                      let packetRange, packetRange.lowerBound % 2 == 0, packetRange.count == expectedCapacity,
                      fields[TIFFXMPDirectory.xmpTag]?.type == 1,
                      let exif = fields[34665], exif.type == 4, exif.count == 1 else { throw unsupported }
                let exifOffset = Int(order.uint32(bytes, at: exif.data.lowerBound))
                guard exifOffset >= packetRange.upperBound else { throw unsupported }
                nikonExifDirectory = exifOffset
            }
            if format == .nikon, let info = fields[nikonNEFInfoTag] {
                // NikonNEFInfo is a second private directory whose offsets use its own TIFF header.
                guard let packetRange, info.type == 7, info.count >= 18,
                      info.data.lowerBound >= packetRange.upperBound,
                      bytes[info.data.prefix(6)].elementsEqual("Nikon\0".utf8) else { throw unsupported }
            }
            if format == .nikon, offset == nikonExifDirectory {
                // Nikon type 3 MakerNote offsets are relative to the TIFF header after this prefix.
                // The camera's entire MakerNote begins after the reserved writable packet.
                let nikonType3: [UInt8] = [0x4e, 0x69, 0x6b, 0x6f, 0x6e, 0, 2, 0x11, 0, 0]
                guard let packetRange, let note = fields[37500], note.type == 7, note.count >= 18,
                      note.data.lowerBound >= packetRange.upperBound,
                      bytes[note.data.prefix(nikonType3.count)].elementsEqual(nikonType3) else { throw unsupported }
                hasNikonMakerNote = true
            }
            let photometric = fields[262].flatMap { field in
                field.type == 3 && field.count == 1 ? order.uint16(bytes, at: field.data.lowerBound) : nil
            }
            if format == .tiff {
                guard fields[versionTag] == nil, photometric != 32803, photometric != 34892 else { throw unsupported }
                if isFirst {
                    guard fields[256] != nil, fields[257] != nil, photometric != nil else { throw unsupported }
                }
            }
            let imageFields: [(UInt16, UInt16)] = [(273, 279), (324, 325), (513, 514)]
            for (offsetTag, countTag) in imageFields {
                guard let offsets = fields[offsetTag] else {
                    guard fields[countTag] == nil else { throw unsupported }
                    continue
                }
                guard let sizes = fields[countTag], offsets.count == sizes.count,
                      offsets.count <= maxExternalRanges - externalData.count else {
                    throw unsupported
                }
                var starts: [Int] = []
                try unsignedValues(offsets) { starts.append($0) }
                var index = 0
                try unsignedValues(sizes) { size in
                    let start = starts[index]
                    index += 1
                    // Some Nikon SubIFDs reserve an unavailable preview as a zeroed strip.
                    if format == .nikon, offsetTag == 273, offsets.count == 1, start == 0, size == 0 { return }
                    guard size > 0 else { throw unsupported }
                    externalData.append(try checked(start, size))
                    if photometric == 32803 || photometric == 34892 { hasRawData = true }
                    if isFirst, offsetTag == 273 || offsetTag == 324 { hasRasterData = true }
                }
            }
            let next = Int(order.uint32(bytes, at: entries.upperBound))
            if next != 0 {
                guard pending.count < 128 else { throw unsupported }
                pending.append(next)
            }
        }
        guard format == .tiff ? hasRasterData : hasRawData,
              !externalData.contains(where: { data in tables.contains { $0.overlaps(data) } }) else {
            throw unsupported
        }
        if format == .nikon {
            guard let packetRange, hasNikonMakerNote,
                  !tables.contains(where: { $0.overlaps(packetRange) }),
                  !externalData.contains(where: { $0.overlaps(packetRange) }) else { throw unsupported }
        }
        return TIFFXMPDirectory(order: order, entries: firstEntries, packetEntry: xmpEntry, packetRange: packetRange)
    }

    private static let nikonPacketCapacities = [
        "NIKON D750\0": 12_288,
        "NIKON D850\0": 12_288,
        "NIKON Z 6\0": 12_288,
        "NIKON Z 6_2\0": 32_768,
        "NIKON Z 7\0": 12_288,
        "NIKON Z 7_2\0": 32_768,
        "NIKON Z 8\0": 32_768,
        "NIKON Z 9\0": 32_768,
        "NIKON Z f\0": 34_816,
    ]
}
