import Foundation

public struct PhotoCopyMetadata: Sendable {
    public let image: URL
    public let sidecar: URL
    public let patch: XMPPatch

    public init(image: URL, sidecar: URL, patch: XMPPatch) {
        self.image = image
        self.sidecar = sidecar
        self.patch = patch
    }
}
