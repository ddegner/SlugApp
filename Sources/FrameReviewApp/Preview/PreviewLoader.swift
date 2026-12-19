import Foundation
import FrameReviewCore
import Observation

@MainActor @Observable
final class PreviewLoader {
    private struct Target: Equatable {
        let capture: PhotoCapture
        let tabID: UUID
        let lease: ObjectIdentifier
        let navigation: UInt64
        let traceID: UInt64
    }

    private(set) var rendered: PreviewLoadedFrame?
    private(set) var quickPreview: PreviewLoadedFrame?
    private(set) var failure: (request: ReviewImageRequest, message: String)?
    @ObservationIgnored private var target: Target?
    @ObservationIgnored private var lease: FolderLease?
    @ObservationIgnored private var demand = PreviewRenditionDemand()
    @ObservationIgnored private var primary: ReviewImageRequest?
    @ObservationIgnored private var quick: ReviewImageRequest?
    @ObservationIgnored private var primaryWork: Task<Void, Never>?
    @ObservationIgnored private var quickWork: Task<Void, Never>?
    @ObservationIgnored private var fallbackWork: Task<Void, Never>?
    @ObservationIgnored private var generation: UInt64 = 0

    private func setTarget(_ next: Target, lease: FolderLease) {
        cancelWork()
        target = next
        self.lease = lease
        if rendered?.belongs(to: next.capture) != true || rendered?.leaseID != next.lease { rendered = nil }
        if quickPreview?.belongs(to: next.capture) != true || quickPreview?.leaseID != next.lease { quickPreview = nil }
        failure = nil
        ReviewTrace.record("target_published", id: next.traceID, capture: next.capture.filename, generation: next.navigation)
    }

    /// Called by the model at navigation commitment, before SwiftUI constructs the next body.
    func accept(_ capture: PhotoCapture?, in tab: ReviewTab, using media: MediaPipeline, isSteppingFit: Bool = false) {
        guard let capture else { suspend(); return }
        let next = Target(capture: capture, tabID: tab.id, lease: ObjectIdentifier(tab.lease),
                          navigation: tab.navigationGeneration, traceID: tab.navigationTraceID)
        guard target != next else { return }
        setTarget(next, lease: tab.lease)
        var original: ReviewImageRequest?
        if demand.wantsOriginal {
            let detail = reviewRequest(capture, representation: .detail, pixels: 8192, pairedJPEG: false)
            original = media.peekCachedInspectionRequest(for: detail) ?? detail.cachedInspectionRequest()
        }
        let plan = PreviewRequestPlan(capture: capture, demand: demand, knownOriginal: original)
        let request = isSteppingFit ? PreviewRequestPlan.browsingFit(for: plan.fit) : plan.primary
        ReviewTrace.$interaction.withValue(next.traceID) {
            load(request, quick: plan.quick, using: media, priority: .preview,
                 cachedFit: isSteppingFit ? plan.fit : nil)
        }
    }

    func configure(capture: PhotoCapture, in tab: ReviewTab, demand: PreviewRenditionDemand,
                   request: ReviewImageRequest, quick: ReviewImageRequest?, using media: MediaPipeline,
                   priority: ReviewImagePriority, isReference: Bool) {
        // An old view update must never replace a target already committed by a newer key event.
        guard tab.byID[capture.id] == capture,
              (isReference ? tab.pinned : tab.previewFocused) == capture else { return }
        self.demand = demand
        let leaseID = ObjectIdentifier(tab.lease)
        if target?.capture != capture || target?.lease != leaseID || target?.tabID != tab.id {
            setTarget(
                Target(capture: capture, tabID: tab.id, lease: leaseID,
                       navigation: tab.navigationGeneration, traceID: tab.navigationTraceID),
                lease: tab.lease)
        }
        ReviewTrace.$interaction.withValue(target?.traceID ?? 0) {
            load(request, quick: quick, using: media, priority: priority)
        }
    }

