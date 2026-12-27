import FrameReviewCore
import SwiftUI

struct PairedJPEGImportRequest: Identifiable {
    let id = UUID()
    let window: ReviewWindow
    let input: MetadataBatchInput
}

extension Workspace {
    var canBeginPairedJPEGMetadataImport: Bool { canBeginPairedJPEGMetadataImport(in: activeReviewMode) }

    func canBeginPairedJPEGMetadataImport(in mode: ReviewMode) -> Bool {
        pairedJPEGImportAction(in: mode).isEnabled
    }

    func pairedJPEGImportAction(in mode: ReviewMode) -> ReviewCommandAction {
        guard let input = pairedJPEGInput(in: mode) else { return .unavailable }
        let window = mode.window
        return ReviewCommandAction(isEnabled: true) {
            self.beginPairedJPEGMetadataImport(input, in: window)
        }
    }

    private func pairedJPEGInput(in mode: ReviewMode) -> MetadataBatchInput? {
        guard !isQuitting, !hasReviewModal, !transferReconnectIsKey,
              let input = MetadataBatchInput(self, surface: mode, scope: .editing) else { return nil }
        let targets = input.pairedJPEGTargets
        guard !targets.isEmpty, batchScopeIssue(input.tab, lease: input.lease, captures: targets) == nil else { return nil }
        return input
    }

    func beginPairedJPEGMetadataImport(in window: ReviewWindow) {
        pairedJPEGImportAction(in: reviewMode(for: window)).perform()
    }

    /// Validate that the originating editor still owns the resolved targets before presenting.
    /// Rejects stale actions instead of choosing a new target.
    func beginPairedJPEGMetadataImport(_ input: MetadataBatchInput, in window: ReviewWindow) {
        guard !isQuitting, !hasReviewModal, !transferReconnectIsKey,
              !input.tab.isLoading, input.tab.canReviewPhotos,
              reviewMode(for: window) == input.surface,
              input.matches(activeTab),
              batchScopeIssue(input.tab, lease: input.lease, captures: input.pairedJPEGTargets) == nil
        else { return }
        pairedJPEGImport = PairedJPEGImportRequest(window: window, input: input)
    }

    func preparePairedJPEGMetadataImport(
        _ mode: PairedJPEGMetadataImportMode, request: PairedJPEGImportRequest
    ) async throws -> BatchTemplateReview {
        guard pairedJPEGImport?.id == request.id, reviewMode(for: request.window) == request.input.surface,
              request.input.matches(activeTab) else {
            throw BatchTemplateReviewError("The photos changed. Review the import again.")
        }
        return try await prepareBatchMetadata(.pairedJPEGImport(mode), in: .current, input: request.input)
    }
}

struct PairedJPEGImportView: View {
    let workspace: Workspace
    let request: PairedJPEGImportRequest
    @Environment(\.dismiss) private var dismiss
    @State private var mode: PairedJPEGMetadataImportMode = .fillMissing
    @State private var review: BatchTemplateReview?
    @State private var issue: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("Import Metadata from Paired JPEGs").font(.headline)
            Picker("Import Mode", selection: $mode) {
                ForEach(PairedJPEGMetadataImportMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            if let issue {
                Text(issue).foregroundStyle(.red)
            } else if let review {
                preview(review)
            } else {
                ProgressView("Reading paired JPEG metadata…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Spacer(minLength: 0)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                Button("Import Metadata") { apply() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(approvedReview == nil)
            }
        }
        .padding(20)
        .frame(minWidth: 620, idealWidth: 720, minHeight: 330, idealHeight: 470)
        .task(id: mode) { await loadPreview(mode) }
    }

    private var approvedReview: BatchTemplateReview? {
        guard let review, review.importMode == mode, issue == nil,
              review.targets.contains(where: { $0.jpegImport?.changes.isEmpty == false }) else { return nil }
        return review
    }

    private func preview(_ review: BatchTemplateReview) -> some View {
        let changed = review.targets.filter { $0.jpegImport?.changes.isEmpty == false }
        let skipped = review.selection.count - review.targets.count
        return VStack(alignment: .leading, spacing: 8) {
            if skipped > 0 {
                Text("\(skipped) selected photos have no unambiguous RAW+JPEG pair.")
                    .foregroundStyle(.secondary)
            }
            if changed.isEmpty {
                Text("The paired JPEGs have no metadata to import in this mode.")
                    .foregroundStyle(.secondary)
            } else {
                Text("\(changed.count) of \(review.targets.count) pairs will change.")
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(changed, id: \.capture.id) { target in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(target.capture.filename).fontWeight(.medium)
                                ForEach(target.jpegImport?.changes ?? [], id: \.field) { change in
                                    HStack(alignment: .firstTextBaseline) {
                                        Text(change.field).foregroundStyle(.secondary)
                                            .frame(width: 125, alignment: .leading)
                                        Text(change.before.flatMap { $0.isEmpty ? "Cleared" : $0 } ?? "Missing")
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                        Image(systemName: "arrow.right").accessibilityHidden(true)
                                        Text(change.after)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                    .font(.callout)
                                    .textSelection(.enabled)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func loadPreview(_ mode: PairedJPEGMetadataImportMode) async {
        review = nil
        issue = nil
        do {
            let result = try await workspace.preparePairedJPEGMetadataImport(mode, request: request)
            try Task.checkCancellation()
            review = result
        } catch is CancellationError {
        } catch {
            if !Task.isCancelled { issue = error.localizedDescription }
        }
    }

    private func apply() {
        guard let review = approvedReview else { return }
        do {
            _ = try workspace.applyBatchTemplate(review)
            dismiss()
        } catch {
            issue = error.localizedDescription
        }
    }
}
