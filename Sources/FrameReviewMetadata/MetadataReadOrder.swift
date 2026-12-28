public enum MetadataReadOrder: String, Codable, CaseIterable, Sendable {
    // These keys are stored in preferences and interrupted transfer jobs.
    case sidecarJPEGRAW, sidecarRAWJPEG
    case rawSidecarJPEG, rawJPEGSidecar
    case jpegSidecarRAW, jpegRAWSidecar

    public enum Source: String, Sendable {
        // Raw values are part of the v1 archive protocol. Only titles are for display.
        case sidecar = "XMP Sidecar"
        case raw = "RAW"
        case developedImage = "Developed Image"

        public var title: String {
            switch self {
            case .raw: "RAW"
            case .developedImage: "Developed"
            case .sidecar: "Sidecar"
            }
        }

        public var fileExtensions: [String] {
            let kind: MediaFileKind = switch self {
            case .raw: .raw
            case .developedImage: .raster
            case .sidecar: .xmp
            }
            return kind.recognizedExtensions.map { $0.uppercased() }
        }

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
        sources.map(\.title).joined(separator: " → ") + (self == .default ? " (Default)" : "")
    }

    /// A pair, a lone RAW and a lone Developed file can have different
    /// first sources. A missing member must not hide a conflict on the others.
    public func possibleConflict(savingTo policy: MetadataWritePolicy) -> (read: Source, saved: Source)? {
        for absent: Source? in [nil, .raw, .developedImage] {
            let available = sources.filter { $0 != absent }
            if let read = available.first, !policy.includes(read),
               let saved = available.first(where: policy.includes) {
                return (read, saved)
            }
        }
        return nil
    }

    public func readingDestinationsFirst(_ policy: MetadataWritePolicy) -> Self {
        let reordered = sources.filter(policy.includes) + sources.filter { !policy.includes($0) }
        return Self.allCases.first { $0.sources == reordered } ?? self
    }
}
