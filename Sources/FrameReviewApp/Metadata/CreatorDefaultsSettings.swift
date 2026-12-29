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
        var preset = Self.preset(freelanceID, "Freelance Client", fields)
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
        _ id: UUID, _ name: String, _ assignment: [MetadataTemplateField]
    ) -> CaptionTemplatePreset {
        var template = CaptionTemplate()
        if assignment.contains(.iptc(.dateCreated)) {
            template.setIPTCAction(.captureTime, for: .dateCreated)
        }
        return CaptionTemplatePreset(
            id: id, name: name, template: template,
            ingestLayout: .init(assignment: assignment, savedDefaults: [])
        )
    }
}

/// A suggestion is never part of the draft until the photographer accepts it.
struct CreatorSuggestion: Equatable {
    let field: InspectorField
    let value: IPTCValue
    let title: String

    init?(_ field: InspectorField, state: SelectionMetadataFieldState, defaults: CaptionTemplate) {
        guard state == .empty else { return nil }
        let candidate: IPTCValue
        switch field {
        case .metadata(.credit) where defaults.isApplied(.common(.credit)): candidate = .text(defaults.credit)
        case .metadata(.creator) where defaults.isApplied(.common(.creator)): candidate = .text(defaults.creator)
        case .metadata(.copyright) where defaults.isApplied(.common(.copyright)): candidate = .text(defaults.copyright)
        case .iptc(let key) where defaults.isApplied(.iptc(key)):
            guard case .set(let entry) = defaults.iptc[key] else { return nil }
            candidate = entry
        default: return nil
        }
        guard !XMPPatch.containsTemplateVariable(candidate), field.acceptsSelectionValue(candidate) else { return nil }
        switch candidate {
        case .text(let text): title = text
        case .list(let list): title = list.joined(separator: ", ")
        case .records: return nil
        }
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        self.field = field
        value = candidate
    }

    func apply(to metadata: inout XMPMetadata) {
        guard field.selectionValue(in: metadata) == nil else { return }
        switch (field, value) {
        case (.metadata(let key), .text(let text)):
            if let path = key.textPath { metadata[keyPath: path] = text }
        case (.iptc(let key), _): metadata.iptc[key] = value
        default: break
        }
    }

    @MainActor func button(accept: @escaping () -> Void) -> some View {
        Button("Use \(title)", action: accept)
            .font(.caption).buttonStyle(.link).lineLimit(1)
            .help("Use \(title) from Creator Details")
    }
}

struct CreatorDefaultsSettings: View {
    @Bindable var workspace: Workspace
    @State private var template = CaptionTemplate()
    @State private var editingFields = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                Text("Default Fields")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                InspectorEditButton(title: CommandOption.creatorFields.title) { editingFields = true }
                    .focusable(false)
                    .commandOption(.creatorFields)
            }
            .padding(.leading, 30)
            .padding(.trailing, 20)
            .padding(.top, 12)
            .padding(.bottom, 4)
            // A grouped Form adds a second accessibility label to each editor in the grid.
            ScrollView {
                MetadataFieldsGrid(workspace.metadataLayout(for: .creator).assignment) { field in
                    MetadataTemplateFieldRow(template: $template, field: field)
                        .commandOption(.creator(field.title))
                }
                .environment(\.isSidebarTemplate, true)
                .font(SidebarTypography.item)
                .padding(10)
                .background(.quaternary.opacity(0.35), in: .rect(cornerRadius: 12))
                .padding([.horizontal, .bottom], 20)
            }
            SettingsFooter {
                Spacer()
                if let error = template.validationError {
                    Text(error.localizedDescription).font(.callout).foregroundStyle(.red)
                }
                Button("Save Details", action: save)
                    .buttonStyle(.borderedProminent)
                    .disabled(template.validationError != nil || template == workspace.ingestCreatorDefaults)
            }
        }
        .sheet(isPresented: $editingFields) {
            MetadataFieldsLayoutSheet(workspace: workspace, location: .creator)
        }
        .onAppear { template = workspace.ingestCreatorDefaults }
    }

    private func save() {
        workspace.saveIngestCreatorDefaults(template, fields: workspace.metadataLayout(for: .creator).assignment)
    }
}

extension Workspace {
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
