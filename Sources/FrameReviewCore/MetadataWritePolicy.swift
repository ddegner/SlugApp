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

    public func requestsProjection(of kind: PhotoFile.Kind, extension fileExtension: String) -> Bool {
        if kind == .raw { return embedsRAW }
        return embedsJPEG && kind == .raster && PhotoFile.Kind.isJPEGExtension(fileExtension)
    }

    public func projectionTargets(in capture: PhotoCapture) -> [PhotoFile] {
        guard !capture.hasAmbiguousCompanions else { return [] }
        return capture.files.filter {
            requestsProjection(of: $0.kind, extension: $0.url.pathExtension) && MetadataEmbeddingFormat(image: $0) != nil
        }.sorted { lhs, rhs in lhs.kind == .raw && rhs.kind != .raw }
    }
}

public enum MetadataEmbeddingFormat: String, Codable, CaseIterable, Sendable {
    case jpeg = "JPEG"
    case dng = "DNG"
    case arw = "Sony ARW"
    case cr3 = "Canon CR3"
    case nef = "Nikon NEF"
    case cr2 = "Canon CR2"
    case orf = "OM System ORF"
    case pef = "Pentax PEF"

    public static var allCases: [Self] {
        [.jpeg, .dng, .arw, .cr3, .nef, .cr2, .orf, .pef].filter(\.isAvailable)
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

    public init?(image: PhotoFile) {
        self.init(fileExtension: image.url.pathExtension, kind: image.kind)
    }

    init?(fileExtension: String, kind: PhotoFile.Kind) {
        switch (kind, fileExtension.lowercased()) {
        case (.raster, let ext) where PhotoFile.Kind.isJPEGExtension(ext): self = .jpeg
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

    public func member(of capture: PhotoCapture) -> PhotoFile? {
        let image = self == .jpeg ? capture.raster : capture.primary
        return image.flatMap { Self(image: $0) == self ? $0 : nil }
    }
}
