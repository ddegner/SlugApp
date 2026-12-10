import FrameReviewCore
import SwiftUI

struct IngestMetadataSection: View {
    private enum TemplateMenuChoice: Hashable {
        case template(IngestTemplateChoice)
        case save, delete
    }

    let workspace: Workspace
    let draft: TransferDraft
    var focus: FocusState<IngestFocus?>.Binding
    let highlightedField: IngestStartField?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.undoManager) private var undoManager
    @MetadataTemplateLayoutPreference private var defaultLayout
    @State private var creatorExpanded = false
    @State private var editingFields = false
    @State private var arrangementID = UUID()
    @State private var editingDefaults = false
    @State private var deletingTemplate = false
    @State private var deletionID: UUID?
    @State private var namingTemplate = false
    @State private var templateName = ""
    @State private var templateError: String?

    private let checkboxTint = Color(nsColor: .systemGray)

    var body: some View {
        let options = draft.ingestOptions
        let rules = workspace.ingestMetadataRules(for: draft)
        let assignment = rules.assignmentRows(in: options.metadataLayout)
        let creator = rules.creatorRows(in: workspace.ingestCreatorDefaultsOrder)
        let examples = workspace.ingestLocationExamples(for: draft)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                IngestHeading("Metadata")
                templateMenu
                Spacer(minLength: 4)
                geocodingButton
                editFieldsButton
            }
            .ingestStartTarget(.metadata, highlighted: highlightedField)
            if let invalid = options.metadata.validationError {
                Text(invalid.localizedDescription).font(.caption).foregroundStyle(.red)
            }
            if let templateError {
                Text(templateError).font(.caption).foregroundStyle(.red)
            }
            if let sample = draft.ingestSample, sample.patch != nil, !assignment.isEmpty {
                Text("Sample from \(sample.sourceName)")
                    .font(.caption)
                    .foregroundStyle(ReviewTheme.secondaryText(in: colorScheme))
            }
            MetadataFieldsGrid(assignment) { field in
                Group {
                    if editingFields {
                        MetadataFieldArrangementRow(field: field, fields: assignment, scope: arrangementID, remove: {
                            workspace.removeIngestAssignmentField(field, in: draft)
                        }, reorder: reorderFields) {
                            assignmentField(field, examples: examples)
                        }
                    } else {
                        assignmentField(field, examples: examples)
                    }
                }
                .environment(\.ingestMetadataTabIndex, assignment.firstIndex(of: field))
            }
            .id(draft.ingestTemplateRevision)
            if editingFields {
                MetadataAddFieldButton(available: MetadataTemplateField.allCases.filter {
                    $0 != .iptc(.locationAttribution) && !assignment.contains($0)
                }) { workspace.addIngestAssignmentField($0, in: draft) }
            }
            creatorSection(creator)
        }
        .sheet(isPresented: $editingDefaults) {
            CreatorDefaultsSettings(workspace: workspace, presentedAsSheet: true)
                .frame(width: 660, height: 515)
                .modifier(ReviewWindowSurface())
        }
        .sheet(isPresented: $deletingTemplate) { deleteTemplateSheet }
        .alert("Save as Template", isPresented: $namingTemplate) {
            TextField("Template Name", text: $templateName)
            Button("Cancel", role: .cancel) {}
            Button(replacesNamedTemplate ? "Replace" : "Save", action: saveTemplate)
                .disabled(trimmedTemplateName.isEmpty)
        } message: {
            if replacesNamedTemplate {
                Text("Replace the fields and values in \(trimmedTemplateName)?")
            } else {
                Text("Save the assignment’s fields, order, values, and automatic rules.")
            }
        }
    }

    // MARK: Template menu

    private var templateMenu: some View {
        let builtIn = IngestMetadataPresets.templates
        let named = workspace.templateLibrary.namedPresets
        let presets: [(TemplateMenuChoice?, String)] = (builtIn + named).map { (.template(.named($0.id)), $0.name) }
        let list = presets + [(.template(.current), "Current Template"), (.save, "Save as Template…")]
        let commands = named.isEmpty ? list : list + [(.delete, "Delete Template…")]
        let selection = Binding<TemplateMenuChoice?>(get: {
            draft.ingestOptions.template.map(TemplateMenuChoice.template)
        }, set: { choice in
            switch choice {
            case .template(let preset): load(preset)
            case .save: beginSaveTemplate()
            case .delete:
                deletionID = selectedNamedTemplate?.id ?? named.first?.id
                deletingTemplate = true
            case nil: break
            }
        })
        return IngestTabPopUp(title: "Template", selection: selection,
                              choices: commands,
                              order: [IngestTabSection.template.rawValue],
                              separatorsBefore: named.isEmpty ? [presets.count, presets.count + 1]
                                  : [builtIn.count, presets.count, presets.count + 1],
                              placeholder: "Choose Template…")
        .frame(maxWidth: 192, alignment: .leading)
        .fixedSize()
        .help("Show a template’s fields and fill them with its values")
    }

    private var editFieldsButton: some View {
        Button(editingFields ? "Finish Editing Fields" : "Edit Metadata Fields", systemImage: "pencil") {
            editingFields.toggle()
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .fixedSize()
        .focusable(false)
        .foregroundStyle(editingFields ? Color.accentColor : .secondary)
        .accessibilityValue(editingFields ? "Editing" : "Ready")
        .help(editingFields ? "Finish Editing Fields" : "Edit Metadata Fields")
    }

    private var selectedNamedTemplate: CaptionTemplatePreset? {
        guard case .named(let id) = draft.ingestOptions.template else { return nil }
        return workspace.templateLibrary.namedPresets.first { $0.id == id }
    }

    private func beginSaveTemplate() {
        if let invalid = draft.ingestOptions.metadata.validationError {
            templateError = invalid.localizedDescription
            return
        }
        templateName = selectedNamedTemplate?.name ?? ""
        templateError = nil
        namingTemplate = true
    }

    private var deleteTemplateSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Delete Template").font(.headline)
            Picker("Saved Template", selection: $deletionID) {
                ForEach(workspace.templateLibrary.namedPresets) { preset in
                    Text(verbatim: preset.name).tag(preset.id as UUID?)
                }
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { deletingTemplate = false }
                Button("Delete Template", role: .destructive) {
                    guard let preset = workspace.templateLibrary.namedPresets.first(where: { $0.id == deletionID }) else { return }
                    do {
                        try workspace.deleteIngestTemplate(preset, from: draft)
                        templateError = nil
                    } catch { templateError = error.localizedDescription }
                    deletingTemplate = false
                }
                .disabled(deletionID == nil)
            }
        }
        .padding(16)
        .frame(width: 360)
    }

    private func load(_ choice: IngestTemplateChoice) {
        let before = draft.ingestTemplateState
        templateError = nil
        guard workspace.loadIngestTemplate(choice, defaultLayout: defaultLayout, in: draft) else { return }
        Self.registerUndo(restoring: before, workspace: workspace, draft: draft, undoManager: undoManager)
    }

    /// Undo puts back the fields a template load replaced. Redo loads them again.
    private static func registerUndo(
        restoring state: IngestTemplateState, workspace: Workspace, draft: TransferDraft, undoManager: UndoManager?
    ) {
        guard let undoManager else { return }
        undoManager.registerUndo(withTarget: draft) { draft in
            MainActor.assumeIsolated {
                let current = draft.ingestTemplateState
                guard workspace.setIngestTemplateState(state, in: draft) else { return }
                registerUndo(restoring: current, workspace: workspace, draft: draft, undoManager: undoManager)
            }
        }
        undoManager.setActionName("Load Template")
    }

    private var trimmedTemplateName: String { templateName.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var replacesNamedTemplate: Bool {
        workspace.templateLibrary.namedPresets.contains {
            $0.name.caseInsensitiveCompare(trimmedTemplateName) == .orderedSame
        }
    }

    private func saveTemplate() {
        do {
            try workspace.saveIngestTemplate(named: trimmedTemplateName, from: draft)
            templateError = nil
        } catch {
            templateError = error.localizedDescription
        }
    }

    // MARK: Fields

    private var metadata: Binding<CaptionTemplate> {
        Binding(get: { draft.ingestOptions.metadata }, set: { template in
            guard template != draft.ingestOptions.metadata else { return }
            var options = draft.ingestOptions
            options.metadata = template
            workspace.setIngestOptions(options, in: draft)
        })
    }

    private func reorderFields(_ fields: [MetadataTemplateField]) {
        var options = draft.ingestOptions
        options.metadataLayout = .init(assignment: fields, savedDefaults: options.metadataLayout.fields(in: .savedDefaults))
        workspace.setIngestOptions(options, in: draft)
    }

    @ViewBuilder
    private func creatorSection(_ fields: [MetadataTemplateField]) -> some View {
        if fields.isEmpty {
            Button("Edit Creator Defaults…") { editingDefaults = true }
                .buttonStyle(.borderless)
        } else {
            DisclosureGroup(isExpanded: $creatorExpanded) {
                MetadataFieldsGrid(fields) { field in
                    VStack(alignment: .leading, spacing: 3) {
                        MetadataTemplateFieldRow(template: .constant(workspace.ingestCreatorDefaults), field: field,
                                                 checkboxTint: checkboxTint, showsKeywordAppend: false)
                            .disabled(true)
                        ruleNote(for: field, template: workspace.ingestCreatorDefaults)
                    }
                    .contextMenu {
                        Button("Set for Assignment") { workspace.addIngestAssignmentField(field, in: draft) }
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    ReviewSubsectionHeading("Creator Defaults")
                    if !creatorExpanded {
                        Text(fields.map(\.title).joined(separator: ", "))
                            .font(.caption)
                            .foregroundStyle(ReviewTheme.secondaryText(in: colorScheme))
                            .lineLimit(1)
                    }
                    Spacer()
                    Button("Edit Creator Defaults…", systemImage: "pencil") { editingDefaults = true }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .help("Edit Creator Defaults…")
                }
            }
            .disclosureGroupStyle(InspectorDisclosureStyle(labelInset: 8))
        }
    }

    private func assignmentField(_ field: MetadataTemplateField, examples: IngestLocationExamples) -> some View {
        let keepsIncoming = draft.ingestOptions.metadata.ingestPreservedFields?.contains(field) == true
        return VStack(alignment: .leading, spacing: 3) {
            if keepsIncoming {
                Text(field.title).font(.caption.weight(.semibold))
                Text("Keep Incoming").font(.caption).foregroundStyle(.secondary)
            } else {
                switch field {
                case .iptc(.city):
                    locationField("City", field: .city, value: \.city, examples: examples.city, focus: .city)
                case .iptc(.stateOrProvince):
                    locationField("State/Province", field: .stateOrProvince, value: \.stateOrProvince,
                                  examples: examples.stateOrProvince, focus: .state)
                case .iptc(.country):
                    locationField("Country", field: .country, value: \.country, examples: examples.country, focus: .country)
                default:
                    MetadataTemplateFieldRow(template: metadata, field: field, checkboxTint: checkboxTint, showsKeywordAppend: false)
                }
                ruleNote(for: field, template: draft.ingestOptions.metadata)
            }
        }
        .contextMenu {
            if keepsIncoming {
                Button("Use Assignment Value") { changeRule(for: field, keepingIncoming: false) }
            } else {
                Button("Keep Incoming") { changeRule(for: field, keepingIncoming: true) }
            }
            Button("Clear") { changeRule(for: field, keepingIncoming: false, clear: true) }
            if case .iptc(let iptc) = field, IngestLocationOverrides.fields.contains(where: { $0.0 == iptc }) {
                Button("Use GPS") { changeRule(for: field, keepingIncoming: false, useGPS: true) }
            }
        }
    }

    private func changeRule(for field: MetadataTemplateField, keepingIncoming: Bool, clear: Bool = false, useGPS: Bool = false) {
        var state = draft.ingestTemplateState
        state.metadata.keepIncomingInIngest(keepingIncoming, for: field)
        state.layout.setSection(.assignment, for: field)
        if case .iptc(let iptc) = field, IngestLocationOverrides.fields.contains(where: { $0.0 == iptc }) {
            if clear {
                state.locations.remove(iptc)
                state.locations.setApplied(true, for: iptc)
            } else if useGPS {
                state.locations.useGPS(for: iptc)
            } else if keepingIncoming {
                state.locations.remove(iptc)
            } else {
                state.locations.enableAutomatic(for: iptc)
            }
        } else if clear {
            state.metadata.clearIngestField(field)
        } else if !keepingIncoming {
            state.metadata.setApplied(true, for: field)
        }
        _ = workspace.setIngestTemplateState(state, in: draft)
        if useGPS, workspace.preferences.automaticLocationLookupEnabled {
            workspace.setIngestReverseGeocoding(true, in: draft)
        }
    }

    @ViewBuilder
    private func ruleNote(for field: MetadataTemplateField, template: CaptionTemplate) -> some View {
        if template.isApplied(field) && template.isExplicitClear(field) {
            Text("Clear").font(.caption).foregroundStyle(.secondary)
        } else if template.isApplied(field) && template.templateKeywordAppends(field) {
            Text("Append").font(.caption).foregroundStyle(.secondary)
        }
        if let sample = draft.ingestSample?.value(for: field),
           sample != template.xmpPatch.ingestDisplayValue(for: field) {
            Text(verbatim: sample.isEmpty ? "Empty in sample" : sample)
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
    }

    // MARK: Location

    private var reverseGeocodes: Bool {
        workspace.preferences.automaticLocationLookupEnabled && draft.reverseGeocodesGPS
    }

    private func locationField(
        _ title: String, field: IPTCField, value: KeyPath<IngestLocationOverrides, String>, examples: [String],
        focus target: IngestFocus
    ) -> some View {
        let location = draft.ingestLocationOverrides
        let applied = location.isApplied(field, reverseGeocodes: reverseGeocodes)
        let clears = location.change(for: field) == .clear
        let suggestions = reverseGeocodes && applied && !clears ? examples : []
        let prompt = if clears { "Clear field" }
            else if draft.ingestSample != nil { "" }
            else { suggestions.prefix(3).joined(separator: ", ") + (suggestions.count > 3 ? ", …" : "") }
        let applyHelp = if clears {
            "Clear this field on every photo. Uncheck to keep existing values."
        } else if reverseGeocodes {
            "Include this location field. An empty field can use GPS when available."
        } else {
            "Apply this value to every photo. Check an empty field to clear it."
        }
        let help = if clears {
            "This field is set to clear. Enter a value to replace it."
        } else if reverseGeocodes {
            "Leave a checked field empty to use GPS. Enter a value to override it for every photo."
        } else {
            "Enter a value to apply it to every photo in this ingest."
        }
        return MetadataApplyField(
            title: title, applies: Binding(
                get: { draft.ingestLocationOverrides.isApplied(field, reverseGeocodes: reverseGeocodes) },
                set: { checked in
                    var overrides = draft.ingestLocationOverrides
                    overrides.setApplied(checked, for: field, reverseGeocodes: reverseGeocodes)
                    workspace.setIngestLocationOverrides(overrides, in: draft)
                }
            ), checkboxTint: checkboxTint, applyHelp: applyHelp
        ) {
            HStack(spacing: 5) {
                Text(title).font(.caption.weight(.semibold))
                if applied && !clears && location.change(for: field) == .unchanged {
                    let unavailable = draft.ingestGPSAvailability == .unavailable
                        || (draft.ingestSample != nil && examples.isEmpty)
                    Text(unavailable ? "GPS location unavailable" : "Use GPS").font(.caption).foregroundStyle(.secondary)
                }
            }
        } input: {
            TextField(title, text: Binding(get: { draft.ingestLocationOverrides[keyPath: value] }, set: { text in
                var overrides = draft.ingestLocationOverrides
                overrides.edit(text, for: field, reverseGeocodes: reverseGeocodes)
                workspace.setIngestLocationOverrides(overrides, in: draft)
            }), prompt: Text(verbatim: prompt))
            .textFieldStyle(.roundedBorder)
            .reviewInputOutline()
            .focused(focus, equals: target)
            .textInputSuggestions {
                ForEach(suggestions, id: \.self) { suggestion in
                    Text(verbatim: suggestion).textInputCompletion(suggestion)
                }
            }
            .accessibilityLabel(title)
            .accessibilityHint(suggestions.isEmpty ? "" : "Found in GPS: \(suggestions.joined(separator: ", "))")
            .help(suggestions.isEmpty ? help : "\(help) Found in GPS: \(suggestions.joined(separator: ", ")).")
            .ingestMetadataTabStop()
        }
    }

    private var geocodingButton: some View {
        let enabled = workspace.preferences.automaticLocationLookupEnabled
        let availability = draft.ingestGPSAvailability
        let description: String = if !enabled { "Automatic location lookup is off in Settings." } else {
            switch availability {
            case .checking: "Checking for GPS coordinates."
            case .available: "GPS coordinates found."
            case .unavailable: "No GPS coordinates found."
            case .unchecked: "Check the selected sources for GPS coordinates."
            case .noSources: "Choose a source to check for GPS coordinates."
            }
        }
        let tint: Color = switch availability {
        case .available where reverseGeocodes: .green
        case .unavailable: .red
        default: .secondary
        }
        return Button {
            workspace.setIngestReverseGeocoding(!reverseGeocodes, in: draft)
        } label: {
            Image(systemName: "globe")
                .font(.callout.weight(.semibold))
                .foregroundStyle(tint)
                .frame(width: 24, height: 20)
                .background(reverseGeocodes ? tint.opacity(0.13) : .clear, in: Circle())
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .help("\(reverseGeocodes ? "Stop filling" : "Fill") checked location fields without manual values from each photo’s GPS. \(description)")
        .accessibilityLabel("Locations from GPS")
        .accessibilityValue(reverseGeocodes ? "On" : "Off")
        .accessibilityHint(description)
        .disabled(!enabled || availability == .noSources)
    }
}
