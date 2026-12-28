import Foundation

/// The original EXIF clock. Date Created in editorial metadata is independent.
package struct PhysicalCameraClock: Sendable, Equatable, Codable {
    package let original: String
    package let subseconds: String?
    package let offset: String?

    package static let rw2Header: [UInt8] = [
        0x49, 0x49, 0x55, 0x00, 0x18, 0x00, 0x00, 0x00,
        0x88, 0xe7, 0x74, 0xd8, 0xf8, 0x25, 0x1d, 0x4d, 0x94, 0x7a, 0x6e, 0x77, 0x82, 0x2b, 0x5d, 0x6a,
    ]

    package static func exifDirectory(
        _ first: TIFFEditorial.Directory, order: TIFFByteOrder, standalone: Bool, read: TIFFEditorial.ReadRange
    ) -> TIFFEditorial.Directory? {
        // Canon's CMT2 box starts a TIFF whose first directory is already ExifIFD.
        if standalone { return first }
        guard case .present(_, let type, 1, let offset) = TIFFEditorial.field(34665, in: first.entries, order: order),
              type == 4 || type == 13,
              let linked = TIFFEditorial.directory(at: offset, order: order, reading: read),
              !first.range.overlaps(linked.range) else { return nil }
        return linked
    }

    package static func read(
        root: TIFFEditorial.Directory?, exif: TIFFEditorial.Directory, order: TIFFByteOrder, read: TIFFEditorial.ReadRange
    ) -> Self? {
        func ascii(_ field: TIFFEditorial.Field, in entries: Data, counts: ClosedRange<Int>, subsecond: Bool = false) -> String? {
            guard case let .present(row, 2, count, offset) = field, counts.contains(count) else { return nil }
            let data: Data
            if count <= 4 {
                data = entries.subdata(in: (row + 8)..<(row + 8 + count))
            } else {
                let range = offset..<(offset + count)
                guard offset >= 8, root?.range.overlaps(range) != true, !exif.range.overlaps(range),
                      let value = read(offset, count) else { return nil }
                data = value
            }
            guard data.last == 0 else { return nil }
            guard subsecond else { return String(bytes: data.dropLast(), encoding: .ascii) }
            // EXIF permits trailing ASCII spaces before the terminator. Some cameras reserve more NULs after it.
            let text = data.prefix { $0 != 0 }
            guard data.dropFirst(text.count).allSatisfy({ $0 == 0 }),
                  let end = text.lastIndex(where: { $0 != 0x20 }) else { return nil }
            return String(bytes: text[...end], encoding: .ascii)
        }

        let exifOriginal = TIFFEditorial.field(36867, in: exif.entries, order: order)
        let subseconds = TIFFEditorial.field(37521, in: exif.entries, order: order)
        let offset = TIFFEditorial.field(36881, in: exif.entries, order: order)
        guard let original = ascii(exifOriginal, in: exif.entries, counts: 20...20),
              subseconds != .duplicate, offset != .duplicate else { return nil }
        if let root {
            // Nikon can repeat DateTimeOriginal in IFD0. Its value must agree with the linked Exif IFD.
            let rootOriginal = TIFFEditorial.field(36867, in: root.entries, order: order)
            guard rootOriginal == .absent || ascii(rootOriginal, in: root.entries, counts: 20...20) == original else {
                return nil
            }
        }
        return Self(original: original, subseconds: ascii(subseconds, in: exif.entries, counts: 2...128, subsecond: true),
                    offset: ascii(offset, in: exif.entries, counts: 7...7))
    }
}
