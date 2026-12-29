import FrameReviewCore
import SwiftUI

/// The status text is the only entry point for warning details. Recovery always
/// rechecks the window target before it can replace an unfinished edit.
struct ReviewWarningText: View {
    let workspace: Workspace
    let window: ReviewWindow
    let warning: ReviewWarning
    @State private var showingDetails = false

    var body: some View {
        Button { showingDetails.toggle() } label: {
            HStack(spacing: 3) {
                Text(verbatim: warning.text.replacingOccurrences(of: "\n", with: " · ")).lineLimit(1)
                Image(systemName: "chevron.down").imageScale(.small).accessibilityHidden(true)
            }
            .font(.caption)
            .foregroundStyle(.orange)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .help(warning.text)
        .accessibilityHint("Show warning details")
        .accessibilityIdentifier("reviewFooterWarning")
        .popover(isPresented: $showingDetails, arrowEdge: .top) {
            ReviewPopoverSurface(owner: workspace.reviewWindow(for: window), width: 380) { cap in
                ReviewPopoverScroll(cap: cap, fitsContent: true) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(verbatim: warning.text).textSelection(.enabled)
                        if warning.text.contains(ReviewWarning.keywordQuotes) {
                            Text("Put a keyword containing a comma in matching double quotes.").foregroundStyle(.secondary)
                        }
                        if let conflict = warning.conflict {
                            if let error = conflict.readError {
                                Text("File contents unknown. \(error)").textSelection(.enabled)
                            } else {
                                ForEach(conflict.differences, id: \.field) { change in
                                    Text("\(change.field.title) in file · \(change.inFile ?? "Empty")")
                                        .textSelection(.enabled)
                                }
                            }
                        }
                        if let issues = warning.issues { BatchTemplateIssuesView(result: issues) }
                        recovery
                        if workspace.tagSaveIssue != nil {
                            Button("Retry Tag Save") { workspace.retryTagSave() }
                        }
                        ForEach(workspace.workspaceRecoveryNotices) { notice in
                            Text(verbatim: notice.message).textSelection(.enabled)
                            HStack {
                                Button("Reveal in Finder") {
                                    NSWorkspace.shared.activateFileViewerSelecting([notice.fileURL])
                                }
                                if !notice.blocksSaving {
                                    Button("Dismiss") { workspace.dismissWorkspaceRecoveryNotice(notice.id) }
                                }
                            }
                        }
                    }
                    .controlSize(.small)
                    .font(.callout)
                }
            }
        }
        .onChange(of: warning.text) { showingDetails = false }
    }

    @ViewBuilder private var recovery: some View {
        switch warning.recovery {
        case .photo(let photo):
            let draft = workspace.draftStore.session(for: photo.id).draft
            let interrupted = workspace.metadataSaves.interruptedSidecars[photo.id]
            HStack {
                if let interrupted {
                    Button("Check Result") { workspace.checkInterruptedSidecar(interrupted) }
                }
                Button(draft?.isDirty == true ? "Discard Draft & Reload" : "Reload") {
                    workspace.reloadMetadata(photo, in: window)
                }
                if workspace.sidecarWriteProblem(for: photo) == nil, let draft, draft.isDirty, draft.matches(photo) {
                    Button("Keep Draft") {
                        guard workspace.sidecarWriteProblem(for: photo) == nil else { return }
                        workspace.recheckMetadataVersion(photo, in: window)
                    }
                    .help("Reload the \(MetadataReadOrder.Source.sidecar.title) and retain only your edits as a new draft")
                }
            }
            .disabled(workspace.editingPhoto(in: window) != photo || workspace.marksStore.entry(for: photo.id).isPending)
        case .selection(let session):
            Button("Reload") {
                guard workspace.selectionMetadataScope(in: workspace.reviewMode(for: window)) == session.scope else { return }
                workspace.reloadSelectionMetadata(in: session.scope)
            }
        case .server(let server):
            ServerEditRecovery(server: server)
        case nil:
            EmptyView()
        }
    }
}

private struct BatchTemplateIssuesView: View {
    let result: BatchTemplateResult

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 8) {
            ForEach(result.outcomes.filter { $0.status.needsAttention }) { row($0) }
        }
    }

    private func row(_ issue: BatchTemplateResult.Outcome) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(verbatim: issue.affectedFile?.lastPathComponent ?? issue.filename)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 5)
                Text(issue.status.title)
            }
            .font(.callout.weight(.medium))
            if let detail = issue.detail {
                Text(verbatim: detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
