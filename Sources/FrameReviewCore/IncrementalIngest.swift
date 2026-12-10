import Foundation

struct IngestFileProof: Sendable {
    let digest: String
    let revalidate: @Sendable () throws -> Void
    var metadataIssue: CopyMetadataIssue?
}

typealias IngestSourceProof = IngestFileProof

struct IngestCaptureProof: Sendable {
    private let files: [IngestFileProof]

    init(files: [IngestFileProof]) {
        self.files = files
    }

    func revalidate() throws {
        for file in files {
            try Task.checkCancellation()
            try file.revalidate()
        }
    }
}

struct IngestVerificationIndex {
    private struct Input: Hashable {
        let path: String
        let outputExtension: String

        init(_ item: FileJobItem) {
            path = item.source.path
            // A synthetic sidecar can have the same source path as the image itself.
            outputExtension = item.destination.pathExtension.lowercased()
        }
    }

    private struct Receipt {
        let item: FileJobItem
        let templateSidecar: FileJobItem?
    }

    private let receipts: [String: [Receipt]]

    init(jobs: [FileJob]) {
        var index: [String: [Receipt]] = [:]
        for job in jobs where job.kind == .copy {
            var sidecars: [Int: [FileJobRole: FileJobItem]] = [:]
            for item in job.items where item.isIngestTemplateSidecar && item.status == .complete {
                sidecars[item.group, default: [:]][item.role] = item
            }
            for item in job.items where item.status == .complete && item.verifiedSHA256 != nil {
                index[item.destination.path, default: []].append(
                    Receipt(item: item, templateSidecar: sidecars[item.group]?[item.role])
                )
            }
        }
        receipts = index
    }

    func prove(_ planned: [FileJobItem]) throws -> IngestCaptureProof? {
        // Don't read source or output data for a capture which has no full set of receipts.
        guard !planned.isEmpty, planned.allSatisfy({ receipts[$0.destination.path] != nil }) else { return nil }
        var inputs: [Input: IngestSourceProof] = [:]
        var outputs: [IngestFileProof] = []
        for item in planned {
            try Task.checkCancellation()
            let key = Input(item)
            let source = try inputs[key] ?? item.ingestSourceProof()
            inputs[key] = source
            let template = planned.first {
                $0.group == item.group && $0.role == item.role && $0.isIngestTemplateSidecar
                    && $0.destination.deletingLastPathComponent() == item.destination.deletingLastPathComponent()
            }
            guard let output = try proveOutput(item, digest: source.digest, template: template) else { return nil }
            outputs.append(output)
        }
        return IngestCaptureProof(files: Array(inputs.values) + outputs)
    }

    private func proveOutput(_ planned: FileJobItem, digest: String, template: FileJobItem?) throws -> IngestFileProof? {
        for receipt in receipts[planned.destination.path] ?? [] {
            // New settings apply to incoming files. A verified byte-different media copy can
            // retain its previous embedding only when the capture's admitted template is the same.
            let priorPolicy = planned.isIngestMediaWithDifferentEmbedding(from: receipt.item)
                && template.map { receipt.templateSidecar?.matchesIngestTemplate(of: $0) == true } == true
            guard receipt.item.verifiedSHA256 == digest || priorPolicy else { continue }
            do {
                if let proof = try receipt.item.completedCopyProof(includingReviewedOutput: false) { return proof }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // An unreadable or changed output is a conflict, not a verified skip.
                continue
            }
        }
        return nil
    }
}
