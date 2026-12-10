import FrameReviewCore
import SwiftUI

struct CopyPhotoOptionsView: View {
    @Binding var options: CopyPhotoOptions
    let captureCount: Int
    let sourceFolder: URL?
    let provisionalExample: String?
    let canCopyToSource: Bool
    let chosenPath: String?
    let needsDestinationReconnect: Bool
    let canEmbedSavedXMP: Bool
    let defaultEmbedSavedXMP: Bool
    let templateAvailable: Bool
    let captionTemplates: [CaptionTemplatePreset]
    let metadataNamingVariables: Set<String>
    let templateGPSFields: Set<IPTCField>
    let templateIssue: String?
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
                    Picker("RAW+JPEG", selection: $options.components) {
                        ForEach(CopyPhotoComponents.allCases, id: \.self) { value in
                            Text(value.rawValue).tag(value)
                        }
                    }
                    Toggle("Include WAV", isOn: $options.includeAudio)
                }
                Divider()
                TransferOptionSection("Naming", summary: namingSummary) { namingOptions }
                Divider()
                TransferOptionSection("Metadata", summary: metadataSummary) { metadataOptions }
                Divider()
                TransferOptionSection("After Copying", summary: completionSummary) {
                    Picker("After Copying", selection: $options.completion) {
                        ForEach(CopyPhotoCompletion.allCases, id: \.self) { value in
                            Text(value.rawValue).tag(value)
                        }
                    }
                    .labelsHidden()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .disclosureGroupStyle(InspectorDisclosureStyle(labelInset: 0))
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: 355)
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
                if let sourceFolder {
                    Text(verbatim: sourceFolder.lastPathComponent).lineLimit(1).help(sourceFolder.path)
                }
                Spacer(minLength: 8)
                Text("\(captureCount) selected").monospacedDigit()
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            Picker("Copy To", selection: $options.destination) {
                ForEach(CopyPhotoDestination.allCases, id: \.self) { value in
                    Text(value.rawValue).tag(value)
                        .disabled(!canCopyToSource && !value.usesFolderPicker)
                }
            }
            if options.destination.usesFolderPicker { destinationFolder }
            if options.destination != .sourceFolder {
                patternField(
                    "Subfolder", text: $options.subfolderPattern,
                    variables: ["slug", "date"], appendLabel: "Append Subfolder Variable"
                )
                if options.subfolderPattern.contains("{slug}") { slugField }
                if !usesFilenamePattern, options.subfolderPattern.contains("{"), let provisionalExample {
                    example(provisionalExample)
                }
            }
            if metadataNamingVariables.contains("slug"), !usesFilenameSlug, !usesSubfolderSlug {
                slugField
            }
        }
    }

    private var namingOptions: some View {
        Group {
            patternField(
                "Filename Pattern", text: $options.filenamePattern,
                variables: ["slug", "date", "original", "sequence"], appendLabel: "Append Filename Variable"
            )
            .help("Leave blank to keep original names")
            if usesFilenameSlug && !usesSubfolderSlug {
                slugField
            }
            if options.filenamePattern.contains("{sequence}") || metadataNamingVariables.contains("sequence") {
                labeledField("Sequence Start") {
                    HStack(spacing: 8) {
                        TextField("Sequence Start", value: $options.sequenceStart, format: .number.grouping(.never))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .reviewInputOutline()
                            .frame(maxWidth: .infinity)
                        Stepper("Digits \(options.sequenceDigits)", value: $options.sequenceDigits, in: 1...12)
                            .accessibilityLabel("Sequence digits")
                    }
                }
            }
            if usesFilenamePattern, let provisionalExample { example(provisionalExample) }
            Picker("Name Conflicts", selection: $options.collision) {
                ForEach(CopyPhotoCollision.allCases, id: \.self) { value in
                    Text(value.rawValue).tag(value)
                }
            }
        }
    }

    private var slugField: some View {
        labeledField("Slug") {
            TextField("Slug", text: $options.slug, prompt: Text(""))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .reviewInputOutline()
                .frame(maxWidth: .infinity)
                .help("Supplies {slug} in names and metadata templates.")
        }
    }

    private func patternField(
        _ title: String, text: Binding<String>, variables: [String], appendLabel: String
    ) -> some View {
        labeledField(title) {
            HStack(spacing: 6) {
                TextField(title, text: text, prompt: Text(""))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .reviewInputOutline()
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

    private func example(_ path: String) -> some View {
        Label {
            Text(verbatim: path).lineLimit(2).truncationMode(.middle)
        } icon: {
            Image(systemName: "arrow.turn.down.right")
        }
        .font(.caption.monospaced())
        .foregroundStyle(.secondary)
        .accessibilityLabel("Example output: \(path)")
        .help("Example output: \(path)")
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
        Menu(presets.first(where: { $0.options == options })?.name ?? "Presets") {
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

    private var filesSummary: String? {
        let parts = [options.components == .both ? nil : options.components.rawValue,
                     options.includeAudio ? nil : "WAV excluded"].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var filenamePattern: String { options.filenamePattern.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var usesFilenamePattern: Bool { !filenamePattern.isEmpty }
    private var usesFilenameSlug: Bool { filenamePattern.contains("{slug}") }
    private var usesSubfolderSlug: Bool {
        options.destination != .sourceFolder && options.subfolderPattern.contains("{slug}")
    }

    private var namingSummary: String? {
        let collision: String? = switch options.collision {
        case .review: nil
        case .skip: "Skip conflicts"
        case .unique: "Unique names"
        }
        let parts = [usesFilenamePattern ? filenamePattern : nil, collision].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var metadataSummary: String? {
        let parts = [options.applyTemplate ? templateSummary : nil,
                     canEmbedSavedXMP && embedsSavedXMP ? "Embed saved XMP" : nil].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var templateSummary: String {
        if let id = options.captionTemplateID {
            return captionTemplates.first(where: { $0.id == id })?.name ?? "Template unavailable"
        }
        return templateAvailable ? "Current Template" : "Current Template unavailable"
    }

    private var embedsSavedXMP: Bool {
        options.embedSavedXMP ?? defaultEmbedSavedXMP
    }

    private var completionSummary: String? {
        options.completion == .none ? nil : options.completion.rawValue
    }

    @ViewBuilder private var metadataOptions: some View {
        if canEmbedSavedXMP {
            Toggle("Embed saved XMP", isOn: Binding(get: { embedsSavedXMP }, set: { options.embedSavedXMP = $0 }))
                .toggleStyle(.checkbox)
                .help("Include saved captions, ratings, and other XMP fields in JPEG-only copies.")
        }
        Toggle("Apply Metadata", isOn: $options.applyTemplate)
            .toggleStyle(.checkbox)
        if options.applyTemplate {
            if !captionTemplates.isEmpty || options.captionTemplateID != nil {
                Picker("Template", selection: $options.captionTemplateID) {
                    Text("Current Template").tag(nil as UUID?)
                        .disabled(!templateAvailable)
                    ForEach(captionTemplates) { template in
                        Text(template.name).tag(Optional(template.id))
                    }
                    if let id = options.captionTemplateID, !captionTemplates.contains(where: { $0.id == id }) {
                        Text("Unavailable Template").tag(Optional(id))
                            .disabled(true)
                    }
                }
            } else {
                Text(templateSummary).font(.caption).foregroundStyle(.secondary)
            }
            if !templateGPSFields.isEmpty {
                let names = IngestLocationOverrides.fields.compactMap { field, _ in templateGPSFields.contains(field) ? field.title : nil }
                Label("Use GPS for \(names.joined(separator: ", "))", systemImage: "location")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let templateIssue {
                Text(templateIssue).font(.caption).foregroundStyle(.red)
            }
        }
    }

    @ViewBuilder private var destinationFolder: some View {
        if let folderPath {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: folderPath)
                    .foregroundStyle(.secondary)
                    .lineLimit(2).truncationMode(.middle).help(folderPath)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if needsDestinationReconnect {
                    Button("Reconnect…", systemImage: "exclamationmark.triangle", action: chooseFolder)
                        .accessibilityLabel("Reconnect Copy Destination")
                } else {
                    Button("Change Copy Destination", systemImage: "folder", action: chooseFolder)
                        .labelStyle(.iconOnly)
                        .help("Change Copy Destination")
                }
            }
        } else {
            Button("Choose Folder…", systemImage: "folder", action: chooseFolder)
                .accessibilityLabel("Choose Copy Destination")
        }
    }

    private var folderPath: String? {
        chosenPath ?? (options.destination == .chosenFolder ? options.chosenFolderPath : nil)
    }
}
