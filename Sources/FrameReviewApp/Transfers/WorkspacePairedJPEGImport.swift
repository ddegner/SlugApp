import FrameReviewCore
import SwiftUI

struct PairedJPEGImportRequest: Identifiable {
    let id = UUID()
    let window: ReviewWindow
    let mode: ReviewMode
    let lease: FolderLease
    let tabID: UUID
    let selection: Set<String>
}

extension PhotoCapture {
    var canImportPairedJPEGMetadata: Bool {
        guard !hasAmbiguousCompanions, primary.kind == .raw, let raster else { return false }
        return MetadataEmbeddingFormat(image: raster) == .jpeg
    }
}

extension Workspace {
    var canBeginPairedJPEGMetadataImport: Bool { canBeginPairedJPEGMetadataImport(in: activeReviewMode) }

    func canBeginPairedJPEGMetadataImport(in mode: ReviewMode) -> Bool {
        !hasReviewModal && !isQuitting && activeTab?.canWrite == true && activeTab?.isLoading == false
            && selection(in: mode).contains(where: \.canImportPairedJPEGMetadata)
    }

    func beginPairedJPEGMetadataImport(in window: ReviewWindow) {
        let mode = reviewMode(for: window)
        guard canBeginPairedJPEGMetadataImport(in: mode), let tab = activeTab else { return }
        pairedJPEGImport = PairedJPEGImportRequest(window: window, mode: mode, lease: tab.lease, tabID: tab.id,
                                                   selection: tab.selectedIDs(in: mode))
    }

    func preparePairedJPEGMetadataImport(
        _ mode: PairedJPEGMetadataImportMode, request: PairedJPEGImportRequest
    ) async throws -> BatchTemplateReview {
        guard pairedJPEGImport?.id == request.id, activeTab?.id == request.tabID,
              activeTab?.lease === request.lease, reviewMode(for: request.window) == request.mode,
              activeTab?.selectedIDs(in: request.mode) == request.selection else {
            throw BatchTemplateReviewError("The folder or selection changed. Check the selection and try again.")
        }
        return try await preparePairedJPEGMetadataImport(mode, surfaceMode: request.mode)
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
        guard let review, case .pairedJPEGImport(let reviewedMode) = review.edit, reviewedMode == mode, issue == nil,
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
