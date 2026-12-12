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

    @ViewBuilder private func rename(_ draft: RenameDraft) -> some View {
        if let plan = draft.plan {
            review(title: "Rename Files") { planSummary(plan, count: draft.renameCaptures.count) }
        } else {
            let templates = TransferTemplateChoices(draft, saved: workspace.saved.renameTemplates)
            setup(saveTitle: templates.saveTitle, save: { workspace.saveRenameTemplate(draft) }) {
                RenameOptionsView(workspace: workspace, draft: draft, templates: templates)
            }
        }
    }

    @ViewBuilder private func copy(_ draft: CopyDraft) -> some View {
        if let copy = draft.review, !draft.committing {
            let present = copy.preview.alreadyPresentFileCount
            let complete = copy.canCommit && present == copy.preview.items.count
            review(title: complete ? "Finish Copy" : "Copy Photos", canCommit: copy.canCommit) {
                copySummary(copy, present: present)
            }
        } else {
            let templates = TransferTemplateChoices(draft, saved: workspace.saved.copyPhotoPresets)
            setup(saveTitle: templates.saveTitle, save: { workspace.saveDestinationTemplate(draft) },
                  waitingForMetadata: draft.waitingForCopyMetadata) {
                CopyPhotoOptionsView(workspace: workspace, draft: draft, templates: templates)
            }
        }
    }

    private func setup(
        saveTitle: LocalizedStringKey?, save: @escaping () -> Void, waitingForMetadata: Bool = false,
        @ViewBuilder options: () -> some View
    ) -> some View {
        let issue = draft.hasReview ? nil : draft.setupIssue
        let ready = draft.qualifies && issue == nil
        return VStack(alignment: .leading, spacing: 14) {
            options()
                .disabled(draft.preparing || draft.committing)
                .onSubmit { submit() }
            feedback(issue: issue)
            if draft.optionsExpanded { Divider() }
            HStack(spacing: 8) {
                if draft.preparing || draft.committing {
                    ProgressView().controlSize(.small)
                        .accessibilityLabel(waitingForMetadata ? "Saving metadata" : "Checking files")
                } else if draft.optionsExpanded, ready, let saveTitle {
                    Button(saveTitle, action: save).buttonStyle(.link)
                }
                Spacer()
                cancel
                if draft.preparing {
                    Button("Stop Checking", action: draft.cancelPreview)
                } else {
                    Button { submit() } label: {
                        Text(draft.rename ? "Review Plan" : "Copy").frame(minWidth: 52)
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!ready)
                }
            }
        }
        .padding(.horizontal, 19)
        .padding(.vertical, 17)
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func submit() {
        guard workspace.canEditTransferDraft(draft), draft.qualifies, draft.setupIssue == nil else { return }
        workspace.previewTransfer(draft, copyWhenReady: !draft.rename)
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

    private func review(title: String, canCommit: Bool = true, @ViewBuilder summary: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 15) {
            summary()
            feedback()
            Divider()
            HStack {
                cancel
                Spacer()
                if draft.committing { ProgressView().controlSize(.small) }
                Button("Edit Options") {
                    draft.invalidatePlan()
                    draft.optionsExpanded = true
                }.disabled(draft.committing)
                Button(title) { workspace.commitTransfer(draft) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(draft.committing || !canCommit)
            }
        }
        .padding(22)
        .frame(width: 560)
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
            Toggle("Incremental Ingest", isOn: Binding(get: { draft.ingestOptions.incremental }, set: {
                workspace.rememberIngestSetting(\.incremental, $0, in: draft)
            }))
                .toggleStyle(.checkbox)
                .tint(Color(nsColor: .systemGray))
                .fixedSize()
                .help("Copy only captures that Frame Review hasn’t already ingested.")
                .disabled(draft.preparing || draft.committing)
            Button("Start") { workspace.startIngest(draft) }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!workspace.canEditTransferDraft(draft))
        }
    }

    private func copySummary(_ copy: ReviewedCopy, present: Int) -> some View {
        let preview = copy.preview
        let skipped = preview.skippedGroups.count
        let toCopy = preview.items.count - present
        let names = preview.skippedGroups.prefix(5).map { copy.captures[$0].filename }
        return VStack(alignment: .leading, spacing: 8) {
            Text(preview.destination.path)
                .lineLimit(2).truncationMode(.middle)
                .help(preview.destination.path)
                .textSelection(.enabled)
            Text(copyFileCounts(present: present, toCopy: toCopy))
                .font(.caption)
                .foregroundStyle(.secondary)
            if !preview.nameConflicts.isEmpty { copyConflicts(preview.nameConflicts, captures: copy.captures) }
            if skipped > 0 {
                Text("\(skipped) \(skipped == 1 ? "capture has" : "captures have") a name conflict and will be skipped.")
                    .foregroundStyle(.orange)
                Text(names.joined(separator: ", ") + (skipped > names.count ? ", …" : ""))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !preview.items.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(preview.captureRanges, id: \.lowerBound) { range in
                            let items = preview.items[range]
                            let present = items.count { $0.isAlreadyPresent }
                            let source = items[range.lowerBound].source.deletingPathExtension().lastPathComponent
                            DisclosureGroup {
                                ForEach(items) { plannedCopyFile($0) }
                            } label: {
                                LabeledContent(source) {
                                    HStack(spacing: 8) {
                                        Text(copyFileCounts(present: present, toCopy: range.count - present))
                                    }
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                }
                            }
                            Divider()
                        }
                    }
                }
                .frame(height: min(300, CGFloat(preview.items.count * 44)))
                .scrollBounceBehavior(.basedOnSize)
            }
        }
    }

    private func copyFileCounts(present: Int, toCopy: Int) -> String {
        if present == 0 { return "\(toCopy) \(toCopy == 1 ? "file" : "files") to copy" }
        return "\(present) verified at destination · \(toCopy) to copy"
    }

    private func plannedCopyFile(_ item: PhotoCopyItem) -> some View {
        let source = item.source.lastPathComponent
        let destination = item.destination.lastPathComponent
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(verbatim: source == destination ? destination : source + " → " + destination)
                    .font(.callout)
                    .lineLimit(2)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                Text(item.isAlreadyPresent ? "Already present" : "To copy")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 3)
        .help(item.destination.path)
    }

    private func copyConflicts(_ conflicts: [PhotoCopyNameConflict], captures: [PhotoCapture]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                let count = conflicts.count
                Label("\(count) \(count == 1 ? "capture needs" : "captures need") attention", systemImage: "exclamationmark.triangle")
                    .font(.callout.weight(.medium)).foregroundStyle(.orange)
                Spacer()
                Button("Skip Conflicts") { workspace.previewTransfer(draft, copyCollisionOverride: .skip) }
                    .fixedSize()
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(conflicts) { conflict in
                        DisclosureGroup {
                            ForEach(conflict.proposedDestinations, id: \.self) { destination in
                                Text(destination.lastPathComponent).font(.caption)
                                    .foregroundStyle(.secondary).help(destination.path)
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(captures[conflict.group].filename).font(.callout.weight(.medium))
                                Text(conflict.reason.localizedDescription).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Divider()
                    }
                }
            }
            .frame(height: min(180, CGFloat(conflicts.count * 66 + 12)))
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    private func planSummary(_ plan: FileJob, count: Int) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Rename \(count) \(count == 1 ? "photo" : "photos") · \(plan.items.count) \(plan.items.count == 1 ? "file" : "files")")
                .font(.headline)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(plan.items) { item in
                        HStack(spacing: 10) {
                            Text(verbatim: item.source.lastPathComponent)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .trailing)
                            Image(systemName: "arrow.right").foregroundStyle(.secondary)
                            Text(verbatim: item.destination.lastPathComponent)
                                .fontWeight(.medium)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .lineLimit(1).truncationMode(.middle)
                        .padding(8)
                        .help(item.source.path + " → " + item.destination.lastPathComponent)
                        Divider()
                    }
                }
            }
            .frame(height: min(300, CGFloat(plan.items.count * 36)))
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
            .scrollBounceBehavior(.basedOnSize)
        }
    }
}
