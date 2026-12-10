import FrameReviewCore
import SwiftUI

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
        VStack(alignment: .leading, spacing: 15) {
            if draft.purpose == .rename { Text(draft.purpose.rawValue).font(.title2.bold()) }
            if draft.purpose == .ingest {
                options.disabled(draft.committing)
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
            } else if let notice = draft.ingestNotice {
                Label(notice, systemImage: "checkmark.circle")
                    .foregroundStyle(.secondary)
            }
            Divider()
            HStack {
                Button("Cancel", role: .cancel) { workspace.cancelTransferDraft(draft) }
                    .keyboardShortcut(.cancelAction)
                    .disabled(draft.committing)
                Spacer()
                if draft.purpose == .ingest {
                    ingestActions
                } else if draft.plan != nil || draft.copyPreview != nil {
                    if draft.waitingForCopyMetadata {
                        ProgressView("Saving metadata…").controlSize(.small)
                    } else if draft.committing { ProgressView().controlSize(.small) }
                    Button("Edit Options") { draft.invalidatePlan() }.disabled(draft.committing)
                    Button(commitTitle) { workspace.commitTransfer(draft) }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(draft.committing || draft.copyPreview?.items.isEmpty == true
                            || draft.copyPreview?.nameConflicts.isEmpty == false)
                } else if draft.preparing {
                    ProgressView(draft.waitingForCopyMetadata ? "Saving metadata…" : "Checking files and destinations…")
                        .controlSize(.small)
                    Button("Stop Checking", action: draft.cancelPreview)
                } else {
                    Button("Review Plan") { workspace.previewTransfer(draft) }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!draft.qualifies || copyTemplateIssue != nil)
                }
            }
        }
        .padding(22)
        .background {
            if draft.purpose == .ingest, colorScheme == .light {
                Color.primary.opacity(0.04)
            }
        }
        .frame(width: draft.purpose == .ingest ? nil : 610)
        .interactiveDismissDisabled(draft.committing)
    }

    private var copyTemplateIssue: String? {
        guard draft.purpose == .copyPhotos else { return nil }
        return workspace.copyMetadataCompatibilityIssue(for: draft.copyOptions)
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

    private var options: some View {
        let count = draft.renameCaptures.count
        let selection = "\(count) selected \(count == 1 ? "frame" : "frames") in view"
        return VStack(alignment: .leading, spacing: 12) {
            if draft.purpose == .ingest {
                IngestOptionsView(workspace: workspace, draft: draft)
            }
            if draft.purpose == .rename {
                Text("Preview new names for \(selection) and companion files.")
                    .foregroundStyle(.secondary)
            }
            if draft.purpose == .copyPhotos {
                CopyPhotoOptionsView(
                    options: Binding(get: { draft.copyOptions }, set: { workspace.setCopyPhotoOptions($0, for: draft) }),
                    captureCount: draft.copyCaptures.count, sourceFolder: draft.source?.url, provisionalExample: copyExample,
                    canCopyToSource: draft.canCopyToSource,
                    chosenPath: draft.primary?.url.path,
                    needsDestinationReconnect: draft.copyNeedsDestinationReconnect,
                    canEmbedSavedXMP: draft.copyCaptures.contains(where: draft.copyOptions.deliversJPEG),
                    defaultEmbedSavedXMP: workspace.preferences.metadataWriteMode.embedsJPEG,
                    templateAvailable: workspace.templateLibrary.current.hasStoredValues,
                    captionTemplates: workspace.templateLibrary.namedPresets,
                    metadataNamingVariables: workspace.copyMetadataNamingVariables(for: draft.copyOptions),
                    templateGPSFields: (try? workspace.copyMetadataTemplate(for: draft.copyOptions))
                        .map { MetadataTemplatePreparation($0).requestedGPSFields } ?? [],
                    templateIssue: copyTemplateIssue,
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
                .scrollContentBackground(colorScheme == .dark ? .hidden : .automatic)
                ForEach(draft.renameExamples) { example in
                    let names = example.source.lastPathComponent + " → " + example.destination
                    Text(verbatim: names)
                        .font(.caption.monospaced()).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).help(names)
                }
            }
        }
        .disabled(draft.preparing)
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
                && PhotoFile.Kind.isJPEGExtension(raster?.url.pathExtension ?? "")
            let image = useJPEG ? raster?.url ?? capture.primary.url : capture.primary.url
            let stem = try options.outputStem(original: capture.storageStem, on: date, offset: 0)
            return outputExample(folder: folder, image: image, stem: stem)
        } catch { return nil }
    }

    private func outputExample(folder: URL, image: URL, stem: String?) -> String {
        guard let stem else { return folder.appending(component: image.lastPathComponent).path }
        return folder.appending(component: stem).appendingPathExtension(image.pathExtension).path
    }

    private func copySummary(_ preview: PhotoCopyPreview) -> some View {
        let skipped = preview.skippedGroups.count
        let present = preview.alreadyPresentFileCount
        let toCopy = preview.items.count - present
        let metadata = CopyMetadataReviewField.summary(for: preview.items)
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
            captionTemplateSummary
            projectionSummary(embedded: preview.items.count { $0.embedsMetadata && !$0.isAlreadyPresent },
                              issues: preview.items.compactMap(\.metadataIssue))
            if !metadata.isEmpty {
                Divider()
                Text("Metadata to Write").font(.headline)
                ViewThatFits(in: .vertical) {
                    CopyMetadataReviewRows(fields: metadata, compact: true)
                        .fixedSize(horizontal: false, vertical: true)
                    ScrollView {
                        CopyMetadataReviewRows(fields: metadata, compact: true)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                }
                .frame(maxHeight: 145)
            } else if draft.previewCaptionTemplateName != nil && preview.nameConflicts.isEmpty {
                Text("0 metadata edits").font(.caption).foregroundStyle(.secondary)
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
                                        if items.contains(where: { $0.metadataWrite != nil }) {
                                            Label("Metadata", systemImage: "list.bullet.rectangle")
                                                .labelStyle(.iconOnly)
                                        }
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
                .frame(height: min(300, max(metadata.isEmpty ? 0 : 170, CGFloat(preview.items.count * 44))))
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
            if let issue = item.metadataIssue { projectionIssue(issue) }
            if let write = item.metadataWrite {
                CopyMetadataReviewRows(fields: CopyMetadataReviewField.fields(in: write))
                    .padding(.vertical, 4)
            }
        }
        .padding(.vertical, 3)
        .help(item.destination.path)
    }

    @ViewBuilder private func projectionSummary(embedded: Int, issues: [CopyMetadataIssue]) -> some View {
        let skipped = issues.count { $0.isSkipped }
        if embedded > 0 {
            Text("Embed metadata in \(embedded) copied \(embedded == 1 ? "file" : "files").")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        if skipped > 0 {
            Text("Embedded metadata will be skipped for \(skipped) \(skipped == 1 ? "file" : "files").")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func projectionIssue(_ issue: CopyMetadataIssue) -> some View {
        Text(verbatim: issue.reason)
            .font(.caption)
            .foregroundStyle(issue.isSkipped ? Color.secondary : Color.orange)
    }

    @ViewBuilder private var captionTemplateSummary: some View {
        if let name = draft.previewCaptionTemplateName {
            LabeledContent("Template", value: name)
                .font(.caption).foregroundStyle(.secondary)
        }
        if !draft.copyTemplateGPSFields.isEmpty {
            let fields = IngestLocationOverrides.fields.compactMap { field, _ in draft.copyTemplateGPSFields.contains(field) ? field.title : nil }
            Label("Use GPS for \(fields.joined(separator: ", "))", systemImage: "location")
                .font(.caption).foregroundStyle(.secondary)
        }
        if let warning = draft.copyTemplateLocationWarning {
            Label(warning, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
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

    private func planSummary(_ plan: FileJob) -> some View {
        let count = draft.rename ? draft.renameCaptures.count : draft.groups.count
        return VStack(alignment: .leading, spacing: 8) {
            Text("\(plan.items.count) file \(plan.items.count == 1 ? "action" : "actions") · \(count) \(count == 1 ? "capture" : "captures")")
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
