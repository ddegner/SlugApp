import SwiftUI

struct AutoIngestRuleDetails {
    struct Detail: Identifiable, Equatable {
        let title: String
        let value: String
        var id: String { title }

        init(_ title: String, _ value: String) {
            self.title = title
            self.value = value
        }
    }

    let locations: [Detail]
    let options: [Detail]

    init(_ rule: AutoIngestRule) {
        var locations: [Detail] = [
            Detail("Source", rule.source.path),
            Detail("Volume UUID", rule.sourceVolumeUUID),
            Detail("Primary", rule.primary.path)
        ]
        if let backup = rule.backup { locations.append(Detail("Backup", backup.path)) }
        self.locations = locations

        let approved = rule.options
        var options: [Detail] = [
            Detail("Folder layout", approved.layout.rawValue),
            Detail("File type", approved.fileFilter.rawValue),
            Detail("Lock status", approved.lockFilter.rawValue)
        ]
        if approved.separateSources && approved.layout != .sourceFolder {
            options.append(Detail("Source folders", "Use the source folder name"))
        }
        let jobName = approved.jobName.trimmingCharacters(in: .whitespacesAndNewlines)
        let folderPattern = approved.jobFolderPattern.trimmingCharacters(in: .whitespacesAndNewlines)
        let filenamePattern = approved.filenamePattern.trimmingCharacters(in: .whitespacesAndNewlines)
        if !jobName.isEmpty { options.append(Detail("Job name", jobName)) }
        if !folderPattern.isEmpty { options.append(Detail("Folder name pattern", folderPattern)) }
        if approved.usesJobSequence {
            options.append(Detail("Job sequence", "\(approved.jobSequence) (\(approved.jobSequenceDigits) digits)"))
        }
        options.append(Detail("Filenames", filenamePattern.isEmpty ? "Keep original names" : filenamePattern))
        if approved.usesFilenameSequence { options.append(Detail("Filename sequence starts at", approved.filenameSequenceValue)) }
        options.append(Detail("Repeated ingest", approved.incremental ? "Skip verified copies" : "Copy all matching captures"))

        let fields = approved.metadata == .job ? approved.jobTemplate.appliedFields.map(\.title) : []
        let metadata = fields.isEmpty ? approved.metadata.rawValue : fields.joined(separator: ", ")
        options.append(Detail("Metadata", metadata))
        let completion = switch (approved.completion, approved.openInBackground) {
        case (.firstVerified, true): "Open in the background when the first capture verifies"
        case (.finished, true): "Open in the background after ingest completes"
        default: approved.completion.rawValue
        }
        options.append(Detail("Contact Sheet", completion))
        if approved.ejectWhenComplete { options.append(Detail("Card", "Eject after all copies verify")) }
        self.options = options
    }
}

struct AutoIngestSettings: View {
    let rules: [AutoIngestRule]
    let presets: [IngestPreset]
    let activeRuleID: UUID?
    let chooseSource: (IngestPreset, @escaping @MainActor (Result<AutoIngestRule, any Error>?) -> Void) -> Void
    let save: (AutoIngestRule) -> Void
    let setEnabled: (UUID, Bool) -> Void
    let remove: (UUID) -> Void
    let reenable: (UUID) -> Void
    let startManualIngest: () -> Void
    let openLog: (UUID?) -> Void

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
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Label(rule.cardName, systemImage: "sdcard")
                    .fontWeight(.medium)
                Spacer()
                Toggle("Enable Auto Ingest for \(rule.cardName)", isOn: Binding(
                    get: { rule.enabled },
                    set: { setEnabled(rule.id, $0) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(rule.pause != nil)
            }
            if let pause = rule.pause, rule.id != activeRuleID {
                Text(pause.reason ?? "The previous attempt was interrupted.")
                    .font(.caption)
                    .foregroundStyle(.orange)
                Text("Start a new manual Ingest from the original card. Choose an empty job folder if names are already in use.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    Button("Start Manual Ingest…", action: startManualIngest)
                    Button("Log") { openLog(pause.jobID ?? (pause.reason == nil ? nil : pause.attemptID)) }
                }
            }
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 8) {
                    approvedDetails(for: rule)
                    if rule.pause != nil, rule.id != activeRuleID {
                        Button("Re-enable for Next Mount") { reenable(rule.id) }
                    }
                    Button("Remove Card", systemImage: "minus.circle", role: .destructive) { remove(rule.id) }
                        .accessibilityLabel("Remove Auto Ingest for \(rule.cardName)")
                }
                .padding(.vertical, 5)
            } label: {
                Text(verbatim: rule.presetName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Approved Ingest preset, \(rule.presetName)")
            }
        }
    }

    private func confirmation(_ rule: AutoIngestRule) -> some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("Enable Auto Ingest for \(rule.cardName)?")
                .font(.headline)
            Text("Mounting this card while Frame Review is open starts copying photos using the approved folders and preset below.")
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    detail(.init("Preset", rule.presetName))
                    approvedDetails(for: rule)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, 8)
            }
            .frame(maxHeight: 320)
            .scrollBounceBehavior(.basedOnSize)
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
        .modifier(ReviewWindowSurface())
    }

    private func approvedDetails(for rule: AutoIngestRule) -> some View {
        let details = AutoIngestRuleDetails(rule)
        return VStack(alignment: .leading, spacing: 5) {
            ForEach(details.locations, content: detail)
            Divider().padding(.vertical, 2)
            ForEach(details.options, content: detail)
        }
        .font(.caption)
    }

    private func detail(_ detail: AutoIngestRuleDetails.Detail) -> some View {
        LabeledContent(detail.title) {
            Text(verbatim: detail.value)
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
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
