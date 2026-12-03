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
    @Environment(\.colorScheme) private var colorScheme
    @State private var template = CaptionTemplate()

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Text("These values apply to every ingest. Values you type under Creator Defaults in Ingest apply to that ingest only.")
                        .foregroundStyle(.secondary)
                    MetadataTemplateRows(template: $template, fields: IngestMetadataPresets.defaultsFields, twoColumns: true)
                        .padding(.horizontal, 4)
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
                Button("Save Defaults", action: save)
                    .buttonStyle(.borderedProminent)
                    .disabled(template.validationError != nil || template == savedTemplate)
            }
            .padding(12)
        }
        .onAppear { template = savedTemplate }
    }

    private var savedTemplate: CaptionTemplate { workspace.saved.creatorDefaults ?? CaptionTemplate() }

    private func save() {
        workspace.saved.creatorDefaults = template
        workspace.saveWorkspace()
    }
}

extension XMPPatch {
    /// Replace creator, credit, copyright and IPTC values with the ones the overrides set.
    func overriding(with overrides: XMPPatch) -> XMPPatch {
        var patch = self
        if overrides.creator != .unchanged { patch.creator = overrides.creator }
        if overrides.credit != .unchanged { patch.credit = overrides.credit }
        if overrides.copyright != .unchanged { patch.copyright = overrides.copyright }
        for (field, value) in overrides.iptc {
            patch.iptc[field] = value
            patch.iptcAppends[field] = nil
        }
        for (field, value) in overrides.iptcAppends {
            patch.iptcAppends[field] = value
            patch.iptc[field] = nil
        }
        return patch
    }

    func addingIngestDefaults(_ defaults: XMPPatch) -> XMPPatch {
        var patch = self
        if patch.creator == .unchanged { patch.creator = defaults.creator }
        if patch.credit == .unchanged { patch.credit = defaults.credit }
        if patch.copyright == .unchanged { patch.copyright = defaults.copyright }
        for (field, value) in defaults.iptc where patch.iptc[field] == nil && patch.iptcAppends[field] == nil {
            patch.iptc[field] = value
        }
        return patch
    }
}
