import FrameReviewMetadata
import Foundation

extension JPEGXMPLayout {
    static func hasJPEGExtension(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return ext == "mpo" || PhotoFile.Kind.jpegExtensions.contains(ext)
    }

    static func readHeaderPacket(_ url: URL, version: HeaderVersion = .bounded) throws -> Data? {
        guard hasJPEGExtension(url) else { return nil }
        return try CaptureMetadataFile.withFile(url) { try readHeader($0, purpose: .xmp, version: version)?.packet }
    }

    static func readHeaderExifTIFF(_ url: URL, version: HeaderVersion = .bounded) throws -> Data? {
        guard hasJPEGExtension(url) else { return nil }
        return try CaptureMetadataFile.withFile(url) { try readHeader($0, purpose: .exif, version: version)?.packet }
    }

    /// Reads the metadata before the first scan, where JPEG stores its standard XMP and IIM resources.
    static func readHeaderMetadata(
        _ url: URL, version: HeaderVersion = .bounded, includesAllLegacyFields: Bool = false,
        usesAuthoritativeLegacyFields: Bool = false, preservesSupplementalCategoryPositions: Bool = false,
        requiresUnambiguousMetadata: Bool = false, forReview: Bool = false
    ) throws -> HeaderMetadata? {
        guard hasJPEGExtension(url) else { return nil }
        return try CaptureMetadataFile.withFile(url) { file in
            try readHeaderMetadata(file, version: version, includesAllLegacyFields: includesAllLegacyFields,
                                   usesAuthoritativeLegacyFields: usesAuthoritativeLegacyFields,
                                   preservesSupplementalCategoryPositions: preservesSupplementalCategoryPositions,
                                   requiresUnambiguousMetadata: requiresUnambiguousMetadata, forReview: forReview)
        }
    }
}
