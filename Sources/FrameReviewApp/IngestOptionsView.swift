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
            namingAndMetadataSection
            Section {
                filesSection
                completionSection
            }
        }
        .formStyle(.grouped)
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
        Section("Culling Destination") {
            destinationRow("Primary", path: primaryPath, savedPath: options.primaryPath, backup: false)
            if backupPath != nil || options.backupPath != nil {
                destinationRow("Backup", path: backupPath, savedPath: options.backupPath, backup: true)
            } else {
                Button("Add Backup…") { chooseDestination(true) }
                    .accessibilityLabel("Choose Backup Destination")
            }
        }
    }

    private var filesSection: some View {
        TransferOptionSection("Files", summary: filesSummary) {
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

    private var namingAndMetadataSection: some View {
        Section("Naming and Metadata") {
            if options.jobFolderPattern.contains("{job}") || options.filenamePattern.contains("{job}") {
                TextField("Job Name", text: $options.jobName)
            }
            HStack {
                TextField("Job Folder", text: $options.jobFolderPattern, prompt: Text("Copy directly to destination"))
                variableMenu(["job", "date", "sequence"], pattern: $options.jobFolderPattern)
                    .accessibilityLabel("Append Job Folder Variable")
            }
            if options.jobFolderPattern.contains("{sequence}") {
                numberRow("Job Number", value: $options.jobSequence, digits: $options.jobSequenceDigits)
            }
            HStack {
                TextField("Filename Pattern", text: $options.filenamePattern, prompt: Text("Keep original names"))
                if !options.filenamePattern.contains("{sequence}") {
                    Button("Number Files", action: numberFiles)
                        .help("Add a sequence to the filename pattern")
                        .fixedSize()
                }
                variableMenu(["job", "date", "original", "sequence"], pattern: $options.filenamePattern)
                    .accessibilityLabel("Append Filename Variable")
            }
            if options.filenamePattern.contains("{sequence}") {
                numberRow("Filename Start", value: $options.sequenceStart, digits: $options.sequenceDigits)
            }
            metadataFields
            if let provisionalExample {
                TransferOutputExample(path: provisionalExample)
            }
        }
    }

    private func numberFiles() {
        let pattern = options.filenamePattern.trimmingCharacters(in: .whitespacesAndNewlines)
        options.filenamePattern = pattern.isEmpty ? "{sequence}" : "\(pattern)_{sequence}"
    }

    @ViewBuilder private var metadataFields: some View {
        TransferCaptionTemplatePicker(
            selection: templateSelection, currentAvailable: templateAvailable,
            named: captionTemplates, allowsJobTemplate: true
        )
        if options.metadata == .saved && options.captionTemplateID == nil && !templateAvailable {
            Text("Save a caption template in Frame Details first.")
                .font(.caption).foregroundStyle(.secondary)
        }
        if options.metadata == .job {
            TransferOptionSection("Edit Ingest Template", summary: jobTemplateError == nil ? "" : "Needs attention") {
                CaptionTemplateFields(template: $options.jobTemplate)
                TemplateReviewMarks(template: $options.jobTemplate)
                IPTCTemplateFields(template: $options.jobTemplate)
            }
            .id(jobTemplateFieldsID)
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

    private var presetsMenu: some View {
        Menu(matchingPreset?.name ?? "Custom Settings") {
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
        return HStack {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(name)
                    if isDefault { Text("Default").font(.caption).foregroundStyle(.secondary) }
                }
                Text(displayedPath ?? (backup ? "Optional separate APFS volume" : "Choose an APFS folder"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(displayedPath ?? "")
                if needsReconnect {
                    Label("Folder needs reconnecting", systemImage: "exclamationmark.circle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            Spacer()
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
