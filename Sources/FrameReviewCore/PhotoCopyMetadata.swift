import Foundation
import FrameReviewMetadata

public struct PhotoCopyMetadata: Sendable {
    public let image: URL
    public let sidecar: URL
    public let patch: XMPPatch
    public let writePolicy: MetadataWritePolicy

    public init(image: URL, sidecar: URL, patch: XMPPatch, writePolicy: MetadataWritePolicy = .sidecar) {
        self.image = image
        self.sidecar = sidecar
        self.patch = patch
        self.writePolicy = writePolicy
    }
}
