import FrameReviewCore
import SwiftUI

/// The template menu only loads fields and values. Editing a field never changes the menu,
/// and the ingest writes the fields as shown.
struct IngestMetadataSection: View {
    let workspace: Workspace
    let draft: TransferDraft
    var focus: FocusState<IngestFocus?>.Binding
    let highlightedField: IngestStartField?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.undoManager) private var undoManager
    @MetadataTemplateLayoutPreference private var defaultLayout
    @State private var creatorExpanded = false
    @State private var customizingFields = false
    @State private var namingTemplate = false
    @State private var templateName = ""
    @State private var templateError: String?

    private static let locationFields: [MetadataTemplateField] = [.iptc(.city), .iptc(.stateOrProvince), .iptc(.country)]
    private let checkboxTint = Color(nsColor: .systemGray)

    var body: some View {
        let options = draft.ingestOptions
        let layout = options.metadataLayout
        let assignment = layout.fields(in: .assignment).filter { !Self.locationFields.contains($0) }
        let creator = layout.fields(in: .savedDefaults).filter { !Self.locationFields.contains($0) }
        let tabFields = assignment + Self.locationFields + creator
        let hidden = options.metadata.appliedFields.filter { layout.section(for: $0) == nil && !Self.locationFields.contains($0) }
        let examples = workspace.ingestLocationExamples(for: draft)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                IngestHeading("Metadata")
                templateMenu
                Spacer(minLength: 4)
                editMenu
            }
            .ingestStartTarget(.metadata, highlighted: highlightedField)
            if let invalid = options.metadata.validationError ?? draft.ingestCreatorOverrides.validationError {
                Text(invalid.localizedDescription).font(.caption).foregroundStyle(.red)
            }
            if let templateError {
                Text(templateError).font(.caption).foregroundStyle(.red)
            }
            if !hidden.isEmpty {
                Label("Hidden fields that will apply: \(hidden.map(\.title).joined(separator: ", ")).", systemImage: "eye.slash")
                    .font(.caption)
                    .foregroundStyle(ReviewTheme.secondaryText(in: colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if assignment.isEmpty {
                Text("Use Customize Fields to show fields.")
                    .font(.caption)
                    .foregroundStyle(ReviewTheme.secondaryText(in: colorScheme))
            }
            MetadataFieldsGrid(assignment + Self.locationFields) { field in
                Group {
                    switch field {
                    case .iptc(.city):
                        locationField("City", field: .city, value: \.city, examples: examples.city, focus: .city)
                    case .iptc(.stateOrProvince):
                        locationField("State/Province", field: .stateOrProvince, value: \.stateOrProvince,
                                      examples: examples.stateOrProvince, focus: .state)
                    case .iptc(.country):
                        locationField("Country", field: .country, value: \.country, examples: examples.country, focus: .country)
                    default:
                        MetadataTemplateFieldRow(template: metadata, field: field, checkboxTint: checkboxTint,
                                                 showsKeywordAppend: false)
                    }
                }
                .environment(\.ingestMetadataTabIndex, tabFields.firstIndex(of: field))
            }
            .id(draft.ingestTemplateRevision)
            if !creator.isEmpty {
                DisclosureGroup(isExpanded: $creatorExpanded) {
                    MetadataFieldsGrid(creator) { field in
                        MetadataTemplateFieldRow(template: creatorOverrides, field: field,
                                                 placeholder: creatorPlaceholder(field), checkboxTint: checkboxTint,
                                                 showsKeywordAppend: false)
                            .environment(\.ingestMetadataTabIndex, tabFields.firstIndex(of: field))
                    }
                    .id(draft.ingestTemplateRevision)
                } label: {
                    HStack(spacing: 8) {
                        ReviewSubsectionHeading("Creator Defaults")
                        if !creatorExpanded, let summary = creatorSummary(creator) {
                            Text(verbatim: summary)
                                .font(.caption)
                                .foregroundStyle(ReviewTheme.secondaryText(in: colorScheme))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                    .help("From Creator Defaults in Settings. Values you type here apply to this ingest only.")
                }
                .disclosureGroupStyle(InspectorDisclosureStyle(labelInset: 8))
            }
        }
        .sheet(isPresented: $customizingFields) {
            MetadataTemplateFieldChooser(layout: layoutBinding, allowsReordering: true)
                .modifier(ReviewWindowSurface())
        }
        .alert("Save as Template", isPresented: $namingTemplate) {
            TextField("Template Name", text: $templateName)
            Button("Cancel", role: .cancel) {}
            Button(replacesNamedTemplate ? "Replace" : "Save", action: saveTemplate)
                .disabled(trimmedTemplateName.isEmpty)
        } message: {
            if replacesNamedTemplate {
                Text("Replace the fields and values in \(trimmedTemplateName)?")
            } else {
                Text("Save these fields and values, including City, State and Country.")
            }
        }
    }

    // MARK: Template menu

    private var templateMenu: some View {
        let name = workspace.ingestTemplateName(draft.ingestOptions.template) ?? "Choose Template…"
        let named = workspace.templateLibrary.namedPresets
        return Menu {
            ForEach(IngestMetadataPresets.templates) { preset in
                Button(preset.name) { load(.named(preset.id)) }
            }
            if !named.isEmpty {
                Divider()
                ForEach(named) { preset in
                    Button(preset.name) { load(.named(preset.id)) }
                }
            }
            Divider()
            Button("Current Template") { load(.current) }
        } label: {
            Text(verbatim: name)
                .lineLimit(1)
                .frame(maxWidth: 170, alignment: .leading)
        }
        .fixedSize()
        .accessibilityLabel("Template")
        .accessibilityValue(name)
        .help("Show a template’s fields and fill them with its values")
        .ingestTabStop(.template, includesTextEditors: false)
    }

    private var editMenu: some View {
        Menu {
            Button("Customize Fields…") { customizingFields = true }
            Button("Save as Template…") {
                if case .named(let id) = draft.ingestOptions.template,
                   let preset = workspace.templateLibrary.namedPresets.first(where: { $0.id == id }) {
                    templateName = preset.name
                } else {
                    templateName = ""
                }
                templateError = nil
                namingTemplate = true
            }
            .disabled(draft.ingestOptions.metadata.validationError != nil)
        } label: {
            Image(systemName: "pencil")
                .foregroundStyle(.secondary)
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .menuIndicator(.hidden)
        .fixedSize()
        .focusable(false)
        .accessibilityLabel("Edit Metadata Template")
        .help("Customize fields or save these values as a template")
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

    private var creatorOverrides: Binding<CaptionTemplate> {
        Binding(get: { draft.ingestCreatorOverrides }, set: { workspace.setIngestCreatorOverrides($0, in: draft) })
    }

    private var layoutBinding: Binding<MetadataTemplateLayout> {
        Binding(get: { draft.ingestOptions.metadataLayout }, set: { layout in
            guard layout != draft.ingestOptions.metadataLayout else { return }
            var options = draft.ingestOptions
            options.metadataLayout = layout
            workspace.setIngestOptions(options, in: draft)
        })
    }

    /// What applies while a Creator Defaults field stays empty: the template's value, then Settings.
    private func creatorPlaceholder(_ field: MetadataTemplateField) -> String? {
        Self.text(of: field, in: draft.ingestOptions.metadata)
            ?? workspace.saved.creatorDefaults.flatMap { Self.text(of: field, in: $0) }
    }

    private func creatorSummary(_ fields: [MetadataTemplateField]) -> String? {
        let values = fields.prefix(3).compactMap { field in
            Self.text(of: field, in: draft.ingestCreatorOverrides) ?? creatorPlaceholder(field)
        }
        return values.isEmpty ? nil : values.joined(separator: " · ")
    }

    private static func text(of field: MetadataTemplateField, in template: CaptionTemplate) -> String? {
        guard template.isApplied(field) else { return nil }
        let text: String? = switch field {
        case .common(.keywords): template.keywords.joined(separator: ", ")
        case .common(let common): template[keyPath: common.text]
        case .iptc(let iptc):
            switch template.iptcValue(for: iptc) {
            case .text(let text): text
            case .list(let entries): entries.joined(separator: ", ")
            default: nil
            }
        default: nil
        }
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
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
        let prompt = clears ? "Clear field" :
            suggestions.prefix(3).joined(separator: ", ") + (suggestions.count > 3 ? ", …" : "")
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
                if field == .city { geocodingButton }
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
