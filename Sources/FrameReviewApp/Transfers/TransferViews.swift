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
    @Bindable var draft: TransferDraft
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Group {
            if draft.purpose == .ingest {
                VStack(alignment: .leading, spacing: 15) {
                    IngestOptionsView(workspace: workspace, draft: draft).disabled(draft.committing)
                    feedback
                    Divider()
                    HStack {
                        cancel
                        Spacer()
                        ingestActions
                    }
                }
                .padding(22)
                .background {
                    if colorScheme == .light { Color.primary.opacity(0.04) }
                }
            } else if draft.plan != nil || (draft.copyPreview != nil && !draft.committing) {
                review
            } else {
                setup
            }
        }
        .interactiveDismissDisabled(draft.committing)
    }

    private var setup: some View {
        VStack(alignment: .leading, spacing: 14) {
            Group {
                if draft.rename {
                    RenameOptionsView(workspace: workspace, draft: draft)
                } else {
                    CopyPhotoOptionsView(workspace: workspace, draft: draft)
                }
            }
            .disabled(draft.preparing || draft.committing)
            .onSubmit { submit() }
            feedback
            if draft.optionsExpanded { Divider() }
            HStack(spacing: 8) {
                if draft.preparing || draft.committing {
                    ProgressView().controlSize(.small)
                        .accessibilityLabel(draft.waitingForCopyMetadata ? "Saving metadata" : "Checking files")
                } else if draft.optionsExpanded && draft.qualifies && setupIssue == nil {
                    templateAction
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
                    .disabled(!draft.qualifies || setupIssue != nil)
                }
            }
        }
        .padding(.horizontal, 19)
        .padding(.vertical, 17)
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var setupIssue: String? {
        draft.rename ? draft.renameIssue : draft.copyIssue
    }

    private func submit() {
        guard workspace.canEditTransferDraft(draft), draft.qualifies, setupIssue == nil else { return }
        workspace.previewTransfer(draft, copyWhenReady: !draft.rename)
    }

    @ViewBuilder private var templateAction: some View {
        if draft.rename {
            let choices = draft.renameTemplates(workspace.saved.renameTemplates ?? [])
            if !choices.contains(draft.renameTemplate) {
                let update = choices.contains { $0.prefix == draft.prefix }
                Button(update ? "Update Template" : "Save Template") {
                    workspace.saveRenameTemplate(draft)
                }.buttonStyle(.link)
            }
        } else {
            let choices = draft.copyTemplates(workspace.saved.copyPhotoPresets ?? [])
            if !choices.contains(draft.copyOptions) {
                let update = choices.contains { $0.sameDestination(as: draft.copyOptions) }
                Button(update ? "Update Template" : "Save Template") {
                    workspace.saveDestinationTemplate(draft)
                }.buttonStyle(.link)
            }
        }
    }

    private var cancel: some View {
        Button(role: .cancel) { workspace.cancelTransferDraft(draft) } label: {
            Text("Cancel").frame(minWidth: draft.purpose == .ingest ? nil : 52)
        }
        .keyboardShortcut(.cancelAction)
        .disabled(draft.committing)
    }

    @ViewBuilder private var feedback: some View {
        if let error = draft.error {
            Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
        } else if let notice = draft.ingestNotice {
            Label(notice, systemImage: "checkmark.circle").foregroundStyle(.secondary)
        } else if draft.purpose != .ingest, draft.plan == nil, draft.copyPreview == nil, let issue = setupIssue {
            Text(issue).font(.callout).foregroundStyle(.secondary)
        }
    }

    private var review: some View {
        VStack(alignment: .leading, spacing: 15) {
            if let preview = draft.copyPreview {
                copySummary(preview)
            } else if let plan = draft.plan {
                planSummary(plan)
            }
            feedback
            Divider()
            HStack {
                cancel
                Spacer()
                if draft.committing { ProgressView().controlSize(.small) }
                Button("Edit Options") {
                    draft.invalidatePlan()
                    draft.optionsExpanded = true
                }.disabled(draft.committing)
                Button(commitTitle) { workspace.commitTransfer(draft) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(draft.committing || draft.copyPreview?.items.isEmpty == true
                        || draft.copyPreview?.nameConflicts.isEmpty == false)
            }
        }
        .padding(22)
        .frame(width: 560)
    }

    private var ingestActions: some View {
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

    private var commitTitle: String {
        switch draft.purpose {
        case .ingest: return "Start"
        case .rename: return "Rename Files"
        case .copyPhotos:
            if let preview = draft.copyPreview, !preview.items.isEmpty, preview.nameConflicts.isEmpty,
               preview.alreadyPresentFileCount == preview.items.count { return "Finish Copy" }
            return "Copy Photos"
        }
    }

    private func copySummary(_ preview: PhotoCopyPreview) -> some View {
        let skipped = preview.skippedGroups.count
        let present = preview.alreadyPresentFileCount
        let toCopy = preview.items.count - present
        let names = preview.skippedGroups.prefix(5).compactMap { draft.reviewedCopyCaptures?[$0].filename }
        return VStack(alignment: .leading, spacing: 8) {
            Text(preview.destination.path)
                .lineLimit(2).truncationMode(.middle)
                .help(preview.destination.path)
                .textSelection(.enabled)
            Text(copyFileCounts(present: present, toCopy: toCopy))
                .font(.caption)
                .foregroundStyle(.secondary)
            if !preview.nameConflicts.isEmpty { copyConflicts(preview.nameConflicts) }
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

    private func copyConflicts(_ conflicts: [PhotoCopyNameConflict]) -> some View {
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
                                Text(draft.reviewedCopyCaptures?[conflict.group].filename ?? "").font(.callout.weight(.medium))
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

    private func planSummary(_ plan: FileJob) -> some View {
        let count = draft.renameCaptures.count
        return VStack(alignment: .leading, spacing: 8) {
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
