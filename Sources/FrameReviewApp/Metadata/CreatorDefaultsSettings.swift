import FrameReviewCore
import SwiftUI

enum IngestMetadataPresets {
    private static let freelanceID = UUID(uuidString: "B203C757-8CC9-4866-BFCC-4B4C42486A01")!
    private static let commercialID = UUID(uuidString: "B203C757-8CC9-4866-BFCC-4B4C42486A02")!
    private static let publicationID = UUID(uuidString: "B203C757-8CC9-4866-BFCC-4B4C42486A03")!
    private static let agencyID = UUID(uuidString: "B203C757-8CC9-4866-BFCC-4B4C42486A04")!

    static let defaultsFields: [MetadataTemplateField] = [
        .common(.creator), .common(.credit), .common(.copyright),
        .iptc(.creatorJobTitle), .iptc(.source), .iptc(.captionWriter), .iptc(.copyrightURL),
        .iptc(.contactEmail), .iptc(.contactPhone), .iptc(.contactWebsite),
        .iptc(.contactAddress), .iptc(.contactCity), .iptc(.contactStateOrProvince),
        .iptc(.contactPostalCode), .iptc(.contactCountry)
    ]

    static let templates: [CaptionTemplatePreset] = [
        preset(freelanceID, "Freelance",
               [.common(.caption), .common(.headline), .common(.keywords), .iptc(.dateCreated)]),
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

    static var freelance: CaptionTemplatePreset { templates[0] }

    private static func preset(
        _ id: UUID, _ name: String, _ assignment: [MetadataTemplateField]
    ) -> CaptionTemplatePreset {
        var template = CaptionTemplate()
        if assignment.contains(.iptc(.dateCreated)) {
            template.setIPTCAction(.captureTime, for: .dateCreated)
        }
        return CaptionTemplatePreset(
            id: id, name: name, template: template,
            ingestLayout: .init(assignment: assignment,
                                savedDefaults: Array(defaultsFields.prefix(7)))
        )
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
    @State private var arrangementID = UUID()

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Creator Defaults").font(.headline)
                Spacer()
                Button(editingFields ? "Finish Editing Fields" : "Edit Fields", systemImage: "pencil") {
                    editingFields.toggle()
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help(editingFields ? "Finish Editing Fields" : "Edit Fields")
            }
            .padding([.horizontal, .top], 16)
            Form {
                Section {
                    Text("These values apply when the assignment leaves the field to Creator Defaults.")
                        .foregroundStyle(.secondary)
                    MetadataFieldsGrid(fields) { field in
                        if editingFields {
                            MetadataFieldArrangementRow(field: field, fields: fields, scope: arrangementID, remove: {
                                template.removeIngestField(field)
                                fields.removeAll { $0 == field }
                            }, reorder: { fields = $0 }) {
                                MetadataTemplateFieldRow(template: $template, field: field)
                            }
                        } else {
                            MetadataTemplateFieldRow(template: $template, field: field)
                        }
                    }
                    if editingFields {
                        MetadataAddFieldButton(available: MetadataTemplateField.allCases.filter {
                            $0 != .iptc(.locationAttribution) && !fields.contains($0)
                        }) { fields.append($0) }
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
        saved.creatorDefaults = template
        saved.creatorDefaultsOrder = fields
        saveWorkspace()
        if let draft = dialog, draft.purpose == .ingest, canEditTransferDraft(draft) {
            draft.invalidatePlan()
            prepareIngestSources(draft)
            refreshIngestGPSLocations(draft)
        }
    }
}
