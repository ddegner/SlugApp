import Foundation

public enum MediaFileKind: CaseIterable, Codable, Sendable {
    case raw, raster, xmp, adjustment, audio

    /// A file's job in a photo. Keep the specific kind for format and storage decisions.
    public enum Role: Sendable {
        case raw, developedImage, sidecar, audio
    }

    public var role: Role {
        switch self {
        case .raw: .raw
        case .raster: .developedImage
        case .xmp, .adjustment: .sidecar
        case .audio: .audio
        }
    }

    public var isImage: Bool { role == .raw || role == .developedImage }
    package static let sidecarKinds = allCases.filter { $0.role == .sidecar }

    package static let jpegExtensions = ["jpg", "jpeg", "jpe", "jfif"]
    // HIF is a camera rendering for pairing, but has no JPEG embedding support.
    fileprivate static let cameraRenderingExtensions = jpegExtensions + ["hif"]
    private static let tiffExtensions = ["tif", "tiff"]

    private static let kindsByExtension = Dictionary(uniqueKeysWithValues: [
        (Self.raw, ["arw", "cr2", "cr3", "crw", "dng", "nef", "nrw", "raf", "orf", "rw2", "pef", "sr2", "srf", "srw", "x3f", "3fr", "iiq", "mos"]),
        (.raster, cameraRenderingExtensions + tiffExtensions + ["mpo", "heic", "heif", "png", "webp", "avif", "jxl", "psd"]),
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

    private static let caseVariants = Dictionary(grouping: caseSensitiveExtensions) { $0.lowercased() }

    /// A planned image can own a dedicated XMP before it arrives or after it
    /// moves away. Match the scanner's extension comparison on either volume.
    package static func forEachCompanion(
        of stem: String, caseSensitive: Bool, planned: [String] = [],
        _ visit: (String, Self) throws -> Bool
    ) rethrows {
        let prefix = stem.precomposedStringWithCanonicalMapping + "."
        let plannedExtensions = planned.map { ($0 as NSString).pathExtension.lowercased() }
        func spellings(_ ext: String) -> [String] {
            caseSensitive ? caseVariants[ext] ?? [ext] : [ext]
        }
        for ext in extensions {
            guard let kind = kindsByExtension[ext] else { continue }
            if kind == .xmp, isDevelopedImageSidecar((prefix + ext) as NSString) { continue }
            let suffixes = spellings(ext)
            var found = false
            for suffix in suffixes {
                if try visit(prefix + suffix, kind) { found = true }
            }
            guard kind.role == .developedImage, found || plannedExtensions.contains(ext) else { continue }
            for suffix in suffixes {
                for sidecar in spellings("xmp") {
                    _ = try visit(prefix + suffix + "." + sidecar, .xmp)
                }
            }
        }
    }

    public static func from(extension ext: String) -> Self? {
        kindsByExtension[ext.lowercased()]
    }

    public static func isJPEGExtension(_ ext: String) -> Bool {
        jpegExtensions.contains(ext.lowercased())
    }

    package static func isTIFFExtension(_ ext: String) -> Bool {
        tiffExtensions.contains(ext.lowercased())
    }

    /// A developed image's own sidecar keeps the original extension, e.g. Frame.HEIC.xmp.
    package static func isDevelopedImageSidecar(_ name: NSString) -> Bool {
        name.pathExtension.lowercased() == "xmp" &&
            from(extension: (name.deletingPathExtension as NSString).pathExtension)?.role == .developedImage
    }

    public static func captureStem(_ name: NSString) -> String {
        let stem = name.deletingPathExtension
        return isDevelopedImageSidecar(name) ? (stem as NSString).deletingPathExtension : stem
    }

    package static func companionExtension(_ name: NSString) -> String {
        guard isDevelopedImageSidecar(name) else { return name.pathExtension }
        return (name.deletingPathExtension as NSString).pathExtension + "." + name.pathExtension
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
        if files.count == 1 { return [Self(images: images, companions: [], ambiguous: false)] }
        let rawCount = images.count { $0.kind.role == .raw }
        var scoped = [Member](), common = [Member](), other = [Member]()
        for file in files where !file.kind.isImage {
            if file.kind != .xmp { other.append(file) }
            else if MediaFileKind.isDevelopedImageSidecar(file.name as NSString) { scoped.append(file) }
            else { common.append(file) }
        }
        let candidates = images.map { image in
            let dedicated = scoped.filter {
                ($0.name as NSString).deletingPathExtension.caseInsensitiveCompare(image.name) == .orderedSame
            }
            let suffix = (image.name as NSString).pathExtension.lowercased()
            let paired = rawCount == 1 && dedicated.isEmpty && MediaFileKind.cameraRenderingExtensions.contains(suffix)
            return (image: image, dedicated: dedicated, jpeg: MediaFileKind.jpegExtensions.contains(suffix),
                    camera: image.kind.role == .raw || paired)
        }
        let camera = candidates.filter(\.camera).map(\.image)
        let separate = candidates.filter { !$0.camera }.map(\.image)
        let count = separate.count + (camera.isEmpty ? 0 : 1)
        let duplicateJPEG = candidates.count(where: \.jpeg) > 1
        let competingRenderings = camera.count > rawCount + 1
        let unclear = rawCount > 1 || duplicateJPEG || competingRenderings || (rawCount > 0 && common.count > 1) ||
            Set(other.map(\.kind)).count != other.count ||
            (count > 1 && other.contains { $0.kind != .adjustment || rawCount != 1 }) ||
            Set(separate.map { $0.name.lowercased() }).count != separate.count
        if unclear {
            return images.map { Self(images: [$0], companions: [], ambiguous: true) }
        }
        var result = [Self]()
        var addedCamera = false
        for candidate in candidates {
            let members: [Member]
            let metadata: [Member]
            if candidate.camera {
                if addedCamera { continue }
                addedCamera = true
                members = camera
                metadata = common + other
            } else {
                members = [candidate.image]
                let dedicated = candidate.dedicated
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
