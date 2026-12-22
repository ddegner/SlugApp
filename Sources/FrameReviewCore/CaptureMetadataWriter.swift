import Foundation
import os

/// A folder scan can recognize a staged revision while the writer exchanges it.
public final class MetadataExchange: Sendable {
    private let candidate = OSAllocatedUnfairLock(initialState: Optional<StagedMetadataEmbedding>.none)
    public init() {}
    public var staged: StagedMetadataEmbedding? { candidate.withLock { $0 } }
    public func record(_ value: StagedMetadataEmbedding) { candidate.withLock { $0 = value } }
}

public struct MetadataProjectionOutcome: Sendable {
    public let capture: PhotoCapture
    public let failure: Failure?
    public var problem: String? { failure?.errorDescription }

    public struct Failure: LocalizedError {
        public let file: URL
        public let detail: String
        public let record: PendingMetadataEmbedding
        public let stopped: Bool
        public var uncertain: Bool { record.uncertain.contains(file) }
        public var errorDescription: String? { "\(file.lastPathComponent). \(detail)" }
    }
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
    /// Image publication was verified individually. The effective metadata
    /// across the capture could not be established after the last exchange.
    struct ReadbackFailure: LocalizedError {
        let underlyingError: any Error
        var errorDescription: String? {
            "Images written. Couldn’t confirm the resulting metadata. " + underlyingError.localizedDescription
        }
    }

    public enum Event: Sendable {
        case sidecar(PhotoCapture, CaptureMetadataSidecarResult)
        case preparingImages
        case exchanging(MetadataExchange)
        case finished(MetadataExchange, PhotoCapture, PhotoFile, PhotoFile?)
        case verified(String, CaptureMetadataProjection)
    }

    let store: XMPStore
    let images: XMPStore
    let journal: MetadataEmbeddingJournal
    let folder: URL
    let changes: MetadataChangeRecorder?
    let observe: @Sendable (Event) async -> Void
    private var recordsIndividualWrites: Bool { changes?.batch == nil }

    public init(store: XMPStore, images: XMPStore, journal: MetadataEmbeddingJournal, folder: URL,
                recordingChanges: MetadataChangeRecorder? = nil, observe: @escaping @Sendable (Event) async -> Void = { _ in }) {
        self.store = store
        self.images = images
        self.journal = journal
        self.folder = folder
        changes = recordingChanges
        self.observe = observe
    }

    public func commit(
        _ plan: CaptureMetadataWritePlan, for capture: PhotoCapture, jobID: UUID, writtenDraftValue: XMPMetadata? = nil,
        stopped: @Sendable () -> Bool = { false }
    ) async throws -> (result: CaptureMetadataSidecarResult, pending: PendingMetadataEmbedding?) {
        @Sendable func pending(_ projections: [CaptureMetadataProjection], imageOnly: Bool = false) -> PendingMetadataEmbedding {
            PendingMetadataEmbedding(id: jobID, folder: folder, captureID: capture.id,
                                     previousSidecarVersion: plan.expectedVersion,
                                     expectedImages: capture.files.filter { $0.kind.isImage }, remaining: projections,
                                     imageOnly: imageOnly ? true : nil,
                                     editorialDraft: imageOnly ? writtenDraftValue.map {
                                         .init(source: capture.primary, writtenValue: $0)
                                     } : nil)
        }
        switch plan.mode {
        case .verifyImageOnly:
            return (try await store.readVerifiedImageOnlySave(plan, capture: capture, original: capture), nil)
        case .embedImages(let projections):
            let record = pending(projections, imageOnly: true)
            if recordsIndividualWrites { try await journal.checkpoint(record) }
            let outcome = await embed(record, for: capture, stopped: stopped)
            if let failure = outcome.failure { throw failure }
            do {
                return (try await store.readVerifiedImageOnlySave(plan, capture: outcome.capture, original: capture), nil)
            } catch {
                throw ReadbackFailure(underlyingError: error)
            }
        case .sidecar:
            do {
                let commit = try await store.applyCaptureSidecar(plan, recordingChanges: changes) { projections in
                    if recordsIndividualWrites { try journal.save(pending(projections)) }
                }
                if let sidecar = commit.sidecarFile, sidecar != capture.files.first(where: { $0.kind == .xmp }) {
                    await observe(.sidecar(capture, commit))
                }
                return (commit, commit.projections.isEmpty ? nil : pending(commit.projections))
            } catch let failure as XMPSidecarWriteFailure {
                if recordsIndividualWrites, failure.publication == .notPublished { try? await journal.retire([jobID]) }
                throw failure
            }
        }
    }

