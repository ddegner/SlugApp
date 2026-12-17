import Foundation
import FrameReviewMetadata

extension PhotoLibrary {
    /// The recorded capture clock in ISO form. The camera's offset and fractional
    /// second are retained when recorded.
    public static func originalCaptureText(for image: URL) -> String? {
        captureDateCreatedText(for: image)
    }
}

enum RAFCameraJPEG {
    // The RAF header specifies where its camera JPEG is stored. Read only
    // marker headers and the requested APP1 payload.
    private static let signature = Array("FUJIFILMCCD-RAW ".utf8)

    static func readClock(_ image: URL) -> TIFFCaptureMetadata? {
        readPacket(image, kind: .exif).flatMap { TIFFCaptureMetadata.readTIFF($0) }
    }

    static func readRatingPacket(_ image: URL) -> Data? {
        guard let packet = readPacket(image, kind: .xmp).map(XMPPacket.removingUTF8Padding),
              !packet.contains(0), String(data: packet, encoding: .utf8) != nil else { return nil }
        return packet
    }

    private static func readPacket(_ image: URL, kind: CameraJPEGMetadata.PacketKind) -> Data? {
        guard image.pathExtension.lowercased() == "raf" else { return nil }
        return CaptureMetadataFile.readFile(image) { file in
            let header = try file.read(0..<0x5c)
            guard header.starts(with: signature) else { return nil }
            let start = UInt64(BMFFCaptureReader.uint32(header, at: 0x54))
            let length = UInt64(BMFFCaptureReader.uint32(header, at: 0x58))
            let end = start + length
            guard start >= 0x5c, end <= file.length else { return nil }
            if kind == .xmp {
                guard length >= 4, try file.read((end - 2)..<end).elementsEqual([0xff, 0xd9]) else { return nil }
            }
            return try CameraJPEGMetadata.readPacket(in: start..<end, file: file, kind: kind)
        }
    }
}

private enum CameraJPEGMetadata {
    private static let exifSignature = Array("Exif\0\0".utf8)
    private static let xmpSignature = Array("http://ns.adobe.com/xap/1.0/\0".utf8)
    private static let extendedXMPSignature = Array("http://ns.adobe.com/xmp/extension/\0".utf8)

    enum PacketKind { case exif, xmp }

    static func readClock(in bounds: Range<UInt64>, file: CaptureMetadataFile) throws -> TIFFCaptureMetadata? {
        try readPacket(in: bounds, file: file, kind: .exif).flatMap { TIFFCaptureMetadata.readTIFF($0) }
    }

    static func readPacket(in bounds: Range<UInt64>, file: CaptureMetadataFile, kind: PacketKind) throws -> Data? {
        guard bounds.count >= 4,
              try file.read(bounds.lowerBound..<(bounds.lowerBound + 2)).elementsEqual([0xff, 0xd8]) else { return nil }
        let identifier = kind == .exif ? exifSignature : xmpSignature
        var cursor = bounds.lowerBound + 2
        var packet: Range<UInt64>?
        var foundFrame = false
        // Typical files have only a handful of markers. Limit marker walks in
        // damaged files and never read scan data.
        for _ in 0..<4096 {
            guard cursor + 4 <= bounds.upperBound else { return nil }
            let header = try file.read(cursor..<(cursor + 4))
            guard header[0] == 0xff else { return nil }
            let marker = header[1]
            if marker == 0xff {
                cursor += 1
                continue
            }
            guard (0xc0...0xfe).contains(marker), !(0xd0...0xd9).contains(marker) else { return nil }
            let length = UInt64(header[2]) << 8 | UInt64(header[3])
            let end = cursor + 2 + length
            guard length >= 2, end <= bounds.upperBound else { return nil }
            if marker == 0xda {
                guard foundFrame, end < bounds.upperBound else { return nil }
                return try packet.map { try file.read($0) }
            }
            if (0xc0...0xc2).contains(marker) {
                guard !foundFrame, length >= 11 else { return nil }
                foundFrame = true
            }
            if marker == 0xe1 {
                let payload = cursor + 4
                let start = payload + UInt64(identifier.count)
                if start < end || (kind == .xmp && start == end),
                   try file.read(payload..<start).elementsEqual(identifier) {
                    guard start < end, packet == nil else { return nil }
                    packet = start..<end
                } else if kind == .xmp {
                    // RAF review only uses one unambiguous standard packet.
                    let extendedEnd = payload + UInt64(extendedXMPSignature.count)
                    if extendedEnd <= end, try file.read(payload..<extendedEnd).elementsEqual(extendedXMPSignature) { return nil }
                }
            }
            cursor = end
        }
        return nil
    }
}

enum CRWCaptureTime {
    private static let signature = Array("HEAPCCDR".utf8)

