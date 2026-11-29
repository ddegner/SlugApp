import AppKit
import FrameReviewCore
import SwiftUI
import UniformTypeIdentifiers

private struct ExportWindowRegistration: NSViewRepresentable {
    let workspace: Workspace

    func makeNSView(context: Context) -> RegistrationView {
        let view = RegistrationView()
        view.workspace = workspace
        return view
    }

    func updateNSView(_ view: RegistrationView, context: Context) {}

    final class RegistrationView: NSView {
        weak var workspace: Workspace?
        private weak var registeredWindow: NSWindow?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window {
                workspace?.exportWindow = window
            } else if workspace?.exportWindow === registeredWindow {
                workspace?.exportWindow = nil
            }
            registeredWindow = window
        }
    }
}

struct ExportWindowView: View {
    let workspace: Workspace
    @State private var choosesFolder = false
    @State private var folderPickerDraftID: UUID?
    @State private var folderPickerPluginID: String?

    private var workflow: ExportWorkflow { workspace.exports }
    private var preparingExport: Bool {
        if case .preparing = workflow.activity { return true }
        return false
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let draft = workflow.draft { setup(draft) }
            Divider()
            footer
        }
        .padding(22)
        .frame(minWidth: 520, minHeight: 345)
        .windowDismissBehavior(preparingExport ? .disabled : .automatic)
        .background {
            ExportWindowRegistration(workspace: workspace)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .task(id: workflow.draft?.id) { await workflow.loadPlugins() }
        .onAppear { workflow.windowVisible = true }
        .onDisappear { workflow.windowClosed() }
        .fileImporter(isPresented: $choosesFolder, allowedContentTypes: [.folder]) { result in
            defer { folderPickerDraftID = nil; folderPickerPluginID = nil }
            guard let draft = workflow.draft, draft.id == folderPickerDraftID, draft.pluginID == folderPickerPluginID,
                  !workflow.isWorking else { return }
            do {
                try draft.setDestinationFolder(result.get())
            } catch {
                draft.error = error.localizedDescription
            }
        }
    }

