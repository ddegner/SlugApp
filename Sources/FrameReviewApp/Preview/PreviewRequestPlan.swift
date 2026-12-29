import Foundation
import FrameReviewCore

func reviewRequest(
    _ capture: PhotoCapture,
    representation: ReviewImageRepresentation,
    pixels: Int,
    pairedJPEG: Bool
) -> ReviewImageRequest {
    let file = reviewSource(capture, pairedJPEG: pairedJPEG && representation != .detail)
    return ReviewImageRequest(
        url: file.url, revision: file.revision, isRAW: file.kind == .raw,
        representation: representation, maximumPixelSize: pixels
    )
}

func reviewSource(_ capture: PhotoCapture, pairedJPEG: Bool) -> PhotoFile {
    pairedJPEG ? capture.raster ?? capture.primary : capture.primary
}

struct PreviewRenditionDemand: Equatable {
    var fitPixels = 2048
    var prefersPairedJPEG = true
    var wantsOriginal = false
}

struct PreviewRequestPlan: Equatable {
    static let quickPixels = 384
    static let originalDetailPixels = 8192
    let primary: ReviewImageRequest
    let quick: ReviewImageRequest
    let fit: ReviewImageRequest

    static func quickRequest(for capture: PhotoCapture, pairedJPEG: Bool) -> ReviewImageRequest {
        reviewRequest(capture, representation: .thumbnail, pixels: quickPixels, pairedJPEG: pairedJPEG)
    }

    static func detailRequest(for capture: PhotoCapture, pixels: Int = originalDetailPixels) -> ReviewImageRequest {
        reviewRequest(capture, representation: .detail, pixels: pixels, pairedJPEG: false)
    }

    static func cachedOriginal(for detail: ReviewImageRequest, in media: MediaPipeline) -> ReviewImageRequest? {
        media.peekCachedInspectionRequest(for: detail) ?? detail.cachedInspectionRequest()
    }

    init(capture: PhotoCapture, demand: PreviewRenditionDemand, knownOriginal: ReviewImageRequest? = nil) {
        fit = reviewRequest(capture, representation: .fit, pixels: demand.fitPixels,
                            pairedJPEG: demand.prefersPairedJPEG)
        quick = Self.quickRequest(for: capture, pairedJPEG: demand.prefersPairedJPEG)
        primary = demand.wantsOriginal ? knownOriginal ?? fit : fit
    }

    static func canReuse(
        _ current: ReviewImageRequest, for planned: ReviewImageRequest, fitPixels: Int? = nil
    ) -> Bool {
        guard current.url == planned.url, current.revision == planned.revision else { return false }
        if current.representation == planned.representation {
            return current.maximumPixelSize >= planned.maximumPixelSize
        }
        return current.representation == .fit && planned.representation == .browsingFit
            && current.maximumPixelSize >= (fitPixels ?? ReviewImageRequest.browsingFallbackPixels)
    }

    /// Prefer the chosen Fit rendering. If it failed, a verified original
    /// already on screen can still show this exact file without a warning.
    static func coversFailedFit(_ current: ReviewImageRequest, for failed: ReviewImageRequest, nativePixels: Bool) -> Bool {
        nativePixels && current.requestsRemoteOriginal && failed.representation.isFit &&
            current.url == failed.url && current.revision == failed.revision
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
        belongs(to: capture.imageIdentity)
    }

    func belongs(to image: PhotoCapture.ImageIdentity) -> Bool {
        guard image.id == captureID else { return false }
        if (image.primary.kind == .raw) == request.isRAW,
           image.primary.url == request.url, image.primary.revision == request.revision {
            return true
        }
        if let raster = image.raster, (raster.kind == .raw) == request.isRAW,
           raster.url == request.url, raster.revision == request.revision {
            return true
        }
        return false
    }
}
