import Foundation

/// Only the physical image fields used by Photo Info and sorting cross the wire.
public struct CameraHeader: Sendable, Codable, Equatable {
    public private(set) var width, height, orientation: Int?
    public private(set) var iso: Int?
    public private(set) var exposureTime, aperture, focalLength, exposureBias: Double?
    public private(set) var make, model, lens, serial: String?
    package private(set) var clock: PhysicalCameraClock?

    public init() {}

    package static func read(_ source: any RandomAccessByteSource, suffix: String) throws -> Self {
        var facts = Self()
        if MediaFileKind.isJPEGExtension(suffix) {
            try facts.readJPEG(source, useFrameSize: true)
        } else if suffix == "raf" {
            let header = try source.read(0..<0x64)
            guard header.starts(with: "FUJIFILMCCD-RAW ".utf8) else { return facts }
            let start = UInt64(MetadataBoxes.uint32(header, at: 0x54))
            let length = UInt64(MetadataBoxes.uint32(header, at: 0x58))
            guard start >= 0x64, start + length <= source.length else { return facts }
            try? facts.readJPEG(EmbeddedJPEG(source: source, start: start, length: length), useFrameSize: false)
            let directory = UInt64(MetadataBoxes.uint32(header, at: 0x5c))
            let size = UInt64(MetadataBoxes.uint32(header, at: 0x60))
            if directory >= start + length, size >= 4, directory + size <= source.length,
               let frame = try Self.rafDimensions(source, in: directory..<directory + size) {
                (facts.width, facts.height) = frame
            }
        } else if ["heic", "heif", "hif", "avif", "cr3"].contains(suffix) {
            let reader = BMFFCaptureReader(file: source)
            let boxes = try reader.boxes(in: 0..<reader.length)
            if suffix == "cr3" {
                guard try BMFFCaptureReader.isCanonRAW(reader, boxes: boxes) else { return facts }
                if let data = try BMFFCaptureReader.canonTIFF("CMT1", in: reader, boxes: boxes) {
                    facts.readTIFF(MetadataBuffer(bytes: data), suffix: suffix)
                }
                if let data = try BMFFCaptureReader.canonTIFF("CMT2", in: reader, boxes: boxes) {
                    facts.readTIFF(MetadataBuffer(bytes: data), suffix: suffix, standalone: true)
                }
            } else if let data = try HEIFCaptureMetadata.exifTIFF(in: reader, boxes: boxes) {
                facts.readTIFF(MetadataBuffer(bytes: data), suffix: suffix)
            }
        } else {
            facts.readTIFF(source, suffix: suffix)
        }
        return facts
    }

    private struct EmbeddedJPEG: RandomAccessByteSource {
        let source: any RandomAccessByteSource
        let start, length: UInt64

        func read(_ bounds: Range<UInt64>) throws -> Data {
            guard bounds.upperBound <= length else { throw XMPStoreError.invalidPacket }
            return try source.read((start + bounds.lowerBound)..<(start + bounds.upperBound))
        }
    }

    private mutating func readJPEG(_ source: any RandomAccessByteSource, useFrameSize: Bool) throws {
        guard let header = try JPEGXMPLayout.readHeader(source, purpose: .exif, version: .bounded) else { return }
        if let packet = header.packet { readTIFF(MetadataBuffer(bytes: packet), suffix: "jpg") }
        // In RAF both the JPEG frame and its EXIF dimensions can refer to the smaller preview.
        width = useFrameSize ? header.width : nil
        height = useFrameSize ? header.height : nil
    }

    private static func rafDimensions(
        _ source: any RandomAccessByteSource, in bounds: Range<UInt64>
    ) throws -> (Int, Int)? {
        let count = MetadataBoxes.uint32(try source.read(bounds.prefix(4)), at: 0)
        guard (1...512).contains(count) else { return nil }
        var offset = bounds.lowerBound + 4
        var frame: (Int, Int)?
        for _ in 0..<count {
            guard offset + 4 <= bounds.upperBound else { return nil }
            let record = try source.read(offset..<offset + 4)
            let tag = Int(record[0]) << 8 | Int(record[1])
            let length = UInt64(record[2]) << 8 | UInt64(record[3])
            offset += 4
            guard offset + length <= bounds.upperBound else { return nil }
            if tag == 0x111 {
                guard length == 4, frame == nil else { return nil }
                let size = try source.read(offset..<offset + 4)
                let width = Int(size[2]) << 8 | Int(size[3])
                let height = Int(size[0]) << 8 | Int(size[1])
                guard width > 0, height > 0 else { return nil }
                frame = (width, height)
            }
            offset += length
        }
        return frame
    }

