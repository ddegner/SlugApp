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
    var label = "Caption Template"

    var body: some View {
        Picker(label, selection: $selection) {
            Text("Keep Existing").tag(TransferCaptionTemplateChoice.none)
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

struct TransferOptionSection<Content: View>: View {
    let title: String
    let summary: String?
    @ViewBuilder let content: () -> Content
    @State private var isExpanded = false

    init(_ title: String, summary: String? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.summary = summary
        self.content = content
    }

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            content()
        } label: {
            HStack {
                Text(title)
                if !isExpanded, let summary {
                    Text(summary).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
    }
}

struct TransferOutputExample: View {
    let path: String

    var body: some View {
        Text(verbatim: path)
            .font(.caption.monospaced())
            .foregroundStyle(.secondary)
            .lineLimit(2)
            .truncationMode(.middle)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityLabel("Example output")
            .accessibilityValue(path)
            .help(path)
    }
}

struct TransferSheet: View {
    let workspace: Workspace
    @Bindable var draft: TransferDraft

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            if draft.purpose == .rename { Text(draft.purpose.rawValue).font(.title2.bold()) }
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
                Button("Cancel", role: .cancel) { workspace.cancelTransferDraft(draft) }
                    .keyboardShortcut(.cancelAction)
                    .disabled(draft.committing)
                Spacer()
                if draft.plan != nil || draft.copyPreview != nil || draft.ingestPreview != nil {
                    if draft.committing { ProgressView().controlSize(.small) }
                    Button("Edit Options") { draft.invalidatePlan() }.disabled(draft.committing)
                    Button(commitTitle) { workspace.commitTransfer(draft) }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(draft.committing || draft.copyPreview?.items.isEmpty == true
                            || draft.copyPreview?.nameConflicts.isEmpty == false
                            || draft.ingestPreview?.items.isEmpty == true)
                } else if draft.preparing {
                    ProgressView("Checking files and destinations…")
                        .controlSize(.small)
                    Button("Stop Checking", action: draft.cancelPreview)
                } else {
                    Button("Review Plan") { workspace.previewTransfer(draft) }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!draft.qualifies)
                }
            }
        }
        .padding(22)
        .frame(width: 610)
        .interactiveDismissDisabled(draft.committing)
    }

    private var commitTitle: String {
        let keepsMetadata = draft.previewCaptionTemplateName != nil && !draft.previewCaptionTemplateHasChanges
        switch draft.purpose {
        case .ingest: return keepsMetadata ? "Keep Metadata and Ingest" : "Start Ingest"
        case .rename: return "Rename Files"
        case .copyPhotos:
            if let preview = draft.copyPreview, !preview.items.isEmpty, preview.nameConflicts.isEmpty,
               preview.alreadyPresentFileCount == preview.items.count { return "Finish Copy" }
            return keepsMetadata ? "Keep Metadata and Copy" : "Copy Photos"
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
                    primaryPath: draft.primary?.url.path,
                    backupPath: draft.backup?.url.path,
                    provisionalExample: ingestExample,
                    defaultPrimaryPath: workspace.defaultIngestDestinationPath,
                    saveDefaultPrimary: { workspace.setDefaultIngestDestination(from: draft) },
                    clearDefaultPrimary: workspace.clearDefaultIngestDestination,
                    currentTemplate: workspace.saved.template,
                    captionTemplates: workspace.saved.namedCaptionTemplates,
                    presets: workspace.saved.ingestPresets ?? [],
                    addFolder: { workspace.chooseIngestFolders(draft) },
                    addMounted: { workspace.chooseIngestFolders(draft, startingAt: $0) },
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
                CopyPhotoOptionsView(
                    options: Binding(get: { draft.copyOptions }, set: { workspace.setCopyPhotoOptions($0, for: draft) }),
                    captureCount: draft.copyCaptures.count, provisionalExample: copyExample,
                    chosenPath: draft.primary?.url.path,
                    needsDestinationReconnect: draft.copyNeedsDestinationReconnect,
                    templateAvailable: workspace.saved.template.hasStoredValues,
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

    private var ingestExample: String? {
        guard let primary = draft.primary?.url, let source = draft.ingestSources.first,
              let capture = source.captures.first else { return nil }
        let options = draft.ingestOptions
        // Use only the source information already in memory. Review Plan resolves the full scope.
        guard options.lockFilter == .all, options.layout != .preserveHierarchy,
              let image = options.fileFilter.files(in: capture).first(where: { $0.kind.isImage }) else { return nil }
        let date = Date()
        let captureDay = options.usesCaptureDate ? "YYYY-MM-DD" : nil
        do {
            var folder = primary
            let jobFolder = try options.jobFolderComponents(on: date, captureDay: captureDay)
            for component in jobFolder {
                folder.append(component: component, directoryHint: .isDirectory)
            }
            if options.separateSources || options.layout == .sourceFolder {
                let name = source.lease.url.lastPathComponent
                folder.append(component: name.isEmpty || name == "/" ? "Source" : name, directoryHint: .isDirectory)
            }
            let stem = try options.outputStem(original: capture.storageStem, on: date, offset: 0,
                                              captureDay: captureDay, jobFolder: jobFolder)
            return outputExample(folder: folder, image: image.url, stem: stem)
        } catch { return nil }
    }

    private var copyExample: String? {
        guard let root = draft.copyDestinationRoot?.url, let capture = draft.copyCaptures.first else { return nil }
        let options = draft.copyOptions
        let date = Date()
        do {
            let folder = try options.destinationSubfolder(on: date).map {
                root.appending(component: $0, directoryHint: .isDirectory)
            } ?? root
            let raster = capture.raster
            let useJPEG = options.components == .jpegOnly && capture.isPair
                && ["jpg", "jpeg"].contains(raster?.url.pathExtension.lowercased() ?? "")
            let image = useJPEG ? raster?.url ?? capture.primary.url : capture.primary.url
            let stem = try options.outputStem(original: capture.storageStem, on: date, offset: 0)
            return outputExample(folder: folder, image: image, stem: stem)
        } catch { return nil }
    }

    private func outputExample(folder: URL, image: URL, stem: String?) -> String {
        guard let stem else { return folder.appending(component: image.lastPathComponent).path }
        return folder.appending(component: stem).appendingPathExtension(image.pathExtension).path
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
            captionTemplateSummary
            if preview.skippedCaptureCount > 0 {
                Text("\(preview.skippedCaptureCount) previously verified \(preview.skippedCaptureCount == 1 ? "capture" : "captures") skipped")
                    .foregroundStyle(.secondary)
            }
            if !preview.items.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(preview.captureRanges, id: \.lowerBound) { range in
                            DisclosureGroup {
                                ForEach(preview.items[range]) { item in
                                    plannedFile(item.source, to: item.destination, role: item.role)
                                }
                            } label: {
                                captureHeading(preview.items[range.lowerBound].source, actions: range.count)
                            }
                            Divider()
                        }
                    }
                }
                .frame(height: min(300, CGFloat(preview.items.count * 42)))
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
        let present = preview.alreadyPresentFileCount
        let toCopy = preview.items.count - present
        let names = preview.skippedGroups.prefix(5).map { draft.copyCaptures[$0].filename }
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
            if toCopy > 0 { captionTemplateSummary }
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
                                    Text(copyFileCounts(present: present, toCopy: range.count - present))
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
        return HStack(spacing: 6) {
            Text(verbatim: source == destination ? destination : source + " → " + destination)
                .font(.callout)
                .lineLimit(2)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            Text(item.isAlreadyPresent ? "Already present" : "To copy")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 3)
        .help(item.destination.path)
    }

    @ViewBuilder private var captionTemplateSummary: some View {
        if let name = draft.previewCaptionTemplateName {
            if draft.previewCaptionTemplateHasChanges {
                Text("Apply “\(name)” to the output metadata.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Label("All fields in “\(name)” are unchecked. Keep existing metadata.", systemImage: "info.circle")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func copyConflicts(_ conflicts: [PhotoCopyNameConflict]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                let count = conflicts.count
                Label("\(count) \(count == 1 ? "capture needs" : "captures need") attention", systemImage: "exclamationmark.triangle")
                    .font(.callout.weight(.medium)).foregroundStyle(.orange)
                Spacer()
                Menu("Resolve Conflicts") {
                    Button("Choose Unique Names") { reviewCopyConflicts(using: .unique) }
                    Button("Skip Conflicting Captures") { reviewCopyConflicts(using: .skip) }
                }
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
                                Text(draft.copyCaptures[conflict.group].filename).font(.callout.weight(.medium))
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

    private func reviewCopyConflicts(using policy: CopyPhotoCollision) {
        workspace.previewTransfer(draft, copyCollisionOverride: policy)
    }

    private func captureHeading(_ source: URL, actions: Int) -> some View {
        LabeledContent(source.deletingPathExtension().lastPathComponent) {
            Text("\(actions) \(actions == 1 ? "file action" : "file actions")")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func plannedFile(_ source: URL, to destination: URL, role: FileJobRole? = nil) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(source.lastPathComponent + " → " + destination.lastPathComponent).font(.callout)
                if let role {
                    Spacer()
                    Text(role.rawValue.capitalized).font(.caption).foregroundStyle(.secondary)
                }
            }
            Text(destination.deletingLastPathComponent().path).font(.caption).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle).help(destination.path)
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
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
                                Text((job.isPhotoCopy ? "Copy Photos" : job.kind.rawValue.capitalized)
                                     + " · " + job.createdAt.formatted(date: .abbreviated, time: .shortened))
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
                    if job.isPhotoCopy {
                        Text("Repeat Copy Photos with the same selection and destination.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else {
                        Button("Resume Unfinished Files") { workspace.retry(job) }
                            .disabled(workspace.runningTransfer)
                    }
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
