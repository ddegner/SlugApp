import FrameReviewCore
import SwiftUI

enum TransferCaptionTemplateChoice: Hashable {
    case none, current, named(UUID), job
}

struct TransferCaptionTemplatePicker: View {
    @Binding var selection: TransferCaptionTemplateChoice
    let currentAvailable: Bool
    let named: [CaptionTemplatePreset]
    var allowsJobTemplate = false

    var body: some View {
        Picker("Caption Template", selection: $selection) {
            Text("Keep existing metadata").tag(TransferCaptionTemplateChoice.none)
            Text("Current Template").tag(TransferCaptionTemplateChoice.current)
                .disabled(!currentAvailable)
            if !named.isEmpty {
                Section("Saved Templates") {
                    ForEach(named) { template in
                        Text(template.name).tag(TransferCaptionTemplateChoice.named(template.id))
                    }
                }
            }
            if case .named(let id) = selection, !named.contains(where: { $0.id == id }) {
                Text("Unavailable Template").tag(TransferCaptionTemplateChoice.named(id))
                    .disabled(true)
            }
            if allowsJobTemplate {
                Text("This Ingest").tag(TransferCaptionTemplateChoice.job)
            }
        }
    }
}

struct TransferSheet: View {
    let workspace: Workspace
    @Bindable var draft: TransferDraft
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text(draft.purpose.rawValue).font(.title2.bold())
            if let preview = draft.ingestPreview {
                ingestSummary(preview)
            } else if let preview = draft.copyPreview {
                copySummary(preview)
            } else if let plan = draft.plan {
                planSummary(plan)
            } else {
                options
            }
            if let error = draft.error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
            Divider()
            HStack {
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(draft.committing)
                Spacer()
                if draft.plan != nil || draft.copyPreview != nil || draft.ingestPreview != nil {
                    if draft.committing { ProgressView().controlSize(.small) }
                    Button("Edit Options") { draft.invalidatePlan() }.disabled(draft.committing)
                    Button(commitTitle) { workspace.commitTransfer(draft) }
                        .buttonStyle(.borderedProminent)
                        .disabled(draft.committing || draft.copyPreview?.items.isEmpty == true
                            || draft.ingestPreview?.items.isEmpty == true)
                } else {
                    if draft.preparing { ProgressView().controlSize(.small) }
                    Button("Review Plan") { workspace.previewTransfer(draft) }
                        .buttonStyle(.borderedProminent)
                        .disabled(!draft.qualifies)
                }
            }
        }
        .padding(22)
        .frame(width: 610)
        .interactiveDismissDisabled(draft.committing)
    }

    private var commitTitle: String {
        switch draft.purpose {
        case .ingest: "Start Ingest"
        case .rename: "Rename Files"
        case .copyPhotos: "Copy Photos"
        }
    }

    private var options: some View {
        let count = draft.groups.count
        let selection = "\(count) selected \(count == 1 ? "frame" : "frames") in view"
        return VStack(alignment: .leading, spacing: 12) {
            if draft.purpose == .ingest {
                IngestOptionsView(
                    options: Binding(get: { draft.ingestOptions }, set: { workspace.setIngestOptions($0, in: draft) }),
                    sources: draft.ingestSources.map(\.row),
                    mounted: draft.ingestMountedVolumes,
                    selectionCount: workspace.canHandoff ? workspace.currentSelection.count : 0,
                    primaryPath: draft.primary?.url.path ?? draft.ingestOptions.primaryPath.map { "\($0) (reconnect)" },
                    backupPath: draft.backup?.url.path ?? draft.ingestOptions.backupPath.map { "\($0) (reconnect or remove)" },
                    templateAvailable: workspace.saved.template.hasContent,
                    captionTemplates: workspace.saved.namedCaptionTemplates,
                    presets: workspace.saved.ingestPresets ?? [],
                    addFolder: { workspace.chooseIngestFolders(draft) },
                    addMounted: { workspace.chooseIngestFolders(draft, startingAt: $0) },
                    addSelection: { workspace.addIngestSelection(to: draft) },
                    rescan: { workspace.rescanIngestSource($0, in: draft) },
                    removeSource: { workspace.removeIngestSource($0, in: draft) },
                    chooseDestination: { workspace.chooseDestination(draft, backup: $0) },
                    removeBackup: { workspace.removeIngestBackup(from: draft) },
                    loadPreset: { workspace.loadIngestPreset($0, in: draft) },
                    savePreset: { workspace.saveIngestPreset($0, from: draft) },
                    deletePreset: { workspace.deleteIngestPreset($0) }
                )
            }
            if draft.purpose == .rename {
                Text("Preview new names for \(selection) and companion files.")
                    .foregroundStyle(.secondary)
            }
            if draft.purpose == .copyPhotos {
                let count = draft.copyCaptures.count
                Text("\(count) selected \(count == 1 ? "capture" : "captures") in view")
                    .foregroundStyle(.secondary)
                CopyPhotoOptionsView(
                    options: Binding(get: { draft.copyOptions }, set: { workspace.setCopyPhotoOptions($0, for: draft) }),
                    sourcePath: draft.source?.url.path, chosenPath: draft.primary?.url.path,
                    needsDestinationReconnect: draft.copyNeedsDestinationReconnect,
                    templateAvailable: workspace.saved.template.hasContent,
                    captionTemplates: workspace.saved.namedCaptionTemplates,
                    presets: workspace.saved.copyPhotoPresets ?? [],
                    chooseFolder: { workspace.chooseCopyPhotoFolder(draft) },
                    loadPreset: { workspace.loadCopyPhotoPreset($0, in: draft) },
                    savePreset: { workspace.saveCopyPhotoPreset($0, from: draft) },
                    deletePreset: { workspace.deleteCopyPhotoPreset($0) }
                )
            }
            if draft.rename {
                Form {
                    TextField("Prefix", text: $draft.prefix, prompt: Text("Assignment_"))
                    HStack {
                        TextField("Start", value: $draft.start, format: .number.grouping(.never))
                        Stepper("Digits: \(draft.padding)", value: $draft.padding, in: 1...12)
                    }
                }
                if let name = try? RenameRecipe(prefix: draft.prefix, start: draft.start, padding: draft.padding).filename(groupOffset: 0, extension: "ARW") {
                    Text(name).monospaced().font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .disabled(draft.preparing)
    }

    private func ingestSummary(_ preview: IngestPreview) -> some View {
        let sizes = Dictionary(grouping: preview.items, by: \.role).mapValues { items in
            (files: items.count, bytes: items.reduce(Int64(0)) { $0 + $1.bytes })
        }
        return VStack(alignment: .leading, spacing: 8) {
            Text("\(preview.captureCount) \(preview.captureCount == 1 ? "capture" : "captures") to ingest")
                .font(.headline)
            ingestDestination("Primary", url: preview.primary, counts: sizes[.primary])
            if let backup = preview.backup { ingestDestination("Backup", url: backup, counts: sizes[.backup]) }
            if let name = draft.previewCaptionTemplateName {
                Text("Use “\(name)” for the ingested XMP.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if preview.skippedCaptureCount > 0 {
                Text("\(preview.skippedCaptureCount) previously verified \(preview.skippedCaptureCount == 1 ? "capture" : "captures") skipped")
                    .foregroundStyle(.secondary)
            }
            if !preview.items.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(preview.items) { item in
                            HStack(spacing: 8) {
                                Text(item.destination.lastPathComponent).font(.callout.weight(.medium))
                                Spacer(minLength: 5)
                                Text(item.role == .primary ? "Primary" : "Backup")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Text(item.destination.deletingLastPathComponent().path)
                                .font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                            Divider()
                        }
                    }
                    .padding(8)
                }
                .frame(height: min(300, CGFloat(preview.items.count * 42)))
                .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    private func ingestDestination(_ title: String, url: URL, counts: (files: Int, bytes: Int64)?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(title) · \(counts?.files ?? 0) files · \(ByteCountFormatter.string(fromByteCount: counts?.bytes ?? 0, countStyle: .file))")
                .font(.callout.weight(.medium))
            Text(url.path).foregroundStyle(.secondary).font(.caption)
                .lineLimit(1).truncationMode(.middle).help(url.path)
        }
    }

    private func copySummary(_ preview: PhotoCopyPreview) -> some View {
        let skipped = preview.skippedGroups.count
        let count = draft.copyCaptures.count - skipped
        let names = preview.skippedGroups.prefix(5).map { draft.copyCaptures[$0].filename }
        return VStack(alignment: .leading, spacing: 8) {
            Text(preview.destination.path)
                .lineLimit(2).truncationMode(.middle)
                .help(preview.destination.path)
            Text("\(preview.items.count) files · \(count) \(count == 1 ? "capture" : "captures")")
                .foregroundStyle(.secondary)
            if skipped > 0 {
                Text("\(skipped) \(skipped == 1 ? "capture has" : "captures have") a name conflict and will be skipped.")
                    .foregroundStyle(.orange)
                Text(names.joined(separator: ", ") + (skipped > names.count ? ", …" : ""))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let name = draft.previewCaptionTemplateName {
                Text("Use “\(name)” for the copied XMP.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !preview.items.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(preview.items) { item in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.destination.lastPathComponent).font(.callout.weight(.medium))
                                Text(item.source.lastPathComponent)
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                            Divider()
                        }
                    }
                }
                .frame(height: min(300, CGFloat(preview.items.count * 44)))
                .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    private func planSummary(_ plan: FileJob) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("\(plan.items.count) file \(plan.items.count == 1 ? "action" : "actions") · \(draft.groups.count) \(draft.groups.count == 1 ? "capture" : "captures")")
                .foregroundStyle(.secondary)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(plan.items) { item in
                        HStack(spacing: 10) {
                            Image(systemName: "arrow.right").foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.destination.lastPathComponent).font(.callout.weight(.medium))
                                Text(item.source.lastPathComponent + " → " + item.destination.deletingLastPathComponent().path)
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            }
                            Spacer()
                            Text(item.role.rawValue.capitalized).font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(8)
                        Divider()
                    }
                }
            }
            .frame(height: min(300, CGFloat(plan.items.count * 44)))
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
        }
    }
}

