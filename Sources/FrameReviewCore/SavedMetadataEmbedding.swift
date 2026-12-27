import Foundation

extension CaptureMetadataWriter {
    /// Retry only the original, unpublished images. Each exchange checks the
    /// recorded sidecar version, still-owed fields, uncertainty blocks and image group before replacing any bytes.
    public func retry(
        _ record: PendingMetadataEmbedding, for capture: PhotoCapture, jobID: UUID,
        issues: [URL: MetadataWriteIssue], allowed: Bool = true,
        failed: @Sendable (MetadataProjectionFailure) async -> Void
    ) async -> MetadataBatch.Result {
        let edit = record.requestedEdit ?? record.remaining.first?.recipe
        let urls = record.remaining.map(\.image.url)
        let outcome: MetadataBatch.Outcome
        do {
            guard allowed, folder == record.folder,
                  record.canRetry(for: capture, sidecarVersion: nil, in: issues) else { throw XMPStoreError.sourceChanged }
            let version = try await store.readReviewSidecar(for: capture).version
            guard record.remaining.allSatisfy({ $0.sidecarVersion == version }) else { throw XMPStoreError.conflict }
            let (updated, _) = try await embed(record, for: capture)
            outcome = .init(capture, updated == capture ? .unchanged : .saved, files: urls.map { ($0, .verified) }, edit: edit)
        } catch let failure as MetadataProjectionFailure {
            await failed(failure)
            outcome = .init(capture, failure: failure, edit: edit)
        } catch {
            outcome = .init(capture, .conflict, error.localizedDescription, files: urls.map { ($0, .unattempted) }, edit: edit)
        }
        return .init(jobID: jobID, outcomes: [outcome], stopped: outcome.status == .unwritten)
    }

    /// Check the complete selection before starting a manual embed.
    public func embedSavedMetadata(
        _ captures: [PhotoCapture], format: MetadataEmbeddingFormat, jobID: UUID,
        blocked: [String: String] = [:],
        stopped: @Sendable () -> Bool = { false },
        verified: @Sendable (PhotoCapture, PhotoFile, PhotoFile) async -> Void
    ) async -> MetadataBatch.Result {
        let files = captures.map { format.member(of: $0) }
        var outcomes = captures.enumerated().map { index, capture in
            MetadataBatch.Outcome(capture, .unwritten, files: [(files[index]?.url ?? capture.primary.url, .unattempted)])
        }
        var versions: [XMPVersion?] = []
        func finish(stopped: Bool = false) -> MetadataBatch.Result {
            .init(jobID: jobID, outcomes: outcomes, stopped: stopped)
        }
        for (index, capture) in captures.enumerated() {
            if stopped() || Task.isCancelled { return finish(stopped: true) }
            let url = files[index]?.url ?? capture.primary.url
            do {
                guard let file = files[index] else { throw XMPStoreError.sourceChanged }
                if let reason = blocked[capture.id] {
                    outcomes[index] = .init(capture, .failed, reason, files: [(url, .unattempted)])
                    return finish()
                }
                let version = captures.count > 1 ? try await store.checkSavedEmbedding(in: file, capture: capture) : nil
                versions.append(version)
            } catch is CancellationError { return finish(stopped: true) }
            catch {
                outcomes[index] = .init(capture, .failed, error.localizedDescription, files: [(url, .unattempted)])
                return finish()
            }
        }
        if !stopped(), !Task.isCancelled { await observe(.preparingImages) }
        for (index, capture) in captures.enumerated() {
            guard !stopped(), !Task.isCancelled, let file = files[index] else { return finish(stopped: true) }
            let version = versions[index]
            do {
                let (edit, updated) = try await exchange(file, capture: capture) { staged in
                    try await images.embedSavedMetadata(to: file, capture: capture, recordingChanges: changes,
                                                        expectedSidecar: version, willExchange: staged)
                }
                outcomes[index] = .init(capture, file == updated ? .unchanged : .saved, files: [(file.url, .verified)], edit: edit)
                await verified(capture, file, updated)
            } catch {
                let failure = error as? MetadataProjectionWriteFailure
                let uncertain = failure?.publication == .uncertain
                let cause = failure?.underlyingError ?? error
                if !uncertain, cause is CancellationError { return finish(stopped: true) }
                let message = cause.localizedDescription + (uncertain ? " Check the file before writing again." : "")
                outcomes[index] = .init(capture, uncertain ? .uncertain : .failed, message,
                                        files: [(file.url, uncertain ? .uncertain : .failed)])
                return finish()
            }
        }
        return finish(stopped: stopped() || Task.isCancelled)
    }
}
