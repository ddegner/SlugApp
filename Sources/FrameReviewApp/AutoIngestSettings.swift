import SwiftUI

struct AutoIngestSettings: View {
    let rules: [AutoIngestRule]
    let presets: [IngestPreset]
    let chooseSource: (IngestPreset, @escaping @MainActor (Result<AutoIngestRule, any Error>?) -> Void) -> Void
    let save: (AutoIngestRule) -> Void
    let setEnabled: (UUID, Bool) -> Void
    let remove: (UUID) -> Void

    @State private var pendingRule: AutoIngestRule?
    @State private var choosingSource = false
    @State private var setupError: String?

    private var destinationPresets: [IngestPreset] {
        presets.filter { $0.options.primaryPath != nil }
    }

    var body: some View {
        Section("Auto Ingest") {
            ForEach(rules) { rule in
                ruleRow(rule)
            }
            if destinationPresets.isEmpty {
                Text("Save an Ingest preset with a primary destination to add a card.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Menu("Add Card…") {
                    ForEach(destinationPresets) { preset in
                        Button(preset.name) { beginSetup(with: preset) }
                    }
                }
                .disabled(choosingSource)
                .help("Choose the Ingest preset to use when this card mounts.")
            }
            if let setupError {
                Label(setupError, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .sheet(item: $pendingRule, content: confirmation)
    }

    private func ruleRow(_ rule: AutoIngestRule) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Toggle(rule.cardName, isOn: Binding(
                    get: { rule.enabled },
                    set: { setEnabled(rule.id, $0) }
                ))
                Spacer()
                Button("Remove", role: .destructive) { remove(rule.id) }
                    .accessibilityLabel("Remove Auto Ingest for \(rule.cardName)")
            }
            approvedLocations(for: rule)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func confirmation(_ rule: AutoIngestRule) -> some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("Enable Auto Ingest for \(rule.cardName)?")
                .font(.headline)
            VStack(alignment: .leading, spacing: 7) {
                Text("While Frame Review is open, mounting this card starts copying photos using the locations below.")
                Text("Frame Review skips a capture only when the source and every requested copy match the recorded checksums.")
                    .foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 6) {
                approvedLocations(for: rule)
                detail("File type", rule.options.fileFilter.rawValue)
                detail("Lock status", rule.options.lockFilter.rawValue)
                if !rule.options.jobFolderPattern.isEmpty {
                    detail("Job folder pattern", rule.options.jobFolderPattern)
                }
                if !rule.options.filenamePattern.isEmpty {
                    detail("Filename pattern", rule.options.filenamePattern)
                }
            }
            .font(.callout)
            if rule.options.ejectWhenComplete {
                Text("Frame Review will eject the card after every requested copy verifies.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { pendingRule = nil }
                    .keyboardShortcut(.cancelAction)
                Button("Enable Auto Ingest") {
                    save(rule)
                    pendingRule = nil
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 440)
    }

    private func approvedLocations(for rule: AutoIngestRule) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            detail("Preset", rule.presetName)
            detail("Source", rule.source.path)
            detail("Primary", rule.primary.path)
            if let backup = rule.backup { detail("Backup", backup.path) }
        }
    }

    private func detail(_ title: String, _ value: String) -> some View {
        LabeledContent(title) {
            Text(value)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(value)
                .accessibilityValue(value)
        }
    }

    private func beginSetup(with preset: IngestPreset) {
        choosingSource = true
        setupError = nil
        chooseSource(preset) { result in
            choosingSource = false
            switch result {
            case .success(let rule): pendingRule = rule
            case .failure(let error): setupError = error.localizedDescription
            case nil: break
            }
        }
    }
}