    private func setup(_ draft: ExportDraft) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(verbatim: draft.source.url.lastPathComponent)
                        .lineLimit(1)
                        .help(draft.source.url.path)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 8)
                    Text("\(draft.captures.count) selected").monospacedDigit()
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                if workflow.loadingPlugins {
                    ProgressView("Finding exporters…").controlSize(.small)
                } else if draft.plugins.isEmpty {
                    Text("No exporters installed").foregroundStyle(.secondary)
                    HStack {
                        Button("Open Exporters Folder", systemImage: "folder", action: revealExporters)
                        Button("Reload Exporters", systemImage: "arrow.clockwise") { Task { await workflow.loadPlugins() } }
                            .labelStyle(.iconOnly)
                    }
                } else if let descriptor = draft.plugin?.descriptor {
                    Picker("Exporter", selection: Binding(get: { draft.pluginID }, set: draft.select)) {
                        ForEach(draft.plugins) { plugin in Text(plugin.descriptor.displayName).tag(Optional(plugin.id)) }
                    }
                    destination(draft, descriptor: descriptor)
                    ForEach(descriptor.options, id: \.key) { option in optionField(option, draft: draft) }
                    if draft.offersSavedXMP {
                        Toggle("Embed saved XMP", isOn: Binding(get: { draft.embedSavedXMP }, set: { draft.embedSavedXMP = $0 }))
                            .toggleStyle(.checkbox)
                            .help("Include saved captions, ratings, and other XMP fields in the exported JPEGs.")
                    }
                    scope(draft)
                }
                if let error = draft.error {
                    Text(error).foregroundStyle(.orange).font(.callout)
                }
                if let warning = draft.resendWarning {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("A previous export may have left files at this destination. Check its result or inspect the destination before sending all \(draft.captures.count) selected photos again.")
                        Text("\(warning.accepted) reported exported · \(warning.failed) failed · \(warning.pending) pending")
                            .monospacedDigit()
                        Button("Check Result") {
                            workspace.openJobLog(jobID: warning.jobID)
                            workspace.checkExportResult(warning.jobID)
                        }
                        .disabled(!workflow.canPerformJobAction)
                    }
                    .foregroundStyle(.orange).font(.callout)
                }
                if !draft.pluginIssues.isEmpty {
                    let issues = draft.pluginIssues.joined(separator: "\n")
                    Text(verbatim: issues).foregroundStyle(.orange).font(.caption).lineLimit(2).help(issues)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollBounceBehavior(.basedOnSize)
        .disabled(workflow.isWorking)
    }

    @ViewBuilder private func destination(_ draft: ExportDraft, descriptor: ExportPluginDescriptor) -> some View {
        if descriptor.effectiveDestinationKind == .folder {
            VStack(alignment: .leading, spacing: 4) {
                Text(descriptor.destinationLabel).font(.caption).foregroundStyle(.secondary)
                Button("Choose Folder…") {
                    folderPickerDraftID = draft.id
                    folderPickerPluginID = draft.pluginID
                    choosesFolder = true
                }
                if let path = draft.destinationFolder?.url.path {
                    TransferDestinationPath(path)
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 4) {
                Text(descriptor.destinationLabel).font(.caption).foregroundStyle(.secondary)
                TextField(descriptor.destinationLabel, text: Binding(get: { draft.destinationText }, set: { draft.destinationText = $0 }),
                          prompt: Text(""))
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel(descriptor.destinationLabel)
            }
        }
    }

    @ViewBuilder private func optionField(_ option: ExportOptionDefinition, draft: ExportDraft) -> some View {
        let text = Binding<String>(get: {
            if case let .text(value) = draft.options[option.key] { return value }
            return ""
        }, set: { draft.options[option.key] = $0.isEmpty ? nil : .text($0) })
        switch option.kind {
        case .text:
            TextField(option.label, text: text).textFieldStyle(.roundedBorder)
        case .boolean:
            Toggle(option.label, isOn: Binding(get: { draft.options[option.key] == .flag(true) },
                                               set: { draft.options[option.key] = .flag($0) }))
                .toggleStyle(.checkbox)
        case .choice:
            Picker(option.label, selection: text) {
                Text("Choose…").tag("")
                ForEach(option.choices ?? [], id: \.self) { Text(verbatim: $0).tag($0) }
            }
        }
    }

    private func scope(_ draft: ExportDraft) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("\(draft.scope.includedFiles) \(draft.scope.includedFiles == 1 ? "file" : "files") to export")
                .foregroundStyle(.secondary)
            if draft.scope.omittedFiles > 0 {
                Text("\(draft.scope.omittedFiles) unsupported \(draft.scope.omittedFiles == 1 ? "file" : "files") excluded")
                    .foregroundStyle(.secondary)
            }
            if draft.scope.incompatibleCaptures > 0 {
                Text("\(draft.scope.incompatibleCaptures) \(draft.scope.incompatibleCaptures == 1 ? "frame has" : "frames have") no supported image.")
                    .foregroundStyle(.orange)
            }
            DisclosureGroup("Selected Photos") {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(draft.captures.prefix(10)) { capture in Text(verbatim: capture.filename).lineLimit(1) }
                    if draft.captures.count > 10 { Text("\(draft.captures.count - 10) more") }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .font(.callout)
    }

    private var footer: some View {
        HStack {
            if !workflow.isWorking {
                Button("Recent Exports", systemImage: "clock.arrow.circlepath") { workspace.openJobLog(workflow: .export) }
                    .labelStyle(.iconOnly).help("Recent Exports")
            }
            Spacer()
            if case let .preparing(id, completed, total) = workflow.activity {
                ProgressView(workflow.waitingForMetadata ? "Saving metadata…" : "Preparing \(completed) of \(total)",
                             value: Double(completed), total: Double(total))
                    .controlSize(.small)
                    .frame(maxWidth: 180)
                Button("Stop") { Task { await workflow.stop(jobID: id) } }
            } else if let draft = workflow.draft, let warning = draft.resendWarning {
                Button("Resend All \(draft.captures.count) \(draft.captures.count == 1 ? "Frame" : "Frames")") {
                    workspace.startExport(draft, confirmingResend: warning)
                }
                .disabled(!workflow.canPerformJobAction || !draft.canStart)
            } else if let draft = workflow.draft {
                Button("Export \(draft.captures.count) \(draft.captures.count == 1 ? "Frame" : "Frames")") {
                    workspace.startExport(draft)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!workflow.canPerformJobAction || !draft.canStart)
            }
        }
    }

    private func revealExporters() {
        do {
            var directory = try ExportPluginRunner.scriptsDirectory()
            while !FileManager.default.fileExists(atPath: directory.path), directory.path != "/" {
                directory.deleteLastPathComponent()
            }
            NSWorkspace.shared.open(directory)
        } catch { workflow.draft?.error = error.localizedDescription }
    }
}

