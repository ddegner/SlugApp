import Foundation
import FrameReviewMetadata

extension PhotoCopyGroup {
    /// Copy Photos selects components. Ingest takes the whole reviewed capture.
    /// A patch supplies the output XMP, so the original is a metadata input only.
    public init(
        capture: PhotoCapture, fileTypes: Set<ExportFileType>? = nil, outputStem: String? = nil,
        patch: XMPPatch? = nil, writePolicy: MetadataWritePolicy = .sidecar,
        readOrder: MetadataReadOrder = .default, embedSavedJPEG: Bool = false
    ) {
        let members = fileTypes.map { capture.files(matching: $0) } ?? capture.files
        let metadata = patch.map {
            PhotoCopyMetadata(image: capture.primary.url, sidecar: capture.sidecar, patch: $0,
                              writePolicy: writePolicy, readOrder: readOrder)
        }
        let expectsXMP = fileTypes?.contains(.xmp) != false && metadata == nil
        let missing = expectsXMP && !members.contains { $0.kind == .xmp }
        self.init(files: members.compactMap { metadata != nil && $0.kind == .xmp ? nil : $0.url },
                  outputStem: outputStem, metadata: metadata, expectedNoSidecar: missing ? capture.reviewSidecar : nil,
                  reviewedCapture: capture, embedSavedJPEG: embedSavedJPEG)
    }
}

public struct PhotoCopyMetadata: Sendable {
    public let image: URL
    public let sidecar: URL
    public let patch: XMPPatch
    public let readOrder: MetadataReadOrder
    public let writePolicy: MetadataWritePolicy

    public init(image: URL, sidecar: URL, patch: XMPPatch, writePolicy: MetadataWritePolicy = .sidecar,
                readOrder: MetadataReadOrder = .default) {
        self.image = image
        self.sidecar = sidecar
        self.patch = patch
        self.writePolicy = writePolicy
        self.readOrder = readOrder
    }
}
