import Foundation

/// Replaces a camera-reserved XMP packet without relocating any CR3 data.
struct CanonRAWXMPLayout {
    private static let reservedCapacity = 65_536
    private static let canonPreviewID = Data([0xea, 0xf4, 0x2b, 0x5e, 0x1c, 0x98, 0x4b, 0x88,
                                              0xb9, 0xfb, 0xb7, 0xdc, 0x40, 0x6e, 0x4d, 0x16])

    let packetRange: Range<Int>

    init(_ data: Data) throws {
        guard data.count <= TIFFXMPDirectory.fileLimit else { throw XMPStoreError.cr3TooLarge }
        do {
            packetRange = try Self.findPacket(in: data)
        } catch is BMFFCaptureReader.ParseError {
            throw XMPStoreError.unsupportedCR3
        }
    }

    func packet(in data: Data) -> Data {
        data.subdata(in: packetRange)
    }

    func replacingPacket(_ packet: Data, in data: Data) throws -> Data {
        try FixedSizeXMPPacket.replace(packetRange, with: packet, in: data, capacityError: .cr3TooLarge)
    }

    private static func findPacket(in data: Data) throws -> Range<Int> {
        typealias Box = BMFFCaptureReader.Box
        let code = BMFFCaptureReader.code
        func indices(_ range: Range<UInt64>) -> Range<Int> {
            (data.startIndex + Int(range.lowerBound))..<(data.startIndex + Int(range.upperBound))
        }
        func boxes(in range: Range<UInt64>) throws -> [Box] {
            try BMFFCaptureReader.readBoxes(in: range) { data[indices($0)] }
        }
        func one(_ type: String, among boxes: [Box]) -> Box? {
            let matches = boxes.filter { $0.type == code(type) }
            return matches.count == 1 ? matches[0] : nil
        }

        let top = try boxes(in: 0..<UInt64(data.count))
        let types = top.map(\.type)
        guard types == ["ftyp", "moov", "uuid", "uuid", "mdat"].map(code)
                || types == ["ftyp", "moov", "uuid", "uuid", "free", "mdat"].map(code),
              top.allSatisfy({ BMFFCaptureReader.uint32(data, at: Int($0.range.lowerBound)) != 0 }),
              data[indices(top[0].payload)] == Data("crx \0\0\0\u{01}crx isom".utf8),
              top[2].userType == BMFFCaptureMetadata.adobeXMPID, top[2].payload.count == reservedCapacity,
              top[3].userType == canonPreviewID, !top[3].payload.isEmpty,
              let media = top.last, !media.payload.isEmpty else { throw BMFFCaptureReader.ParseError.invalid }

        let movie = try boxes(in: top[1].payload)
        let camera = movie.filter { $0.userType == BMFFCaptureMetadata.canonMetadataID }
        guard camera.count == 1 else { throw BMFFCaptureReader.ParseError.invalid }
        let cameraBoxes = try boxes(in: camera[0].payload)
        guard let compressor = one("CNCV", among: cameraBoxes),
              let table = one("CTBO", among: cameraBoxes),
              let ifd = one("CMT1", among: cameraBoxes), let makerNotes = one("CMT3", among: cameraBoxes),
              let tags = CameraDirectory(data[indices(ifd.payload)]),
              tags.ascii(271) == "Canon",
              let model = tags.ascii(272), let layout = CameraLayout(rawValue: model),
              data[indices(compressor.payload)] == Data(layout.compressor.utf8),
              let makerTags = CameraDirectory(data[indices(makerNotes.payload)]),
              makerTags.hasSupportedRAWQuality,
              matchesOffsets(data[indices(table.payload)], layout: layout, targets: [top[2], top[3], media])
        else { throw BMFFCaptureReader.ParseError.invalid }
        let result = indices(top[2].payload)
        guard FixedSizeXMPPacket.writableEnding(in: data[result]) != nil else { throw BMFFCaptureReader.ParseError.invalid }
        return result
    }

    private enum CameraLayout: String {
        case eosR = "Canon EOS R"
        case eosR6MarkIII = "Canon EOS R6 Mark III"

