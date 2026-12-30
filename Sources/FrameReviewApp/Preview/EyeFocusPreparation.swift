import CoreGraphics
import Foundation
import FrameReviewCore

/// The exact pixels used by both speculative detection and the command. A paired
/// JPEG can have a different crop, so only the primary file can supply an anchor.
struct EyeFocusInput: Sendable {
    struct Key: Equatable {
        let captureID: PhotoCapture.ID
        let leaseID: ObjectIdentifier
        let request: ReviewImageRequest
        let serverGeneration: UUID?
    }

    let key: Key
    let image: CGImage?
    let lease: FolderLease
    private let source: PhotoFile

    init(capture: PhotoCapture, lease: FolderLease, rendered: PreviewLoadedFrame?, serverGeneration: UUID? = nil) {
        self.lease = lease
        source = capture.primary
        let leaseID = ObjectIdentifier(lease)
        let request: ReviewImageRequest
        if let rendered, rendered.leaseID == leaseID, rendered.belongs(to: capture),
           rendered.request.url == capture.primary.url, rendered.request.representation != .thumbnail,
           rendered.image.cameraFrame == nil {
            request = rendered.request
            image = rendered.image.image
        } else {
            request = reviewRequest(capture, representation: .fit, pixels: 1536, pairedJPEG: false)
            image = nil
        }
        key = Key(captureID: capture.id, leaseID: leaseID, request: request, serverGeneration: serverGeneration)
    }

    @MainActor func sourceIsCurrent(on server: ServerReview?) async -> Bool {
        guard !source.url.isFileURL else { return await localFileIsCurrent() }
        guard let server, server.connected, !server.loading, server.workspace?.serverReview === server,
              server.generation == key.serverGeneration, server.tab.lease === lease else { return false }
        guard let current = server.tab.byID[key.captureID], current.primary == source else { return false }
        return key.request.matches(current.imageIdentity)
    }

    @concurrent private func localFileIsCurrent() async -> Bool {
        defer { withExtendedLifetime(lease) {} }
        return source.isCurrent()
    }
}

@MainActor
final class EyeFocusPreparation {
    typealias Detector = @Sendable (CGImage) async throws -> CGPoint?

    private let detect: Detector
    private(set) var prepared: (key: EyeFocusInput.Key, task: Task<CGPoint?, Error>)?

    init(detect: @escaping Detector = EyeFocusDetector.locate) {
        self.detect = detect
    }

    /// A completed task retains only the point (including a successful no-eye result).
    func prepare(_ input: EyeFocusInput, using media: MediaPipeline) {
        guard prepared?.key != input.key else { return }
        cancel()
        let task = Task(priority: .utility) { [weak self, detect] in
            // The shortcut may have claimed the task before its first turn.
            let priority: ReviewImagePriority = self?.prepared?.key == input.key ? .prefetch : .preview
            return try await Self.locate(input, using: media, priority: priority, detect: detect)
        }
        prepared = (input.key, task)
    }

    func locate(_ input: EyeFocusInput, using media: MediaPipeline, server: ServerReview? = nil) async throws -> CGPoint? {
        let point = try await preparedOrForegroundPoint(for: input, using: media)
        let current = await input.sourceIsCurrent(on: server)
        try Task.checkCancellation()
        guard current else { throw ReviewMediaError.imageUnavailable }
        return point
    }

    private func preparedOrForegroundPoint(for input: EyeFocusInput, using media: MediaPipeline) async throws -> CGPoint? {
        try Task.checkCancellation()
        if let prepared, prepared.key == input.key {
            // The command now owns this work, even if Fit upgrades while Vision runs.
            self.prepared = nil
            do {
                let point = try await withTaskCancellationHandler {
                    if input.image == nil { await media.prioritizeSample(for: input.key.request) }
                    return try await prepared.task.value
                } onCancel: {
                    prepared.task.cancel()
                }
                try Task.checkCancellation()
                return point
            } catch {
                // Pressure or a speculative failure must not disable the explicit command.
                try Task.checkCancellation()
            }
        }
        return try await Self.locate(input, using: media, priority: .preview, detect: detect)
    }

    func cancel() {
        prepared?.task.cancel()
        prepared = nil
    }

    isolated deinit { cancel() }

    @concurrent private static func locate(
        _ input: EyeFocusInput, using media: MediaPipeline, priority: ReviewImagePriority, detect: Detector
    ) async throws -> CGPoint? {
        defer { withExtendedLifetime(input.lease) {} }
        try Task.checkCancellation()
        let pixels: CGImage
        if let image = input.image {
            pixels = image
        } else {
            pixels = try await media.image(for: input.key.request, priority: priority, cacheResult: false).image
        }
        try Task.checkCancellation()
        let point = try await detect(pixels)
        try Task.checkCancellation()
        return point
    }
}
