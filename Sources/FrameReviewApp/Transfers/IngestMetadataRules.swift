import FrameReviewCore
import Foundation

/// Selects the same winning rule for the form and the transfer.
struct IngestMetadataRules {
    let creatorFields: Set<MetadataTemplateField>
    let form: CaptionTemplate
    let patch: XMPPatch?
    var gpsFields: Set<IPTCField> { preparation.gpsFields }
    var preparation: MetadataTemplatePreparation

    init(assignment: CaptionTemplate, defaults: CaptionTemplate, locations: TemplateLocations,
         details: CaptionTemplate? = nil) {
        let reserved = Set(locations.explicitFields.map(MetadataTemplateField.iptc))
        var displayed = assignment.populated(with: defaults, excluding: reserved)
        // Visibility only changes presentation. A job override remains effective
        // when a field moves or is hidden in either Ingest or Creator Details.
        creatorFields = assignment.jobCreatorFields(from: defaults, excluding: reserved)
        if let details {
            for field in creatorFields where details.suppliesField(field) {
                displayed.keepIncomingInIngest(details.ingestPreservedFields?.contains(field) == true, for: field)
                displayed.copyIngestField(field, from: details)
            }
        }
        form = displayed
        let preserved = displayed.ingestPreservedFields ?? []
        let changes = displayed.excludingFields(preserved).xmpPatch
        patch = changes == XMPPatch() ? nil : changes

        // MetadataTemplatePreparation already removes preserved and authored fields from GPS.
        var effective = locations
        for field in LocationFieldState.fields where preserved.contains(.iptc(field)) {
            effective[field] = .unchanged()
        }
        preparation = MetadataTemplatePreparation(patch: patch, locationOverrides: effective, gpsFields: effective.gpsFields,
                                                  requestedGPSFields: effective.requestedGPS, preserved: preserved,
                                                  legacyGPSProjection: assignment.geocodesPhotoMechanicLocations == true,
                                                  locationStyle: displayed.templateVariableStyle)
    }

}

extension XMPPatch {
    /// The caller selects one source for each field before combining these changes.
    func fillingTemplateFields(from inherited: XMPPatch) -> Self {
        var patch = self
        var inherited = inherited
        if patch.templateVariableStyle == .frameReview || inherited.templateVariableStyle == .frameReview {
            patch = patch.convertingPhotoMechanicDateAlias()
            inherited = inherited.convertingPhotoMechanicDateAlias()
        }
        func take<Value>(_ key: WritableKeyPath<XMPPatch, XMPChange<Value>>) {
            if patch[keyPath: key] == .unchanged { patch[keyPath: key] = inherited[keyPath: key] }
        }
        if patch.caption == .unchanged { patch.captionPlacement = inherited.captionPlacement }
        take(\.caption)
        take(\.headline)
        take(\.creator)
        take(\.credit)
        take(\.copyright)
        take(\.rating)
        take(\.label)
        if patch.keywords == .unchanged { patch.keywords = inherited.keywords }
        patch.iptc.merge(inherited.iptc) { assignment, _ in assignment }
        patch.iptcAppends.merge(inherited.iptcAppends) { assignment, _ in assignment }
        patch.dateCreatedSource = patch.dateCreatedSource ?? inherited.dateCreatedSource
        patch.templateVariableValues = patch.templateVariableValues ?? inherited.templateVariableValues
        patch.supplementalCategoryEdits.merge(inherited.supplementalCategoryEdits) { assignment, _ in assignment }
        if patch.templateVariableStyle == nil { patch.templateVariableStyle = inherited.templateVariableStyle }
        else if patch.templateVariableStyle == .photoMechanic, inherited.templateVariableStyle == .photoMechanicExtended {
            patch.templateVariableStyle = .photoMechanicExtended
        }
        return patch
    }
}

struct IngestSample: Sendable {
    let sourceName: String
    let relativeName: String
    let patch: XMPPatch?

    func value(for field: MetadataTemplateField) -> String? { patch?.ingestDisplayValue(for: field) }
}

extension XMPPatch {
    func ingestDisplayValue(for field: MetadataTemplateField) -> String? {
        func text<Value>(_ change: XMPChange<Value>, format: (Value) -> String) -> String? {
            switch change {
            case .set(let value): format(value)
            case .clear: "Clear"
            case .unchanged: nil
            }
        }
        switch field {
        case .common(.caption): return text(caption) { $0 }
        case .common(.headline): return text(headline) { $0 }
        case .common(.creator): return text(creator) { $0 }
        case .common(.credit): return text(credit) { $0 }
        case .common(.copyright): return text(copyright) { $0 }
        case .common(.keywords):
            switch keywords {
            case .clear: return "Clear"
            case .replace(let values), .append(let values): return values.joined(separator: ", ")
            case .unchanged: return nil
            }
        case .rating: return text(rating) { String($0) }
        case .xmpLabel: return text(label) { $0 }
        case .iptc(let field):
            if let change = iptc[field] { return text(change, format: Self.describeIngestValue) }
            if let value = iptcAppends[field] { return Self.describeIngestValue(value) }
            if let member = field.capturePlaceMember, case .set(let location) = iptc[.locationCreated] {
                return location.capturePlaceText(member)
            }
            return nil
        }
    }

    private static func describeIngestValue(_ value: IPTCValue) -> String {
        switch value {
        case .text(let text): text
        case .list(let list): list.joined(separator: ", ")
        case .records(let records): records.map { record in
            record.fields.keys.sorted { $0.rawValue < $1.rawValue }.compactMap { record.fields[$0] }
                .map(describeIngestValue).joined(separator: ", ")
        }.joined(separator: " · ")
        }
    }
}