    static func read(_ image: URL) -> TIFFCaptureMetadata? {
        CaptureMetadataFile.readFile(image) { file in
            let header = try file.read(0..<14)
            guard header[6...].elementsEqual(signature) else { return nil }
            let order: TIFFByteOrder
            switch (header[0], header[1]) {
            case (0x49, 0x49): order = .little
            case (0x4d, 0x4d): order = .big
            default: return nil
            }
            let root = header.withUnsafeBytes { UInt64(order.uint32($0, at: 2)) }
            guard root >= 14, root < file.length,
                  let imageProperties = try record(0x300a, in: root..<file.length, file: file, order: order),
                  let timestamp = try record(0x180e, in: imageProperties, file: file, order: order),
                  timestamp.count == 12 else { return nil }
            let data = try file.read(timestamp)
            let (seconds, zone, flags) = data.withUnsafeBytes {
                (order.uint32($0, at: 0), Int(Int32(bitPattern: order.uint32($0, at: 4))), order.uint32($0, at: 8))
            }
            guard seconds > 0 else { return nil }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.calendar = Calendar(identifier: .gregorian)
            // CIFF encodes the camera wall clock as epoch seconds. Its separate
            // zone code is authoritative only when the validity flag is set.
            formatter.timeZone = .gmt
            formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
            let offset = flags == 0x8000_0000 && abs(zone) <= 14 * 3600 && zone.isMultiple(of: 60)
                ? String(format: "%@%02d:%02d", zone < 0 ? "-" : "+", abs(zone) / 3600, abs(zone) / 60 % 60)
                : nil
            return TIFFCaptureMetadata(original: formatter.string(from: Date(timeIntervalSince1970: Double(seconds))),
                                       subseconds: nil, offset: offset)
        }
    }

    private static func record(
        _ tag: UInt16, in heap: Range<UInt64>, file: CaptureMetadataFile, order: TIFFByteOrder
    ) throws -> Range<UInt64>? {
        guard heap.count >= 6 else { return nil }
        let footer = heap.upperBound - 4
        let pointer = try file.read(footer..<heap.upperBound)
        let directory = heap.lowerBound + pointer.withUnsafeBytes { UInt64(order.uint32($0, at: 0)) }
        guard directory + 2 <= footer else { return nil }
        let header = try file.read(directory..<(directory + 2))
        let count = header.withUnsafeBytes { UInt64(order.uint16($0, at: 0)) }
        guard (1...256).contains(count), directory + 2 + count * 10 == footer else { return nil }
        let entries = try file.read((directory + 2)..<footer)
        return entries.withUnsafeBytes { bytes -> Range<UInt64>? in
            var result: Range<UInt64>?
            for row in stride(from: 0, to: bytes.count, by: 10) {
                let entry = order.uint16(bytes, at: row)
                guard entry & 0x3fff == tag else { continue }
                guard entry == tag, result == nil else { return nil }
                let start = heap.lowerBound + UInt64(order.uint32(bytes, at: row + 6))
                let end = start + UInt64(order.uint32(bytes, at: row + 2))
                guard end > start, end <= directory else { return nil }
                result = start..<end
            }
            return result
        }
    }
}

enum X3FCaptureTime {
    private static let order = TIFFByteOrder.little
    private static let versions: Set<UInt32> = [0x0002_0002, 0x0002_0003, 0x0003_0000, 0x0004_0001, 0x0004_0002]

    static func read(_ image: URL) -> TIFFCaptureMetadata? {
        CaptureMetadataFile.readFile(image) { file in
            let header = try file.read(0..<8)
            guard header.starts(with: "FOVb".utf8), versions.contains(word(header, at: 4)), file.length >= 56 else {
                return nil
            }
            let footer = file.length - 4
            let directory = UInt64(word(try file.read(footer..<file.length), at: 0))
            guard directory >= 40, directory + 12 <= footer else { return nil }
            let directoryHeader = try file.read(directory..<(directory + 12))
            let count = UInt64(word(directoryHeader, at: 8))
            guard directoryHeader.starts(with: "SECd".utf8), word(directoryHeader, at: 4) == 0x0002_0000,
                  (1...64).contains(count), directory + 12 + count * 12 == footer else { return nil }
            let entries = try file.read((directory + 12)..<footer)
            var sections: [Range<UInt64>] = []
            var images: [Range<UInt64>] = []
            for row in stride(from: 0, to: entries.count, by: 12) {
                let start = UInt64(word(entries, at: row))
                let end = start + UInt64(word(entries, at: row + 4))
                guard start >= 40, end > start, end <= directory else { return nil }
                let bounds = start..<end
                guard !sections.contains(where: { $0.overlaps(bounds) }) else { return nil }
                sections.append(bounds)
                if entries[(row + 8)..<(row + 12)].elementsEqual("IMA2".utf8) {
                    images.append(bounds)
                }
            }

            var clock: TIFFCaptureMetadata?
            var jpegCount = 0
            for image in images {
                let payload = image.lowerBound + 28
                guard payload < image.upperBound else { return nil }
                let imageHeader = try file.read(image.lowerBound..<payload)
                guard imageHeader.starts(with: "SECi".utf8) else { return nil }
                // SECi 2.0, type 2, format 18 identifies the camera JPEG.
                guard word(imageHeader, at: 4) == 0x0002_0000, word(imageHeader, at: 8) == 2,
                      word(imageHeader, at: 12) == 18 else { continue }
                jpegCount += 1
                guard jpegCount <= 4 else { return nil }
                if let recorded = try CameraJPEGMetadata.readClock(in: payload..<image.upperBound, file: file) {
                    guard clock == nil || clock == recorded else { return nil }
                    clock = recorded
                }
            }
            return clock
        }
    }

    private static func word(_ data: Data, at offset: Int) -> UInt32 {
        data.withUnsafeBytes { order.uint32($0, at: offset) }
    }
}
