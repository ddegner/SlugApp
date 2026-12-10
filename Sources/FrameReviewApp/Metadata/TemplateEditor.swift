import AppKit
import Combine
import FrameReviewCore
import SwiftUI
import UniformTypeIdentifiers

struct TemplateEditor: View {
    private enum DraftOrigin {
        case current, named(UUID), detached(String)
    }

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
        case discardDraft
        case saveNamed
        case renameNamed(CaptionTemplatePreset)
        case deleteNamed(CaptionTemplatePreset)
        case error(title: String, message: String)

        var title: String {
            switch self {
            case .replaceDraft: "Replace Template Draft?"
            case .discardDraft: "Discard Template Changes?"
            case .saveNamed: "Save Named Template"
            case .renameNamed: "Rename Template"
            case .deleteNamed: "Delete Saved Template?"
            case .error(let title, _): title
            }
        }
    }

    @Bindable var workspace: Workspace
    @Environment(\.dismiss) private var dismiss
    @State private var editing: CaptionTemplateEditSession
    @State private var draftOrigin = DraftOrigin.current
    @State private var templateName = ""
    @State private var slug = ""
    @State private var sequence = "00001"
    @State private var preparation: Task<Void, Never>?
    @State private var execution: BatchTemplateExecution?
    @State private var applyError: String?
    @State private var prompt: Prompt?
    @State private var fileDialogs = TemplateEditorFileDialogs()
    @State private var fileReadTask: Task<Void, Never>?
    @State private var fileStatus: String?
    @State private var templateFieldsID = UUID()
    @MetadataTemplateLayoutPreference private var fieldLayout

    private var isFileOperationActive: Bool {
        fileDialogs.isActive || fileReadTask != nil
    }

    init(workspace: Workspace) {
        self.workspace = workspace
        _editing = State(initialValue: CaptionTemplateEditSession(saved: workspace.templateLibrary.current))
    }

    var body: some View {
        attachFileDialogs(editorSurface)
    }

    private var editorSurface: some View {
        editor
            .padding(20)
            .frame(width: 570)
            .disabled(isFileOperationActive)
            .interactiveDismissDisabled(editing.hasChanges || isFileOperationActive || isApplying || result != nil)
            .onDisappear {
                preparation?.cancel()
                fileReadTask?.cancel()
                fileReadTask = nil
            }
            .onChange(of: result?.isSuccessful) { _, successful in
                if successful == true, result?.review.locationWarning == nil { dismiss() }
            }
            .alert(prompt?.title ?? "", isPresented: Binding(
                get: { prompt != nil },
                set: { if !$0 { prompt = nil } }
            ), presenting: prompt) { prompt in
                promptActions(prompt)
            } message: { prompt in
                promptMessage(prompt)
            }
    }

    private func attachFileDialogs<Content: View>(_ view: Content) -> some View {
        view
            .fileImporter(isPresented: $fileDialogs.showsOpenPanel, allowedContentTypes: [TemplateEditorFile.contentType]) { result in
                handleOpenTemplate(result)
            }
            .fileDialogConfirmationLabel("Open Template")
            .fileDialogMessage("Open Photo Mechanic XMP Template")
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
            .fileDialogMessage("Export Photo Mechanic XMP Template")
    }

    private var result: BatchTemplateResult? { execution?.result }
    private var isApplying: Bool { preparation != nil || (execution != nil && result == nil) }
    private var canEdit: Bool { !isApplying && result == nil }

    private var editor: some View {
        let selected = workspace.currentSelection.count
        let hidden = (workspace.activeTab?.selection.count ?? selected) - selected
        let preparation = MetadataTemplatePreparation(editing.draft)
        let fields = BatchTemplateFields(layout: fieldLayout, template: editing.draft, preparation: preparation,
                                         lookupAllowed: workspace.preferences.automaticLocationLookupEnabled)
        let usesSlug = preparation.requiredVariables.contains("slug")
        let usesSequence = preparation.requiredVariables.contains("sequence")
        let validationError = editing.draft.validationError
        return VStack(alignment: .leading, spacing: 12) {
            MetadataTemplateHeader(title: "Batch Template", layout: $fieldLayout, requiredFields: fields.required)
                .disabled(!canEdit)
            if hidden > 0 {
                Text("\(hidden) selected outside view")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            MetadataTemplateForm(template: $editing.draft, fields: fields)
                .id(templateFieldsID)
                .disabled(!canEdit)
            if usesSlug {
                LabeledContent("Slug") {
                    TextField("Slug", text: $slug)
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .help("Fills {slug} in the template fields.")
                }
                .disabled(!canEdit)
            }
            if usesSequence {
                LabeledContent("Starting Sequence") {
                    TextField("Starting Sequence", text: $sequence)
                        .labelsHidden()
                        .monospacedDigit()
                        .textFieldStyle(.roundedBorder)
                        .help("Numbers the selected frames in Contact Sheet order for {sequence}.")
                }
                .disabled(!canEdit)
            }
            if let message = validationError?.localizedDescription ?? preparation.compatibilityIssue ?? applyError {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            if let warning = result?.review.locationWarning {
                Text(warning).font(.caption).foregroundStyle(.orange)
            }
            if let result, !isApplying, !result.isSuccessful {
                BatchTemplateIssuesView(result: result)
            }
            Divider()
            HStack {
                savedTemplatesMenu
                    .disabled(!canEdit)
                MetadataTemplateApplySummary(template: editing.draft, fields: fields)
                    .disabled(isApplying)
                Spacer(minLength: 0)
                if isFileOperationActive {
                    ProgressView().controlSize(.small)
                        .accessibilityLabel("Template file operation")
                } else if let fileStatus {
                    Text(fileStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(fileStatus)
                }
                if let result {
                    Button("Done") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                    let count = result.retryableIDs.count
                    if count > 0 {
                        Button(frameAction("Retry", count: count)) { startApply(retrying: result) }
                            .buttonStyle(.borderedProminent)
                            .disabled(isApplying)
                    }
                } else {
                    Button("Close", action: close)
                        .keyboardShortcut(.cancelAction)
                    Button(selected == 0 ? "Apply" : frameAction("Apply to", count: selected)) { startApply() }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent)
                        .disabled(isApplying || validationError != nil || !preparation.hasWork || selected == 0
                                  || preparation.inputIssue(slug: slug) != nil || (usesSequence && sequenceStart == nil))
                }
            }
        }
    }

    private func frameAction(_ action: String, count: Int) -> String {
        "\(action) \(count.formatted()) \(count == 1 ? "Frame" : "Frames")"
    }

    @ViewBuilder
    private func promptActions(_ prompt: Prompt) -> some View {
        switch prompt {
        case .replaceDraft(let target):
            Button("Keep Editing", role: .cancel) {}
            Button("Load Template", role: .destructive) { stage(target) }
        case .discardDraft:
            Button("Keep Editing", role: .cancel) {}
            Button("Discard Changes", role: .destructive) {
                editing.restoreSaved()
                dismiss()
            }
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
        case .discardDraft, .saveNamed, .renameNamed:
            EmptyView()
        case .deleteNamed(let preset):
            Text("Remove “\(preset.name)” from Saved Templates?")
        case .error(_, let message):
            Text(message)
        }
    }

    private var savedTemplatesMenu: some View {
        let presets = workspace.templateLibrary.namedPresets
        let valid = editing.draft.validationError == nil
        return MetadataTemplateSelector(name: draftName, edited: editing.hasChanges) {
            Button("Blank Template") { requestLoad(.blank) }
            Button("Current Template") { requestLoad(.current(workspace.templateLibrary.current)) }
            ForEach(presets, id: \.id) { preset in
                Button(preset.name) { requestLoad(.named(preset)) }
            }
            Divider()
            Button("Save as Current", action: saveCurrentTemplate)
                .help("Save the default used by Batch Template, Copy Photos, and Ingest")
                .disabled(!editing.differs(from: workspace.templateLibrary.current) || !valid)
            Button("Save As…") {
                if case .named(let id) = draftOrigin {
                    templateName = presets.first { $0.id == id }?.name ?? ""
                } else {
                    templateName = ""
                }
                prompt = .saveNamed
            }
            .disabled(!valid || !editing.draft.hasStoredValues)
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
                .help("Load a Photo Mechanic XMP template")
            Button("Export XMP…", systemImage: "square.and.arrow.up", action: exportTemplateFile)
                .help("Export a Photo Mechanic XMP template")
                .disabled(!editing.draft.hasContent)
        }
    }

    private var draftName: String {
        switch draftOrigin {
        case .current: "Current Template"
        case .named(let id): workspace.templateLibrary.captionTemplateName(id: id)
        case .detached(let name): name
        }
    }

    private var trimmedTemplateName: String { templateName.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var existingTemplateName: Bool {
        workspace.templateLibrary.namedPresets.contains {
            $0.name.caseInsensitiveCompare(trimmedTemplateName) == .orderedSame
        }
    }

    private func close() {
        if execution != nil { dismiss() }
        else if editing.hasChanges { prompt = .discardDraft }
        else { dismiss() }
    }

    private func saveCurrentTemplate() {
        guard editing.differs(from: workspace.templateLibrary.current),
              workspace.saveCurrentCaptionTemplate(editing.draft) else { return }
        editing.didSave()
        draftOrigin = .current
        fileStatus = "Saved as Current Template"
    }

    private func saveNamedTemplate() {
        do {
            let preset = try workspace.saveNamedCaptionTemplate(editing.draft, named: trimmedTemplateName)
            editing.didSave()
            draftOrigin = .named(preset.id)
            fileStatus = "Saved \(preset.name)"
        } catch {
            reportNamedTemplateError("Could Not Save Template", error)
        }
    }

    private func renameTemplate(_ preset: CaptionTemplatePreset) {
        do {
            let renamed = try workspace.renameNamedCaptionTemplate(preset.id, to: trimmedTemplateName)
            fileStatus = "Renamed to \(renamed.name)"
        } catch {
            reportNamedTemplateError("Could Not Rename Template", error)
        }
    }

    private func deleteTemplate(_ preset: CaptionTemplatePreset) {
        do {
            try workspace.deleteNamedCaptionTemplate(preset.id)
            if case .named(let id) = draftOrigin, id == preset.id { draftOrigin = .detached(preset.name) }
            fileStatus = "Deleted \(preset.name)"
        } catch {
            reportNamedTemplateError("Could Not Delete Template", error)
        }
    }

    private func reportNamedTemplateError(_ title: String, _ error: any Error) {
        let message = error.localizedDescription
        Task { @MainActor in prompt = .error(title: title, message: message) }
    }

    private func startApply(retrying prior: BatchTemplateResult? = nil) {
        guard !isApplying else { return }
        applyError = nil
        let template = prior?.review.template ?? editing.draft
        let start = sequenceStart ?? 1
        preparation = Task {
            defer { preparation = nil }
            do {
                execution = try await workspace.startBatchTemplate(template, slug: slug, sequenceStart: start, retrying: prior)
            } catch is CancellationError {
                // Dismissing the editor cancels checks before any write is accepted.
            } catch {
                applyError = error.localizedDescription
            }
        }
    }

    private var sequenceStart: Int? {
        guard !sequence.isEmpty, sequence.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int(sequence)
    }

    private func openTemplateFile() {
        guard !isFileOperationActive else { return }
        fileDialogs.beginOpen()
    }

    private func exportTemplateFile() {
        guard !isFileOperationActive, editing.draft.hasContent else { return }
        do {
            try fileDialogs.beginExport(for: editing.draft)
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
            fileStatus = status
        case .failed(let message):
            prompt = .error(title: "Could Not Export Template", message: message)
        case nil:
            break
        }
    }

    private func requestLoad(_ target: TemplateToLoad) {
        if editing.hasChanges, editing.differs(from: target.template) {
            prompt = .replaceDraft(target)
        } else {
            stage(target)
        }
    }

    private func stage(_ target: TemplateToLoad) {
        switch target {
        case .blank:
            editing = CaptionTemplateEditSession(saved: CaptionTemplate())
            draftOrigin = .detached(target.name)
        case .current(let template):
            editing = CaptionTemplateEditSession(saved: template)
            draftOrigin = .current
        case .named(let preset):
            editing = CaptionTemplateEditSession(saved: preset.template)
            draftOrigin = .named(preset.id)
        case .file(let template, _):
            editing = CaptionTemplateEditSession(saved: template)
            draftOrigin = .detached(target.name)
        }
        templateFieldsID = UUID()
        fileStatus = nil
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
