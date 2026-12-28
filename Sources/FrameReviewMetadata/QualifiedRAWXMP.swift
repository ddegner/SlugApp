import Foundation

/// Write profiles for native RAW layouts that can keep all existing image and maker-note offsets.
package struct QualifiedRAWXMPLayout {
    package enum Format: String, Codable, Sendable {
        case cr2, orf, pef

        var name: String {
            switch self {
            case .cr2: "Canon 5D Mark IV CR2"
            case .orf: "OM System OM-1 ORF"
            case .pef: "Pentax K-3 Mark III PEF"
            }
        }

        var unsupported: XMPStoreError {
            .unsupportedRAWLayout("This \(name) layout isn’t supported for embedding. Keep its \(MetadataReadOrder.Source.sidecar.title).")
        }

        var fileTooLarge: XMPStoreError {
            .unsupportedRAWLayout("This \(name) exceeds the 128 MiB embedding limit. Keep its \(MetadataReadOrder.Source.sidecar.title).")
        }
    }

    static let fileLimit = TIFFXMPDirectory.fileLimit
    private static let pentaxPacketCapacity = 16_384

    private let format: Format
    private let directory: TIFFXMPDirectory
    private let writablePacketRange: Range<Int>?

    init(_ data: Data, as format: Format) throws {
        guard data.count <= Self.fileLimit else { throw format.fileTooLarge }
        guard data.startIndex == 0, data.count >= 16 else { throw format.unsupported }
        directory = try data.withUnsafeBytes { try Parser(bytes: $0, format: format).validate() }
        self.format = format
        if let range = directory.packetRange {
            // OM-1's TIFF tag includes a newline and NUL after the writable XMP wrapper.
            let terminator = format == .orf ? 2 : 0
            guard terminator == 0 || data[range].suffix(terminator).elementsEqual([0x0a, 0]) else {
                throw format.unsupported
            }
            let writable = range.lowerBound..<(range.upperBound - terminator)
            guard FixedSizeXMPPacket.writableEnding(in: data.subdata(in: writable)) != nil else {
                throw format.unsupported
            }
            writablePacketRange = writable
        } else {
            writablePacketRange = nil
        }
    }

    func packet(in data: Data) -> Data? {
        writablePacketRange.map { data.subdata(in: $0) }
    }

    func replacingPacket(_ packet: Data, in data: Data) throws -> Data {
        let capacityError = XMPStoreError.rawPacketDoesNotFit(
            "The edited XMP does not fit the writable \(format.name) packet. Keep its \(MetadataReadOrder.Source.sidecar.title)."
        )
        let output: Data
        if let range = writablePacketRange {
            output = try FixedSizeXMPPacket.replace(range, with: packet, in: data, capacityError: capacityError)
            guard output.count == data.count, output[..<range.lowerBound] == data[..<range.lowerBound],
                  output[range.upperBound...] == data[range.upperBound...] else { throw XMPStoreError.invalidPacket }
        } else {
            guard format == .pef else { throw format.unsupported }
            let slot = Data(count: Self.pentaxPacketCapacity)
            let padded = try FixedSizeXMPPacket.replace(0..<slot.count, with: packet, in: slot, capacityError: capacityError)
            output = try directory.appendingPacket(padded, to: data, unsupported: format.unsupported, tooLarge: format.fileTooLarge)
        }
        let verified = try Self(output, as: format)
        guard let range = verified.writablePacketRange,
              let ending = FixedSizeXMPPacket.writableEnding(in: packet),
              let stored = verified.packet(in: output),
              let storedEnding = FixedSizeXMPPacket.writableEnding(in: stored),
              stored.prefix(ending).elementsEqual(packet.prefix(ending)),
              stored.suffix(from: storedEnding) == packet.suffix(from: ending),
              range.count == stored.count else { throw XMPStoreError.invalidPacket }
        return output
    }

    private struct Field {
        let type: UInt16
        let count: Int
        let row: Int
        let value: Range<Int>

        var isExternal: Bool { value.count > 4 }
    }

    private struct Directory {
        let table: Range<Int>
        let entries: Range<Int>
        let fields: [UInt16: Field]
        let next: Int
    }

    private struct Parser {
        static let widths = [0, 1, 1, 2, 4, 8, 1, 1, 2, 4, 8, 4, 8, 4]
        static let pointers: Set<UInt16> = [330, 34665, 34853, 40965]
        static let mediaPairs: [(UInt16, UInt16)] = [(273, 279), (324, 325), (513, 514)]
        static let xmp = TIFFXMPDirectory.xmpTag

        let bytes: UnsafeRawBufferPointer
        let format: Format

        private var unsupported: XMPStoreError { format.unsupported }

        func validate() throws -> TIFFXMPDirectory {
            guard bytes[0] == 0x49, bytes[1] == 0x49,
                  uint16(2) == (format == .orf ? 0x4f52 : 42) else { throw unsupported }
            let headerSize = format == .cr2 ? 16 : 8
            let physical = headerSize..<bytes.count
            let first = uint32(4)
            var pending = [first]
            var directories: [Int: Directory] = [:]
            var protected: [Range<Int>] = []
            var packet: Field?

            while let offset = pending.popLast() {
                try Task.checkCancellation()
                guard directories.count < 128, directories[offset] == nil else { throw unsupported }
                let current = try readDirectory(offset, within: physical)
                guard !directories.values.contains(where: { $0.table.overlaps(current.table) }) else {
                    throw unsupported
                }
                directories[offset] = current
                if current.next != 0 { pending.append(current.next) }
                for (tag, field) in current.fields {
                    if tag == Self.xmp {
                        guard offset == first, field.type == 1, field.isExternal, field.value.lowerBound.isMultiple(of: 2)
                        else { throw unsupported }
                        packet = field
                        continue
                    }
                    if field.isExternal { protected.append(field.value) }
                    if Self.pointers.contains(tag) || field.type == 13 {
                        let pointers = try unsignedValues(field, limit: 128)
                        guard pointers.allSatisfy({ $0 != 0 }), pending.count + pointers.count <= 128
                        else { throw unsupported }
                        pending.append(contentsOf: pointers)
                    }
                }
                for (offsetTag, countTag) in Self.mediaPairs {
                    protected.append(contentsOf: try media(in: current, offsets: offsetTag, lengths: countTag, within: physical))
                }
                guard protected.count <= 4096 else { throw unsupported }
            }
            guard let root = directories[first], root.fields[50706] == nil,
                  let exifOffset = number(34665, in: root),
                  let exif = directories[exifOffset], let maker = exif.fields[37500],
                  maker.type == 7, maker.isExternal,
                  protected.allSatisfy({ range in !directories.values.contains { $0.table.overlaps(range) } })
            else { throw unsupported }

            if let packet {
                guard !protected.contains(where: { $0.overlaps(packet.value) }),
                      !directories.values.contains(where: { $0.table.overlaps(packet.value) }) else { throw unsupported }
            }

            switch format {
            case .cr2:
                try validateCanon(root, directories: directories, maker: maker.value, packet: packet?.value, within: physical)
            case .orf:
                try validateOM(root, maker: maker.value, packet: packet?.value, within: physical)
            case .pef:
                try validatePentax(root, directories: directories, maker: maker.value, packet: packet, within: physical,
                                  lastProtectedByte: protected.map(\.upperBound).max() ?? 0)
            }

            let insertion = root.fields.values
                .filter { field in uint16(field.row) >= Self.xmp }
                .map(\.row).min() ?? root.entries.upperBound
            return TIFFXMPDirectory(order: .little, entries: root.entries, packetEntry: packet?.row ?? insertion,
                                    packetRange: packet?.value)
        }

        private func validateCanon(
            _ root: Directory, directories: [Int: Directory], maker: Range<Int>,
            packet: Range<Int>?, within physical: Range<Int>
        ) throws {
            // CR2 offsets in the MakerNote and in the secondary RAW header are file-relative.
            guard root.table.lowerBound == 16, bytes[8..<12].elementsEqual([0x43, 0x52, 2, 0]),
                  ascii(271, in: root) == "Canon", ascii(272, in: root) == "Canon EOS 5D Mark IV",
                  number(256, in: root) == 6720, number(257, in: root) == 4480, number(259, in: root) == 6,
                  let thumbnail = directories[root.next], let reduced = directories[thumbnail.next],
                  let sensor = directories[reduced.next], sensor.next == 0, sensor.table.lowerBound == uint32(12),
                  number(256, in: sensor) == 6880, number(257, in: sensor) == 4544,
                  number(259, in: sensor) == 6, number(0xc5e0, in: sensor) == 1,
                  number(0xc6c5, in: sensor) == 1,
                  let packet, packet.count == 8192, packet.lowerBound >= maker.upperBound else { throw unsupported }

            let note = try readDirectory(maker.lowerBound, within: maker)
            let preview = try singleMedia(in: root, within: physical)
            let thumb = try singleMedia(in: thumbnail, offsets: 513, lengths: 514, within: physical)
            let reducedImage = try singleMedia(in: reduced, within: physical)
            let sensorImage = try singleMedia(in: sensor, within: physical)
            guard note.next == 0,
                  makerValue(note, tag: 0x0001, type: 3, count: 49, index: 3) == 4, // Quality
                  makerValue(note, tag: 0x0001, type: 3, count: 49, index: 46) == 0, // SRAWQuality
                  makerValue(note, tag: 0x4018, type: 4, count: 13, index: 11) == 0, // DualPixelRaw
                  makerValue(note, tag: 0x4021, type: 4, count: 5, index: 1) == 0, // MultiExposure
                  makerValue(note, tag: 0x4025, type: 4, count: 9, index: 1) == 0, // HDR
                  packet.upperBound == thumb.lowerBound,
                  thumb.upperBound <= preview.lowerBound, preview.upperBound <= reducedImage.lowerBound,
                  reducedImage.upperBound == sensorImage.lowerBound, sensorImage.upperBound == bytes.count,
                  isJPEG(thumb), isJPEG(preview), isJPEG(sensorImage) else { throw unsupported }
        }

        private func validateOM(_ root: Directory, maker: Range<Int>, packet: Range<Int>?, within physical: Range<Int>) throws {
            guard root.table.lowerBound == 8, root.next == 0,
                  ascii(271, in: root) == "OM Digital Solutions", ascii(272, in: root) == "OM-1",
                  ascii(305, in: root) == "Version 1.0",
                  number(256, in: root) == 5220, number(257, in: root) == 3912,
                  number(258, in: root) == 16, number(259, in: root) == 1, number(262, in: root) == 1,
                  let packet, packet.count == 2301, packet.upperBound <= maker.lowerBound,
                  maker.count >= 22,
                  bytes[maker.prefix(16)].elementsEqual("OM SYSTEM\0\0\0II\u{4}\0".utf8) else { throw unsupported }

            // OM SYSTEM MakerNote directory offsets are relative to its own header.
            let note = try readDirectory(maker.lowerBound + 16, base: maker.lowerBound, within: maker)
            guard note.next == 0, let relativeSettings = number(0x2020, in: note),
                  let thumbnail = note.fields[0x0100], thumbnail.type == 7, isJPEG(thumbnail.value) else { throw unsupported }
            let settings = try readDirectory(maker.lowerBound + relativeSettings, base: maker.lowerBound, within: maker)
            let preview = try singleMedia(in: settings, offsets: 0x0101, lengths: 0x0102, base: maker.lowerBound, within: maker)
            let sensor = try singleMedia(in: root, within: physical)
            guard settings.next == 0, number(0x0100, in: settings) == 1,
                  makerValue(settings, tag: 0x0804, type: 4, count: 2, index: 0) == 0, // StackedImage
                  makerValue(settings, tag: 0x0804, type: 4, count: 2, index: 1) == 0,
                  isJPEG(preview), thumbnail.value.upperBound <= preview.lowerBound,
                  maker.upperBound == sensor.lowerBound, sensor.upperBound == bytes.count else { throw unsupported }
        }

        private func validatePentax(
            _ root: Directory, directories: [Int: Directory], maker: Range<Int>,
            packet: Field?, within physical: Range<Int>, lastProtectedByte: Int
        ) throws {
            guard ascii(271, in: root) == "RICOH IMAGING COMPANY, LTD.", ascii(272, in: root) == "PENTAX K-3 Mark III",
                  let software = ascii(305, in: root),
                  ["PENTAX K-3 Mark III Ver. 1.01", "PENTAX K-3 Mark III Ver. 1.41"].contains(software),
                  number(256, in: root) == 6304, number(257, in: root) == 4224,
                  number(258, in: root) == 14, number(259, in: root) == 65535, number(262, in: root) == 32803,
                  let thumbnail = directories[root.next], let preview = directories[thumbnail.next], preview.next == 0,
                  number(256, in: thumbnail) == 160, number(257, in: thumbnail) == 120,
                  maker.count >= 16, bytes[maker.prefix(10)].elementsEqual("PENTAX \0II".utf8)
            else { throw unsupported }

            let note = try readDirectory(maker.lowerBound + 10, base: maker.lowerBound, within: maker)
            guard note.next == 0,
                  makerValue(note, tag: 0x0085, type: 1, count: 4, index: 0) == 0, // HDR
                  makerValue(note, tag: 0x0243, type: 7, count: 70, index: 0) == 0 else { throw unsupported } // PixelShiftResolution
            let sensor = try singleMedia(in: root, within: physical)
            let thumb = try singleMedia(in: thumbnail, offsets: 513, lengths: 514, within: physical)
            let fullPreview = try singleMedia(in: preview, offsets: 513, lengths: 514, within: physical)
            let notePreview = try singleMedia(in: note, offsets: 0x0004, lengths: 0x0003, base: maker.lowerBound, within: maker)
            guard isJPEG(thumb), isJPEG(fullPreview), isJPEG(notePreview),
                  maker.upperBound <= thumb.lowerBound, thumb.upperBound <= sensor.lowerBound,
                  sensor.upperBound <= fullPreview.lowerBound, fullPreview.upperBound == lastProtectedByte,
                  directories.values.allSatisfy({ $0.table == root.table || $0.table.upperBound <= lastProtectedByte })
            else { throw unsupported }

            guard let packet else {
                guard root.table.lowerBound == 8, lastProtectedByte == bytes.count else { throw unsupported }
                return
            }

            // Subsequent writes recognize only the exact appended shape this codec creates.
            let original = try readDirectory(8, within: 8..<lastProtectedByte)
            let aligned = lastProtectedByte + lastProtectedByte % 2
            guard packet.value.count == QualifiedRAWXMPLayout.pentaxPacketCapacity,
                  packet.value.lowerBound == aligned, packet.value.upperBound == root.table.lowerBound,
                  aligned == lastProtectedByte || bytes[lastProtectedByte] == 0,
                  root.table.upperBound == bytes.count, original.fields[Self.xmp] == nil,
                  root.entries.count == original.entries.count + 12, original.next == root.next,
                  !protectedDirectoryOverlap(original.table, in: directories),
                  bytes[root.entries.lowerBound..<packet.row].elementsEqual(
                      bytes[original.entries.lowerBound..<(original.entries.lowerBound + packet.row - root.entries.lowerBound)]
                  ),
                  bytes[(packet.row + 12)..<root.entries.upperBound].elementsEqual(
                      bytes[(original.entries.lowerBound + packet.row - root.entries.lowerBound)..<original.entries.upperBound]
                  ) else { throw unsupported }
        }

        private func protectedDirectoryOverlap(_ table: Range<Int>, in directories: [Int: Directory]) -> Bool {
            directories.values.contains { $0.table.overlaps(table) || $0.fields.values.contains { $0.isExternal && $0.value.overlaps(table) } }
        }

        private func readDirectory(_ offset: Int, base: Int = 0, within bounds: Range<Int>) throws -> Directory {
            guard offset.isMultiple(of: 2) else { throw unsupported }
            _ = try checked(offset, 2, within: bounds)
            let count = uint16(offset)
            guard (1...512).contains(count) else { throw unsupported }
            let table = try checked(offset, 6 + count * 12, within: bounds)
            let entries = (offset + 2)..<(table.upperBound - 4)
            var fields: [UInt16: Field] = [:]
            var previous: UInt16?
            for row in stride(from: entries.lowerBound, to: entries.upperBound, by: 12) {
                let tag = UInt16(uint16(row))
                let type = uint16(row + 2)
                let elements = uint32(row + 4)
                guard previous.map({ $0 < tag }) ?? true, tag != 52545,
                      (1..<Self.widths.count).contains(type), elements > 0 else { throw unsupported }
                previous = tag
                let length = Self.widths[type] * elements
                let valueField = row + 8
                let value = length <= 4
                    ? valueField..<(valueField + length)
                    : try checked(base + uint32(valueField), length, within: bounds)
                if length > 4, table.overlaps(value) { throw unsupported }
                fields[tag] = Field(type: UInt16(type), count: elements, row: row, value: value)
            }
            return Directory(table: table, entries: entries, fields: fields, next: uint32(entries.upperBound))
        }

        private func checked(_ start: Int, _ length: Int, within bounds: Range<Int>) throws -> Range<Int> {
            guard bounds.lowerBound <= start, start <= bounds.upperBound,
                  length > 0, length <= bounds.upperBound - start else { throw unsupported }
            return start..<(start + length)
        }

        private func ascii(_ tag: UInt16, in directory: Directory) -> String? {
            guard let field = directory.fields[tag], field.type == 2, field.count <= 64,
                  bytes[field.value.upperBound - 1] == 0 else { return nil }
            let text = bytes[field.value].dropLast()
            guard !text.contains(0) else { return nil }
            return String(bytes: text, encoding: .ascii)?.trimmingCharacters(in: .whitespaces)
        }

        private func makerValue(_ directory: Directory, tag: UInt16, type: UInt16, count: Int, index: Int) -> Int? {
            guard let field = directory.fields[tag], field.type == type, field.count == count,
                  index < count else { return nil }
            let width = Self.widths[Int(type)]
            let offset = field.value.lowerBound + width * index
            switch width {
            case 1: return Int(bytes[offset])
            case 2: return uint16(offset)
            case 4: return uint32(offset)
            default: return nil
            }
        }

        private func number(_ tag: UInt16, in directory: Directory) -> Int? {
            guard let field = directory.fields[tag], field.count == 1, [3, 4, 13].contains(field.type) else { return nil }
            return field.type == 3 ? uint16(field.value.lowerBound) : uint32(field.value.lowerBound)
        }

        private func unsignedValues(_ field: Field, limit: Int) throws -> [Int] {
            guard [3, 4, 13].contains(field.type), field.count <= limit else { throw unsupported }
            let width = Self.widths[Int(field.type)]
            return stride(from: field.value.lowerBound, to: field.value.upperBound, by: width).map {
                width == 2 ? uint16($0) : uint32($0)
            }
        }

        private func media(
            in directory: Directory, offsets: UInt16, lengths: UInt16, base: Int = 0, within bounds: Range<Int>
        ) throws -> [Range<Int>] {
            guard let offset = directory.fields[offsets] else {
                guard directory.fields[lengths] == nil else { throw unsupported }
                return []
            }
            guard let length = directory.fields[lengths], offset.count == length.count else { throw unsupported }
            return try zip(unsignedValues(offset, limit: 512), unsignedValues(length, limit: 512)).map { start, size in
                try checked(base + start, size, within: bounds)
            }
        }

        private func singleMedia(
            in directory: Directory, offsets: UInt16 = 273, lengths: UInt16 = 279, base: Int = 0, within bounds: Range<Int>
        ) throws -> Range<Int> {
            let ranges = try media(in: directory, offsets: offsets, lengths: lengths, base: base, within: bounds)
            guard ranges.count == 1 else { throw unsupported }
            return ranges[0]
        }

        private func isJPEG(_ range: Range<Int>) -> Bool {
            range.count >= 4 && bytes[range.prefix(2)].elementsEqual([0xff, 0xd8])
                && bytes[range.suffix(2)].elementsEqual([0xff, 0xd9])
        }

        private func uint16(_ at: Int) -> Int { Int(TIFFByteOrder.little.uint16(bytes, at: at)) }
        private func uint32(_ at: Int) -> Int { Int(TIFFByteOrder.little.uint32(bytes, at: at)) }
    }
}