struct JobLogExportDetails: View {
    let workspace: Workspace
    let jobID: UUID
    let isSelected: @MainActor () -> Bool
    @State private var loadError: String?

    private var workflow: ExportWorkflow { workspace.exports }
    private var record: ExportJobRecord? { workflow.record(for: jobID) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let record {
                Text(verbatim: record.exporterName)
                    .font(.headline)
                Text(verbatim: record.manifest.destination)
                    .lineLimit(1).truncationMode(.middle).help(record.manifest.destination)
                    .textSelection(.enabled)
                Text("\(record.accepted) exported · \(record.failed) failed · \(record.pending) pending")
                    .monospacedDigit().foregroundStyle(.secondary)
                stateNote(record)
                DisclosureGroup("Photo Results") { photoResults(record) }
                actions(record)
            } else if let loadError {
                Text(verbatim: loadError).foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small).accessibilityLabel("Loading Export Result")
            }
            if let error = workflow.jobError(for: jobID) {
                Text(verbatim: error).foregroundStyle(.orange).textSelection(.enabled)
            }
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .task(id: jobID) {
            guard record == nil else { return }
            loadError = nil
            do { try await workflow.loadRecord(jobID) }
            catch {
                guard !Task.isCancelled, isSelected() else { return }
                loadError = error.localizedDescription
            }
        }
    }

    @ViewBuilder private func stateNote(_ record: ExportJobRecord) -> some View {
        if record.deliveryUnknown, workflow.activity?.jobID != record.id {
            Text("Delivery unknown. Check Result or inspect the destination.").foregroundStyle(.orange)
        } else if JobStatus.exportOutcome(record).phase == .stopped {
            Text(JobStatus.Phase.stopped.title).foregroundStyle(.secondary)
        }
        if let message = record.message { Text(verbatim: message).foregroundStyle(.orange) }
    }

    private func photoResults(_ record: ExportJobRecord) -> some View {
        let outcomes = Dictionary(uniqueKeysWithValues: record.outcomes.map { ($0.id, $0) })
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 5) {
                ForEach(record.manifest.captures, id: \.id) { capture in
                    let outcome = outcomes[capture.id]
                    let image = capture.files.first { $0.kind == .raster || $0.kind == .raw } ?? capture.files.first
                    let filename = image?.path.split(separator: "/").last.map(String.init) ?? "Frame"
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(verbatim: filename)
                            Spacer()
                            Text(photoResultTitle(outcome)).foregroundStyle(.secondary)
                        }
                        if let identifier = outcome?.outputIdentifier, identifier != filename {
                            Text(verbatim: identifier).font(.caption).foregroundStyle(.secondary)
                        }
                        if let message = outcome?.message {
                            Text(verbatim: message).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: 150)
        .scrollBounceBehavior(.basedOnSize)
    }

    private func photoResultTitle(_ result: ExportCaptureResult?) -> String {
        switch result?.status {
        case .accepted: "Exported"
        case .failed: "Failed"
        case .pending, nil: "Pending"
        }
    }

    private func actions(_ record: ExportJobRecord) -> some View {
        HStack {
            Spacer()
            if workflow.checkingResultID == jobID {
                ProgressView("Checking Result…").controlSize(.small)
            } else if let activity = workflow.activity, activity.jobID == jobID {
                if case .sending(_, true) = activity {
                    Text("Stop requested").foregroundStyle(.secondary)
                } else {
                    Button("Stop") {
                        guard isSelected() else { return }
                        Task { await workflow.stop(jobID: jobID) }
                    }
                }
            } else {
                Button("Check Result") {
                    guard isSelected() else { return }
                    workspace.checkExportResult(jobID)
                }
                .disabled(!workflow.canPerformJobAction || record.stoppedBeforeLaunch)
            }
        }
    }
}
