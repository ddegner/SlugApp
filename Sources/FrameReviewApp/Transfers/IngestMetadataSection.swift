import FrameReviewCore
import SwiftUI

struct IngestMetadataSection: View {
    private enum TemplateMenuChoice: Hashable {
        case template(IngestTemplateChoice)
        case save, delete
    }

    let workspace: Workspace
    let draft: IngestDraft
    let highlightedField: IngestStartField?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.undoManager) private var undoManager
    @MetadataTemplateLayoutPreference private var defaultLayout
    @State private var editingFields = false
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
        let availability = draft.ingestGPSAvailability
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                IngestHeading("Metadata")
                templateMenu
                Spacer(minLength: 4)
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
            MetadataEditableFieldsGrid(
                fields: assignment,
                isEditing: editingFields,
                setsTabIndex: true,
                gridID: draft.ingestTemplateRevision,
                remove: { workspace.removeIngestAssignmentField($0, in: draft) },
                reorder: reorderFields,
                add: { workspace.addIngestAssignmentField($0, in: draft) }
            ) { field in
                assignmentField(field, rules: rules, availability: availability)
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
        MetadataFieldEditButton(
            isEditing: $editingFields,
            title: "Edit Metadata Fields",
            showsEditingTint: true,
            reportsEditingStatus: true
        )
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
        restoring state: IngestTemplateState, workspace: Workspace, draft: IngestDraft, undoManager: UndoManager?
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
        workspace.templateLibrary.containsNamedPreset(named: trimmedTemplateName)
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
            DisclosureGroup {
                MetadataFieldsGrid(fields) { field in
                    MetadataAssignmentField(field: field, template: workspace.ingestCreatorDefaults,
                                            sample: draft.ingestSample?.value(for: field)) {
                        MetadataTemplateFieldRow(template: .constant(workspace.ingestCreatorDefaults), field: field,
                                                 checkboxTint: checkboxTint, showsKeywordAppend: false, showsCaptureTimeHelp: false)
                            .disabled(true)
                    }
                    .contextMenu {
                        Button("Set for Assignment") { workspace.addIngestAssignmentField(field, in: draft) }
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    ReviewSubsectionHeading("Creator Defaults")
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

    @ViewBuilder
    private func assignmentField(_ field: MetadataTemplateField, rules: IngestMetadataRules,
                                 availability: IngestGPSAvailability) -> some View {
        if let place = field.gpsField {
            let result = draft.ingestGPSResult
            let row = MetadataLocationField(
                field: place, state: draft.ingestLocationOverrides[place],
                lookupEnabled: workspace.preferences.automaticLocationLookupEnabled, allowsGPS: rules.preparation.allowsGPS,
                keepsIncoming: rules.preparation.preservedFields.contains(place),
                availability: availability, examples: draft.ingestLocationExamples,
                lookingUp: result == nil && draft.ingestGPSLookup != nil,
                lookupError: result?.error ?? (place == .city ? result?.onlineLookupError : nil),
                sample: draft.ingestSample?.value(for: field)
            ) { workspace.editIngestLocation(place, $0, in: draft) }
            row.contextMenu { row.actions }
        } else {
            let keepsIncoming = draft.ingestOptions.metadata.ingestPreservedFields?.contains(field) == true
            MetadataAssignmentField(field: field, template: draft.ingestOptions.metadata,
                                    sample: draft.ingestSample?.value(for: field)) {
                MetadataTemplateFieldRow(template: metadata, field: field, checkboxTint: checkboxTint,
                                         showsKeywordAppend: false, showsCaptureTimeHelp: false)
            }
            .contextMenu {
                if keepsIncoming {
                    Button("Use Assignment Value") { changeRule(for: field, keepingIncoming: false) }
                } else {
                    Button("Keep Incoming") { changeRule(for: field, keepingIncoming: true) }
                }
                Button("Clear") { changeRule(for: field, keepingIncoming: false, clear: true) }
            }
        }
    }

    private func changeRule(for field: MetadataTemplateField, keepingIncoming: Bool, clear: Bool = false) {
        var state = draft.ingestTemplateState
        state.metadata.keepIncomingInIngest(keepingIncoming, for: field)
        state.layout.setSection(.assignment, for: field)
        if clear {
            state.metadata.clearIngestField(field)
        } else if !keepingIncoming {
            state.metadata.setApplied(true, for: field)
        }
        _ = workspace.setIngestTemplateState(state, in: draft)
    }
}
