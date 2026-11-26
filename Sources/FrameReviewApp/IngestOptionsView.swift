import FrameReviewCore
import SwiftUI

struct IngestSourceRow: Identifiable {
    let id: UUID
    let url: URL
    let scanning: Bool
    let problem: String?
}

struct IngestMountedVolume: Identifiable {
    let url: URL
    let name: String

    var id: URL { url }
}

struct IngestOptionsView: View {
    @Binding var options: IngestOptions
    let sources: [IngestSourceRow]
    let folders: [URL]
    let mounted: [IngestMountedVolume]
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
    let selectFolder: (URL) -> Void
    let rescan: (UUID) -> Void
    let removeSource: (UUID) -> Void
    let chooseDestination: (Bool) -> Void
    let removeDestination: (Bool) -> Void
    let loadPreset: (IngestPreset) -> Void
    let savePreset: (String) -> Void
    let deletePreset: (IngestPreset) -> Void

    @State private var presetName = ""
    @State private var namingPreset = false
    @State private var editingTemplate = false
    @State private var editingSequence = false
    @State private var sequenceDraft = ""
    @FocusState private var sequenceFieldFocused: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                sourcesSection
                Divider()
                destinationSection
                Divider()
                metadataSection
                Divider()
                advancedOptions
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .disclosureGroupStyle(InspectorDisclosureStyle(labelInset: 0))
        .scrollBounceBehavior(.basedOnSize)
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
                selection: templateSelection, current: currentTemplate,
                named: captionTemplates, job: options.jobTemplate, onUse: useMetadataTemplate
            )
        }
    }

    private var sourcesSection: some View {
        let volumePaths = Set(mounted.map { $0.url.path })
        let selected = Dictionary(uniqueKeysWithValues: sources.map { ($0.url.path, $0) })
        return HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(mounted) { volume in
                    sourceRow(volume.url, name: volume.name, symbol: "externaldrive", source: selected[volume.url.path]) {
                        addMounted(volume.url)
                    }
                }
                ForEach(folders.filter { !volumePaths.contains($0.path) }, id: \.self) { folder in
                    sourceRow(folder, name: folder.lastPathComponent, symbol: "folder", source: selected[folder.path]) {
                        selectFolder(folder)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button("Add Folder…", systemImage: "folder.badge.plus", action: addFolder)
                .buttonStyle(.borderless)
                .fixedSize()
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Ingest sources")
    }

    private func sourceRow(
        _ url: URL, name: String, symbol: String, source: IngestSourceRow?, select: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Toggle(isOn: Binding(get: { source != nil }, set: { checked in
                    if checked { select() }
                    else if let source { removeSource(source.id) }
                })) {
                    Label(name, systemImage: symbol)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .toggleStyle(.checkbox)
                .help(url.path)
                Spacer(minLength: 0)
                if let source, source.scanning {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("Reading \(name)")
                } else if let source, source.problem != nil {
                    Button("Retry", systemImage: "arrow.clockwise") { rescan(source.id) }
                        .labelStyle(.iconOnly)
                        .help("Read \(name) again")
                }
            }
            .buttonStyle(.borderless)
            if let problem = source?.problem {
                Text(verbatim: problem).font(.caption).foregroundStyle(.orange)
            }
        }
        .contextMenu {
            if let source {
                Button("Read Folder Again") { rescan(source.id) }.disabled(source.scanning)
            }
        }
    }

    private var destinationSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                sectionHeading(hasBackup ? "Destinations" : "Destination")
                Spacer()
                destinationAction("Add Destination", symbol: "plus") { chooseDestination(true) }
                    .disabled(hasBackup)
            }
            destination(path: primaryPath, savedPath: options.primaryPath, backup: false)
            if hasBackup {
                destination(path: backupPath, savedPath: options.backupPath, backup: true)
            }
            namingFields
        }
    }

    private var hasBackup: Bool { backupPath != nil || options.backupPath != nil }

    private var advancedOptions: some View {
        TransferOptionSection("Options", summary: optionsSummary) {
            VStack(alignment: .leading, spacing: 7) {
                fileOptions
                completionOptions
            }
            .toggleStyle(.checkbox)
        }
    }

    private var fileOptions: some View {
        Group {
            Picker("Files", selection: $options.fileFilter) {
                ForEach(IngestFileFilter.allCases, id: \.self) { value in
                    Text(value.rawValue).tag(value)
                }
            }
            Picker("Lock Status", selection: $options.lockFilter) {
                ForEach(IngestLockFilter.allCases, id: \.self) { value in
                    Text(value.rawValue).tag(value)
                }
            }
            Toggle("Incremental Ingest", isOn: $options.incremental)
                .help("Skip captures already verified at the chosen destinations.")
            Picker("Folder Layout", selection: $options.layout) {
                ForEach(IngestFolderLayout.allCases, id: \.self) { value in
                    Text(value.rawValue).tag(value)
                }
            }
            if options.layout != .sourceFolder {
                Toggle("Separate Sources", isOn: $options.separateSources)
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

    private var namingFields: some View {
        VStack(alignment: .leading, spacing: 6) {
            if options.jobFolderPattern.contains("{job}") || options.filenamePattern.contains("{job}") {
                VStack(alignment: .leading, spacing: 3) {
                    fieldHeading("Job Name")
                    TextField("Job Name", text: $options.jobName, prompt: Text(""))
                        .textFieldStyle(.roundedBorder)
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                fieldHeading("Folder Name")
                HStack(spacing: 8) {
                    TextField("Folder Name", text: $options.jobFolderPattern, prompt: Text(""))
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("Folder Name")
                        .help("Leave empty to use the destination folder.")
                    variableMenu(["job", "ingestdate", "todaysort", "capturedate", "year4", "month0", "day0",
                                  "datesort", "ingestsequence"], pattern: $options.jobFolderPattern)
                        .accessibilityLabel("Append Folder Name Variable")
                }
            }
            if options.usesJobSequence {
                numberRow("Job Number", value: $options.jobSequence, digits: $options.jobSequenceDigits)
            }
            VStack(alignment: .leading, spacing: 3) {
                fieldHeading("File Names")
                HStack(spacing: 8) {
                    TextField("File Names", text: $options.filenamePattern, prompt: Text(""))
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("File Names")
                        .help("Leave empty to keep the original names.")
                    variableMenu(["folderslug", "job", "ingestdate", "todaysort", "capturedate", "datesort", "original", "sequence"],
                                 pattern: $options.filenamePattern, offersNumbering: !options.usesFilenameSequence)
                        .accessibilityLabel("Append Filename Variable")
                }
            }
            if options.usesFilenameSequence {
                filenameSequenceRow
            }
            if let provisionalExample, !options.jobFolderPattern.isEmpty || !options.filenamePattern.isEmpty {
                TransferOutputExample(path: provisionalExample)
            }
        }
    }

    private func numberFiles() {
        let pattern = options.filenamePattern.trimmingCharacters(in: .whitespacesAndNewlines)
        options.filenamePattern = pattern.isEmpty ? "{sequence}" : "\(pattern)_{sequence}"
    }

    private var metadataSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionHeading("Metadata")
            HStack(spacing: 8) {
                Toggle("Apply Metadata", isOn: $options.appliesMetadata)
                    .toggleStyle(.checkbox)
                Button("Edit Metadata", systemImage: "pencil") { editingTemplate = true }
                    .labelStyle(.iconOnly)
                    .help("Edit Metadata Template")
                    .fixedSize()
                if options.appliesMetadata, let templateName {
                    Text(templateName).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            if let invalid = jobTemplateError {
                Text(invalid.localizedDescription).font(.caption).foregroundStyle(.red)
            }
        }
    }

    private var templateSelection: TransferCaptionTemplateChoice {
        switch options.selectedMetadataTemplate {
        case .none: .none
        case .saved: options.captionTemplateID.map(TransferCaptionTemplateChoice.named) ?? .current
        case .job: .job
        }
    }

    private var templateName: String? {
        switch templateSelection {
        case .none: nil
        case .current: currentTemplate.hasStoredValues ? "Current Template" : "No template fields"
        case .named(let id): captionTemplates.first(where: { $0.id == id })?.name ?? "Template unavailable"
        case .job: nil
        }
    }

    private func useMetadataTemplate(_ selection: TransferCaptionTemplateChoice, _ template: CaptionTemplate) {
        var updated = options
        switch selection {
        case .none: return
        case .current:
            updated.selectedMetadataTemplate = .saved
            updated.captionTemplateID = nil
        case .named(let id):
            updated.selectedMetadataTemplate = .saved
            updated.captionTemplateID = id
        case .job:
            updated.selectedMetadataTemplate = .job
            updated.captionTemplateID = nil
            updated.jobTemplate = template
        }
        options = updated
    }

    private var completionOptions: some View {
        Group {
            Picker("After Ingest", selection: $options.completion) {
                ForEach(IngestCompletion.allCases, id: \.self) { value in
                    Text(value.rawValue).tag(value)
                }
            }
            if options.completion != .closed {
                Toggle("Open in Background", isOn: $options.openInBackground)
            }
            Toggle("Eject Sources", isOn: $options.ejectWhenComplete)
                .help("Eject removable sources after all copies verify.")
        }
    }

    private var presetsMenu: some View {
        Menu("Presets") {
            ForEach(presets) { preset in
                Button { loadPreset(preset) } label: {
                    if preset.id == matchingPreset?.id { Label(preset.name, systemImage: "checkmark") }
                    else { Text(preset.name) }
                }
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
        .accessibilityLabel("Ingest Presets")
        .accessibilityValue(matchingPreset?.name ?? "")
    }

    private var matchingPreset: IngestPreset? { presets.first { $0.options == options } }

    private var optionsSummary: String? {
        var items = options.fileFilter == .all ? [] : [options.fileFilter.rawValue]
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
        if options.completion == .finished { items.append("Open after ingest") }
        if options.completion == .closed { items.append("Keep destination closed") }
        if options.completion != .closed && options.openInBackground { items.append("Open in background") }
        if options.ejectWhenComplete { items.append("Eject sources") }
        return items.isEmpty ? nil : items.joined(separator: " · ")
    }

    private var trimmedPresetName: String { presetName.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var jobTemplateError: CaptionTemplate.ValidationError? {
        options.metadata == .job ? options.jobTemplate.validationError : nil
    }

    private func destination(path: String?, savedPath: String?, backup: Bool) -> some View {
        let role = backup ? "Backup" : "Primary"
        return VStack(alignment: .leading, spacing: 3) {
            if hasBackup {
                HStack {
                    fieldHeading(role)
                    Spacer()
                    destinationAction("Remove \(role) Destination", symbol: "minus") { removeDestination(backup) }
                }
            }
            destinationRow(path: path, savedPath: savedPath, backup: backup)
        }
    }

    private func destinationAction(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .labelStyle(.iconOnly)
                .frame(width: 16, height: 14)
                .contentShape(Rectangle())
        }
        .help(title)
    }

    private func destinationRow(path: String?, savedPath: String?, backup: Bool) -> some View {
        let displayedPath = path ?? savedPath
        let needsReconnect = path == nil && savedPath != nil
        let action = needsReconnect ? "Reconnect…" : "Choose Folder…"
        let destination = backup ? "Backup Destination" : "Ingest Destination"
        let isDefault = !backup && displayedPath != nil && displayedPath == defaultPrimaryPath
        return HStack(spacing: 8) {
            Button(action) { chooseDestination(backup) }
                .fixedSize()
                .accessibilityLabel("\(action) \(destination)")
            if let displayedPath {
                Text(verbatim: displayedPath)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(displayedPath)
            }
            Spacer(minLength: 0)
            if !backup, path != nil || defaultPrimaryPath != nil {
                Menu {
                    Button("Set as Default", action: saveDefaultPrimary).disabled(path == nil || isDefault)
                    if defaultPrimaryPath != nil {
                        Button("Clear Default", action: clearDefaultPrimary)
                    }
                } label: {
                    Label("Default Destination", systemImage: isDefault ? "pin.fill" : "pin")
                        .labelStyle(.iconOnly)
                }
                .fixedSize()
                .help(isDefault ? "Default Ingest Folder" : "Set Default Ingest Folder")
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

    private var filenameSequenceRow: some View {
        HStack(spacing: 8) {
            fieldHeading("Photo Number")
            Button {
                sequenceDraft = options.filenameSequenceValue
                editingSequence = true
            } label: {
                Text(options.filenameSequenceValue).monospacedDigit()
            }
            .accessibilityLabel("Set Photo Number")
            .accessibilityValue(options.filenameSequenceValue)
            .help("Set the starting number and width")
            .popover(isPresented: $editingSequence, arrowEdge: .bottom) {
                let parsed = IngestOptions.parseFilenameSequence(sequenceDraft)
                VStack(alignment: .leading, spacing: 8) {
                    TextField("Photo Number", text: $sequenceDraft)
                        .font(.body.monospacedDigit())
                        .textFieldStyle(.roundedBorder)
                        .focused($sequenceFieldFocused)
                        .onAppear { sequenceFieldFocused = true }
                        .onSubmit(applyFilenameSequence)
                    Text("Use leading zeros for width, as in 005.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    HStack {
                        Button("Reset") {
                            let digits = parsed?.digits ?? min(max(options.sequenceDigits, 1), 12)
                            sequenceDraft = String(repeating: "0", count: digits - 1) + "1"
                        }
                        Spacer()
                        Button("Set", action: applyFilenameSequence)
                            .buttonStyle(.borderedProminent)
                        .disabled(parsed == nil)
                    }
                }
                .padding(12)
                .frame(width: 242)
            }
        }
    }

    private func applyFilenameSequence() {
        guard let parsed = IngestOptions.parseFilenameSequence(sequenceDraft) else { return }
        if sequenceDraft != options.filenameSequenceValue {
            var updated = options
            updated.sequenceStart = parsed.start
            updated.sequenceDigits = parsed.digits
            options = updated
        }
        editingSequence = false
    }

    private func variableMenu(_ names: [String], pattern: Binding<String>, offersNumbering: Bool = false) -> some View {
        Menu {
            if offersNumbering {
                Button("Number Files", action: numberFiles)
                Divider()
            }
            ForEach(names, id: \.self) { name in
                let token = "{\(name)}"
                Button("\(variableTitle(name)) · \(token)") { pattern.wrappedValue += token }
            }
        } label: {
            Label("Add Variable", systemImage: "curlybraces")
                .labelStyle(.iconOnly)
        }
        .fixedSize()
        .help("Add Variable")
    }

    private func variableTitle(_ name: String) -> String {
        switch name {
        case "folderslug": "Folder Slug"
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
    let onUse: (TransferCaptionTemplateChoice, CaptionTemplate) -> Void
    @State private var source: TemplateChoice
    @State private var replacement: TemplateChoice?
    @State private var editing: CaptionTemplateEditSession
    @State private var templateFieldsID = UUID()
    @MetadataTemplateLayoutPreference private var fieldLayout
    @Environment(\.dismiss) private var dismiss

    init(selection: TransferCaptionTemplateChoice, current: CaptionTemplate, named: [CaptionTemplatePreset],
         job: CaptionTemplate, onUse: @escaping (TransferCaptionTemplateChoice, CaptionTemplate) -> Void) {
        let blank = TemplateChoice(id: .none, name: "Blank Template", template: CaptionTemplate())
        var choices = [blank, TemplateChoice(id: .current, name: "Current Template", template: current)]
        choices += named.map { TemplateChoice(id: .named($0.id), name: $0.name, template: $0.template) }
        if selection == .job || job.hasStoredValues {
            choices.append(TemplateChoice(id: .job, name: "Edited Template", template: job))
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
        let useSavedTemplate = !editing.hasChanges && source.id != .job && source.id != .none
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
                Button("Done") {
                    onUse(useSavedTemplate ? source.id : .job, draft)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(invalid != nil || (patch == XMPPatch() && !(useSavedTemplate && draft.hasStoredValues)))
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
