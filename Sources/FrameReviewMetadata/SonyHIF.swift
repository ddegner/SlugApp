#if os(macOS)
import CoreMedia
import Foundation
import ImageIO

/// One camera rendering for the Mac worker and local review. ImageIO already
/// handles Sony's thumbnail padding and rotation. The full image's range
/// conflicts with the coded picture, which can darken Fit as it sharpens.
package struct SonyHIF {
    private let input: HeaderInput
    private let flag: Int

    package var source: CGImageSource? { imageSource(skipping: nil)?.source }

    package init?(_ input: HeaderInput) {
        // Bound both the reserved space and the cost of a non-grid fallback.
        let reader = BMFFCaptureReader(file: input)
        guard input.length <= 32 << 20,
              let table = try? HEIFCaptureMetadata.sonyProperties(in: reader),
              let boxes = try? reader.boxes(in: table.payload),
              let flag = try? Self.rangeFlag(in: boxes, reader: reader),
              let camera = try? CameraHeader.read(input, suffix: "hif"),
              camera.make == "SONY", camera.model == "ILCE-7RM5" else { return nil }
        self.input = input
        self.flag = flag
    }

    private func imageSource(skipping grid: Range<Int>?) -> (source: CGImageSource, portrait: Bool)? {
        // ImageIO requests the complete file from a custom data provider.
        // Reserve the address space but leave the grid pages untouched.
        let length = Int(input.length)
        guard let data = NSMutableData(length: length) else { return nil }
        func read(_ range: Range<Int>) -> Bool {
            var start = range.lowerBound
            while start < range.upperBound {
                let n = pread(input.file.fileDescriptor, data.mutableBytes.advanced(by: start),
                              range.upperBound - start, off_t(start))
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { return false }
                start += n
            }
            return true
        }
        if let grid {
            guard read(0..<grid.lowerBound), read(grid.upperBound..<length) else { return nil }
        } else if !read(0..<length) { return nil }
        data.mutableBytes.storeBytes(of: UInt8(0x80), toByteOffset: flag, as: UInt8.self)
        guard let source = CGImageSourceCreateWithData(data, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(
                  source, CGImageSourceGetPrimaryImageIndex(source), nil
              ) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (width == 8448 && height == 6336) || (width == 5552 && height == 4160),
              properties[kCGImagePropertyProfileName] as? String == "sRGB IEC61966-2.1",
              properties[kCGImagePropertyDepth] as? Int == 10,
              let orientation = properties[kCGImagePropertyOrientation] as? Int,
              [1, 3, 6, 8].contains(orientation) else { return nil }
        return (source, orientation >= 5)
    }

    /// Never start a full decode in a thumbnail slot. A missing, small or
    /// differently cropped preview belongs on the ordinary full-image path.
    package func embedded(maximum: Int) -> CGImage? {
        guard (321...1280).contains(maximum) else { return nil }
        let grid = try? HEIFCaptureMetadata.sonyGrid(in: BMFFCaptureReader(file: input))
        guard let (source, portrait) = imageSource(skipping: grid) else { return nil }
        let index = CGImageSourceGetPrimaryImageIndex(source)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: false,
            kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maximum
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, index) == .statusComplete,
              (portrait ? image.height : image.width) == maximum,
              abs((portrait ? image.width : image.height) * 4 - maximum * 3) <= 4,
              image.colorSpace?.name == CGColorSpace.sRGB, image.contentHeadroom == 1 else { return nil }
        return image
    }

    /// Correct the shared SDR nclx property only when Core Media confirms
    /// that every HEVC configuration actually uses the full signal range.
    private static func rangeFlag(in boxes: [MetadataBoxes.Box], reader: BMFFCaptureReader) throws -> Int? {
        let colors = boxes.filter { $0.type == MetadataBoxes.code("colr") }
        let configs = boxes.filter { $0.type == MetadataBoxes.code("hvcC") }
        guard colors.count == 1, let color = colors.first, color.payload.count == 11,
              try reader.read(color.payload) == Data([0x6e, 0x63, 0x6c, 0x78, 0, 1, 0, 13, 0, 5, 0]),
              (1...3).contains(configs.count),
              !boxes.contains(where: { $0.type == MetadataBoxes.code("clap") || $0.type == MetadataBoxes.code("imir") }),
              try configs.allSatisfy({ try fullRange(reader.read($0.payload)) }) else { return nil }
        return Int(color.payload.upperBound) - 1
    }

    private static func fullRange(_ config: Data) -> Bool {
        // Sony writes exactly one VPS, SPS and PPS, in order, after the
        // 23-byte HEVC configuration record. Leave other layouts to ImageIO.
        config.withUnsafeBytes { bytes in
            guard bytes.count >= 23, bytes[0] == 1, bytes[22] == 3, let base = bytes.baseAddress else { return false }
            var offset = 23
            var pointers = [UnsafePointer<UInt8>]()
            var sizes = [Int]()
            for type: UInt8 in [32, 33, 34] {
                guard offset + 5 <= bytes.count, bytes[offset] & 63 == type,
                      bytes[offset + 1] == 0, bytes[offset + 2] == 1 else { return false }
                let size = Int(bytes[offset + 3]) * 256 + Int(bytes[offset + 4])
                offset += 5
                guard size >= 2, offset + size <= bytes.count else { return false }
                pointers.append(base.advanced(by: offset).assumingMemoryBound(to: UInt8.self))
                sizes.append(size)
                offset += size
            }
            var format: CMVideoFormatDescription?
            guard offset == bytes.count, CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                allocator: nil, parameterSetCount: pointers.count, parameterSetPointers: pointers,
                parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &format
            ) == noErr, let format else { return false }
            return CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_FullRangeVideo)
                as? Bool == true
        }
    }
}
#endif
