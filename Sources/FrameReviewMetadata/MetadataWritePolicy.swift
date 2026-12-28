import Foundation

public enum MetadataWritePolicy: String, Codable, CaseIterable, Sendable {
    // Keep the persisted JPEG-era keys readable in preferences, jobs and Undo records.
    case sidecar
    case sidecarAndJPEG
    case sidecarAndRAW
    case sidecarRAWAndJPEG
    case jpeg
    case raw
    case rawAndJPEG

    public static let `default`: Self = .sidecarAndJPEG

    public init(embedsDevelopedImage: Bool, embedsRAW: Bool, writesSidecar: Bool = true) {
        self = switch (writesSidecar, embedsDevelopedImage, embedsRAW) {
        case (_, false, false): .sidecar
        case (true, true, false): .sidecarAndJPEG
        case (true, false, true): .sidecarAndRAW
        case (true, true, true): .sidecarRAWAndJPEG
        case (false, true, false): .jpeg
        case (false, false, true): .raw
        case (false, true, true): .rawAndJPEG
        }
    }

    public var writesSidecar: Bool { self != .jpeg && self != .raw && self != .rawAndJPEG }
    public var embedsDevelopedImage: Bool { self == .sidecarAndJPEG || self == .sidecarRAWAndJPEG || self == .jpeg || self == .rawAndJPEG }
    public var embedsRAW: Bool { self == .sidecarAndRAW || self == .sidecarRAWAndJPEG || self == .raw || self == .rawAndJPEG }

    public func includes(_ source: MetadataReadOrder.Source) -> Bool {
        switch source {
        case .raw: embedsRAW
        case .developedImage: embedsDevelopedImage
        case .sidecar: writesSidecar
        }
    }

    public var title: String {
        let sources: [MetadataReadOrder.Source] = [.raw, .developedImage, .sidecar]
        return sources.filter(includes).map(\.title).joined(separator: " + ")
    }

    public enum SidecarReason: Sendable {
        case contentCredentials, noEmbeddingSupport
    }

    package static func sidecarReason(kind: MediaFileKind, suffix: String, bytes: Int64,
                                      protectedTIFF: () throws -> Bool) rethrows -> SidecarReason? {
        guard kind == .raster else { return nil }
        guard let format = MetadataEmbeddingFormat(fileExtension: suffix, kind: kind) else { return .noEmbeddingSupport }
        if format == .tiff, try protectedTIFF() { return .contentCredentials }
        return bytes > MetadataImageKind(format).limit ? .noEmbeddingSupport : nil
    }

    /// A standalone developed file with no existing XMP does not need a redundant copy.
    package func resolved(primary: MediaFileKind, requiresSidecar: Bool, hasSidecar: Bool,
                          sidecarIsCurrent: @autoclosure () -> Bool) -> Self {
        guard primary == .raster else { return self }
        if requiresSidecar { return .sidecar }
        if embedsDevelopedImage && !hasSidecar && sidecarIsCurrent() { return .jpeg }
        return self
    }

    package static func manifestNames(for name: String) -> [String] {
        [name, (name as NSString).deletingPathExtension].flatMap { [$0 + ".c2pa", $0 + ".C2PA"] }
    }

    public func requestsProjection(of kind: MediaFileKind, extension fileExtension: String) -> Bool {
        if kind.role == .raw {
            // With XMP selected, also embed in supported RAW formats. Without XMP the RAW write is required.
            return embedsRAW && (!writesSidecar || MetadataEmbeddingFormat(fileExtension: fileExtension, kind: kind) != nil)
        }
        return embedsDevelopedImage && kind.role == .developedImage && MetadataEmbeddingFormat(fileExtension: fileExtension, kind: kind) != nil
    }

}

public enum MetadataEmbeddingFormat: String, Codable, CaseIterable, Sendable {
    case jpeg = "JPEG"
    case tiff = "TIFF"
    case dng = "DNG"
    case arw = "Sony ARW"
    case cr3 = "Canon CR3"
    case nef = "Nikon NEF"
    case cr2 = "Canon CR2"
    case orf = "OM System ORF"
    case pef = "Pentax PEF"

    public static var allCases: [Self] {
        [.jpeg, .tiff, .dng, .arw, .cr3, .nef, .cr2, .orf, .pef].filter(\.isAvailable)
    }

    var isAvailable: Bool {
        switch self {
        case .cr2:
            #if FRAME_REVIEW_QUALIFY_CR2_EMBEDDING
            return true
            #else
            return false
            #endif
        case .orf:
            #if FRAME_REVIEW_QUALIFY_ORF_EMBEDDING
            return true
            #else
            return false
            #endif
        case .pef:
            #if FRAME_REVIEW_QUALIFY_PEF_EMBEDDING
            return true
            #else
            return false
            #endif
        default:
            return true
        }
    }

    package init?(fileExtension: String, kind: MediaFileKind) {
        self.init(recognizedExtension: fileExtension)
        guard isAvailable, MetadataImageKind(self).imageKind == kind else { return nil }
    }

    /// A saved write or Undo record must still match its original format,
    /// even when that format is unavailable for new writes in this build.
    init?(recognizedExtension suffix: String) {
        switch suffix.lowercased() {
        case let ext where MediaFileKind.isJPEGExtension(ext): self = .jpeg
        case let ext where MediaFileKind.isTIFFExtension(ext): self = .tiff
        case "dng": self = .dng
        case "arw": self = .arw
        case "cr3": self = .cr3
        case "nef": self = .nef
        case "cr2": self = .cr2
        case "orf": self = .orf
        case "pef": self = .pef
        default: return nil
        }
    }

}