    private func load(_ preferred: ReviewImageRequest, quick quickRequest: ReviewImageRequest?,
                      using media: MediaPipeline, priority: ReviewImagePriority, cachedFit: ReviewImageRequest? = nil) {
        guard let target, let lease else { return }
        let alreadyLoaded = rendered?.request == preferred && rendered?.captureID == target.capture.id
        // A return visit can show the full Fit immediately without starting a larger decode.
        let request: ReviewImageRequest
        let cached: ReviewImage?
        if !alreadyLoaded, let cachedFit, cachedFit != preferred, let full = media.peekCachedImage(for: cachedFit) {
            request = cachedFit
            cached = full
        } else {
            request = preferred
            cached = alreadyLoaded ? nil : media.peekCachedImage(for: preferred)
        }
        if let cached {
            ReviewTrace.record("loader_memory_hit", id: target.traceID, capture: target.capture.filename)
            rendered = PreviewLoadedFrame(captureID: target.capture.id, request: request,
                                          image: cached, leaseID: target.lease)
        }
        let stamp = generation
        if primary != request {
            primaryWork?.cancel()
            primary = request
            failure = nil
            if !alreadyLoaded && cached == nil {
                primaryWork = Task(priority: .userInitiated) { [weak self] in
                    defer { withExtendedLifetime(lease) {} }
                    do {
                        let image = try await media.image(for: request, priority: priority)
                        guard let self, !Task.isCancelled, self.target == target, generation == stamp,
                              primary == request else { return }
                        rendered = PreviewLoadedFrame(captureID: target.capture.id, request: request,
                                                      image: image, leaseID: target.lease)
                        ReviewTrace.record("image_accepted", id: target.traceID, capture: target.capture.filename,
                                           generation: target.navigation)
                        primaryWork = nil
                    } catch is CancellationError {
                    } catch {
                        guard let self, !Task.isCancelled, self.target == target, generation == stamp,
                              primary == request else { return }
                        failure = (request, error.localizedDescription)
                        primaryWork = nil
                    }
                }
            }
        }
        if quick != quickRequest {
            quickWork?.cancel()
            quick = quickRequest
            if let quickRequest, rendered == nil {
                if let image = media.peekCachedThumbnail(for: quickRequest) {
                    quickPreview = PreviewLoadedFrame(captureID: target.capture.id, request: quickRequest,
                                                      image: image, leaseID: target.lease)
                } else {
                    quickWork = Task(priority: .userInitiated) { [weak self] in
                        defer { withExtendedLifetime(lease) {} }
                        guard let image = try? await media.image(for: quickRequest, priority: .preview),
                              let self, !Task.isCancelled, self.target == target, generation == stamp,
                              quick == quickRequest else { return }
                        quickPreview = PreviewLoadedFrame(captureID: target.capture.id, request: quickRequest,
                                                          image: image, leaseID: target.lease)
                        quickWork = nil
                    }
                }
            }
        }
    }

    func loadFallback(detail: ReviewImageRequest, preview: ReviewImageRequest,
                      using media: MediaPipeline, priority: ReviewImagePriority) {
        fallbackWork?.cancel()
        guard let target, let lease else { return }
        let stamp = generation
        fallbackWork = Task(priority: .userInitiated) { [weak self] in
            defer { withExtendedLifetime(lease) {} }
            guard let image = try? await media.image(for: preview, priority: priority),
                  let self, !Task.isCancelled, self.target == target, generation == stamp,
                  rendered?.request != detail, media.peekCachedImage(for: detail) == nil else { return }
            rendered = PreviewLoadedFrame(captureID: target.capture.id, request: preview,
                                          image: image, leaseID: target.lease)
            fallbackWork = nil
        }
    }

    func suspend() {
        cancelWork()
        target = nil
        lease = nil
        rendered = nil
        quickPreview = nil
        failure = nil
    }

    private func cancelWork() {
        generation &+= 1
        primaryWork?.cancel(); primaryWork = nil; primary = nil
        quickWork?.cancel(); quickWork = nil; quick = nil
        fallbackWork?.cancel(); fallbackWork = nil
    }

    isolated deinit { cancelWork() }
}
