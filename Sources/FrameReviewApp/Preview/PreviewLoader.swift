import Foundation
import FrameReviewCore
import Observation

@MainActor @Observable
final class PreviewLoader {
    private struct Target: Equatable {
        let image: PhotoCapture.ImageIdentity
        let tabID: UUID
        let lease: ObjectIdentifier
        let navigation: UInt64
        let traceID: UInt64

        var captureID: String { image.id }
        var filename: String { image.primary.url.lastPathComponent }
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
        // An unsupported original can display a worker preview of its pair.
        if target?.image != next.image, rendered?.request.requestsRemoteOriginal == true,
           rendered?.image.isNativeResolution == false { rendered = nil }
        target = next
        self.lease = lease
        if rendered?.belongs(to: next.image) != true || rendered?.leaseID != next.lease { rendered = nil }
        if quickPreview?.belongs(to: next.image) != true || quickPreview?.leaseID != next.lease { quickPreview = nil }
        failure = nil
        ReviewTrace.record("target_published", id: next.traceID, capture: next.filename, generation: next.navigation)
    }

    private func publishRendered(_ frame: PreviewLoadedFrame) {
        rendered = frame
        cancelQuick()
        quickPreview = nil
        cancelFallback()
    }

    /// Called by the model at navigation commitment, before SwiftUI constructs the next body.
    func accept(_ capture: PhotoCapture?, in tab: ReviewTab, using media: MediaPipeline, fitMode: PreviewFitMode = .full) {
        guard let capture else { suspend(); return }
        let next = Target(image: capture.imageIdentity, tabID: tab.id, lease: ObjectIdentifier(tab.lease),
                          navigation: tab.navigationGeneration, traceID: tab.navigationTraceID)
        guard target != next else { return }
        setTarget(next, lease: tab.lease)
        demand.fitMode = fitMode
        var original: ReviewImageRequest?
        if demand.wantsOriginal {
            let detail = PreviewRequestPlan.detailRequest(for: capture)
            original = PreviewRequestPlan.cachedOriginal(for: detail, in: media)
        }
        let plan = PreviewRequestPlan(capture: capture, demand: demand, knownOriginal: original)
        ReviewTrace.$interaction.withValue(next.traceID) {
            load(plan.primary, quick: plan.quick, using: media, priority: .preview,
                 cachedFit: fitMode == .browsing ? plan.fit : nil)
        }
    }

