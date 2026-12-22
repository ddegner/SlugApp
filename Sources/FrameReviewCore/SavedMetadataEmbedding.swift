import Foundation

public struct SavedMetadataEmbedding: Sendable {
    public struct Receipt: Sendable {
        public let capture: PhotoCapture
        public let original: PhotoFile
        public let updated: PhotoFile
        public let resolved: Bool
        public let retired: [UUID]
    }

    public struct Failure: Sendable {
        public enum Stage: Sendable { case check, write, receipt }
        public let stage: Stage
        public let index: Int
        public let file: URL
        public let uncertain: Bool
        public let message: String
    }

    public let verified: [Receipt]
    public let failure: Failure?
    public let stopped: Bool
    public var written: Int { verified.count { $0.updated != $0.original } }
}

extension CaptureMetadataWriter {
    /// A bad later member must not leave a half-embedded selection. A single
    /// image can go straight to the renderer unless an old receipt needs proof.
    public func embedSavedMetadata(
        _ captures: [PhotoCapture], format: MetadataEmbeddingFormat,
        blocked: [String: String] = [:], pending: Set<String> = [],
        stopped: @Sendable () -> Bool = { false },
        verified: @Sendable (SavedMetadataEmbedding.Receipt) async -> Void = { _ in }
    ) async -> SavedMetadataEmbedding {
        var receipts: [SavedMetadataEmbedding.Receipt] = []
        var members: [(PhotoFile, XMPVersion?)] = []
        func interrupted(_ error: any Error, _ stage: SavedMetadataEmbedding.Failure.Stage,
                         _ index: Int, _ url: URL) -> SavedMetadataEmbedding {
            let failure = error as? MetadataProjectionWriteFailure
            let uncertain = failure?.publication == .uncertain
            let cause = failure?.underlyingError ?? error
            if !uncertain, cause is CancellationError { return .init(verified: receipts, failure: nil, stopped: true) }
            let message = "\(url.lastPathComponent). " + (stage == .receipt ? "Image verified. Could not retire the earlier receipt. " : "")
                + cause.localizedDescription + (uncertain ? " Verify the file before writing again." : "")
            return .init(verified: receipts, failure: .init(stage: stage, index: index, file: url,
                         uncertain: uncertain, message: message), stopped: false)
        }
        for (index, capture) in captures.enumerated() {
            if stopped() || Task.isCancelled { return .init(verified: [], failure: nil, stopped: true) }
            let member = format.member(of: capture)
            do {
                guard let file = member else { throw XMPStoreError.sourceChanged }
                if let reason = blocked[capture.id] {
                    return .init(verified: [], failure: .init(stage: .check, index: index, file: file.url, uncertain: false,
                                 message: "\(capture.filename). \(reason)"), stopped: false)
                }
                let group = captures.count > 1
                let version = group || pending.contains(capture.id)
                    ? try await store.checkSavedEmbedding(in: file, capture: capture, render: group) : nil
                members.append((file, version))
            } catch { return interrupted(error, .check, index, member?.url ?? capture.primary.url) }
        }
        if !stopped(), !Task.isCancelled { await observe(.preparingImages) }
        for (index, capture) in captures.enumerated() {
            if stopped() || Task.isCancelled { return .init(verified: receipts, failure: nil, stopped: true) }
            let (file, version) = members[index]
            let updated: PhotoFile
            do {
                updated = try await exchange(file, capture: capture) { staged in
                    try await images.embedSavedMetadata(to: file, capture: capture, recordingChanges: changes,
                                                        expectedSidecar: version, willExchange: staged)
                }
            } catch { return interrupted(error, .write, index, file.url) }
            var resolved = !pending.contains(capture.id)
            var retired: [UUID] = []
            var bookkeeping: (any Error)?
            if !resolved, let version {
                do {
                    if try await store.read(capture.sidecar).version == version {
                        (resolved, retired) = try await journal.retireVerifiedProjections(
                            for: capture, from: file, to: updated, in: folder, at: version, requiresReceipt: false
                        )
                    }
                } catch { bookkeeping = error }
            }
            let receipt = SavedMetadataEmbedding.Receipt(capture: capture, original: file, updated: updated,
                                                         resolved: resolved, retired: retired)
            receipts.append(receipt)
            await verified(receipt)
            if let bookkeeping { return interrupted(bookkeeping, .receipt, index, file.url) }
        }
        return .init(verified: receipts, failure: nil, stopped: stopped() || Task.isCancelled)
    }
}
