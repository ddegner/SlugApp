import Foundation
import FrameReviewCore
import SwiftUI
import UniformTypeIdentifiers

struct TemplateEditor: View {
    private enum TemplateToLoad {
        case blank
        case current(CaptionTemplate)
        case named(CaptionTemplatePreset)
        case file(CaptionTemplate, filename: String)

        var template: CaptionTemplate {
            switch self {
            case .blank: CaptionTemplate()
            case .current(let template), .file(let template, _): template
            case .named(let preset): preset.template
            }
        }

        var name: String {
            switch self {
            case .blank: "Blank Template"
            case .current: "Current Template"
            case .named(let preset): preset.name
            case .file(_, let filename): filename
            }
        }
    }

    private enum Prompt {
        case replaceDraft(TemplateToLoad)
        case saveNamed
        case renameNamed(CaptionTemplatePreset)
        case deleteNamed(CaptionTemplatePreset)
        case error(title: String, message: String)

        var title: String {
            switch self {
            case .replaceDraft: "Replace Template Draft?"
            case .saveNamed: "Save Named Template"
            case .renameNamed: "Rename Template"
            case .deleteNamed: "Delete Saved Template?"
            case .error(let title, _): title
            }
        }
    }

    let workspace: Workspace
    let mode: ReviewMode
    let direct: EditorialMetadataDraft?
    @Bindable private var session: BatchTemplateSession
    @State private var editingFields = false
    @State private var templateName = ""
    @State private var prompt: Prompt?
    @State private var fileDialogs = TemplateEditorFileDialogs()
    @State private var fileReadTask: Task<Void, Never>?

    private var window: ReviewWindow { mode == .grid ? .contactSheet : .preview }
    private var isFileOperationActive: Bool { fileDialogs.isActive || fileReadTask != nil }

    init(workspace: Workspace, mode: ReviewMode = .grid, direct: EditorialMetadataDraft? = nil) {
        self.workspace = workspace
        self.mode = mode
        self.direct = direct
        self.session = workspace.batchEditor
    }

    var body: some View {
        attachFileDialogs(content)
            .sheet(isPresented: $editingFields) {
                MetadataFieldsLayoutSheet(workspace: workspace, location: .batch)
            }
            .alert(prompt?.title ?? "", item: $prompt) { prompt in
                promptActions(prompt)
            } message: { prompt in
                promptMessage(prompt)
            }
            .onDisappear { fileReadTask?.cancel() }
    }

    @ViewBuilder private var content: some View {
        if direct == nil {
            editor.environment(\.ingestTabNavigation, session.tabNavigation)
        } else {
            selector
        }
    }

    private var selector: some View {
        HStack(spacing: 8) {
            Text("Template").font(.callout).foregroundStyle(.secondary)
            savedTemplatesMenu
        }
        .disabled(session.busy || isFileOperationActive)
    }

    private func attachFileDialogs<Content: View>(_ view: Content) -> some View {
        view
            .fileImporter(isPresented: $fileDialogs.showsOpenPanel, allowedContentTypes: [TemplateEditorFile.contentType]) { result in
                handleOpenTemplate(result)
            }
            .fileDialogConfirmationLabel("Open Template")
            .fileDialogMessage("Open XMP Metadata Template")
            .fileExporter(
                isPresented: $fileDialogs.showsExportPanel,
                document: fileDialogs.pendingExport,
                contentTypes: [TemplateEditorFile.contentType],
                defaultFilename: TemplateEditorFile.defaultFilename
            ) { result in
                handleExportTemplate(result)
            } onCancellation: {
                fileDialogs.cancelExport()
            }
            .fileDialogConfirmationLabel("Export Template")
            .fileDialogMessage("Export XMP Metadata Template")
    }

