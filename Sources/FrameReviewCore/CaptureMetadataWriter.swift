import Foundation
import os

/// A folder scan can recognize a staged revision while the writer exchanges it.
public final class MetadataExchange: Sendable {
    private let candidate = OSAllocatedUnfairLock(initialState: Optional<StagedMetadataEmbedding>.none)
    public init() {}
    public var staged: StagedMetadataEmbedding? { candidate.withLock { $0 } }
    public func record(_ value: StagedMetadataEmbedding) { candidate.withLock { $0 = value } }
}

/// Only needed while the photographer can correct this session's edit.
public struct PendingMetadataEmbedding: Sendable {
    public let id: UUID
    public let folder: URL
    public private(set) var captureID: String
    public var expectedImages: [PhotoFile]
    public var remaining: [CaptureMetadataProjection]
    public let imageOnly: Bool
    // A rendered recipe can carry Creator or translations outside its patch.
    // A retry still settles the fields requested by the original command.
    public internal(set) var requestedEdit: MetadataProjectionRecipe?

    public mutating func followRegroupedPhoto(_ photo: PhotoCapture) {
        if expectedImages == photo.files.filter({ $0.kind.isImage }) { captureID = photo.id }
    }

    /// Follow only a verified restoration of the revision this retry expected.
    /// The original sidecar digest still has to match at publication.
    public mutating func rebind(_ expected: PhotoFile, to restored: PhotoFile) {
        guard expected.url == restored.url, expected.kind == restored.kind else { return }
        if let index = expectedImages.firstIndex(of: expected) { expectedImages[index] = restored }
        for index in remaining.indices {
            let projection = remaining[index]
            let version = projection.sidecarVersion
            if projection.image == expected {
                remaining[index] = .init(image: restored, sidecar: projection.sidecar, sidecarVersion: version, recipe: projection.recipe)
            } else if projection.sidecar == expected.url, version.inode == expected.inode, let inode = restored.inode {
                let rebound = XMPVersion(digest: version.digest, device: version.device, inode: inode)
                remaining[index] = .init(image: projection.image, sidecar: projection.sidecar, sidecarVersion: rebound, recipe: projection.recipe)
            }
        }
    }
}

public struct MetadataProjectionFailure: LocalizedError {
    public let file: URL
    public let detail: String
    public let record: PendingMetadataEmbedding
    public let outcome: OperationOutcome
    public let canRetry: Bool
    let verified: [URL]
    public var errorDescription: String? { "\(file.lastPathComponent). \(detail)" }
}

extension CaptureMetadataSidecarResult {
    /// Only advance the reviewed revision or the predecessor seen by the writer.
    public func publishingSidecar(in current: PhotoCapture, reviewed: PhotoCapture) -> PhotoCapture {
        guard let sidecarFile else { return current }
        let old = current == reviewed ? reviewed.files.first(where: { $0.kind == .xmp }) : previousSidecar
        return current.publishingSidecar(sidecarFile, replacing: old)
    }
}

/// A command may publish its sidecar before the last image has finished. The
/// caller can display that revision immediately. Only the writer decides which
/// images are still required and when a publication is uncertain.
public struct CaptureMetadataWriter: Sendable {
    public enum Event: Sendable {
        case sidecar(PhotoCapture, CaptureMetadataSidecarResult)
        case preparingImages
        case exchanging(MetadataExchange)
        case finished(MetadataExchange, PhotoCapture, PhotoFile, PhotoFile?)
    }

    let store: XMPStore
    let images: XMPStore
    let folder: URL
    let changes: MetadataChangeRecorder?
    let observe: @Sendable (Event) async -> Void

    public init(store: XMPStore, images: XMPStore, folder: URL,
                recordingChanges: MetadataChangeRecorder? = nil, observe: @escaping @Sendable (Event) async -> Void = { _ in }) {
        self.store = store
        self.images = images
        self.folder = folder
        changes = recordingChanges
        self.observe = observe
    }