struct TransferHistoryView: View {
    let workspace: Workspace
    @Environment(\.dismiss) private var dismiss
    @State private var jobID: UUID?

    private var jobs: [FileJob] {
        if let current = workspace.currentJob {
            return [current] + workspace.history.filter { $0.id != current.id }
        }
        return workspace.history
    }

    private var selected: FileJob? { jobs.first { $0.id == jobID } ?? jobs.first }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text("Transfer History").font(.title2.bold())
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if jobs.isEmpty {
                ContentUnavailableView("No transfer records", systemImage: "tray")
            } else {
                HStack(alignment: .top, spacing: 12) {
                    List(selection: $jobID) {
                        ForEach(jobs) { job in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(job.kind.rawValue.capitalized + " · " + job.createdAt.formatted(date: .abbreviated, time: .shortened))
                                TransferHistoryCount(workspace: workspace, job: job)
                            }
                            .tag(job.id)
                        }
                    }
                    .frame(width: 215)
                    if let selected {
                        details(selected)
                    }
                }
            }
            if let message = workspace.operationMessage {
                Text(message).foregroundStyle(.secondary).font(.callout)
            }
        }
        .padding(18)
        .frame(width: 762, height: 470)
    }

    private func details(_ job: FileJob) -> some View {
        let running = workspace.runningTransfer && workspace.currentJob?.id == job.id
        return VStack(alignment: .leading, spacing: 7) {
            TransferHistoryDestinations(workspace: workspace, job: job, running: running)
            List(job.items) { item in
                TransferHistoryItemRow(workspace: workspace, original: item, running: running)
            }
            HStack {
                if running {
                    Button("Stop", action: workspace.stopTransfer)
                } else if !job.isComplete {
                    Button("Resume Unfinished Files") { workspace.retry(job) }
                        .disabled(workspace.runningTransfer)
                }
                Spacer()
            }
        }
    }
}

