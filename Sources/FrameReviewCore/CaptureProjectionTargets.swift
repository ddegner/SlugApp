import Foundation
import FrameReviewMetadata

extension MetadataWritePolicy {
    public func writesSidecar(for capture: PhotoCapture) -> Bool {
        writesSidecar && capture.reviewSidecar != nil
    }

    public func requestsProjection(of image: PhotoFile, in capture: PhotoCapture) -> Bool {
        if capture.usesEmbeddedMetadataOnly, image == capture.primary { return embedsJPEG }
        return requestsProjection(of: image.kind, extension: image.url.pathExtension)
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
