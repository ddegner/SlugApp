import FrameReviewMetadata

public typealias MetadataReadOrder = FrameReviewMetadata.MetadataReadOrder

extension MetadataReadOrder {
    func resolved(for capture: PhotoCapture) -> Self {
        resolved(requiresSidecar: capture.requiresImageSidecar)
    }
}
