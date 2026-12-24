import Foundation
import FrameReviewMetadata

extension MetadataWritePolicy {
    /// RAW and paired photos follow the selected destinations. Standalone
    /// developed images embed by default. Keep an existing, owned XMP in sync
    /// when enabled, but never create a redundant copy of the embedded fields.
    func resolved(for capture: PhotoCapture) -> Self {
        guard capture.primary.kind == .raster else { return self }
        if capture.requiresImageSidecar { return .sidecar }
        if embedsDevelopedImage && !capture.files.contains(where: { $0.kind == .xmp }) && capture.sidecarIsCurrent() {
            return .jpeg
        }
        return self
    }

    public func writesSidecar(for capture: PhotoCapture) -> Bool {
        resolved(for: capture).writesSidecar && capture.reviewSidecar != nil
    }

    public func requestsProjection(of image: PhotoFile, in capture: PhotoCapture) -> Bool {
        !capture.requiresImageSidecar && requestsProjection(of: image.kind, extension: image.url.pathExtension)
    }

    /// Used for failures before a capture plan exists.
    public func destinationURLs(for capture: PhotoCapture) -> [URL] {
        (writesSidecar(for: capture) ? [capture.sidecar] : []) + projectionTargets(in: capture).map(\.url)
    }

    public func projectionTargets(in capture: PhotoCapture) -> [PhotoFile] {
        guard !capture.hasAmbiguousCompanions else { return [] }
        return capture.files.filter {
            requestsProjection(of: $0, in: capture) && MetadataEmbeddingFormat(image: $0) != nil
        }.sorted { lhs, rhs in lhs.kind == .raw && rhs.kind != .raw }
    }
}

extension MetadataEmbeddingFormat {
    public init?(image: PhotoFile) {
        self.init(fileExtension: image.url.pathExtension, kind: image.kind)
    }

    public func member(of capture: PhotoCapture) -> PhotoFile? {
        let image = self == .jpeg || self == .tiff ? capture.raster : capture.primary
        return image.flatMap { Self(image: $0) == self ? $0 : nil }
    }
}
