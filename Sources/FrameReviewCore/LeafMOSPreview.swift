import Foundation
import FrameReviewMetadata

/// Reads the camera JPEG from the verified Leaf Aptus 22 MOS packet layout.
enum LeafMOSPreview {
    static let decoderBuild = "leaf-mos-aptus22-1"
    private static let tiffHeader: [UInt8] = [0x4d, 0x4d, 0, 42, 0, 0, 0, 8]
    private static let leafDataTag: UInt16 = 0x8606
    private static let order = TIFFByteOrder.big
    static let previewDimensions = (width: 332, height: 244)

    struct Preview {
        let jpeg: Data
        let orientation: Int
    }

    static func supports(_ url: URL) -> Bool {
        url.isFileURL && url.pathExtension.lowercased() == "mos"
    }

    static func read(_ url: URL) -> Preview? {
        guard supports(url) else { return nil }
        return CaptureMetadataFile.readFile(url) { file in
            guard try file.read(0..<8).elementsEqual(tiffHeader),
                  let bounds = try leafData(in: file),
                  let root = try records(in: bounds, file: file),
                  let camera = try children("camera_profile", in: root, file: file),
                  let capture = try children("CamProf_capture_profile", in: camera, file: file),
                  let image = try children("CamProf_image_profile", in: camera, file: file),
                  let shooting = try children("ImgProf_shoot_setup", in: image, file: file),
                  // The Leaf camera-profile back type 12 identifies the Aptus 22.
                  try integer("ShootObj_back_type", in: shooting, file: file) == 12,
                  let rawRotation = try integer("CaptProf_raw_data_rotation", in: capture, file: file),
                  let viewRotation = try integer("ImgProf_rotation_angle", in: image, file: file),
                  let rawTurns = quarterTurns(rawRotation), let viewTurns = quarterTurns(viewRotation),
                  let info = root["JPEG_preview_info"],
                  info.count == 12,
                  try file.read(info).elementsEqual("8\n332\n244\n1\0".utf8),
                  let preview = root["JPEG_preview_data"], (4...TIFFXMPDirectory.packetLimit).contains(preview.count)
            else { return nil }
            let jpeg = try file.read(preview)
            guard jpeg.starts(with: [0xff, 0xd8, 0xff]), jpeg.suffix(2).elementsEqual([0xff, 0xd9]) else { return nil }
            let orientation = [1, 6, 3, 8][(viewTurns - rawTurns + 4) % 4]
            return Preview(jpeg: jpeg, orientation: orientation)
        }
    }

    private static func leafData(in file: CaptureMetadataFile) throws -> Range<UInt64>? {
        let count = try file.read(8..<10).withUnsafeBytes { Int(order.uint16($0, at: 0)) }
        guard (1...512).contains(count) else { return nil }
        let end = UInt64(10 + count * 12 + 4)
        let table = try file.read(10..<end)
        return table.withUnsafeBytes { bytes in
            var bounds: Range<UInt64>?
            for row in stride(from: 0, to: count * 12, by: 12) where order.uint16(bytes, at: row) == leafDataTag {
                // Leaf declares the binary packet tree as a TIFF ASCII field.
                guard bounds == nil, order.uint16(bytes, at: row + 2) == 2 else { return nil }
                let size = UInt64(order.uint32(bytes, at: row + 4))
                let start = UInt64(order.uint32(bytes, at: row + 8))
                guard (52...UInt64(TIFFXMPDirectory.packetLimit)).contains(size), start >= end,
                      start + size <= file.length else { return nil }
                bounds = start..<(start + size)
            }
            return bounds
        }
    }

    private typealias Records = [String: Range<UInt64>]

    private static func records(in bounds: Range<UInt64>, file: CaptureMetadataFile) throws -> Records? {
        var result: Records = [:]
        var cursor = bounds.lowerBound
        while bounds.upperBound - cursor >= 52 {
            guard result.count < 256 else { return nil }
            let header = try file.read(cursor..<(cursor + 52))
            guard header.prefix(8).elementsEqual([0x50, 0x4b, 0x54, 0x53, 0, 0, 0, 1]),
                  let terminator = header[8..<48].firstIndex(of: 0), terminator > 8,
                  header[terminator..<48].allSatisfy({ $0 == 0 }),
                  let name = String(bytes: header[8..<terminator], encoding: .ascii), result[name] == nil else { return nil }
            let size = header.withUnsafeBytes { UInt64(order.uint32($0, at: 48)) }
            let start = cursor + 52
            guard size <= bounds.upperBound - start else { return nil }
            cursor = start + size
            result[name] = start..<cursor
        }
        // Nested profiles in these files end in one NUL byte.
        if cursor < bounds.upperBound {
            guard cursor + 1 == bounds.upperBound,
                  try file.read(cursor..<bounds.upperBound).elementsEqual([0]) else { return nil }
        }
        return result
    }

    private static func children(_ name: String, in entries: Records, file: CaptureMetadataFile) throws -> Records? {
        guard let bounds = entries[name] else { return nil }
        return try records(in: bounds, file: file)
    }

    private static func integer(_ name: String, in entries: Records, file: CaptureMetadataFile) throws -> Int? {
        guard let bounds = entries[name], (2...5).contains(bounds.count) else { return nil }
        let raw = try file.read(bounds)
        guard raw.last == 0, let text = String(bytes: raw.dropLast(), encoding: .ascii) else { return nil }
        return Int(text)
    }

    private static func quarterTurns(_ degrees: Int) -> Int? {
        (0..<360).contains(degrees) && degrees.isMultiple(of: 90) ? degrees / 90 : nil
    }
}