        var compressor: String {
            switch self {
            case .eosR: "CanonCR3_001/00.09.00/00.00.00"
            case .eosR6MarkIII: "CanonCR3_001/00.10.00/00.00.00"
            }
        }

        var entryCount: Int { self == .eosR ? 4 : 5 }
    }

    private static func matchesOffsets(
        _ data: Data, layout: CameraLayout, targets: [BMFFCaptureReader.Box]
    ) -> Bool {
        guard data.count == 4 + 20 * layout.entryCount else { return false }
        return data.withUnsafeBytes { bytes in
            guard TIFFByteOrder.big.uint32(bytes, at: 0) == layout.entryCount else { return false }
            for index in 0..<layout.entryCount {
                let row = 4 + 20 * index
                let id = TIFFByteOrder.big.uint32(bytes, at: row)
                let offset = UInt64(bigEndian: bytes.loadUnaligned(fromByteOffset: row + 4, as: UInt64.self))
                let size = UInt64(bigEndian: bytes.loadUnaligned(fromByteOffset: row + 12, as: UInt64.self))
                guard id == index + 1 else { return false }
                if index < targets.count {
                    let range = targets[index].range
                    guard offset == range.lowerBound, size == UInt64(range.count) else { return false }
                } else if offset != 0 || size != 0 {
                    // A nonempty fifth row refers to Canon burst data outside the verified layouts.
                    return false
                }
            }
            return true
        }
    }

    // The camera's CMT1 and CMT3 payloads contain classic TIFF directories.
    private struct CameraDirectory {
        let data: Data
        let order: TIFFByteOrder
        let limit: Int

        init?(_ data: Data) {
            guard data.count >= 14, data.count <= 512 * 1024 else { return nil }
            let prefix = data.prefix(2)
            if prefix.elementsEqual([0x49, 0x49]) {
                order = .little
            } else if prefix.elementsEqual([0x4d, 0x4d]) {
                order = .big
            } else {
                return nil
            }
            let byteOrder = order
            guard let directoryLimit: Int = data.withUnsafeBytes({ bytes in
                guard byteOrder.uint16(bytes, at: 2) == 42, byteOrder.uint32(bytes, at: 4) == 8 else { return nil }
                let count = Int(byteOrder.uint16(bytes, at: 8))
                let end = 10 + 12 * count
                guard (1...512).contains(count), end + 4 <= bytes.count else { return nil }
                return end
            }) else { return nil }
            self.data = data
            limit = directoryLimit
        }

        func ascii(_ tag: UInt16) -> String? {
            guard let value = field(tag, type: 2, width: 1, counts: 2...128),
                  value.last == 0, !value.dropLast().contains(0) else { return nil }
            return String(bytes: value.dropLast(), encoding: .ascii)
        }

        var hasSupportedRAWQuality: Bool {
            guard let settings = field(1, type: 3, width: 2, counts: 4...512) else { return false }
            // CameraSettings index 3 is Quality. The verified codes are RAW (4) and C-RAW (7).
            let quality = settings.withUnsafeBytes { order.uint16($0, at: 6) }
            return quality == 4 || quality == 7
        }

        private func field(_ tag: UInt16, type: UInt16, width: Int, counts: ClosedRange<Int>) -> Data? {
            data.withUnsafeBytes { bytes in
                let matches = stride(from: 10, to: limit, by: 12).filter { order.uint16(bytes, at: $0) == tag }
                guard matches.count == 1, let entry = matches.first, order.uint16(bytes, at: entry + 2) == type
                else { return nil }
                let count = Int(order.uint32(bytes, at: entry + 4))
                guard counts.contains(count) else { return nil }
                let size = count * width
                let offset = size <= 4 ? entry + 8 : Int(order.uint32(bytes, at: entry + 8))
                guard (size <= 4 || offset >= limit + 4), offset <= data.count - size else { return nil }
                let first = data.startIndex + offset
                return data[first..<(first + size)]
            }
        }
    }
}
