import FrameReviewCore
import SwiftUI

struct TransferDestinationPath: View {
    let path: String

    init(_ path: String) { self.path = path }

    var body: some View {
        Text(verbatim: path)
            .lineLimit(nil)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
            .help(path)
    }
}

struct TransferSheet: View {
    let workspace: Workspace
    let draft: TransferDraft
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Group {
            if let draft = draft as? IngestDraft {
                ingest(draft)
            } else if let draft = draft as? RenameDraft {
                rename(draft)
            } else if let draft = draft as? CopyDraft {
                copy(draft)
            }
        }
        .interactiveDismissDisabled(draft.committing)
    }

    private func rename(_ draft: RenameDraft) -> some View {
        let templates = TransferTemplateChoices(draft, saved: workspace.saved.renameTemplates)
        return setup(saveTitle: templates.saveTitle, save: { workspace.saveRenameTemplate(draft) }) {
            RenameOptionsView(workspace: workspace, draft: draft, templates: templates)
        }
    }

    private func copy(_ draft: CopyDraft) -> some View {
        let templates = TransferTemplateChoices(draft, saved: workspace.saved.copyPhotoPresets)
        return setup(saveTitle: templates.saveTitle, save: { workspace.saveDestinationTemplate(draft) },
                     waitingForMetadata: draft.waitingForCopyMetadata) {
            CopyPhotoOptionsView(workspace: workspace, draft: draft, templates: templates)
        }
    }

    private func setup(
        saveTitle: LocalizedStringKey?, save: @escaping () -> Void, waitingForMetadata: Bool = false,
        @ViewBuilder options: () -> some View
    ) -> some View {
        let issue = draft.setupIssue
        let ready = draft.qualifies && issue == nil
        return VStack(alignment: .leading, spacing: 14) {
            options()
                .disabled(draft.preparing || draft.committing)
                .onSubmit { submit() }
            feedback(issue: issue)
            Divider()
            HStack(spacing: 8) {
                if draft.preparing || draft.committing {
                    ProgressView().controlSize(.small)
                        .accessibilityLabel(waitingForMetadata ? "Saving metadata" : "Checking files")
                } else if ready, let saveTitle {
                    Button(saveTitle, action: save).buttonStyle(.link)
                }
                Spacer()
                cancel
                if draft.preparing {
                    Button("Stop Checking", action: draft.cancelPreview)
                } else {
                    Button { submit() } label: {
                        Text(draft.rename ? "Rename" : "Copy").frame(minWidth: 52)
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!ready)
                }
            }
        }
        .padding(.horizontal, 19)
        .padding(.vertical, 17)
        .frame(width: draft.rename ? 475 : 420)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func submit() {
        guard workspace.canEditTransferDraft(draft) else { return }
        if let copy = draft as? CopyDraft, let path = copy.enteredCopyPath {
            workspace.setCopyParent(path, for: copy)
            return
        }
        guard draft.qualifies, draft.setupIssue == nil else { return }
        workspace.submitPhotoTransfer(draft)
    }

    private var cancel: some View {
        Button(role: .cancel) { workspace.cancelTransferDraft(draft) } label: {
            Text("Cancel").frame(minWidth: draft.purpose == .ingest ? nil : 52)
        }
        .keyboardShortcut(.cancelAction)
        .disabled(draft.committing)
    }

    @ViewBuilder private func feedback(issue: String? = nil, notice: String? = nil) -> some View {
        if let error = draft.error {
            Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
        } else if let notice {
            Label(notice, systemImage: "checkmark.circle").foregroundStyle(.secondary)
        } else if let issue {
            Text(issue).font(.callout).foregroundStyle(.secondary)
        }
    }

    private func ingest(_ draft: IngestDraft) -> some View {
        VStack(alignment: .leading, spacing: 15) {
            IngestOptionsView(workspace: workspace, draft: draft).disabled(draft.committing)
            feedback(notice: draft.ingestNotice)
            Divider()
            HStack {
                cancel
                Spacer()
                ingestActions(draft)
            }
        }
        .padding(22)
        .background {
            if colorScheme == .light { Color.primary.opacity(0.04) }
        }
    }

    private func ingestActions(_ draft: IngestDraft) -> some View {
        Group {
            if draft.preparing {
                ProgressView().controlSize(.small).accessibilityLabel("Preparing ingest")
            }
            Toggle("Open Ingest on card insertion", isOn: Binding(
                get: { workspace.preferences.opensIngestForMemoryCards },
                set: { enabled in
                    workspace.preferences.opensIngestForMemoryCards = enabled
                    workspace.savePreferences()
                }
            ))
            .toggleStyle(.checkbox)
            .tint(Color(nsColor: .systemGray))
            .help("Open this window when a memory card is connected.")
            .commandOption(.cardInsertion)
            .disabled(draft.preparing || draft.committing)
            Toggle("Incremental Ingest", isOn: Binding(get: { draft.ingestOptions.incremental }, set: {
                workspace.rememberIngestSetting(\.incremental, $0, in: draft)
            }))
                .commandOption(.incremental)
                .toggleStyle(.checkbox)
                .tint(Color(nsColor: .systemGray))
                .fixedSize()
                .help("Copy only captures you haven’t already ingested.")
                .disabled(draft.preparing || draft.committing)
            Button("Start") { workspace.startIngest(draft) }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!workspace.canEditTransferDraft(draft))
        }
    }
}
