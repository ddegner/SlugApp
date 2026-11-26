import SwiftUI

struct CopyPhotoOptionsView: View {
    @Binding var options: CopyPhotoOptions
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
        VStack(alignment: .leading, spacing: 12) {
            Form {
                Picker("Destination", selection: $options.destination) {
                    ForEach(CopyPhotoDestination.allCases, id: \.self) { value in
                        Text(value.rawValue).tag(value)
                    }
                }
                destinationFolder
                if options.destination != .sourceFolder {
                    HStack {
                        TextField(
                            "Subfolder",
                            text: $options.subfolderPattern,
                            prompt: Text(options.destination == .sourceSubfolder ? "Enter a name" : "Optional")
                        )
                        variableMenu(["job", "date"], pattern: $options.subfolderPattern)
                            .accessibilityLabel("Append Subfolder Variable")
                    }
                }
                HStack {
                    TextField("Filename Pattern", text: $options.filenamePattern, prompt: Text("Keep original names"))
                    variableMenu(["job", "date", "original", "sequence"], pattern: $options.filenamePattern)
                        .accessibilityLabel("Append Filename Variable")
                }
                if options.subfolderPattern.contains("{job}") && options.destination != .sourceFolder
                    || options.filenamePattern.contains("{job}") {
                    TextField("Job Name", text: $options.jobName)
                }
                if options.filenamePattern.contains("{sequence}") {
                    HStack {
                        TextField("Sequence Start", value: $options.sequenceStart, format: .number.grouping(.never))
                        Stepper("Digits \(options.sequenceDigits)", value: $options.sequenceDigits, in: 1...12)
                            .accessibilityLabel("Sequence digits")
                    }
                }
                Divider()
                Picker("RAW+JPEG Pairs", selection: $options.components) {
                    ForEach(CopyPhotoComponents.allCases, id: \.self) { value in
                        Text(value.rawValue).tag(value)
                    }
                }
                Toggle("Include associated WAV files", isOn: $options.includeAudio)
                TransferCaptionTemplatePicker(
                    selection: templateSelection, currentAvailable: templateAvailable, named: captionTemplates
                )
                Divider()
                Picker("Name Conflicts", selection: $options.collision) {
                    ForEach(CopyPhotoCollision.allCases, id: \.self) { value in
                        Text(value.rawValue).tag(value)
                    }
                }
                Picker("After Copying", selection: $options.completion) {
                    ForEach(CopyPhotoCompletion.allCases, id: \.self) { value in
                        Text(value.rawValue).tag(value)
                    }
                }
            }
            Menu("Copy Presets") {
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
        }
        .alert("Save Copy Preset", isPresented: $namingPreset) {
            TextField("Preset Name", text: $presetName)
            Button("Cancel", role: .cancel) {}
            Button(presets.contains(where: { $0.name.caseInsensitiveCompare(trimmedPresetName) == .orderedSame })
                   ? "Replace" : "Save") { savePreset(trimmedPresetName) }
                .disabled(trimmedPresetName.isEmpty)
        }
    }

    private var trimmedPresetName: String { presetName.trimmingCharacters(in: .whitespacesAndNewlines) }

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
            Text(folderPath ?? "Choose a destination folder")
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(folderPath ?? "")
            if options.destination.usesFolderPicker {
                Spacer()
                Button(destinationButton, action: chooseFolder)
                    .accessibilityLabel(needsDestinationReconnect ? "Reconnect Copy Destination" : "Choose Copy Destination")
            }
        }
    }

    private var destinationButton: String {
        if needsDestinationReconnect { return "Reconnect…" }
        return chosenPath == nil ? "Choose…" : "Change…"
    }

    private var folderPath: String? {
        switch options.destination {
        case .sourceFolder, .sourceSubfolder: sourcePath
        case .chosenFolder: chosenPath ?? options.chosenFolderPath.map { "\($0) (reconnect)" }
        case .chooseEachTime: chosenPath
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
