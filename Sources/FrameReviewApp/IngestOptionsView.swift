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
    let templateAvailable: Bool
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
    @State private var jobTemplateFieldsID = UUID()

    var body: some View {
        Form {
            sourcesSection
            destinationSection
            filesSection
            namingSection
            metadataSection
            completionSection
        }
        .formStyle(.grouped)
        .frame(height: 448)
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
    }

    private var sourcesSection: some View {
        Section("Sources") {
            ForEach(sources) { source in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(source.name).lineLimit(1).truncationMode(.middle)
                        if !source.detail.isEmpty {
                            Text(source.detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                    Spacer()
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
                Button("Add Folder…", action: addFolder)
                Menu("Mounted Disks") {
                    if mounted.isEmpty {
                        Text("No removable disks mounted")
                    }
                    ForEach(mounted) { volume in
                        Button(volume.name) { addMounted(volume.url) }
                    }
                }
                .fixedSize()
                Button("Use Current Selection", action: addSelection)
                    .disabled(selectionCount == 0)
                    .help("\(selectionCount) selected captures in view")
            }
            Toggle("Incremental ingest", isOn: $options.incremental)
                .help("Skip captures already verified at the chosen destinations.")
        }
    }

    private var destinationSection: some View {
        Section("Destinations") {
            destinationRow("Primary", path: primaryPath, backup: false)
            destinationRow("Backup", path: backupPath, backup: true)
            HStack {
                TextField("Job Folder Pattern", text: $options.jobFolderPattern, prompt: Text("Copy directly to roots"))
                variableMenu(["job", "date", "sequence"], pattern: $options.jobFolderPattern)
                    .accessibilityLabel("Append Job Folder Variable")
            }
            if options.jobFolderPattern.contains("{sequence}") {
                numberRow("Job Number", value: $options.jobSequence, digits: $options.jobSequenceDigits)
            }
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

    private var filesSection: some View {
        Section("Files") {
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
        }
    }

    private var namingSection: some View {
        Section("Names") {
            if options.jobFolderPattern.contains("{job}") || options.filenamePattern.contains("{job}") {
                TextField("Job Name", text: $options.jobName)
            }
            HStack {
                TextField("Filename Pattern", text: $options.filenamePattern, prompt: Text("Keep original names"))
                variableMenu(["job", "date", "original", "sequence"], pattern: $options.filenamePattern)
                    .accessibilityLabel("Append Filename Variable")
            }
            if options.filenamePattern.contains("{sequence}") {
                numberRow("Filename Start", value: $options.sequenceStart, digits: $options.sequenceDigits)
            }
        }
    }

    private var metadataSection: some View {
        Section("Metadata") {
            TransferCaptionTemplatePicker(
                selection: templateSelection, currentAvailable: templateAvailable,
                named: captionTemplates, allowsJobTemplate: true
            )
            if options.metadata == .saved && options.captionTemplateID == nil && !templateAvailable {
                Text("Save a caption template in Frame Details first.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if options.metadata == .job {
                Group {
                    CaptionTemplateFields(template: $options.jobTemplate)
                    TemplateReviewMarks(template: $options.jobTemplate)
                    IPTCTemplateFields(template: $options.jobTemplate)
                }
                .id(jobTemplateFieldsID)
            }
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
        Section("After Ingest") {
            Picker("Contact Sheet", selection: $options.completion) {
                ForEach(IngestCompletion.allCases, id: \.self) { value in
                    Text(value.rawValue).tag(value)
                }
            }
            if options.completion != .closed {
                Toggle("Open in background", isOn: $options.openInBackground)
            }
            Toggle("Eject removable sources after all copies verify", isOn: $options.ejectWhenComplete)
            presetsMenu
        }
    }

    private var presetsMenu: some View {
        Menu("Ingest Presets") {
            ForEach(presets) { preset in
                Button(preset.name) {
                    loadPreset(preset)
                    jobTemplateFieldsID = UUID()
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
    }

    private var trimmedPresetName: String { presetName.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var jobTemplateError: CaptionTemplate.ValidationError? {
        options.metadata == .job ? options.jobTemplate.validationError : nil
    }

    private func destinationRow(_ name: String, path: String?, backup: Bool) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                Text(path ?? (backup ? "Optional separate APFS volume" : "Choose an APFS folder"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(path ?? "")
            }
            Spacer()
            Button(path == nil ? "Choose…" : "Change…") { chooseDestination(backup) }
                .accessibilityLabel("Choose \(name) Destination")
            if backup && path != nil {
                Button("Remove", action: removeBackup)
                    .accessibilityLabel("Remove Backup Destination")
            }
        }
    }

    private func numberRow(_ title: String, value: Binding<Int>, digits: Binding<Int>) -> some View {
        HStack {
            TextField(title, value: value, format: .number.grouping(.never))
            Stepper("Digits \(digits.wrappedValue)", value: digits, in: 1...12)
                .accessibilityLabel("\(title) digits")
        }
    }

    private func variableMenu(_ names: [String], pattern: Binding<String>) -> some View {
        Menu("Append Variable") {
            ForEach(names, id: \.self) { name in
                let token = "{\(name)}"
                Button(token) { pattern.wrappedValue += token }
            }
        }
        .fixedSize()
    }
}