    private mutating func readTIFF(_ source: any RandomAccessByteSource, suffix: String, standalone: Bool = false) {
        func read(_ start: Int, _ count: Int) -> Data? {
            guard !Task.isCancelled, start >= 0, count >= 0, UInt64(start + count) <= source.length else { return nil }
            return try? source.read(UInt64(start)..<UInt64(start + count))
        }
        let header: TIFFEditorial.Header?
        let panasonic = PhysicalCameraClock.rw2Header
        if suffix == "rw2", read(0, panasonic.count)?.elementsEqual(panasonic) == true {
            header = (.little, panasonic.count)
        } else {
            header = TIFFEditorial.directoryHeader(read, allowsOlympusMagic: suffix == "orf")
        }
        guard let (order, offset) = header,
              let first = TIFFEditorial.directory(at: offset, order: order, reading: read) else { return }
        let root = standalone ? nil : first
        let exif = PhysicalCameraClock.exifDirectory(first, order: order, standalone: standalone, read: read)

        func external(_ offset: Int, _ count: Int) -> Data? {
            let range = offset..<(offset + count)
            guard offset >= 8, root?.range.overlaps(range) != true, exif?.range.overlaps(range) != true else { return nil }
            return read(offset, count)
        }
        func text(_ tag: UInt16, in directory: TIFFEditorial.Directory) -> String? {
            guard case .present(let row, 2, let count, let offset) = TIFFEditorial.field(tag, in: directory.entries, order: order),
                  (1...1024).contains(count) else { return nil }
            let raw = count <= 4 ? directory.entries.subdata(in: row + 8..<row + 8 + count) : external(offset, count)
            guard let raw, let value = String(bytes: raw.prefix { $0 != 0 }, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
            return value
        }
        func integer(_ tag: UInt16, in directory: TIFFEditorial.Directory) -> Int? {
            guard case .present(let row, let type, 1, let value) = TIFFEditorial.field(tag, in: directory.entries, order: order)
            else { return nil }
            if type == 3 { return directory.entries.withUnsafeBytes { Int(order.uint16($0, at: row + 8)) } }
            return type == 4 ? value : nil
        }
        func dimensions(_ w: UInt16, _ h: UInt16, in directory: TIFFEditorial.Directory) -> (Int, Int)? {
            guard let x = integer(w, in: directory), let y = integer(h, in: directory), x > 0, y > 0 else { return nil }
            return (x, y)
        }
        if let root {
            make = text(271, in: root)
            model = text(272, in: root)
            orientation = integer(274, in: root)
            if integer(254, in: root).map({ $0 & 1 == 0 }) != false,
               let size = dimensions(256, 257, in: root) {
                (width, height) = size
            }
            if suffix == "nef", let exif, let size = Self.nikonFrame(in: exif, order: order, read: external) {
                (width, height) = size
            } else if suffix == "dng" {
                // IFD0 can be a 160-pixel thumbnail. A RAW SubIFD can also contain
                // masked sensor margins, so prefer its explicit default crop.
                let images = [root] + Self.subimages(in: root, order: order, read: read)
                let raw = images.filter {
                    integer(254, in: $0).map({ $0 & 1 == 0 }) != false &&
                        [32803, 34892].contains(integer(262, in: $0) ?? 0)
                }
                if raw.count == 1, let image = raw.first, let sensor = dimensions(256, 257, in: image) {
                    if let frame = Self.defaultCrop(in: image, order: order, read: external),
                       frame.0 <= sensor.0, frame.1 <= sensor.1 {
                        (width, height) = frame
                    } else {
                        (width, height) = sensor
                    }
                }
            }
        }
        guard let exif else { return }
        func rational(_ tag: UInt16) -> Double? {
            guard case .present(_, let type, 1, let offset) = TIFFEditorial.field(tag, in: exif.entries, order: order),
                  type == 5 || type == 10, let bytes = external(offset, 8) else { return nil }
            return bytes.withUnsafeBytes { raw -> Double? in
                func number(_ index: Int) -> Double {
                    let bits = order.uint32(raw, at: index)
                    return type == 10 ? Double(Int32(bitPattern: bits)) : Double(bits)
                }
                let denominator = number(4)
                return denominator == 0 ? nil : number(0) / denominator
            }
        }
        if (width == nil || (!MediaFileKind.isTIFFExtension(suffix) && suffix != "dng" && suffix != "nef")),
           let size = dimensions(40962, 40963, in: exif) {
            (width, height) = size
        }
        iso = [34855, 34867, 34865, 34866].lazy.compactMap { integer($0, in: exif) }.first
        exposureTime = rational(33434)
        aperture = rational(33437)
        focalLength = rational(37386)
        exposureBias = rational(37380)
        lens = text(42036, in: exif)
        serial = text(42033, in: exif)
        clock = PhysicalCameraClock.read(root: root, exif: exif, order: order, read: read)
    }

    private static func subimages(
        in root: TIFFEditorial.Directory, order: TIFFByteOrder, read: TIFFEditorial.ReadRange
    ) -> [TIFFEditorial.Directory] {
        guard case .present(_, let type, let count, let offset) = TIFFEditorial.field(330, in: root.entries, order: order),
              type == 4 || type == 13, (1...16).contains(count) else { return [] }
        let offsets: [Int]
        if count == 1 {
            offsets = [offset]
        } else {
            guard offset >= 8, !root.range.overlaps(offset..<offset + count * 4),
                  let data = read(offset, count * 4) else { return [] }
            offsets = data.withUnsafeBytes { raw in (0..<count).map { Int(order.uint32(raw, at: 4 * $0)) } }
        }
        return offsets.compactMap { offset in
            guard let directory = TIFFEditorial.directory(at: offset, order: order, reading: read),
                  !root.range.overlaps(directory.range) else { return nil }
            return directory
        }
    }

    private static func defaultCrop(
        in image: TIFFEditorial.Directory, order: TIFFByteOrder, read: TIFFEditorial.ReadRange
    ) -> (Int, Int)? {
        guard case .present(let row, let type, 2, let offset) = TIFFEditorial.field(50720, in: image.entries, order: order)
        else { return nil }
        let width, height: Int
        if type == 3 {
            (width, height) = image.entries.withUnsafeBytes {
                (Int(order.uint16($0, at: row + 8)), Int(order.uint16($0, at: row + 10)))
            }
        } else {
            guard type == 4 || type == 5, let data = read(offset, type == 4 ? 8 : 16) else { return nil }
            func value(_ index: Int) -> Int {
                data.withUnsafeBytes { raw in
                    if type == 4 { return Int(order.uint32(raw, at: 4 * index)) }
                    let divisor = order.uint32(raw, at: 8 * index + 4)
                    guard divisor > 0 else { return 0 }
                    return Int((Double(order.uint32(raw, at: 8 * index)) / Double(divisor)).rounded())
                }
            }
            (width, height) = (value(0), value(1))
        }
        return width > 0 && height > 0 ? (width, height) : nil
    }

    /// Nikon type 3 maker notes have a TIFF origin and byte order of their own.
    private static func nikonFrame(
        in exif: TIFFEditorial.Directory, order: TIFFByteOrder, read: TIFFEditorial.ReadRange
    ) -> (Int, Int)? {
        guard case .present(_, 7, let length, let start) = TIFFEditorial.field(37500, in: exif.entries, order: order),
              length >= 18, let signature = read(start, 10),
              signature.starts(with: [78, 105, 107, 111, 110, 0, 2]) else { return nil }
        func note(_ offset: Int, _ count: Int) -> Data? {
            guard offset >= 0, offset + count <= length - 10 else { return nil }
            return read(start + 10 + offset, count)
        }
        guard let (endian, offset) = TIFFEditorial.directoryHeader(note),
              let directory = TIFFEditorial.directory(at: offset, order: endian, reading: note),
              case .present(_, 3, 4, let crop) = TIFFEditorial.field(0x0045, in: directory.entries, order: endian),
              crop >= 8, !directory.range.overlaps(crop..<crop + 8),
              let data = note(crop, 8) else { return nil }
        let (width, height) = data.withUnsafeBytes { (Int(endian.uint16($0, at: 4)), Int(endian.uint16($0, at: 6))) }
        return width > 0 && height > 0 ? (width, height) : nil
    }
}
