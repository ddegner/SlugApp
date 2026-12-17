public enum MetadataReadOrder: String, Codable, CaseIterable, Sendable {
    case sidecarJPEGRAW, sidecarRAWJPEG
    case rawSidecarJPEG, rawJPEGSidecar
    case jpegSidecarRAW, jpegRAWSidecar

    public enum Source: String, Sendable {
        case sidecar = "XMP Sidecar"
        case raw = "RAW"
        case jpeg = "JPEG"
    }

    public static let `default`: Self = .sidecarJPEGRAW

    public var sources: [Source] {
        switch self {
        case .sidecarRAWJPEG: [.sidecar, .raw, .jpeg]
        case .sidecarJPEGRAW: [.sidecar, .jpeg, .raw]
        case .rawSidecarJPEG: [.raw, .sidecar, .jpeg]
        case .rawJPEGSidecar: [.raw, .jpeg, .sidecar]
        case .jpegSidecarRAW: [.jpeg, .sidecar, .raw]
        case .jpegRAWSidecar: [.jpeg, .raw, .sidecar]
        }
    }

    public var title: String {
        sources.map(\.rawValue).joined(separator: " → ") + (self == .default ? " (Default)" : "")
    }
}
