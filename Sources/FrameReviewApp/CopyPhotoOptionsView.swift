import SwiftUI

struct CopyPhotoOptionsView: View {
    @Binding var options: CopyPhotoOptions
    let captureCount: Int
    let provisionalExample: String?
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
        ScrollView {
            VStack(alignment: .leading, spacing: 9) {
                destinationOptions
                Divider()
                TransferOptionSection("Files", summary: filesSummary) {
                    Picker("RAW+JPEG Pairs", selection: $options.components) {
                        ForEach(CopyPhotoComponents.allCases, id: \.self) { value in
                            Text(value.rawValue).tag(value)
                        }
                    }
                    Toggle("Include associated WAV files", isOn: $options.includeAudio)
                }
                Divider()
                TransferOptionSection("Naming", summary: namingSummary) { namingOptions }
                Divider()
                TransferOptionSection("Metadata", summary: metadataSummary) {
                    TransferCaptionTemplatePicker(
                        selection: templateSelection, currentAvailable: templateAvailable, named: captionTemplates
                    )
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .disclosureGroupStyle(InspectorDisclosureStyle(labelInset: 0))
        .scrollBounceBehavior(.basedOnSize)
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

    private var destinationOptions: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("Destination")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                Text("\(captureCount) selected \(captureCount == 1 ? "photo" : "photos")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Picker("Copy To", selection: $options.destination) {
                ForEach(CopyPhotoDestination.allCases, id: \.self) { value in
                    Text(value.rawValue).tag(value)
                }
            }
            if options.destination.usesFolderPicker { destinationFolder }
            if options.destination != .sourceFolder {
                patternField(
                    "Subfolder", text: $options.subfolderPattern,
                    prompt: options.destination == .sourceSubfolder ? "Enter a name" : "Optional",
                    variables: ["job", "date"], appendLabel: "Append Subfolder Variable"
                )
                if options.subfolderPattern.contains("{job}") { jobNameField }
            }
            if let provisionalExample { TransferOutputExample(path: provisionalExample) }
            Picker("After Copying", selection: $options.completion) {
                ForEach(CopyPhotoCompletion.allCases, id: \.self) { value in
                    Text(value.rawValue).tag(value)
                }
            }
        }
    }

    private var namingOptions: some View {
        Group {
            patternField(
                "Filename Pattern", text: $options.filenamePattern, prompt: "Keep original names",
                variables: ["job", "date", "original", "sequence"], appendLabel: "Append Filename Variable"
            )
            if options.filenamePattern.contains("{job}")
                && (options.destination == .sourceFolder || !options.subfolderPattern.contains("{job}")) {
                jobNameField
            }
            if options.filenamePattern.contains("{sequence}") {
                labeledField("Sequence Start") {
                    HStack(spacing: 8) {
                        TextField("Sequence Start", value: $options.sequenceStart, format: .number.grouping(.never))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: .infinity)
                        Stepper("Digits \(options.sequenceDigits)", value: $options.sequenceDigits, in: 1...12)
                            .accessibilityLabel("Sequence digits")
                    }
                }
            }
            Picker("Name Conflicts", selection: $options.collision) {
                ForEach(CopyPhotoCollision.allCases, id: \.self) { value in
                    Text(value.rawValue).tag(value)
                }
            }
        }
    }

    private var jobNameField: some View {
        labeledField("Job Name") {
            TextField("Job Name", text: $options.jobName, prompt: Text(""))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: .infinity)
        }
    }

    private func patternField(
        _ title: String, text: Binding<String>, prompt: String, variables: [String], appendLabel: String
    ) -> some View {
        labeledField(title) {
            HStack(spacing: 6) {
                TextField(title, text: text, prompt: Text(prompt))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: .infinity)
                Menu {
                    ForEach(variables, id: \.self) { name in
                        let token = "{\(name)}"
                        Button(token) { text.wrappedValue += token }
                    }
                } label: {
                    Label(appendLabel, systemImage: "curlybraces")
                        .labelStyle(.iconOnly)
                }
                .fixedSize()
                .accessibilityLabel(appendLabel)
                .help(appendLabel)
            }
        }
    }

    private func labeledField<Field: View>(_ title: String, @ViewBuilder content: () -> Field) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.caption.weight(.semibold))
                .accessibilityHidden(true)
            content()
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
        let names = options.filenamePattern.isEmpty ? "Keep original names" : options.filenamePattern
        switch options.collision {
        case .review: return names
        case .skip: return names + " · Skip conflicts"
        case .unique: return names + " · Choose unique names"
        }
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
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text(folderPath ?? "Choose a destination folder")
                    .foregroundStyle(.secondary)
                    .lineLimit(2).truncationMode(.middle).help(folderPath ?? "")
                    .textSelection(.enabled)
                if needsDestinationReconnect {
                    Label("Destination unavailable", systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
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
}