    private var editor: some View {
        let selection = BatchTemplateSelection(tab: workspace.activeTab, mode: mode)
        let fields = BatchTemplateFields(layout: workspace.metadataLayout(for: .batch), template: session.editing.draft,
                                         lookupAllowed: workspace.preferences.automaticLocationLookupEnabled)
        let hidden = session.hidden(fields, for: selection)
        let count = (session.applyingTo ?? selection)?.scope.count ?? 0
        let enabled = session.canApply(fields, to: selection, in: workspace) && !isFileOperationActive && !editingFields && prompt == nil
        let apply = ReviewCommandAction(isEnabled: enabled) {
            session.apply(fields, to: selection, in: workspace)
        }
        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Metadata").font(SidebarTypography.sectionHeading)
                    Spacer()
                    MetadataTemplateApplySummary(template: session.editing.draft, fields: fields)
                    InspectorEditButton(title: "Choose fields for Metadata") { editingFields = true }
                        .disabled(session.busy || isFileOperationActive)
                }
                selector
            }
            .padding(8)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    HiddenMetadataReview(changes: hidden, accepted: session.accepted) {
                        session.accepted = hidden
                    } omit: { field in
                        session.editing.draft.setTemplateFieldChecked(false, for: field)
                    }
                    if fields.preparation.requiredVariables.contains("slug") {
                        LabeledContent("Slug") {
                            TextField("Slug", text: $session.slug)
                                .labelsHidden().textFieldStyle(.roundedBorder)
                                .ingestMetadataTabStop().environment(\.ingestMetadataTabIndex, -2)
                                .help("Fills {slug} in the template fields.")
                        }
                    }
                    if fields.preparation.requiredVariables.contains("sequence") {
                        LabeledContent("Starting Sequence") {
                            TextField("Starting Sequence", text: $session.sequence)
                                .labelsHidden().monospacedDigit().textFieldStyle(.roundedBorder)
                                .ingestMetadataTabStop().environment(\.ingestMetadataTabIndex, -1)
                                .help("Numbers the selected frames in Contact Sheet order for {sequence}.")
                        }
                    }
                    MetadataTemplateForm(workspace: workspace, window: window, template: $session.editing.draft,
                                         fields: fields, inherited: session.inherited(from: workspace.ingestCreatorDefaults))
                        .id(session.revision)
                    if let issues = session.issues { BatchTemplateIssuesView(result: issues) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .disabled(session.busy || isFileOperationActive)
            }
            Divider()
            VStack(alignment: .leading, spacing: 5) {
                if let message = fields.templateToApply.validationError?.localizedDescription
                    ?? fields.preparation.inputIssue(slug: session.slug)
                    ?? workspace.batchTemplateConflict(for: selection) {
                    Text(message).font(.caption).foregroundStyle(.red)
                } else if fields.preparation.requiredVariables.contains("sequence"), session.sequenceStart == nil {
                    Text("Enter a valid starting sequence.").font(.caption).foregroundStyle(.red)
                } else if let warning = session.locationWarning {
                    Text(warning).font(.caption).foregroundStyle(.orange)
                } else if let status = session.status {
                    Text(verbatim: status).font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Button("Revert") {
                        session.editing.restoreSaved()
                        session.reset()
                    }.disabled(!session.editing.hasChanges || session.busy || isFileOperationActive)
                    Spacer(minLength: 0)
                    if session.busy || isFileOperationActive {
                        ProgressView().accessibilityLabel(session.busy ? "Applying template" : "Template file operation")
                    }
                    Button(count == 0 ? "Apply" : "Apply to \(count.formatted()) \(count == 1 ? "Frame" : "Frames")",
                           action: apply.perform)
                        .buttonStyle(.borderedProminent)
                        .disabled(!enabled)
                        .help(selection?.folder.path ?? "Select photos to apply this template")
                }.controlSize(.small)
            }.padding(8)
        }
        .font(SidebarTypography.item)
        .background {
            ReviewShortcutRegistration(workspace: workspace, window: window,
                actions: [.saveMetadata: apply, .saveAndNext: .unavailable, .saveAndPrevious: .unavailable],
                acceptsTextEditingShortcuts: true)
                .allowsHitTesting(false).accessibilityHidden(true)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("batch-template-editor")
        .onSubmit { apply.perform() }
        .onExitCommand { workspace.focusPhoto(in: window) }
        .onChange(of: selection?.scope) { resetFeedback(); session.accepted = nil }
        .onChange(of: session.editing.draft) { resetFeedback() }
        .onChange(of: session.slug) { resetFeedback() }
        .onChange(of: session.sequence) { resetFeedback() }
    }

    private func resetFeedback() {
        session.locationWarning = nil
        session.status = nil
        session.issues = nil
    }

    @ViewBuilder
    private func promptActions(_ prompt: Prompt) -> some View {
        switch prompt {
        case .replaceDraft(let target):
            Button("Keep Editing", role: .cancel) {}
            Button("Load Template", role: .destructive) { stage(target) }
        case .saveNamed:
            TextField("Template Name", text: $templateName)
            Button("Cancel", role: .cancel) {}
            Button(existingTemplateName ? "Replace" : "Save", action: saveNamedTemplate)
                .disabled(trimmedTemplateName.isEmpty)
        case .renameNamed(let preset):
            TextField("Template Name", text: $templateName)
            Button("Cancel", role: .cancel) {}
            Button("Rename") { renameTemplate(preset) }
                .disabled(trimmedTemplateName.isEmpty)
        case .deleteNamed(let preset):
            Button("Cancel", role: .cancel) {}
            Button("Delete Template", role: .destructive) { deleteTemplate(preset) }
        case .error:
            Button("OK", role: .cancel) {}
        }
    }

    @ViewBuilder
    private func promptMessage(_ prompt: Prompt) -> some View {
        switch prompt {
        case .replaceDraft(let target):
            Text("Loading \(target.name) will replace the unsaved changes in this form.")
        case .saveNamed, .renameNamed:
            EmptyView()
        case .deleteNamed(let preset):
            Text("Remove “\(preset.name)” from Saved Templates?")
        case .error(_, let message):
            Text(message)
        }
    }

    private var savedTemplatesMenu: some View {
        let presets = workspace.templateLibrary.namedPresets
        let valid = session.editing.draft.validationError == nil
        return MetadataTemplateSelector(name: direct == nil ? draftName : "None",
                                        edited: direct == nil && session.editing.hasChanges) {
            Button("None (Selected Photos)") { session.window = nil }
                .disabled(direct != nil)
            if direct != nil && session.initialized {
                Button("Resume \(draftName)") { workspace.showBatchTemplate(in: window) }
            }
            Divider()
            Button("Blank Template") { requestLoad(.blank) }
            Button(IngestMetadataPresets.freelance.name) {
                requestLoad(.named(IngestMetadataPresets.freelance))
            }
            Button("Current Template") {
                let current = workspace.templateLibrary.current
                requestLoad(current == IngestMetadataPresets.freelance.template
                            ? .named(IngestMetadataPresets.freelance)
                            : .current(current))
            }
            ForEach(presets, id: \.id) { preset in
                Button(preset.name) { requestLoad(.named(preset)) }
            }
            Divider()
            if direct == nil {
                Button("Save as Current", action: saveCurrentTemplate)
                    .help("Save the default used by Batch Edit and Ingest")
                    .disabled(!differsFromCurrent || !valid)
            }
            Button("Save As…") {
                if direct == nil, case .named(let id) = session.origin {
                    templateName = presets.first { $0.id == id }?.name ?? ""
                } else {
                    templateName = ""
                }
                prompt = .saveNamed
            }
            .disabled(direct.map { !$0.canApply || workspace.needsHiddenReview($0) } ?? !valid)
            if !presets.isEmpty {
                Menu("Rename Template") {
                    ForEach(presets, id: \.id) { preset in
                        Button(preset.name) {
                            templateName = preset.name
                            prompt = .renameNamed(preset)
                        }
                    }
                }
                Menu("Delete Template") {
                    ForEach(presets, id: \.id) { preset in
                        Button(preset.name, role: .destructive) { prompt = .deleteNamed(preset) }
                    }
                }
            }
            Divider()
            Button("Open XMP…", systemImage: "folder", action: openTemplateFile)
                .help("Load a batch metadata template from an XMP file")
            if direct == nil {
                Button("Export XMP…", systemImage: "square.and.arrow.up", action: exportTemplateFile)
                    .help("Export the active template fields to an XMP file")
                    .disabled(!session.editing.draft.hasContent)
            }
        }
    }

    private var draftName: String {
        switch session.origin {
        case .current: "Current Template"
        case .named(let id): workspace.templateLibrary.captionTemplateName(id: id)
        case .detached(let name): name
        }
    }

    private var trimmedTemplateName: String { templateName.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var existingTemplateName: Bool {
        workspace.templateLibrary.containsNamedPreset(named: trimmedTemplateName)
    }

    private var differsFromCurrent: Bool {
        session.editing.differs(from: workspace.templateLibrary.current)
    }

    private func saveCurrentTemplate() {
        guard differsFromCurrent, workspace.saveCurrentCaptionTemplate(session.editing.draft) else { return }
        session.editing.didSave()
        session.origin = .current
        session.status = "Saved as Current Template"
    }

    private func saveNamedTemplate() {
        do {
            let value: CaptionTemplate
            if let direct {
                guard direct.canApply, !workspace.needsHiddenReview(direct) else { return }
                value = try CaptionTemplate(importing: direct.patch)
            } else { value = session.editing.draft }
            let preset = try workspace.saveNamedCaptionTemplate(value, named: trimmedTemplateName,
                                                               ingestLayout: workspace.metadataLayout(for: .batch))
            if direct == nil {
                session.editing.didSave()
                session.origin = .named(preset.id)
                session.status = "Saved \(preset.name)"
            }
        } catch {
            reportNamedTemplateError("Could Not Save Template", error)
        }
    }

    private func renameTemplate(_ preset: CaptionTemplatePreset) {
        do {
            let renamed = try workspace.renameNamedCaptionTemplate(preset.id, to: trimmedTemplateName)
            session.status = "Renamed to \(renamed.name)"
        } catch {
            reportNamedTemplateError("Could Not Rename Template", error)
        }
    }

    private func deleteTemplate(_ preset: CaptionTemplatePreset) {
        do {
            try workspace.deleteNamedCaptionTemplate(preset.id)
            if case .named(let id) = session.origin, id == preset.id { session.origin = .detached(preset.name) }
            session.status = "Deleted \(preset.name)"
        } catch {
            reportNamedTemplateError("Could Not Delete Template", error)
        }
    }

    private func reportNamedTemplateError(_ title: String, _ error: any Error) {
        let message = error.localizedDescription
        Task { @MainActor in prompt = .error(title: title, message: message) }
    }

    private func openTemplateFile() {
        guard !isFileOperationActive else { return }
        fileDialogs.beginOpen()
    }

    private func exportTemplateFile() {
        guard !isFileOperationActive, session.editing.draft.hasContent else { return }
        do {
            try fileDialogs.beginExport(for: session.editing.draft)
        } catch {
            prompt = .error(title: "Could Not Export Template", message: error.localizedDescription)
        }
    }

    private func handleOpenTemplate(_ result: Result<URL, any Error>) {
        switch result {
        case .success(let url):
            guard fileReadTask == nil else { return }
            fileReadTask = Task {
                defer { fileReadTask = nil }
                do {
                    let template = try await Task.detached(priority: .userInitiated) {
                        try TemplateEditorFile.read(from: url)
                    }.value
                    try Task.checkCancellation()
                    requestLoad(.file(template, filename: url.lastPathComponent))
                } catch is CancellationError {
                    return
                } catch {
                    prompt = .error(title: "Could Not Open Template", message: error.localizedDescription)
                }
            }
        case .failure(let error):
            if !isUserCancelledError(error) {
                prompt = .error(title: "Could Not Open Template", message: error.localizedDescription)
            }
        }
    }

    private func handleExportTemplate(_ result: Result<URL, any Error>) {
        switch fileDialogs.finishExport(result) {
        case .exported(let status):
            session.status = status
        case .failed(let message):
            prompt = .error(title: "Could Not Export Template", message: message)
        case nil:
            break
        }
    }

    private func requestLoad(_ target: TemplateToLoad) {
        if session.editing.hasChanges && (direct != nil || session.editing.differs(from: target.template)) {
            prompt = .replaceDraft(target)
        } else {
            stage(target)
        }
    }

    private func stage(_ target: TemplateToLoad) {
        let origin: BatchTemplateSession.Origin
        switch target {
        case .blank, .file: origin = .detached(target.name)
        case .current: origin = .current
        case .named(let preset):
            origin = preset.id == IngestMetadataPresets.freelance.id ? .detached(preset.name) : .named(preset.id)
        }
        let load: @MainActor @Sendable () -> Void = { [workspace] in
            workspace.batchEditor.load(target.template, origin: origin, details: workspace.ingestCreatorDefaults)
        }
        if direct == nil { load() }
        else { workspace.showBatchTemplate(in: window, loading: load) }
    }
}

