import Foundation

/// Shared, bounded TIFF directory and packet reader for the Mac and the folder worker.
package enum TIFFEditorial {
    package typealias Directory = (entries: Data, range: Range<Int>)
    package typealias Header = (order: TIFFByteOrder, offset: Int)
    package typealias ReadRange = (Int, Int) -> Data?

    package static func acceptsDirectoryMagic(_ magic: UInt16, allowsOlympusMagic: Bool) -> Bool {
        magic == 42 || (allowsOlympusMagic && (magic == 0x4f52 || magic == 0x5352))
    }

    package enum EditorialTag: UInt16 {
        case xmp = 700
        case iptc = 33723
        case photoshop = 34377

        func width(of type: UInt16) -> Int? {
            switch (self, type) {
            case (_, 1), (_, 7), (.iptc, 2): 1
            case (.iptc, 4): 4
            default: nil
            }
        }
    }

    package static func editorialField(
        _ tag: EditorialTag, root: Directory, order: TIFFByteOrder, read: ReadRange
    ) -> (type: UInt16, data: Data)? {
        guard case .present(let row, let type, let count, let offset) = field(tag.rawValue, in: root.entries, order: order),
              let width = tag.width(of: type), (1...(TIFFXMPDirectory.packetLimit / width)).contains(count)
        else { return nil }
        let length = count * width
        if length <= 4 { return (type, root.entries.subdata(in: (row + 8)..<(row + 8 + length))) }
        guard offset >= 8, !root.range.overlaps(offset..<(offset + length)), let data = read(offset, length)
        else { return nil }
        return (type, data)
    }

    package static func directoryHeader(_ read: ReadRange, allowsOlympusMagic: Bool = false) -> Header? {
        guard let header = read(0, 8) else { return nil }
        let order: TIFFByteOrder
        switch (header[0], header[1]) {
        case (0x49, 0x49): order = .little
        case (0x4d, 0x4d): order = .big
        default: return nil
        }
        let rootOffset = header.withUnsafeBytes { bytes -> Int? in
            guard acceptsDirectoryMagic(order.uint16(bytes, at: 2), allowsOlympusMagic: allowsOlympusMagic)
            else { return nil }
            return Int(order.uint32(bytes, at: 4))
        }
        return rootOffset.map { (order, $0) }
    }

    package static func directory(at offset: Int, order: TIFFByteOrder, reading: (Int, Int) -> Data?) -> Directory? {
        guard offset >= 8, offset.isMultiple(of: 2), let countBytes = reading(offset, 2) else { return nil }
        let count = countBytes.withUnsafeBytes { Int(order.uint16($0, at: 0)) }
        guard (1...512).contains(count), let bytes = reading(offset + 2, 12 * count + 4) else { return nil }
        return (bytes, offset..<(offset + 2 + bytes.count))
    }

    package enum Field: Equatable {
        case absent
        case present(row: Int, type: UInt16, count: Int, offset: Int)
        case duplicate
    }

    package static func field(_ tag: UInt16, in entries: Data, order: TIFFByteOrder) -> Field {
        entries.withUnsafeBytes { bytes in
            var match = Field.absent
            // The last four bytes of the table are its next-IFD pointer.
            for row in stride(from: 0, to: bytes.count - 4, by: 12) where order.uint16(bytes, at: row) == tag {
                guard match == .absent else { return .duplicate }
                match = .present(row: row, type: order.uint16(bytes, at: row + 2),
                                 count: Int(order.uint32(bytes, at: row + 4)), offset: Int(order.uint32(bytes, at: row + 8)))
            }
            return match
        }
    }

    static func integer(_ tag: UInt16, in directory: Directory, order: TIFFByteOrder) -> Int? {
        guard case .present(let row, let type, 1, let value) = field(tag, in: directory.entries, order: order)
        else { return nil }
        if type == 3 { return directory.entries.withUnsafeBytes { Int(order.uint16($0, at: row + 8)) } }
        return type == 4 ? value : nil
    }

    package static func hasContentCredentials(header: Header, root: Directory, read: ReadRange) -> Bool {
        let order = header.order
        var pending = [header.offset]
        var visited = Set<Int>()
        while let offset = pending.popLast(), visited.count < 128 {
            guard visited.insert(offset).inserted,
                  let table = offset == header.offset ? root : directory(at: offset, order: order, reading: read)
            else { continue }
            let found = table.entries.withUnsafeBytes { bytes in
                let end = bytes.count - 4
                let next = Int(order.uint32(bytes, at: end))
                if next != 0 { pending.append(next) }
                for row in stride(from: 0, to: end, by: 12) {
                    let tag = order.uint16(bytes, at: row)
                    if tag == TIFFXMPDirectory.contentCredentialsTag { return true }
                    let type = order.uint16(bytes, at: row + 2)
                    guard type == 13 || (type == 4 && TIFFXMPDirectory.directoryPointers.contains(tag)) else { continue }
                    let count = Int(order.uint32(bytes, at: row + 4))
                    guard count > 0, count <= 128 - pending.count else { continue }
                    let value = Int(order.uint32(bytes, at: row + 8))
                    if count == 1 {
                        pending.append(value)
                    } else if let pointers = read(value, count * 4) {
                        pointers.withUnsafeBytes { offsets in
                            for i in 0..<count { pending.append(Int(order.uint32(offsets, at: i * 4))) }
                        }
                    }
                }
                return false
            }
            if found { return true }
        }
        guard let data = editorialField(.xmp, root: root, order: order, read: read)?.data else { return false }
        return (try? XMPPacket(XMPPacket.removingUTF8Padding(data)).referencesC2PAManifest()) == true
    }

    package static func read(_ source: some RandomAccessByteSource, credentials: Bool,
                             allowsOlympusMagic: Bool = false) throws -> (packet: Data?, protected: Bool) {
        func bytes(_ offset: Int, _ size: Int) -> Data? {
            try? source.read(UInt64(offset)..<UInt64(offset + size))
        }
        guard let header = directoryHeader(bytes, allowsOlympusMagic: allowsOlympusMagic),
              let root = directory(at: header.offset, order: header.order, reading: bytes) else {
            throw XMPStoreError.invalidPacket
        }
        let data = editorialField(.xmp, root: root, order: header.order, read: bytes)?.data
        if data == nil, field(EditorialTag.xmp.rawValue, in: root.entries, order: header.order) != .absent {
            throw XMPStoreError.invalidPacket
        }
        return (data.map(XMPPacket.removingUTF8Padding),
                credentials && hasContentCredentials(header: header, root: root, read: bytes))
    }
}
