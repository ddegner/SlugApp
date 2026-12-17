import FrameReviewCore
import SwiftUI

enum IngestMetadataPresets {
    private static let freelanceID = UUID(uuidString: "B203C757-8CC9-4866-BFCC-4B4C42486A01")!
    private static let commercialID = UUID(uuidString: "B203C757-8CC9-4866-BFCC-4B4C42486A02")!
    private static let publicationID = UUID(uuidString: "B203C757-8CC9-4866-BFCC-4B4C42486A03")!
    private static let agencyID = UUID(uuidString: "B203C757-8CC9-4866-BFCC-4B4C42486A04")!

    static let attributionFields: [MetadataTemplateField] = [.common(.credit), .iptc(.captionWriter)]

    static let defaultsFields: [MetadataTemplateField] = attributionFields + [
        .common(.creator), .common(.copyright), .iptc(.creatorJobTitle), .iptc(.source), .iptc(.copyrightURL),
        .iptc(.contactEmail), .iptc(.contactPhone), .iptc(.contactWebsite),
        .iptc(.contactAddress), .iptc(.contactCity), .iptc(.contactStateOrProvince),
        .iptc(.contactPostalCode), .iptc(.contactCountry)
    ]

    static let templates: [CaptionTemplatePreset] = [
        freelance,
        preset(commercialID, "Commercial",
               [.common(.caption), .iptc(.objectTitle), .common(.keywords), .iptc(.jobIdentifier),
                .iptc(.rightsUsageTerms), .iptc(.instructions)]),
        preset(publicationID, "Publication",
               [.common(.caption), .common(.headline), .iptc(.objectTitle), .iptc(.dateCreated),
                .iptc(.sublocation), .iptc(.personsShown), .iptc(.jobIdentifier), .common(.keywords)]),
        preset(agencyID, "Agency",
               [.common(.caption), .common(.headline), .iptc(.event), .iptc(.dateCreated),
                .iptc(.sublocation), .iptc(.jobIdentifier), .common(.keywords), .iptc(.category),
                .iptc(.supplementalCategories), .iptc(.personality), .iptc(.instructions), .iptc(.rightsUsageTerms)])
    ]

    static let freelance: CaptionTemplatePreset = {
        let fields: [MetadataTemplateField] = [
            .common(.headline), .common(.caption), .common(.keywords), .iptc(.city),
            .iptc(.stateOrProvince), .iptc(.country), .iptc(.source), .iptc(.dateCreated)
        ]
        var preset = Self.preset(freelanceID, "Freelance Client", fields, inheritsCreatorAttribution: true)
        preset.template.editTemplateText(
            "{city:UC}, {state:UC} - {iptcmonthname:UC} {day0}: ShortDescription on {iptcmonthname} {day0}, {iptcyear4} in {city}, {state}. LongDescriptionForAllPhotos. ( {credit} )",
            for: .caption
        )
        preset.template.editTemplateIPTC(.text("{credit}"), for: .source)
        preset.template.appendKeywords = false
        for field in fields where !preset.template.isApplied(field) {
            if let location = field.gpsField {
                preset.template.editLocation(location, .automatic(true))
            } else {
                preset.template.includeWhenFilled(field)
            }
        }
        return preset
    }()

    private static func preset(
        _ id: UUID, _ name: String, _ assignment: [MetadataTemplateField], inheritsCreatorAttribution: Bool = false
    ) -> CaptionTemplatePreset {
        var template = CaptionTemplate()
        var additional = Array(defaultsFields.prefix(7))
        if inheritsCreatorAttribution {
            template.inheritsCreatorAttribution = true
            additional.removeAll(where: attributionFields.contains)
        }
        if assignment.contains(.iptc(.dateCreated)) {
            template.setIPTCAction(.captureTime, for: .dateCreated)
        }
        return CaptionTemplatePreset(
            id: id, name: name, template: template,
            ingestLayout: .init(assignment: assignment, savedDefaults: additional)
        )
    }
}

