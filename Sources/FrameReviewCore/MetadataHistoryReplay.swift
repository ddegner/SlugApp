import Foundation

public struct MetadataReplayFailure: LocalizedError {
    public let verified: [MetadataFileChange]
    public let stopped: Bool
    public let reason: String
    public let affected: URL?
    public let unattempted: [URL]
    public let uncertain: Bool
    public let preflight: Bool
    public let cause: (any Error)?
    public var errorDescription: String? { reason }

    public init(verified: [MetadataFileChange], stopped: Bool, reason: String, affected: URL? = nil,
                unattempted: [URL] = [], uncertain: Bool = false, preflight: Bool = false, cause: (any Error)? = nil) {
        self.verified = verified
        self.stopped = stopped
        self.reason = reason
        self.affected = affected
        self.unattempted = unattempted
        self.uncertain = uncertain
        self.preflight = preflight
        self.cause = cause
    }
}

extension XMPStore {
    public enum ReplayEvent: Sendable {
        case exchanging(MetadataExchange)
        case finished(MetadataExchange, PhotoFile?, PhotoFile?)
        case verified(URL, PhotoFile?, [FileLocationReceipt.Restoration], PhotoFile?, String?, Int)
    }

    /// Only verified writes can be reversed. Keep receipts in their original
    /// order so either direction can use the same history after an interruption.
    public func replayHistory(
        _ original: [MetadataFileChange], captures snapshots: [PhotoCapture], direction: ReviewHistoryDirection,
        observe: @Sendable (ReplayEvent) async -> Void = { _ in }
    ) async throws -> [MetadataFileChange] {
        let sequence = direction == .undo ? Array(original.indices.reversed()) : Array(original.indices)
        var files = original
        let changesByFile = Dictionary(grouping: sequence) { files[$0].url }
        // A single file is checked by restoreHistoryChange itself. For a file written twice
        // by one action, the intervening versions are checked in execution order.
        var expectedFiles: [URL: MetadataFileChange.State] = [:]
        var captures = snapshots
        var captureByFile: [URL: Int] = [:]
        var affected: URL?
        func interruption(_ error: any Error, completed: Int, preflight: Bool = false) -> MetadataReplayFailure {
            let failure = error as? XMPSidecarWriteFailure
            let uncertain = failure?.publication == .uncertain
            let stopped = !uncertain && (failure?.underlyingError ?? error) is CancellationError
            let detail = stopped ? "Stopped." : error.localizedDescription
            let remaining = sequence.dropFirst(completed + (stopped || preflight ? 0 : 1))
            return .init(verified: sequence.prefix(completed).sorted().map { files[$0] },
                         stopped: stopped, reason: "\(completed) of \(sequence.count) metadata writes completed. \(detail)",
                         affected: affected, unattempted: remaining.map { files[$0].url },
                         uncertain: uncertain, preflight: preflight, cause: error)
        }
        do {
            for index in sequence where expectedFiles[files[index].url] == nil {
                let change = files[index]
                affected = change.url
                try Task.checkCancellation()
                if changesByFile.count > 1 { try validateHistoryChange(change, direction: direction) }
                expectedFiles[change.url] = change.source(for: direction)
            }
            for (index, capture) in captures.enumerated() {
                for url in Set(capture.files.map(\.url) + [capture.reviewSidecar].compactMap { $0 }) {
                    captureByFile[url] = index
                    if let expected = expectedFiles[url] {
                        captures[index] = captures[index].restoringMetadataFile(
                            expected.file, replacing: capture.files.first { $0.url == url }
                        )
                    }
                }
            }
            // A sidecar replay checks both its own version and the associated images
            // at publication. Check the rest of a multi-file edit before changing any member.
            if changesByFile.count > 1 || captures.contains(where: { expectedFiles[$0.sidecar] == nil }) {
                if let changed = try PhotoLibrary.firstChangedHistoryCapture(captures) {
                    affected = changed.primary.url
                    throw XMPStoreError.sourceChanged
                }
            }
        } catch {
            throw interruption(error, completed: 0, preflight: true)
        }
        for (completed, index) in sequence.enumerated() {
            let change = files[index]
            let source = change.source(for: direction)
            let desired = change.destination(for: direction)
            let captureIndex = captureByFile[change.url]
            let result: MetadataFileChange.State
            affected = change.url
            let exchange = source.file?.kind.isImage == true ? MetadataExchange() : nil
            if let exchange { await observe(.exchanging(exchange)) }
            do {
                try Task.checkCancellation()
                result = try restoreHistoryChange(change, direction: direction, matching: captureIndex.map { captures[$0] },
                                                  willExchange: exchange?.record)
            } catch {
                if let exchange { await observe(.finished(exchange, source.file, nil)) }
                throw interruption(error, completed: completed)
            }
            if let exchange { await observe(.finished(exchange, source.file, result.file)) }
            if let captureIndex {
                captures[captureIndex] = captures[captureIndex].restoringMetadataFile(result.file, replacing: source.file)
            }
            for other in changesByFile[change.url] ?? [] {
                files[other].rebind(desired, to: result)
            }
            var restored: [FileLocationReceipt.Restoration] = []
            if let before = desired.file, let after = result.file {
                restored.append((before, after))
                // Review and transfers can spell the same folder /private/var and /var.
                let transfer = change.url.resolvingSymlinksInPath()
                if transfer != change.url { restored.append((before.usingPath(transfer), after.usingPath(transfer))) }
            }
            await observe(.verified(change.url, source.file, restored, result.file, captureIndex.map { captures[$0].id }, completed + 1))
            if Task.isCancelled {
                affected = nil
                throw interruption(CancellationError(), completed: completed + 1)
            }
        }
        return files
    }
}
