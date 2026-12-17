import Foundation
import FrameReviewMetadata

extension MetadataWritePolicy {
    public func projectionTargets(in capture: PhotoCapture) -> [PhotoFile] {
        guard !capture.hasAmbiguousCompanions else { return [] }
        return capture.files.filter {
            requestsProjection(of: $0.kind, extension: $0.url.pathExtension) && MetadataEmbeddingFormat(image: $0) != nil
        }.sorted { lhs, rhs in lhs.kind == .raw && rhs.kind != .raw }
    }
}

extension MetadataEmbeddingFormat {
    public init?(image: PhotoFile) {
        self.init(fileExtension: image.url.pathExtension, kind: image.kind)
    }

    public func member(of capture: PhotoCapture) -> PhotoFile? {
        let image = self == .jpeg ? capture.raster : capture.primary
        return image.flatMap { Self(image: $0) == self ? $0 : nil }
    }
}
