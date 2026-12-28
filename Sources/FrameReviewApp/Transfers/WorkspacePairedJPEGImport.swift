import FrameReviewCore
import SwiftUI

struct PairedJPEGImportRequest: Identifiable {
    let id = UUID()
    let window: ReviewWindow
    let input: MetadataBatchInput
}

/// Both sources present one review sheet. The approval closure retains the
/// original local plan or the server's reviewed photo revisions.
@MainActor
struct PairedJPEGPreview {
    struct Pair {
        let capture: PhotoCapture
        let changes: [PairedJPEGMetadataImportPlan.Change]
    }
    let importMode: PairedJPEGMetadataImportMode
    let selectedCount: Int
    let pairs: [Pair]
    let apply: @MainActor () throws -> Void
}

extension Workspace {
    var canBeginPairedJPEGMetadataImport: Bool { canBeginPairedJPEGMetadataImport(in: activeReviewMode) }

    func canBeginPairedJPEGMetadataImport(in mode: ReviewMode) -> Bool {
        pairedJPEGImportAction(in: mode).isEnabled
    }

    func pairedJPEGImportAction(in mode: ReviewMode) -> ReviewCommandAction {
        guard !isQuitting, !hasReviewModal, !transferReconnectIsKey,
              let input = MetadataBatchInput(self, surface: mode, scope: .editing),
              !input.pairedJPEGTargets.isEmpty else { return .unavailable }
        if let issue = pairedJPEGProblem(input) {
            return .init(isEnabled: false, reason: issue) {}
        }
        let window = mode.window
        return ReviewCommandAction(isEnabled: true) {
            self.beginPairedJPEGMetadataImport(input, in: window)
        }
    }

    private func pairedJPEGProblem(_ input: MetadataBatchInput) -> String? {
        if let serverReview { return serverReview.importProblem(input) }
        guard !input.tab.isRemote else { return "Reconnect to the server." }
        return batchScopeIssue(input.tab, lease: input.lease, captures: input.pairedJPEGTargets)?.localizedDescription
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
              !input.pairedJPEGTargets.isEmpty, pairedJPEGProblem(input) == nil
        else { return }
        pairedJPEGImport = PairedJPEGImportRequest(window: window, input: input)
    }

    func preparePairedJPEGPreview(
        _ mode: PairedJPEGMetadataImportMode, request: PairedJPEGImportRequest
    ) async throws -> PairedJPEGPreview {
        if let serverReview { return try await serverReview.previewJPEGImport(mode, request: request) }
        let local = try await preparePairedJPEGMetadataImport(mode, request: request)
        let pairs = local.targets.map { PairedJPEGPreview.Pair(capture: $0.capture, changes: $0.jpegImport?.changes ?? []) }
        return PairedJPEGPreview(importMode: mode, selectedCount: local.selection.count, pairs: pairs) {
            _ = try self.applyBatchTemplate(local)
        }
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
    @State private var review: PairedJPEGPreview?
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

    private var approvedReview: PairedJPEGPreview? {
        guard let review, review.importMode == mode, issue == nil,
              review.pairs.contains(where: { !$0.changes.isEmpty }) else { return nil }
        return review
    }

    private func preview(_ review: PairedJPEGPreview) -> some View {
        let changed = review.pairs.filter { !$0.changes.isEmpty }
        let skipped = review.selectedCount - review.pairs.count
        return VStack(alignment: .leading, spacing: 8) {
            if skipped > 0 {
                Text("No clear \(MetadataReadOrder.Source.raw.title) and JPEG pair for \(skipped) selected \(skipped == 1 ? "photo" : "photos").")
                    .foregroundStyle(.secondary)
            }
            if changed.isEmpty {
                Text("The paired JPEGs have no metadata to import in this mode.")
                    .foregroundStyle(.secondary)
            } else {
                Text("\(changed.count) of \(review.pairs.count) pairs will change.")
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(changed, id: \.capture.id) { target in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(target.capture.filename).fontWeight(.medium)
                                ForEach(target.changes, id: \.field) { change in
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
            let result = try await workspace.preparePairedJPEGPreview(mode, request: request)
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
            try review.apply()
            dismiss()
        } catch {
            issue = error.localizedDescription
        }
    }
}
