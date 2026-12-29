import Foundation
import FrameReviewCore

extension RemoteMetadataOperation {
    var historyName: String {
        switch self {
        case .embed(let format): "embedding in \(format.rawValue)"
        case .importJPEG: "paired JPEG import"
        }
    }

    func status(count: Int) -> String {
        switch self {
        case .embed(let format): "Embedding saved metadata in \(count) \(format.rawValue) \(count == 1 ? "file" : "files")…"
        case .importJPEG: "Importing metadata from \(count) paired \(count == 1 ? "JPEG" : "JPEGs")…"
        }
    }
}

extension ServerReview {
    private func savedMetadataProblem(_ photos: [PhotoCapture]) -> String? {
        guard supportsSavedMetadata else { return "Update Slug Server to use this metadata command." }
        guard canEdit, canStartCommand, !draft.isPaste else {
            return writable ? "Finish the current edit or operation first." : "Connect with write access to change metadata."
        }
        guard !photos.isEmpty else { return "Select photos with saved metadata." }
        guard photos.count <= 2_000 else { return "Select up to 2,000 photos for a server edit." }
        for photo in photos {
            guard tab.byID[photo.id] == photo else { return XMPStoreError.sourceChanged.localizedDescription }
            if let reason = markProblem(for: photo, in: tab) { return reason }
        }
        return nil
    }

    func embeddingAction(_ format: MetadataEmbeddingFormat, in mode: ReviewMode) -> ReviewCommandAction {
        let targets = tab.editingTargets(in: mode).filter { format.member(of: $0) != nil && !$0.requiresImageSidecar }
        guard !targets.isEmpty, targets.allSatisfy({ photo in
            photo.reviewSidecar != nil ||
                (dirty && canSubmitTyping && draftTargets == [photo.id] && policy.writesSidecar) ||
                commands.contains { $0.writesSidecar && !$0.stopping && $0.request.inputs.contains(photo) }
        }) else { return .unavailable }
        let problem = savedMetadataProblem(targets)
        return ReviewCommandAction(isEnabled: problem == nil, reason: problem) { [weak self, weak tab] in
            guard let self, let tab, self.tab === tab, self.workspace?.serverReview === self,
                  self.workspace?.hasReviewModal == false, self.savedMetadataProblem(targets) == nil else { return }
            self.enqueue(.edit, patch: XMPPatch(), keys: targets.map(\.id), operation: .embed(format))
        }
    }

    func importProblem(_ input: MetadataBatchInput) -> String? {
        guard input.tab === tab, input.policy == policy, input.readOrder == workspace?.preferences.metadataReadOrder else {
            return "The folder or metadata settings changed. Review the import again."
        }
        guard input.policy.writesSidecar || input.policy.embedsRAW else {
            return PairedJPEGMetadataImportMode.destinationWarning
        }
        return savedMetadataProblem(input.pairedJPEGTargets)
    }

    /// Read only the field differences. The server keeps all originals, checks
    /// the reviewed file revisions again on Apply and records one undoable job.
    func previewJPEGImport(_ mode: PairedJPEGMetadataImportMode, request: PairedJPEGImportRequest) async throws -> PairedJPEGPreview {
        let input = request.input
        let photos = input.pairedJPEGTargets
        let token = generation
        func validate() throws {
            guard let workspace, workspace.serverReview === self, generation == token,
                  workspace.pairedJPEGImport?.id == request.id, workspace.reviewMode(for: request.window) == input.surface,
                  input.matches(workspace.activeTab) else {
                throw BatchTemplateReviewError("The photos changed. Review the import again.")
            }
            if let issue = importProblem(input) { throw BatchTemplateReviewError(issue) }
        }
        try validate()
        let options = RemoteJPEGImport(mode: mode, policy: input.policy, order: input.readOrder.wire)
        let targets = try photos.map { photo -> RemotePhotoVersion in
            guard let row = rows[photo.id] else { throw XMPStoreError.sourceChanged }
            return RemotePhotoVersion(row)
        }
        var pairs = [PairedJPEGPreview.Pair]()
        for start in stride(from: 0, to: targets.count, by: 32) {
            try Task.checkCancellation()
            let range = start..<min(targets.count, start + 32)
            guard case .jpegReview(let fields) = try await client.command(.reviewJPEG(targets: Array(targets[range]), options: options)),
                  fields.count == range.count else { throw BatchTemplateReviewError("Couldn’t read the paired JPEGs.") }
            for index in range {
                guard let changes = fields[targets[index].id] else { throw XMPStoreError.sourceChanged }
                pairs.append(.init(capture: photos[index], changes: changes))
            }
        }
        try Task.checkCancellation()
        try validate()
        return PairedJPEGPreview(importMode: mode, selectedCount: input.selected.count, pairs: pairs) {
            try validate()
            guard zip(photos, targets).allSatisfy({ photo, target in
                self.rows[photo.id].map(RemotePhotoVersion.init) == target
            }) else { throw XMPStoreError.sourceChanged }
            let keys = pairs.filter { !$0.changes.isEmpty }.map(\.capture.id)
            guard !keys.isEmpty,
                  self.enqueue(.edit, patch: XMPPatch(), keys: keys, operation: .importJPEG(options)) != nil else {
                throw BatchTemplateReviewError("No paired JPEG edits could be submitted.")
            }
        }
    }
}
