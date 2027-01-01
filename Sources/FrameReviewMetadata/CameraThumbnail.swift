import Foundation

/// The camera's small JPEG and the geometry of its parent, in sensor order.
/// This is a placeholder only. It never supplies a finished rendition.
public struct CameraThumbnail: Codable, Sendable {
    package let jpeg: Data
    package let width, height, orientation: Int
    static let byteLimit = 64 * 1024

    package static func read(_ source: any RandomAccessByteSource, suffix: String) throws -> Self? {
        if suffix == "hif" { return try HEIFCaptureMetadata.sonyThumbnail(in: source) }
        guard MediaFileKind.isJPEGExtension(suffix),
              let frame = try JPEGXMPLayout.readHeader(source, purpose: .exif, version: .bounded, maximumBytes: 256 << 10),
              let width = frame.width, let height = frame.height, let tiff = frame.packet else { return nil }
        func bytes(_ offset: Int, _ length: Int) -> Data? {
            guard offset >= 0, length >= 0, offset + length <= tiff.count else { return nil }
            return tiff.subdata(in: offset..<offset + length)
        }
        guard let (order, first) = TIFFEditorial.directoryHeader(bytes),
              let root = TIFFEditorial.directory(at: first, order: order, reading: bytes) else { return nil }
        let next = root.entries.withUnsafeBytes { Int(order.uint32($0, at: $0.count - 4)) }
        guard let child = TIFFEditorial.directory(at: next, order: order, reading: bytes),
              !root.range.overlaps(child.range),
              TIFFEditorial.integer(259, in: child, order: order) == 6,
              let start = TIFFEditorial.integer(513, in: child, order: order),
              let length = TIFFEditorial.integer(514, in: child, order: order),
              start >= 8, !root.range.overlaps(start..<start + length), !child.range.overlaps(start..<start + length),
              let data = bytes(start, length) else { return nil }
        func orientation(_ directory: TIFFEditorial.Directory, default value: Int) -> Int? {
            if TIFFEditorial.field(274, in: directory.entries, order: order) == .absent { return value }
            return TIFFEditorial.integer(274, in: directory, order: order)
        }
        guard let turn = orientation(root, default: 1), orientation(child, default: turn) == turn else { return nil }
        return try Self(jpeg: data, width: width, height: height, orientation: turn)
    }

    init?(jpeg: Data, width: Int, height: Int, orientation: Int) throws {
        // Sony pads its item extent. Never send the bytes following the JPEG.
        guard jpeg.count <= Self.byteLimit, (1...8).contains(orientation), width > 0, height > 0,
              let frame = try JPEGXMPLayout.readHeader(MetadataBuffer(bytes: jpeg), purpose: .exif, version: .bounded),
              let w = frame.width, let h = frame.height, max(w, h) <= 192, min(w, h) > 0,
              let end = jpeg.range(of: Data([0xff, 0xd9]), in: frame.scanStart..<jpeg.count)
        else { return nil }
        self.jpeg = jpeg.prefix(end.upperBound)
        self.width = width
        self.height = height
        self.orientation = orientation
    }
}