private struct TransferHistoryCount: View {
    let workspace: Workspace
    let job: FileJob

    var body: some View {
        let progress = workspace.runningTransfer && workspace.currentJob?.id == job.id
            ? workspace.liveTransferProgress : nil
        Text("\(progress?.completedCount ?? job.completedCount)/\(job.items.count) verified")
            .font(.caption).foregroundStyle(.secondary).monospacedDigit()
    }
}

private struct TransferHistoryDestinations: View {
    let workspace: Workspace
    let job: FileJob
    let running: Bool

    var body: some View {
        if running {
            if let progress = workspace.liveTransferProgress, progress.backup.total > 0 {
                counts(primary: progress.primary.completed, of: progress.primary.total,
                       backup: progress.backup.completed, of: progress.backup.total)
            }
        } else {
            let backup = job.items.filter { $0.role == .backup }
            if !backup.isEmpty {
                let primary = job.items.filter { $0.role == .primary }
                counts(primary: primary.count { $0.status == .complete }, of: primary.count,
                       backup: backup.count { $0.status == .complete }, of: backup.count)
            }
        }
    }

    private func counts(primary: Int, of primaryTotal: Int, backup: Int, of backupTotal: Int) -> some View {
        Text("Primary \(primary)/\(primaryTotal) · Backup \(backup)/\(backupTotal)")
            .font(.caption.weight(.semibold)).monospacedDigit()
    }
}

private struct TransferHistoryItemRow: View {
    let workspace: Workspace
    let original: FileJobItem
    let running: Bool

    var body: some View {
        let item = (running ? workspace.runningTransferItems[original.id] : nil) ?? original
        VStack(alignment: .leading, spacing: 3) {
            Label(item.destination.lastPathComponent, systemImage: icon(item.status))
            Text(item.role.rawValue.capitalized + " · " + item.status.rawValue.capitalized)
                .font(.caption).foregroundStyle(.secondary)
            if let error = item.error {
                Text(error).font(.caption).foregroundStyle(.orange)
            }
        }
        .help(item.destination.path)
    }

    private func icon(_ status: FileJobStatus) -> String {
        switch status {
        case .pending: "clock"
        case .failed: "exclamationmark.circle"
        case .complete: "checkmark.circle"
        }
    }
}
