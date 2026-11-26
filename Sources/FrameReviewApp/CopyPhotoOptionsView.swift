import SwiftUI

struct CopyPhotoOptionsView: View {
    @Binding var options: CopyPhotoOptions
    let captureCount: Int
    let provisionalExample: String?
    let sourcePath: String?
    let chosenPath: String?
    let needsDestinationReconnect: Bool
    let templateAvailable: Bool
    let captionTemplates: [CaptionTemplatePreset]
    let presets: [CopyPhotoPreset]
    let chooseFolder: () -> Void
    let loadPreset: (CopyPhotoPreset) -> Void
    let savePreset: (String) -> Void
    let deletePreset: (CopyPhotoPreset) -> Void

    @State private var presetName = ""
    @State private var namingPreset = false

    var body: some View {
        Form {
            Section("Source") {
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(captureCount) selected \(captureCount == 1 ? "capture" : "captures") in view")
                    if let sourcePath {
                        Text(sourcePath).font(.caption).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle).help(sourcePath)
                    }
                }
            }
            Section("Destination") {
                Picker("Destination", selection: $options.destination) {
                    ForEach(CopyPhotoDestination.allCases, id: \.self) { value in
                        Text(value.rawValue).tag(value)
                    }
                }
                if options.destination.usesFolderPicker { destinationFolder }
                if options.destination != .sourceFolder {
                    HStack {
                        TextField(
                            "Subfolder", text: $options.subfolderPattern,
                            prompt: Text(options.destination == .sourceSubfolder ? "Enter a name" : "Optional")
                        )
                        variableMenu(["job", "date"], pattern: $options.subfolderPattern)
                            .accessibilityLabel("Append Subfolder Variable")
                    }
                    if options.subfolderPattern.contains("{job}") {
                        TextField("Job Name", text: $options.jobName)
                    }
                }
                if let provisionalExample { TransferOutputExample(path: provisionalExample) }
                Picker("After Copying", selection: $options.completion) {
                    ForEach(CopyPhotoCompletion.allCases, id: \.self) { value in
                        Text(value.rawValue).tag(value)
                    }
                }
            }
            Section {
                TransferOptionSection("Files", summary: filesSummary) {
                    Picker("RAW+JPEG Pairs", selection: $options.components) {
                        ForEach(CopyPhotoComponents.allCases, id: \.self) { value in
                            Text(value.rawValue).tag(value)
                        }
                    }
                    Toggle("Include associated WAV files", isOn: $options.includeAudio)
                }
                TransferOptionSection("Naming", summary: namingSummary) { namingOptions }
                TransferOptionSection("Metadata", summary: metadataSummary) {
                    TransferCaptionTemplatePicker(
                        selection: templateSelection, currentAvailable: templateAvailable, named: captionTemplates
                    )
                }
            }
        }
        .formStyle(.grouped)
        .frame(height: 435)
        .toolbar {
            ToolbarItem { presetsMenu }
        }
        .alert("Save Copy Preset", isPresented: $namingPreset) {
            TextField("Preset Name", text: $presetName)
            Button("Cancel", role: .cancel) {}
            Button(presets.contains(where: { $0.name.caseInsensitiveCompare(trimmedPresetName) == .orderedSame })
                   ? "Replace" : "Save") { savePreset(trimmedPresetName) }
                .disabled(trimmedPresetName.isEmpty)
        }
    }

    private var namingOptions: some View {
        Group {
            HStack {
                TextField("Filename Pattern", text: $options.filenamePattern, prompt: Text("Keep original names"))
                variableMenu(["job", "date", "original", "sequence"], pattern: $options.filenamePattern)
                    .accessibilityLabel("Append Filename Variable")
            }
            if options.filenamePattern.contains("{job}")
                && (options.destination == .sourceFolder || !options.subfolderPattern.contains("{job}")) {
                TextField("Job Name", text: $options.jobName)
            }
            if options.filenamePattern.contains("{sequence}") {
                HStack {
                    TextField("Sequence Start", value: $options.sequenceStart, format: .number.grouping(.never))
                    Stepper("Digits \(options.sequenceDigits)", value: $options.sequenceDigits, in: 1...12)
                        .accessibilityLabel("Sequence digits")
                }
            }
            Picker("Name Conflicts", selection: $options.collision) {
                ForEach(CopyPhotoCollision.allCases, id: \.self) { value in
                    Text(value.rawValue).tag(value)
                }
            }
        }
    }

    private var presetsMenu: some View {
        Menu(presets.first(where: { $0.options == options })?.name ?? "Custom Settings") {
            ForEach(presets) { preset in
                Button(preset.name) { loadPreset(preset) }
            }
            if !presets.isEmpty { Divider() }
            Button("Save Copy Preset…") {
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
        .accessibilityLabel("Copy Presets")
    }

    private var trimmedPresetName: String { presetName.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var filesSummary: String {
        options.components.rawValue + (options.includeAudio ? " · Include WAV" : "")
    }

    private var namingSummary: String {
        if !options.filenamePattern.isEmpty { return options.filenamePattern }
        return "Keep original names"
    }

    private var metadataSummary: String {
        switch templateSelection.wrappedValue {
        case .none, .job: "Keep existing metadata"
        case .current: templateAvailable ? "Current Template" : "Current Template unavailable"
        case .named(let id): captionTemplates.first(where: { $0.id == id })?.name ?? "Template unavailable"
        }
    }

    private var templateSelection: Binding<TransferCaptionTemplateChoice> {
        Binding {
            guard options.applyTemplate else { return .none }
            return options.captionTemplateID.map(TransferCaptionTemplateChoice.named) ?? .current
        } set: { selection in
            var updated = options
            updated.captionTemplateID = nil
            switch selection {
            case .none: updated.applyTemplate = false
            case .current: updated.applyTemplate = true
            case .named(let id):
                updated.applyTemplate = true
                updated.captionTemplateID = id
            case .job: return
            }
            options = updated
        }
    }

    private var destinationFolder: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(folderPath ?? "Choose a destination folder")
                    .foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).help(folderPath ?? "")
                if needsDestinationReconnect {
                    Label("Destination unavailable", systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
            Spacer()
            Button(destinationButton, action: chooseFolder)
                .accessibilityLabel(needsDestinationReconnect ? "Reconnect Copy Destination" : "Choose Copy Destination")
        }
    }

    private var destinationButton: String {
        if needsDestinationReconnect { return "Reconnect…" }
        return chosenPath == nil ? "Choose…" : "Change…"
    }

    private var folderPath: String? {
        chosenPath ?? (options.destination == .chosenFolder ? options.chosenFolderPath : nil)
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
