import Foundation

public enum MetadataWritePolicy: String, Codable, CaseIterable, Sendable {
    case sidecar
    case sidecarAndJPEG
    case sidecarAndRAW
    case sidecarRAWAndJPEG

    public static let `default`: Self = .sidecarAndJPEG

    public init(embedsJPEG: Bool, embedsRAW: Bool) {
        self = switch (embedsJPEG, embedsRAW) {
        case (false, false): .sidecar
        case (true, false): .sidecarAndJPEG
        case (false, true): .sidecarAndRAW
        case (true, true): .sidecarRAWAndJPEG
        }
    }

    public var embedsJPEG: Bool { self == .sidecarAndJPEG || self == .sidecarRAWAndJPEG }
    public var embedsRAW: Bool { self == .sidecarAndRAW || self == .sidecarRAWAndJPEG }

    public var title: String {
        switch self {
        case .sidecar: "Sidecar"
        case .sidecarAndJPEG: "Sidecar + JPEG"
        case .sidecarAndRAW: "Sidecar + RAW"
        case .sidecarRAWAndJPEG: "Sidecar + RAW + JPEG"
        }
    }

    public func requestsProjection(of kind: PhotoFile.Kind, extension fileExtension: String) -> Bool {
        if kind == .raw { return embedsRAW }
        return embedsJPEG && MetadataEmbeddingFormat(fileExtension: fileExtension, kind: kind) == .jpeg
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

    public init?(image: PhotoFile) {
        self.init(fileExtension: image.url.pathExtension, kind: image.kind)
    }

    init?(fileExtension: String, kind: PhotoFile.Kind) {
        switch (kind, fileExtension.lowercased()) {
        case (.raster, "jpg"), (.raster, "jpeg"): self = .jpeg
        case (.raw, "dng"): self = .dng
        case (.raw, "arw"): self = .arw
        case (.raw, "cr3"): self = .cr3
        case (.raw, "nef"): self = .nef
        default: return nil
        }
    }

    public func member(of capture: PhotoCapture) -> PhotoFile? {
        let image = self == .jpeg ? capture.raster : capture.primary
        return image.flatMap { Self(image: $0) == self ? $0 : nil }
    }
}
