public enum MetadataReadOrder: String, Codable, CaseIterable, Sendable {
    // These keys are stored in preferences and interrupted transfer jobs.
    case sidecarJPEGRAW, sidecarRAWJPEG
    case rawSidecarJPEG, rawJPEGSidecar
    case jpegSidecarRAW, jpegRAWSidecar

    public enum Source: String, Sendable {
        case sidecar = "XMP Sidecar"
        case raw = "RAW"
        case developedImage = "Developed Image"
    }

    public static let `default`: Self = .sidecarJPEGRAW

    /// A sidecar-only image records edits in its own sidecar. Missing
    /// fields still inherit from the embedded original.
    func resolved(for capture: PhotoCapture) -> Self {
        capture.requiresImageSidecar ? .default : self
    }

    public var sources: [Source] {
        switch self {
        case .sidecarRAWJPEG: [.sidecar, .raw, .developedImage]
        case .sidecarJPEGRAW: [.sidecar, .developedImage, .raw]
        case .rawSidecarJPEG: [.raw, .sidecar, .developedImage]
        case .rawJPEGSidecar: [.raw, .developedImage, .sidecar]
        case .jpegSidecarRAW: [.developedImage, .sidecar, .raw]
        case .jpegRAWSidecar: [.developedImage, .raw, .sidecar]
        }
    }

    public var title: String {
        sources.map(\.rawValue).joined(separator: " → ") + (self == .default ? " (Default)" : "")
    }
}
