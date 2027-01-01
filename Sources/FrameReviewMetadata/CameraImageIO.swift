#if os(macOS)
import ImageIO

/// The Mac and its worker both return upright pixels. Camera-sized placeholders
/// are requested separately and must never substitute for a finished raster.
package enum CameraImageIO {
    package static func render(_ source: CGImageSource, index: Int, isRAW: Bool, maximum: Int,
                               developMissingRAW: Bool = false) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: !isRAW,
            kCGImageSourceCreateThumbnailFromImageIfAbsent: isRAW && developMissingRAW,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maximum
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary)
    }
}
#endif
