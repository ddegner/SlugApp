import Foundation
import FrameReviewCore

struct PreviewRenditionDemand: Equatable {
    var fitPixels = 2048
    var prefersPairedJPEG = true
    var wantsOriginal = false
}

struct PreviewRequestPlan: Equatable {
    static let quickPixels = 384
    let primary: ReviewImageRequest
    let quick: ReviewImageRequest
    let fit: ReviewImageRequest

    init(capture: PhotoCapture, demand: PreviewRenditionDemand, knownOriginal: ReviewImageRequest? = nil) {
        fit = reviewRequest(capture, representation: .fit, pixels: demand.fitPixels,
                            pairedJPEG: demand.prefersPairedJPEG)
        quick = reviewRequest(capture, representation: .thumbnail, pixels: Self.quickPixels,
                              pairedJPEG: demand.prefersPairedJPEG)
        primary = demand.wantsOriginal ? knownOriginal ?? fit : fit
    }

    static func canReuse(_ current: ReviewImageRequest, for planned: ReviewImageRequest) -> Bool {
        current.url == planned.url && current.revision == planned.revision
            && (current.representation == planned.representation
                || (current.representation == .fit && planned.representation == .browsingFit))
    }

    static func browsingFit(for fit: ReviewImageRequest) -> ReviewImageRequest {
        guard fit.maximumPixelSize > ReviewImageRequest.browsingFallbackPixels else { return fit }
        return ReviewImageRequest(url: fit.url, revision: fit.revision, isRAW: fit.isRAW, representation: .browsingFit,
                                  maximumPixelSize: ReviewImageRequest.maximumCameraPreviewPixels)
    }
}

struct PreviewLoadedFrame {
    let captureID: String
    let request: ReviewImageRequest
    let image: ReviewImage
    let leaseID: ObjectIdentifier

    func belongs(to capture: PhotoCapture) -> Bool {
        capture.id == captureID && capture.files.contains {
            $0.kind.isImage && ($0.kind == .raw) == request.isRAW && $0.url == request.url && $0.revision == request.revision
        }
    }
}
