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
    private var sendingJobID: UUID? {
        if case let .sending(id, _) = workflow.activity { return id }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if workflow.showsResults { results }
            else if let draft = workflow.draft { setup(draft) }
            if let error = workflow.resultError {
                Text(error).foregroundStyle(.orange).font(.callout)
            }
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
                    scope(draft)
                }
                if let error = draft.error {
                    Text(error).foregroundStyle(.orange).font(.callout)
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
                HStack(spacing: 8) {
                    Button("Choose Folder…") {
                        folderPickerDraftID = draft.id
                        folderPickerPluginID = draft.pluginID
                        choosesFolder = true
                    }
                    if let path = draft.destinationFolder?.url.path {
                        Text(verbatim: path).lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(path)
                    }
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

    private var results: some View {
        VStack(alignment: .leading, spacing: 10) {
            if workflow.records.isEmpty {
                Text("No export results").foregroundStyle(.secondary)
            } else {
                Picker("Export", selection: Binding(get: { workflow.selectedRecordID }, set: { workflow.selectedRecordID = $0 })) {
                    ForEach(workflow.records) { record in
                        Text("\(record.exporterName) · \(record.createdAt.formatted(date: .abbreviated, time: .shortened))")
                            .tag(Optional(record.id))
                    }
                }
                if let record = workflow.selectedRecord {
                    let outcomes = Dictionary(uniqueKeysWithValues: record.outcomes.map { ($0.id, $0) })
                    let unfinished = record.manifest.captures.filter { outcomes[$0.id]?.status != .accepted }
                    Text(verbatim: record.manifest.destination)
                        .lineLimit(1).truncationMode(.middle).help(record.manifest.destination)
                    Text("\(record.accepted) exported · \(record.failed) failed · \(record.pending) pending")
                        .font(.headline).monospacedDigit()
                    if record.accepted < record.manifest.captures.count {
                        if record.interruptedOnQuit == true {
                            Text("Export interrupted. Start a new export.")
                                .foregroundStyle(.orange).font(.callout)
                        } else if record.cooperativeStopRequested == true, JobStatus.exportOutcome(record).phase == .stopped {
                            Text(JobStatus.Phase.stopped.title).foregroundStyle(.secondary).font(.callout)
                        } else if record.hasUnconfirmedExporterExit(activeJobID: sendingJobID) {
                            Text("Export may be incomplete. Start a new export.")
                                .foregroundStyle(.orange).font(.callout)
                                .help("Check Result for a newer receipt.")
                        }
                    }
                    if let message = record.message { Text(verbatim: message).foregroundStyle(.orange).font(.callout) }
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 6) {
                            ForEach(unfinished, id: \.id) { capture in
                                let outcome = outcomes[capture.id]
                                let image = capture.files.first { $0.kind == .raster || $0.kind == .raw } ?? capture.files.first
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack {
                                        Text(image?.path.split(separator: "/").last.map(String.init) ?? "Frame")
                                        Spacer()
                                        Text(outcome?.status == .failed ? "Failed" : "Pending").foregroundStyle(.secondary)
                                    }
                                    if let message = outcome?.message {
                                        Text(verbatim: message).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                }
            }
            Spacer(minLength: 0)
        }
    }

    private var footer: some View {
        HStack {
            if workflow.showsResults, workflow.draft != nil, !workflow.isWorking {
                Button("Back to Export") { workflow.showsResults = false }
            } else if !workflow.showsResults, !workflow.isWorking {
                Button("Recent Exports", systemImage: "clock.arrow.circlepath", action: workspace.showExportResults)
                    .labelStyle(.iconOnly).help("Recent Exports")
            }
            Spacer()
            switch workflow.activity {
            case let .preparing(id, completed, total):
                ProgressView("Preparing \(completed) of \(total)", value: Double(completed), total: Double(total))
                    .controlSize(.small)
                    .frame(maxWidth: 180)
                Button("Stop") { Task { await workflow.stop(jobID: id) } }
            case let .checkingRetry(id):
                ProgressView("Checking export…").controlSize(.small)
                Button("Stop") { Task { await workflow.stop(jobID: id) } }
            case let .sending(id, stopRequested):
                ProgressView(stopRequested ? "Stop requested" : "Exporting…").controlSize(.small)
                Button("Stop") { Task { await workflow.stop(jobID: id) } }.disabled(stopRequested)
            case nil:
                if workflow.showsResults {
                    let record = workflow.selectedRecord
                    Button("Check Result") {
                        if let record { workspace.checkExportResult(record.id) }
                    }
                    .disabled(record == nil || record?.stoppedBeforeLaunch == true)
                    if record?.canRetry == true {
                        Button("Retry Unfinished", action: workspace.retryExport)
                            .buttonStyle(.borderedProminent)
                            .disabled(!workspace.canRetryExport)
                    }
                } else if let draft = workflow.draft {
                    Button("Export \(draft.captures.count) \(draft.captures.count == 1 ? "Frame" : "Frames")") {
                        workspace.startExport(draft)
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!draft.canStart)
                }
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
