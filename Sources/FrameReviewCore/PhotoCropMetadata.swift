import Foundation
import FrameReviewMetadata
import ImageIO

/// Reads the non-destructive crop used by Camera Raw and current Photo Mechanic files.
public enum PhotoCropMetadata {
    /// An explicit sidecar value takes precedence over the original and its paired rendition.
    /// An invalid or unreadable crop packet returns nil.
    public static func hasCrop(for capture: PhotoCapture) -> Bool? {
        XMPStore.readCrop(for: capture)
    }

    static func embeddedState(_ file: PhotoFile) throws -> Bool? {
        guard file.isCurrent() else { throw XMPStoreError.sourceChanged }
        let image = file.url
        let packet: Data?
        if JPEGXMPLayout.hasJPEGExtension(image) {
            packet = try JPEGXMPLayout.readHeaderPacket(image)
        } else if let container = BMFFCaptureMetadata(image: image) {
            packet = container.editorialPacket(from: image)
        } else {
            packet = TIFFCaptureMetadata.readEditorialPacket(from: image) ?? imageIOPacket(image)
        }
        try Task.checkCancellation()
        guard file.isCurrent() else { throw XMPStoreError.sourceChanged }
        guard let packet else { return nil }
        return try state(in: XMPPacket(packet))
    }

    private static func imageIOPacket(_ image: URL) -> Data? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(image as CFURL, options),
              CGImageSourceGetCount(source) > 0,
              let metadata = CGImageSourceCopyMetadataAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), options),
              let bytes = CGImageMetadataCreateXMPData(metadata, nil) else { return nil }
        return bytes as Data
    }

    static func state(in packet: XMPPacket) throws -> Bool? {
        try packet.cropState()
    }
}
