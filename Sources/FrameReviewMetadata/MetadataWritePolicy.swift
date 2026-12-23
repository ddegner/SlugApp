import Foundation

public enum MetadataWritePolicy: String, Codable, CaseIterable, Sendable {
    case sidecar
    case sidecarAndJPEG
    case sidecarAndRAW
    case sidecarRAWAndJPEG
    case jpeg
    case raw
    case rawAndJPEG

    public static let `default`: Self = .sidecarAndJPEG

    public init(embedsJPEG: Bool, embedsRAW: Bool, writesSidecar: Bool = true) {
        self = switch (writesSidecar, embedsJPEG, embedsRAW) {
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
    public var embedsJPEG: Bool { self == .sidecarAndJPEG || self == .sidecarRAWAndJPEG || self == .jpeg || self == .rawAndJPEG }
    public var embedsRAW: Bool { self == .sidecarAndRAW || self == .sidecarRAWAndJPEG || self == .raw || self == .rawAndJPEG }

    public var title: String {
        switch self {
        case .sidecar: "Sidecar"
        case .sidecarAndJPEG: "Sidecar + JPEG"
        case .sidecarAndRAW: "Sidecar + RAW"
        case .sidecarRAWAndJPEG: "Sidecar + RAW + JPEG"
        case .jpeg: "JPEG"
        case .raw: "RAW"
        case .rawAndJPEG: "RAW + JPEG"
        }
    }

    public func requestsProjection(of kind: MediaFileKind, extension fileExtension: String) -> Bool {
        if kind == .raw {
            // With XMP selected, also embed in supported RAW formats. Without XMP the RAW write is required.
            return embedsRAW && (!writesSidecar || MetadataEmbeddingFormat(fileExtension: fileExtension, kind: kind) != nil)
        }
        return embedsJPEG && kind == .raster && MediaFileKind.isJPEGExtension(fileExtension)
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
        switch (kind, fileExtension.lowercased()) {
        case (.raster, let ext) where MediaFileKind.isJPEGExtension(ext): self = .jpeg
        case (.raster, let ext) where MediaFileKind.isTIFFExtension(ext): self = .tiff
        case (.raw, "dng"): self = .dng
        case (.raw, "arw"): self = .arw
        case (.raw, "cr3"): self = .cr3
        case (.raw, "nef"): self = .nef
        case (.raw, "cr2"): self = .cr2
        case (.raw, "orf"): self = .orf
        case (.raw, "pef"): self = .pef
        default: return nil
        }
        guard isAvailable else { return nil }
    }

}
