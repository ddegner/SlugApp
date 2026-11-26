import FrameReviewCore
import SwiftUI

struct IngestSourceRow: Identifiable {
    let id: UUID
    let name: String
    let detail: String
    let canRescan: Bool
}

struct IngestMountedVolume: Identifiable {
    let url: URL
    let name: String

    var id: URL { url }
}

struct IngestOptionsView: View {
    @Binding var options: IngestOptions
    let sources: [IngestSourceRow]
    let mounted: [IngestMountedVolume]
    let selectionCount: Int
    let primaryPath: String?
    let backupPath: String?
    let provisionalExample: String?
    let defaultPrimaryPath: String?
    let saveDefaultPrimary: () -> Void
    let clearDefaultPrimary: () -> Void
    let currentTemplate: CaptionTemplate
    let captionTemplates: [CaptionTemplatePreset]
    let presets: [IngestPreset]
    let addFolder: () -> Void
    let addMounted: (URL) -> Void
    let addSelection: () -> Void
    let rescan: (UUID) -> Void
    let removeSource: (UUID) -> Void
    let chooseDestination: (Bool) -> Void
    let removeBackup: () -> Void
    let loadPreset: (IngestPreset) -> Void
    let savePreset: (String) -> Void
    let deletePreset: (IngestPreset) -> Void

