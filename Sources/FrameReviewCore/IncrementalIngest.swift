import Foundation

struct IngestFileProof: Sendable {
    let digest: String
    let revalidate: @Sendable () throws -> Void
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

    private let receipts: [String: [FileJobItem]]

    init(jobs: [FileJob]) {
        var index: [String: [FileJobItem]] = [:]
        for job in jobs where job.kind == .copy {
            for item in job.items where item.status == .complete && item.verifiedSHA256 != nil {
                index[item.destination.path, default: []].append(item)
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
            guard let output = try proveOutput(item, digest: source.digest) else { return nil }
            outputs.append(output)
        }
        return IngestCaptureProof(files: Array(inputs.values) + outputs)
    }

    private func proveOutput(_ planned: FileJobItem, digest: String) throws -> IngestFileProof? {
        for receipt in receipts[planned.destination.path] ?? [] where receipt.verifiedSHA256 == digest {
            do {
                if let proof = try receipt.ingestReceiptProof() { return proof }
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