struct CreatorDefaultsSection: View {
    let workspace: Workspace
    let fields: [MetadataTemplateField]
    var sample: IngestSample?
    var setForAssignment: ((MetadataTemplateField) -> Void)?
    @State private var editingDefaults = false

    var body: some View {
        Group {
            if fields.isEmpty {
                Button("Edit Creator Defaults…") { editingDefaults = true }
                    .buttonStyle(.borderless)
            } else {
                DisclosureGroup {
                    MetadataFieldsGrid(fields) { field in
                        MetadataAssignmentField(field: field, template: workspace.ingestCreatorDefaults,
                                                sample: sample?.value(for: field)) {
                            MetadataTemplateFieldRow(template: .constant(workspace.ingestCreatorDefaults), field: field,
                                                     checkboxTint: .init(nsColor: .systemGray), showsKeywordAppend: false,
                                                     showsCaptureTimeHelp: false)
                                .disabled(true)
                        }
                        .contextMenu {
                            if let setForAssignment {
                                Button("Set for Assignment") { setForAssignment(field) }
                            }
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
        .sheet(isPresented: $editingDefaults) {
            CreatorDefaultsSettings(workspace: workspace, presentedAsSheet: true)
                .frame(width: 660, height: 515)
                .modifier(ReviewWindowSurface())
        }
    }
}

struct CreatorDefaultsSettings: View {
    @Bindable var workspace: Workspace
    var presentedAsSheet = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @State private var template = CaptionTemplate()
    @State private var fields: [MetadataTemplateField] = []
    @State private var editingFields = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Creator Defaults").font(.headline)
                Spacer()
                MetadataFieldEditButton(isEditing: $editingFields, title: "Edit Fields")
            }
            .padding([.horizontal, .top], 16)
            Form {
                Section {
                    MetadataEditableFieldsGrid(
                        fields: fields,
                        isEditing: editingFields,
                        remove: { field in
                            template.removeIngestField(field)
                            fields.removeAll { $0 == field }
                        },
                        reorder: { fields = $0 },
                        add: { fields.append($0) }
                    ) { field in
                        MetadataTemplateFieldRow(template: $template, field: field)
                    }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(colorScheme == .dark ? .hidden : .automatic)
            Divider()
            HStack {
                if let error = template.validationError {
                    Text(error.localizedDescription).foregroundStyle(.red)
                }
                Spacer()
                if presentedAsSheet { Button("Cancel", role: .cancel) { dismiss() } }
                Button("Save Defaults", action: save)
                    .buttonStyle(.borderedProminent)
                    .disabled(template.validationError != nil || (template == workspace.ingestCreatorDefaults
                        && fields == workspace.ingestCreatorDefaultsOrder))
            }
            .padding(12)
        }
        .onAppear {
            template = workspace.ingestCreatorDefaults
            fields = workspace.ingestCreatorDefaultsOrder
        }
    }

    private func save() {
        workspace.saveIngestCreatorDefaults(template, fields: fields)
        if presentedAsSheet { dismiss() }
    }
}

extension Workspace {
    var ingestCreatorDefaultsOrder: [MetadataTemplateField] {
        var seen = Set<MetadataTemplateField>()
        return ((saved.creatorDefaultsOrder ?? IngestMetadataPresets.defaultsFields) + ingestCreatorDefaults.appliedFields)
            .filter { seen.insert($0).inserted }
    }

    func saveIngestCreatorDefaults(_ template: CaptionTemplate, fields: [MetadataTemplateField]) {
        if let draft = ingestDraft, canEditTransferDraft(draft) {
            editIngestDraft(draft) { saved.creatorDefaults = template }
        } else {
            saved.creatorDefaults = template
        }
        saved.creatorDefaultsOrder = fields
        saveWorkspace()
    }
}
