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
}

package protocol CaptureMember {
    var kind: MediaFileKind { get }
}

package struct CaptureGroup<Member: CaptureMember> {
    package let images: [Member]
    package let companions: [Member]
    package let ambiguous: Bool

    package init?(_ files: [Member]) {
        images = files.filter { $0.kind.isImage }
        guard !images.isEmpty else { return nil }
        companions = files.filter { !$0.kind.isImage }
        ambiguous = images.filter { $0.kind == .raw }.count > 1 ||
            images.filter { $0.kind == .raster }.count > 1 ||
            Set(companions.map(\.kind)).count != companions.count
    }
}