    func configure(capture: PhotoCapture, in tab: ReviewTab, demand: PreviewRenditionDemand,
                   request: ReviewImageRequest, quick: ReviewImageRequest?, using media: MediaPipeline,
                   priority: ReviewImagePriority, isReference: Bool) {
        // An old view update must never replace a target already committed by a newer key event.
        let image = capture.imageIdentity
        guard tab.byID[capture.id]?.imageIdentity == image,
              (isReference ? tab.pinned : tab.previewFocused)?.imageIdentity == image else { return }
        // Compare and inspection should never inherit a pending Fit delay.
        if self.demand.fitMode == .progressive && demand.fitMode != .progressive { cancelWork() }
        self.demand = demand
        let leaseID = ObjectIdentifier(tab.lease)
        if target?.image != image || target?.lease != leaseID || target?.tabID != tab.id {
            setTarget(
                Target(image: image, tabID: tab.id, lease: leaseID,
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
        let alreadyLoaded = rendered?.request == preferred && rendered?.captureID == target.captureID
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
            ReviewTrace.record("loader_memory_hit", id: target.traceID, capture: target.filename)
            publishRendered(PreviewLoadedFrame(captureID: target.captureID, request: request,
                                               image: cached, leaseID: target.lease))
        }
        let stamp = generation
        if primary != request {
            primaryWork?.cancel()
            primaryWork = nil
            cancelFallback()
            primary = request
            failure = nil
            if !alreadyLoaded && cached == nil {
                let interim = demand.fitMode.interimFit(for: request)
                if let interim, let image = media.peekCachedImage(for: interim) {
                    publishRendered(PreviewLoadedFrame(captureID: target.captureID, request: interim,
                                                       image: image, leaseID: target.lease))
                }
                primaryWork = Task(priority: .userInitiated) { [weak self] in
                    defer { withExtendedLifetime(lease) {} }
                    do {
                        // Start the pause with useful pixels on screen. Moving on cancels
                        // this task. A missing browsing image goes straight to full Fit.
                        if let interim {
                            if self?.rendered?.request != interim,
                               let image = try? await media.image(for: interim, priority: priority) {
                                guard !Task.isCancelled, self?.target == target, self?.generation == stamp else { return }
                                self?.publishRendered(PreviewLoadedFrame(captureID: target.captureID, request: interim,
                                                                       image: image, leaseID: target.lease))
                            }
                            if self?.rendered?.request == interim, media.peekCachedImage(for: request) == nil {
                                try await Task.sleep(for: PreviewRequestPlan.remoteFitDelay)
                            }
                        }
                        try Task.checkCancellation()
                        let image = try await media.image(for: request, priority: priority)
                        guard let self, !Task.isCancelled, self.target == target, generation == stamp,
                              primary == request else { return }
                        publishRendered(PreviewLoadedFrame(captureID: target.captureID, request: request,
                                                           image: image, leaseID: target.lease))
                        ReviewTrace.record("image_accepted", id: target.traceID, capture: target.filename,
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
        let desiredQuick = rendered == nil ? quickRequest : nil
        if quick != desiredQuick {
            cancelQuick()
            quick = desiredQuick
            if let quickRequest = desiredQuick {
                if let image = media.peekCachedThumbnail(for: quickRequest) {
                    quickPreview = PreviewLoadedFrame(captureID: target.captureID, request: quickRequest,
                                                      image: image, leaseID: target.lease)
                } else {
                    quickWork = Task(priority: .userInitiated) { [weak self] in
                        defer { withExtendedLifetime(lease) {} }
                        let show: @MainActor @Sendable (ReviewImage) -> Void = { [weak self] image in
                            guard let self, self.target == target, generation == stamp,
                                  quick == quickRequest, rendered == nil else { return }
                            quickPreview = PreviewLoadedFrame(captureID: target.captureID, request: quickRequest,
                                                              image: image, leaseID: target.lease)
                        }
                        let image = try? await media.displayImage(for: quickRequest, priority: .preview, showInterim: show)
                        guard let image, !Task.isCancelled else { return }
                        show(image)
                        self?.quickWork = nil
                    }
                }
            }
        }
    }

    func loadFallback(detail: ReviewImageRequest, preview: ReviewImageRequest,
                      using media: MediaPipeline, priority: ReviewImagePriority) {
        cancelFallback()
        guard let target, let lease, primary == detail else { return }
        let stamp = generation
        fallbackWork = Task(priority: .userInitiated) { [weak self] in
            defer { withExtendedLifetime(lease) {} }
            guard let image = try? await media.image(for: preview, priority: priority),
                  let self, !Task.isCancelled, self.target == target, generation == stamp,
                  primary == detail, rendered?.request != detail, media.peekCachedImage(for: detail) == nil else { return }
            rendered = PreviewLoadedFrame(captureID: target.captureID, request: preview,
                                          image: image, leaseID: target.lease)
            cancelQuick()
            quickPreview = nil
            fallbackWork = nil
        }
    }

    func cancelFallback() {
        fallbackWork?.cancel()
        fallbackWork = nil
    }

    func suspend() {
        cancelWork()
        target = nil
        lease = nil
        rendered = nil
        quickPreview = nil
        failure = nil
    }

    private func cancelQuick() {
        quickWork?.cancel()
        quickWork = nil
        quick = nil
    }

    private func cancelWork() {
        generation &+= 1
        primaryWork?.cancel(); primaryWork = nil; primary = nil
        cancelQuick()
        cancelFallback()
    }

    isolated deinit { cancelWork() }
}