    public func embed(
        _ original: PendingMetadataEmbedding?, for capture: PhotoCapture, stopped: @Sendable () -> Bool = { false }
    ) async -> MetadataProjectionOutcome {
        guard var record = original else { return .init(capture: capture, failure: nil) }
        var current = capture
        record.lastFailure = nil
        let imageOnly = record.imageOnly == true
        await observe(.preparingImages)
        for projection in record.remaining {
            let file = projection.image
            let latest = current
            let intended = OSAllocatedUnfairLock(initialState: Optional<XMPVersion>.none)
            var problem: String?
            var interrupted = false
            do {
                try Task.checkCancellation()
                if stopped() { throw CancellationError() }
                guard !record.uncertain.contains(file.url) else { throw XMPStoreError.conflict }
                let beforeExchange: (@Sendable (XMPVersion) throws -> Void)?
                if imageOnly, recordsIndividualWrites {
                    let previous = record
                    beforeExchange = { version in
                        var staged = previous
                        staged.intendedImageVersions = [file.url: version]
                        try journal.save(staged)
                        intended.withLock { $0 = version }
                    }
                } else {
                    beforeExchange = nil
                }
                let updated = try await exchange(file, capture: latest) { staged in
                    try await images.applyCaptureProjection(projection, capture: latest, recordingChanges: changes,
                                                            willExchange: staged, recordIntendedImageVersion: beforeExchange)
                }
                current = latest.replacingFile(file, with: updated)
                record.expectedImages = current.files.filter { $0.kind.isImage }
                record.remaining.removeFirst()
                record.intendedImageVersions = nil
                await observe(.verified(capture.id, projection))
            } catch {
                if let version = intended.withLock({ $0 }) { record.intendedImageVersions = [file.url: version] }
                let failure = error as? MetadataProjectionWriteFailure
                if failure?.publication == .uncertain { record.uncertain.insert(file.url) }
                let context = imageOnly ? "" : "XMP sidecar saved. "
                let reason = failure?.underlyingError ?? error
                interrupted = reason is CancellationError && !record.uncertain.contains(file.url)
                problem = context + (interrupted ? "Embedding stopped." : reason.localizedDescription)
                record.lastFailure = problem
            }
            if recordsIndividualWrites, record.editorialDraft == nil || !record.remaining.isEmpty {
                do { try await journal.checkpoint(record) }
                catch {
                    record.uncertain.insert(file.url)
                    interrupted = false
                    problem = "Could not record the embedding result. \(error.localizedDescription)"
                }
            }
            if let problem {
                return .init(capture: current, failure: .init(file: file.url, detail: problem, record: record, stopped: interrupted))
            }
        }
        return .init(capture: current, failure: nil)
    }

    func exchange(
        _ file: PhotoFile, capture: PhotoCapture,
        operation: (@escaping @Sendable (StagedMetadataEmbedding) -> Void) async throws -> PhotoFile
    ) async throws -> PhotoFile {
        let exchange = MetadataExchange()
        await observe(.exchanging(exchange))
        do {
            let updated = try await operation(exchange.record)
            await observe(.finished(exchange, capture, file, updated))
            return updated
        } catch {
            await observe(.finished(exchange, capture, file, nil))
            throw error
        }
    }
}
