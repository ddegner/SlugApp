import Foundation

public enum MediaFileKind: Codable, Sendable {
    case raw, raster, xmp, adjustment, audio

    public var isImage: Bool { self == .raw || self == .raster }

    package static let jpegExtensions = ["jpg", "jpeg", "jpe", "jfif"]

    private static let kindsByExtension = Dictionary(uniqueKeysWithValues: [
        (Self.raw, ["arw", "cr2", "cr3", "crw", "dng", "nef", "nrw", "raf", "orf", "rw2", "pef", "sr2", "srf", "srw", "x3f", "3fr", "iiq", "mos"]),
        (.raster, jpegExtensions + ["mpo", "heic", "heif", "hif", "tiff", "tif", "png", "webp", "avif", "jxl", "psd"]),
        (.xmp, ["xmp"]), (.adjustment, ["acr"]), (.audio, ["wav"]),
    ].flatMap { kind, extensions in extensions.map { ($0, kind) } })

    package static let extensions = kindsByExtension.keys.sorted()

    private static let caseSensitiveExtensions = extensions.flatMap { suffix in
        suffix.reduce([""]) { prefixes, character in
            let lower = String(character)
            let upper = lower.uppercased()
            if upper == lower { return prefixes.map { $0 + lower } }
            return prefixes.flatMap { [$0 + lower, $0 + upper] }
        }
    }

    package static func companionExtensions(caseSensitive: Bool) -> [String] {
        caseSensitive ? caseSensitiveExtensions : extensions
    }

    public static func from(extension ext: String) -> Self? {
        kindsByExtension[ext.lowercased()]
    }

    public static func isJPEGExtension(_ ext: String) -> Bool {
        jpegExtensions.contains(ext.lowercased())
    }

    package static func isTIFFExtension(_ ext: String) -> Bool {
        let suffix = ext.lowercased()
        return suffix == "tif" || suffix == "tiff"
    }

    /// A rendered JPEG and TIFF can coexist without becoming a camera pair.
    package static func areIndependentRasters(_ first: String, _ second: String) -> Bool {
        let a = (first as NSString).pathExtension
        let b = (second as NSString).pathExtension
        return (isJPEGExtension(a) && isTIFFExtension(b)) || (isTIFFExtension(a) && isJPEGExtension(b))
    }
}

package protocol CaptureMember {
    var kind: MediaFileKind { get }
    var name: String { get }
}

package struct CaptureGroup<Member: CaptureMember> {
    package let images: [Member]
    package let companions: [Member]
    package let ambiguous: Bool
    package let independentTIFF: Member?

    package init?(_ files: [Member]) {
        images = files.filter { $0.kind.isImage }
        guard !images.isEmpty else { return nil }
        let rawCount = images.count { $0.kind == .raw }
        let rasters = images.filter { $0.kind == .raster }
        if rasters.count == 2, MediaFileKind.areIndependentRasters(rasters[0].name, rasters[1].name) {
            independentTIFF = rasters.first { MediaFileKind.isTIFFExtension(($0.name as NSString).pathExtension) }
        } else {
            independentTIFF = nil
        }
        // JPEG and TIFF own their embedded metadata. An XMP beside them
        // belongs to a RAW, if present. Otherwise leave it unassigned.
        let ignoresXMP = independentTIFF != nil && rawCount == 0
        companions = files.filter { !$0.kind.isImage && !(ignoresXMP && $0.kind == .xmp) }
        ambiguous = rawCount > 1 || Set(companions.map(\.kind)).count != companions.count ||
            (independentTIFF == nil ? rasters.count > 1 : companions.contains {
                $0.kind != .xmp && !($0.kind == .adjustment && rawCount == 1)
            })
    }
}
