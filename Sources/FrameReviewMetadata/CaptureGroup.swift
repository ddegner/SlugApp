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

    /// A developed image's own sidecar keeps the original extension, e.g. Frame.HEIC.xmp.
    package static func isDevelopedImageSidecar(_ name: NSString) -> Bool {
        name.pathExtension.lowercased() == "xmp" &&
            from(extension: (name.deletingPathExtension as NSString).pathExtension) == .raster
    }

    package static func captureStem(_ name: NSString) -> String {
        let stem = name.deletingPathExtension
        return isDevelopedImageSidecar(name) ? (stem as NSString).deletingPathExtension : stem
    }

    package static func companionExtension(_ name: NSString) -> String {
        guard isDevelopedImageSidecar(name) else { return name.pathExtension }
        return (name.deletingPathExtension as NSString).pathExtension + "." + name.pathExtension
    }

    /// Only a JPEG can become a RAW's camera companion.
    package static func areIndependentImages(_ first: String, _ second: String) -> Bool {
        let a = (first as NSString).pathExtension
        let b = (second as NSString).pathExtension
        switch (from(extension: a), from(extension: b)) {
        case (.raster, .raster):
            return a.lowercased() != b.lowercased() && !(isJPEGExtension(a) && isJPEGExtension(b))
        case (.raster, .raw): return !isJPEGExtension(a)
        case (.raw, .raster): return !isJPEGExtension(b)
        default: return false
        }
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

    /// Resolve ownership before reading any metadata. A filename-specific XMP
    /// identifies a separate developed photo even beside a same-stem RAW.
    package static func photos(in files: [Member]) -> [Self] {
        let images = files.filter { $0.kind.isImage }
        guard !images.isEmpty else { return [] }
        let rawCount = images.filter { $0.kind == .raw }.count
        let sidecars = files.filter { $0.kind == .xmp }
        let scoped = sidecars.filter { MediaFileKind.isDevelopedImageSidecar($0.name as NSString) }
        let common = sidecars.filter { !MediaFileKind.isDevelopedImageSidecar($0.name as NSString) }
        let other = files.filter { !$0.kind.isImage && $0.kind != .xmp }
        func owned(by image: Member) -> [Member] {
            scoped.filter { ($0.name as NSString).deletingPathExtension.caseInsensitiveCompare(image.name) == .orderedSame }
        }
        func cameraMember(_ image: Member) -> Bool {
            image.kind == .raw || (rawCount == 1 && MediaFileKind.isJPEGExtension((image.name as NSString).pathExtension)
                                   && owned(by: image).isEmpty)
        }
        let camera = images.filter(cameraMember)
        let separate = images.filter { !cameraMember($0) }
        let count = separate.count + (camera.isEmpty ? 0 : 1)
        let duplicateJPEG = images.filter { MediaFileKind.isJPEGExtension(($0.name as NSString).pathExtension) }.count > 1
        let unclear = rawCount > 1 || duplicateJPEG || (rawCount > 0 && common.count > 1) ||
            Set(other.map(\.kind)).count != other.count ||
            (count > 1 && other.contains { $0.kind != .adjustment || rawCount != 1 }) ||
            Set(separate.map { $0.name.lowercased() }).count != separate.count
        if unclear {
            return images.map { Self(images: [$0], companions: [], ambiguous: true) }
        }
        var result = [Self]()
        var addedCamera = false
        for image in images {
            let members: [Member]
            let metadata: [Member]
            if cameraMember(image) {
                if addedCamera { continue }
                addedCamera = true
                members = camera
                metadata = common + other
            } else {
                members = [image]
                let dedicated = owned(by: image)
                // Retain a legacy XMP only when a single photo can own it.
                metadata = count == 1 ? (dedicated.isEmpty ? common : dedicated) + other : dedicated
            }
            let ambiguous = metadata.filter { $0.kind == .xmp }.count > 1
            result.append(Self(images: members, companions: ambiguous ? [] : metadata.sorted { $0.name < $1.name },
                               ambiguous: ambiguous))
        }
        return result
    }
}