    @State private var presetName = ""
    @State private var namingPreset = false
    @State private var editingTemplate = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                sourcesSection
                Divider()
                destinationSection
                Divider()
                namingAndMetadataSection
                Divider()
                filesSection
                Divider()
                completionSection
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .disclosureGroupStyle(InspectorDisclosureStyle(labelInset: 0))
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: 575)
        .toolbar {
            ToolbarItem { presetsMenu }
        }
        .alert("Save Ingest Preset", isPresented: $namingPreset) {
            TextField("Preset Name", text: $presetName)
            Button("Cancel", role: .cancel) {}
            Button(presets.contains(where: { $0.name.caseInsensitiveCompare(trimmedPresetName) == .orderedSame })
                   ? "Replace" : "Save") { savePreset(trimmedPresetName) }
                .disabled(trimmedPresetName.isEmpty || jobTemplateError != nil)
        } message: {
            if let invalid = jobTemplateError {
                Text(invalid.localizedDescription)
            }
        }
        .sheet(isPresented: $editingTemplate) {
            TransferMetadataTemplateEditor(
                selection: templateSelection.wrappedValue, current: currentTemplate,
                named: captionTemplates, job: options.jobTemplate
            ) { template in
                var updated = options
                updated.metadata = .job
                updated.captionTemplateID = nil
                updated.jobTemplate = template
                options = updated
            }
        }
    }

    private var sourcesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeading("Sources")
            ForEach(sources) { source in
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(source.name).lineLimit(1).truncationMode(.middle)
                        if !source.detail.isEmpty {
                            Text(source.detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if source.canRescan {
                        Button { rescan(source.id) } label: {
                            Label("Rescan", systemImage: "arrow.clockwise")
                        }
                        .labelStyle(.iconOnly)
                        .accessibilityLabel("Rescan \(source.name)")
                        .help("Rescan \(source.name)")
                    }
                    Button { removeSource(source.id) } label: {
                        Label("Remove Source", systemImage: "minus.circle")
                    }
                    .labelStyle(.iconOnly)
                    .accessibilityLabel("Remove \(source.name)")
                    .help("Remove \(source.name)")
                }
                .buttonStyle(.borderless)
            }
            HStack(spacing: 10) {
                Menu("Cards & Drives") {
                    if mounted.isEmpty {
                        Text("No external drives mounted")
                    }
                    ForEach(mounted) { volume in
                        Button(volume.name) { addMounted(volume.url) }
                    }
                }
                .fixedSize()
                Button("Add Folder…", action: addFolder)
                if selectionCount > 0 {
                    Spacer()
                    Menu("Other Sources") {
                        Button("Use Current Selection", action: addSelection)
                            .help("\(selectionCount) selected captures in view")
                    }
                    .fixedSize()
                }
            }
        }
    }

    private var destinationSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeading("Culling Destination")
            destinationRow("Primary", path: primaryPath, savedPath: options.primaryPath, backup: false)
            if backupPath != nil || options.backupPath != nil {
                destinationRow("Backup", path: backupPath, savedPath: options.backupPath, backup: true)
            } else {
                Button("Add Backup…") { chooseDestination(true) }
                    .accessibilityLabel("Choose Backup Destination")
            }
        }
    }

    private func sectionHeading(_ title: String) -> some View {
        Text(title)
            .font(.headline)
            .accessibilityAddTraits(.isHeader)
    }

    private func fieldHeading(_ title: String) -> some View {
        Text(title)
            .font(.caption)
            .foregroundStyle(.secondary)
            .accessibilityHidden(true)
    }

    private var filesSection: some View {
        TransferOptionSection("Files", summary: filesSummary) {
            VStack(alignment: .leading, spacing: 6) {
                Picker("File Type", selection: $options.fileFilter) {
                    ForEach(IngestFileFilter.allCases, id: \.self) { value in
                        Text(value.rawValue).tag(value)
                    }
                }
                Picker("Lock Status", selection: $options.lockFilter) {
                    ForEach(IngestLockFilter.allCases, id: \.self) { value in
                        Text(value.rawValue).tag(value)
                    }
                }
                Toggle("Incremental ingest", isOn: $options.incremental)
                    .help("Skip captures already verified at the chosen destinations.")
                Picker("Folder Layout", selection: $options.layout) {
                    ForEach(IngestFolderLayout.allCases, id: \.self) { value in
                        Text(value.rawValue).tag(value)
                    }
                }
                if options.layout != .sourceFolder {
                    Toggle("Keep sources in separate folders", isOn: $options.separateSources)
                }
            }
        }
    }

    private var namingAndMetadataSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeading("Naming and Metadata")
            if options.jobFolderPattern.contains("{job}") || options.filenamePattern.contains("{job}") {
                VStack(alignment: .leading, spacing: 3) {
                    fieldHeading("Job Name")
                    TextField("Job Name", text: $options.jobName, prompt: Text(""))
                        .textFieldStyle(.roundedBorder)
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    fieldHeading("Job Folder")
                    Spacer(minLength: 8)
                    variableMenu(["job", "ingestdate", "todaysort", "capturedate", "year4", "month0", "day0",
                                  "datesort", "ingestsequence"], pattern: $options.jobFolderPattern)
                        .accessibilityLabel("Append Job Folder Variable")
                }
                TextField("Job Folder", text: $options.jobFolderPattern, prompt: Text("Copy directly to destination"))
                    .textFieldStyle(.roundedBorder)
                    .help("Use a relative path, such as Pictures/{year4}/{capturedate}.")
            }
            if options.usesJobSequence {
                numberRow("Job Number", value: $options.jobSequence, digits: $options.jobSequenceDigits)
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    fieldHeading("Filename Pattern")
                    Spacer(minLength: 8)
                    if !options.usesFilenameSequence {
                        Button("Number Files", action: numberFiles)
                            .help("Add a sequence to the filename pattern")
                            .fixedSize()
                    }
                    variableMenu(["job", "ingestdate", "todaysort", "capturedate", "datesort", "original", "sequence"],
                                 pattern: $options.filenamePattern)
                        .accessibilityLabel("Append Filename Variable")
                }
                TextField("Filename Pattern", text: $options.filenamePattern, prompt: Text("Keep original names"))
                    .textFieldStyle(.roundedBorder)
            }
            if options.usesFilenameSequence {
                numberRow("Filename Start", value: $options.sequenceStart, digits: $options.sequenceDigits)
            }
            metadataFields
            if let provisionalExample {
                TransferOutputExample(path: provisionalExample)
            }
            if options.usesCaptureDate {
                Text("Review Plan replaces date placeholders with camera dates, or file dates when needed.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func numberFiles() {
        let pattern = options.filenamePattern.trimmingCharacters(in: .whitespacesAndNewlines)
        options.filenamePattern = pattern.isEmpty ? "{sequence}" : "\(pattern)_{sequence}"
    }

    @ViewBuilder private var metadataFields: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                fieldHeading("Metadata Template")
                Spacer(minLength: 8)
                Button("Edit Template…", systemImage: "pencil") { editingTemplate = true }
                    .help("Edit a copy of the metadata template for this ingest")
                    .fixedSize()
            }
            TransferCaptionTemplatePicker(
                selection: templateSelection, currentAvailable: currentTemplate.hasStoredValues,
                named: captionTemplates, allowsJobTemplate: true, label: "Metadata Template"
            )
            .labelsHidden()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        if options.metadata == .saved && options.captionTemplateID == nil && !currentTemplate.hasStoredValues {
            Text("Current Template has no saved fields.")
                .font(.caption).foregroundStyle(.secondary)
        }
        if let invalid = jobTemplateError {
            Text(invalid.localizedDescription).font(.caption).foregroundStyle(.red)
        }
    }

    private var templateSelection: Binding<TransferCaptionTemplateChoice> {
        Binding {
            switch options.metadata {
            case .none: .none
            case .saved: options.captionTemplateID.map(TransferCaptionTemplateChoice.named) ?? .current
            case .job: .job
            }
        } set: { selection in
            var updated = options
            updated.captionTemplateID = nil
            switch selection {
            case .none: updated.metadata = .none
            case .current: updated.metadata = .saved
            case .named(let id):
                updated.metadata = .saved
                updated.captionTemplateID = id
            case .job: updated.metadata = .job
            }
            options = updated
        }
    }

    private var completionSection: some View {
        TransferOptionSection("After Ingest", summary: completionSummary) {
            VStack(alignment: .leading, spacing: 6) {
                Picker("Contact Sheet", selection: $options.completion) {
                    ForEach(IngestCompletion.allCases, id: \.self) { value in
                        Text(value.rawValue).tag(value)
                    }
                }
                if options.completion != .closed {
                    Toggle("Open in background", isOn: $options.openInBackground)
                }
                Toggle("Eject removable sources after all copies verify", isOn: $options.ejectWhenComplete)
            }
        }
    }

    private var presetsMenu: some View {
        Menu(matchingPreset?.name ?? "Custom Settings") {
            ForEach(presets) { preset in
                Button(preset.name) { loadPreset(preset) }
            }
            if !presets.isEmpty { Divider() }
            Button("Save Ingest Preset…") {
                presetName = ""
                namingPreset = true
            }
            if !presets.isEmpty {
                Menu("Delete Preset") {
                    ForEach(presets) { preset in
                        Button(preset.name, role: .destructive) { deletePreset(preset) }
                    }
                }
            }
        }
        .accessibilityLabel("Ingest Preset")
        .accessibilityValue(matchingPreset?.name ?? "Custom Settings")
    }

    private var matchingPreset: IngestPreset? { presets.first { $0.options == options } }

    private var filesSummary: String {
        var items = [options.fileFilter.rawValue]
        if options.lockFilter != .all { items.append(options.lockFilter.rawValue) }
        if options.incremental { items.append("Incremental") }
        switch options.layout {
        case .flatten:
            if options.separateSources { items.append("Separate sources") }
        case .sourceFolder:
            items.append("Source folder names")
        case .preserveHierarchy:
            items.append(options.separateSources ? "Separate folder trees" : "Preserve folder tree")
        }
        return items.joined(separator: " · ")
    }

    private var completionSummary: String {
        let open = switch options.completion {
        case .firstVerified: options.openInBackground ? "Open first verified in background" : "Open first verified"
        case .finished: options.openInBackground ? "Open in background at completion" : "Open at completion"
        case .closed: "Keep destination closed"
        }
        return options.ejectWhenComplete ? "\(open) · Eject sources" : open
    }

    private var trimmedPresetName: String { presetName.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var jobTemplateError: CaptionTemplate.ValidationError? {
        options.metadata == .job ? options.jobTemplate.validationError : nil
    }

    private func destinationRow(_ name: String, path: String?, savedPath: String?, backup: Bool) -> some View {
        let displayedPath = path ?? savedPath
        let needsReconnect = path == nil && savedPath != nil
        let action = needsReconnect ? "Reconnect" : (path == nil ? "Choose" : "Change")
        let isDefault = !backup && displayedPath != nil && displayedPath == defaultPrimaryPath
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Text(name)
                if isDefault { Text("Default").font(.caption).foregroundStyle(.secondary) }
                Spacer(minLength: 8)
                Button("\(action)…") { chooseDestination(backup) }
                    .accessibilityLabel("\(action) \(name) Destination")
                if backup && displayedPath != nil {
                    Button("Remove", action: removeBackup)
                        .accessibilityLabel("Remove Backup Destination")
                } else if !backup && (path != nil || defaultPrimaryPath != nil) {
                    Menu("Default") {
                        Button("Use This Folder as Default", action: saveDefaultPrimary).disabled(path == nil || isDefault)
                        if defaultPrimaryPath != nil {
                            Button("Clear Default", action: clearDefaultPrimary)
                        }
                    }
                    .accessibilityLabel("Default Ingest Destination")
                    .fixedSize()
                }
            }
            if let displayedPath {
                Text(displayedPath)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(displayedPath)
            } else {
                Text(backup ? "Optional separate APFS volume" : "Choose an APFS folder")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if needsReconnect {
                Label("Folder needs reconnecting", systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }

    private func numberRow(_ title: String, value: Binding<Int>, digits: Binding<Int>) -> some View {
        HStack(spacing: 8) {
            fieldHeading(title)
            TextField(title, value: value, format: .number.grouping(.never))
                .textFieldStyle(.roundedBorder)
                .frame(width: 88)
            Stepper("Digits \(digits.wrappedValue)", value: digits, in: 1...12)
                .accessibilityLabel("\(title) digits")
                .fixedSize()
        }
    }

    private func variableMenu(_ names: [String], pattern: Binding<String>) -> some View {
        Menu("Append Variable") {
            ForEach(names, id: \.self) { name in
                let token = "{\(name)}"
                Button("\(variableTitle(name)) · \(token)") { pattern.wrappedValue += token }
            }
        }
        .fixedSize()
    }

    private func variableTitle(_ name: String) -> String {
        switch name {
        case "job": "Job Name"
        case "ingestdate": "Ingest Date (YYYY-MM-DD)"
        case "todaysort": "Ingest Date (YYYYMMDD)"
        case "capturedate": "Capture Date (YYYY-MM-DD)"
        case "datesort": "Capture Date (YYYYMMDD)"
        case "year4": "Capture Year (YYYY)"
        case "month0": "Capture Month (MM)"
        case "day0": "Capture Day (DD)"
        case "ingestsequence": "Ingest Number"
        case "original": "Original Filename Without Extension"
        case "sequence": "Photo Number"
        default: name
        }
    }
}

struct TransferMetadataTemplateEditor: View {
    private struct TemplateChoice: Identifiable {
        let id: TransferCaptionTemplateChoice
        let name: String
        let template: CaptionTemplate
    }

    private let choices: [TemplateChoice]
    let onUse: (CaptionTemplate) -> Void
    @State private var source: TemplateChoice
    @State private var replacement: TemplateChoice?
    @State private var editing: CaptionTemplateEditSession
    @State private var templateFieldsID = UUID()
    @MetadataTemplateLayoutPreference private var fieldLayout
    @Environment(\.dismiss) private var dismiss

    init(selection: TransferCaptionTemplateChoice, current: CaptionTemplate, named: [CaptionTemplatePreset],
         job: CaptionTemplate, onUse: @escaping (CaptionTemplate) -> Void) {
        let blank = TemplateChoice(id: .none, name: "Blank Template", template: CaptionTemplate())
        var choices = [blank, TemplateChoice(id: .current, name: "Current Template", template: current)]
        choices += named.map { TemplateChoice(id: .named($0.id), name: $0.name, template: $0.template) }
        if selection == .job || job.hasStoredValues {
            choices.append(TemplateChoice(id: .job, name: "This Ingest", template: job))
        }
        let initial = choices.first { $0.id == selection } ?? blank
        self.choices = choices
        self.onUse = onUse
        _source = State(initialValue: initial)
        _editing = State(initialValue: CaptionTemplateEditSession(saved: initial.template))
    }

    var body: some View {
        let draft = editing.draft
        let patch = draft.xmpPatch
        let invalid = draft.validationError
        VStack(alignment: .leading, spacing: 12) {
            MetadataTemplateHeader(title: "Ingest Metadata Template", layout: $fieldLayout)
            MetadataTemplateForm(template: $editing.draft, layout: fieldLayout)
                .id(templateFieldsID)
            if let invalid {
                Text(invalid.localizedDescription).font(.caption).foregroundStyle(.red)
            }
            Divider()
            HStack {
                MetadataTemplateSelector(name: source.name, edited: editing.hasChanges) {
                    ForEach(choices) { choice in
                        Button(choice.name) {
                            if editing.hasChanges && editing.differs(from: choice.template) {
                                replacement = choice
                            } else {
                                load(choice)
                            }
                        }
                    }
                }
                MetadataTemplateApplySummary(template: draft, layout: fieldLayout)
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Use Template") {
                    onUse(draft)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(invalid != nil || patch == XMPPatch())
            }
        }
        .padding(20)
        .frame(width: 570)
        .alert("Replace Template Draft?", isPresented: Binding(
            get: { replacement != nil },
            set: { if !$0 { replacement = nil } }
        ), presenting: replacement) { choice in
            Button("Keep Editing", role: .cancel) {}
            Button("Load Template", role: .destructive) { load(choice) }
        } message: { choice in
            Text("Loading \(choice.name) will replace the unsaved changes in this form.")
        }
    }

    private func load(_ choice: TemplateChoice) {
        source = choice
        editing = CaptionTemplateEditSession(saved: choice.template)
        templateFieldsID = UUID()
    }
}
