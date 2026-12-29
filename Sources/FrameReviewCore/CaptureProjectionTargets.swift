import Foundation
import FrameReviewMetadata

extension PhotoCapture {
    func destinations(_ policy: MetadataWritePolicy, order: MetadataReadOrder = .default) -> MetadataDestinations<PhotoFile> {
        MetadataDestinations(primary: primary, files: files, reason: imageSidecarReason, policy: policy,
                             order: order, sidecarIsCurrent: sidecarIsCurrent())
    }
}

extension MetadataWritePolicy {
    /// RAW and paired photos follow the selected destinations. Standalone
    /// developed images embed by default. Keep an existing, owned XMP in sync
    /// when enabled, but never create a redundant copy of the embedded fields.
    func resolved(for capture: PhotoCapture) -> Self {
        capture.destinations(self).policy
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
        return capture.destinations(self).images.filter { MetadataEmbeddingFormat(image: $0) != nil }
    }
}

extension MetadataEmbeddingFormat {
    public init?(image: PhotoFile) {
        self.init(fileExtension: image.url.pathExtension, kind: image.kind)
    }

    public func member(of capture: PhotoCapture) -> PhotoFile? {
        capture.files.first { Self(image: $0) == self }
    }
}
