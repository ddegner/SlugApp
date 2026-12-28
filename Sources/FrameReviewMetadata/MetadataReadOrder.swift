public enum MetadataReadOrder: String, Codable, CaseIterable, Sendable {
    // These keys are stored in preferences and interrupted transfer jobs.
    case sidecarJPEGRAW, sidecarRAWJPEG
    case rawSidecarJPEG, rawJPEGSidecar
    case jpegSidecarRAW, jpegRAWSidecar

    public enum Source: String, Sendable {
        case sidecar = "XMP Sidecar"
        case raw = "RAW"
        case developedImage = "Developed Image"

        /// Resolve the same source for file URLs and already decoded metadata.
        package func value<Value>(primary: Value, role: MediaFileKind.Role, paired: Value?, sidecar: Value? = nil) -> Value? {
            switch self {
            case .sidecar: sidecar
            case .raw: role == .raw ? primary : nil
            case .developedImage: role == .developedImage ? primary : paired
            }
        }
    }

    public static let `default`: Self = .sidecarJPEGRAW

    package init?(wire: [String]) {
        guard let match = Self.allCases.first(where: { $0.wire == wire }) else { return nil }
        self = match
    }

    public var wire: [String] { sources.map(\.rawValue) }

    package func resolved(requiresSidecar: Bool) -> Self {
        requiresSidecar ? .default : self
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
