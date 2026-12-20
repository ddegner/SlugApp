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
    @State private var editingFields = false
    @State private var deletingTemplate = false
    @State private var deletionID: UUID?
    @State private var namingTemplate = false
    @State private var templateName = ""
    @State private var templateError: String?

    var body: some View {
        let layout = workspace.metadataLayout(for: .ingest)
        let rules = workspace.ingestMetadataRules(for: draft)
        let creator = rules.creatorFields
        let changes = workspace.hiddenIngestChanges(draft)
        let checked = rules.preparation.patch.writtenTemplateFields.union(rules.gpsFields.map(MetadataTemplateField.iptc))
        let availability = draft.ingestGPSAvailability
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                IngestHeading("Metadata")
                templateMenu
                    .commandOption(.ingestTemplate)
                Spacer(minLength: 4)
                InspectorEditButton(title: "Edit Metadata Fields") { editingFields = true }
            }
            .ingestStartTarget(.metadata, highlighted: highlightedField)
            if let invalid = rules.form.validationError {
                Text(invalid.localizedDescription).font(.caption).foregroundStyle(.red)
            }
            if let templateError {
                Text(templateError).font(.caption).foregroundStyle(.red)
            }
            if let sample = draft.ingestSample, sample.patch != nil, !layout.shown.isEmpty {
                Text("Sample from \(sample.sourceName)")
                    .font(.caption)
                    .foregroundStyle(ReviewTheme.secondaryText(in: colorScheme))
            }
            HiddenMetadataReview(changes: changes, accepted: draft.acceptedHiddenChanges) {
                draft.acceptedHiddenChanges = changes
            } omit: { field in
                if let place = field.gpsField {
                    workspace.editIngestLocation(place, .keepIncoming, in: draft)
                } else {
                    var value = binding(forCreator: creator.contains(field)).wrappedValue
                    value.setTemplateFieldChecked(false, for: field)
                    binding(forCreator: creator.contains(field)).wrappedValue = value
                }
            }
            TemplateFieldSections(workspace: workspace, location: .ingest, layout: layout, checked: checked) { field in
                assignmentField(field, rules: rules, availability: availability, creator: creator.contains(field))
            }
            .id(draft.ingestTemplateRevision)
        }
        .sheet(isPresented: $editingFields) {
            MetadataFieldsLayoutSheet(workspace: workspace, location: .ingest)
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
                Text("Save the assignment’s values and automatic rules.")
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
        .help("Load a template’s values and rules")
    }

    private var selectedNamedTemplate: CaptionTemplatePreset? {
        guard case .named(let id) = draft.ingestOptions.template else { return nil }
        return workspace.templateLibrary.namedPresets.first { $0.id == id }
    }

    private func beginSaveTemplate() {
        if let invalid = workspace.ingestMetadataRules(for: draft).form.validationError {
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
        guard workspace.loadIngestTemplate(choice, in: draft) else { return }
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

    private func binding(forCreator creator: Bool) -> Binding<CaptionTemplate> {
        if creator {
            return Binding(get: { workspace.ingestMetadataRules(for: draft).form },
                           set: { workspace.setCreatorDetails($0, for: draft) })
        }
        return Binding(get: { draft.ingestOptions.metadata }, set: { template in
            guard template != draft.ingestOptions.metadata else { return }
            var options = draft.ingestOptions
            options.metadata = template
            workspace.setIngestOptions(options, in: draft)
        })
    }

    @ViewBuilder
    private func assignmentField(_ field: MetadataTemplateField, rules: IngestMetadataRules,
                                 availability: IngestGPSAvailability, creator: Bool) -> some View {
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
            MetadataRuleRow(template: binding(forCreator: creator), field: field,
                            inherited: creator && workspace.ingestCreatorDefaults.isApplied(field)
                                && draft.creatorDetails?.suppliesField(field) != true
                                && !draft.ingestOptions.metadata.suppliesField(field),
                            sample: draft.ingestSample?.value(for: field))
        }
    }
}