struct TemplateEditorFileDialogs {
    enum ExportOutcome: Equatable {
        case exported(String)
        case failed(String)
    }

    var showsOpenPanel = false
    var showsExportPanel = false
    private(set) var pendingExport: RawDataFileDocument?

    var isActive: Bool {
        showsOpenPanel || showsExportPanel || pendingExport != nil
    }

    mutating func beginOpen() {
        guard !isActive else { return }
        showsOpenPanel = true
    }

    mutating func beginExport(for draft: CaptionTemplate) throws {
        guard !isActive, draft.hasContent else { return }
        pendingExport = try TemplateEditorFile.prepareExport(for: draft)
        showsExportPanel = true
    }

    mutating func cancelExport() {
        showsExportPanel = false
        pendingExport = nil
    }

    mutating func finishExport(_ result: Result<URL, any Error>) -> ExportOutcome? {
        showsExportPanel = false
        pendingExport = nil
        switch result {
        case .success(let url):
            return .exported("Exported \(url.lastPathComponent)")
        case .failure(let error):
            guard !isUserCancelledError(error) else { return nil }
            return .failed(error.localizedDescription)
        }
    }
}

enum TemplateEditorFile {
    static let contentType = RawDataFileDocument.xmpContentType
    static let defaultFilename = "Caption Template"

    static func prepareExport(for draft: CaptionTemplate) throws -> RawDataFileDocument {
        RawDataFileDocument(data: try PhotoMechanicTemplate.encode(draft.interchangePatch))
    }

    static func read(from url: URL) throws -> CaptionTemplate {
        let patch = try withFileAccess(to: url) { try PhotoMechanicTemplate.read(from: url) }
        return try CaptionTemplate(importing: patch)
    }

    private static func withFileAccess<Value>(to url: URL, operation: () throws -> Value) rethrows -> Value {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        return try operation()
    }
}