    public func commit(
        _ plan: CaptureMetadataWritePlan, for capture: PhotoCapture, jobID: UUID,
        stopped: @Sendable () -> Bool = { false }
    ) async throws -> (result: CaptureMetadataSidecarResult, pending: PendingMetadataEmbedding?) {
        func pending(_ projections: [CaptureMetadataProjection], imageOnly: Bool = false) -> PendingMetadataEmbedding {
            PendingMetadataEmbedding(id: jobID, folder: folder, captureID: capture.id,
                                     expectedImages: capture.files.filter { $0.kind.isImage },
                                     remaining: projections, imageOnly: imageOnly)
        }
        switch plan.mode {
        case .verifyImageOnly:
            try await store.validate(plan)
            return (try plan.imageResult(nil, for: capture, original: capture), nil)
        case .embedImages(let projections):
            let (updated, snapshot) = try await embed(pending(projections, imageOnly: true), for: capture,
                                                      preferred: plan.authoritativeImage, stopped: stopped)
            return (try plan.imageResult(snapshot, for: updated, original: capture), nil)
        case .sidecar:
            let commit = try await store.applyCaptureSidecar(plan, recordingChanges: changes)
            if let sidecar = commit.sidecarFile, sidecar != capture.files.first(where: { $0.kind == .xmp }) {
                await observe(.sidecar(capture, commit))
            }
            return (commit, commit.projections.isEmpty ? nil : pending(commit.projections))
        }
    }

    func embed(
        _ original: PendingMetadataEmbedding, for capture: PhotoCapture, preferred: URL? = nil,
        stopped: @Sendable () -> Bool = { false }
    ) async throws -> (PhotoCapture, XMPSnapshot?) {
        var current = capture
        var snapshot: XMPSnapshot?
        var verified: [URL] = []
        await observe(.preparingImages)
        for projection in original.remaining {
            let file = projection.image
            do {
                try Task.checkCancellation()
                if stopped() { throw CancellationError() }
                let latest = current
                let (value, updated) = try await exchange(file, capture: latest) { staged in
                    try await images.writeProjection(projection, capture: latest, recordingChanges: changes, willExchange: staged)
                }
                if snapshot == nil || file.url == preferred { snapshot = value }
                current = latest.replacingFile(file, with: updated)
                verified.append(file.url)
            } catch {
                let failure = error as? MetadataProjectionWriteFailure
                let reason = failure?.underlyingError ?? error
                let state: OperationOutcome = failure?.publication == .uncertain ? .uncertain :
                    (reason is CancellationError ? .unattempted : .failed)
                let context = original.imageOnly ? "" : "\(MetadataReadOrder.Source.sidecar.title) saved. "
                let detail = context + (state == .unattempted ? "Embedding stopped." : reason.localizedDescription)
                var record = original
                record.expectedImages = current.files.filter { $0.kind.isImage }
                record.remaining.removeFirst(verified.count)
                let error = reason as? XMPStoreError
                let canRetry = state == .failed && !record.imageOnly && error != .sourceChanged && error != .conflict
                throw MetadataProjectionFailure(file: file.url, detail: detail, record: record, outcome: state,
                                                canRetry: canRetry, verified: verified)
            }
        }
        return (current, snapshot)
    }

    func exchange<Value: Sendable>(
        _ file: PhotoFile, capture: PhotoCapture,
        operation: (@escaping @Sendable (StagedMetadataEmbedding) -> Void) async throws -> (Value, PhotoFile)
    ) async throws -> (Value, PhotoFile) {
        let exchange = MetadataExchange()
        await observe(.exchanging(exchange))
        do {
            let (value, updated) = try await operation(exchange.record)
            await observe(.finished(exchange, capture, file, updated))
            return (value, updated)
        } catch {
            await observe(.finished(exchange, capture, file, nil))
            throw error
        }
    }
}
