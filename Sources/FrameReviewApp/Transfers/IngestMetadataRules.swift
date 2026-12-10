import FrameReviewCore
import Foundation

/// Selects the same winning rule for the form and the transfer.
struct IngestMetadataRules {
    private let assignmentFields: Set<MetadataTemplateField>
    private let inheritedFields: [MetadataTemplateField]
    let patch: XMPPatch?
    let locations: IngestLocationOverrides
    let gpsFields: Set<IPTCField>
    let preparation: MetadataTemplatePreparation

    init(assignment: CaptionTemplate, defaults: CaptionTemplate, locations: IngestLocationOverrides) {
        let preserved = assignment.ingestPreservedFields ?? []
        let owned = Set(assignment.appliedFields).union(preserved).union(locations.authoredFields.map(MetadataTemplateField.iptc))
        assignmentFields = owned
        inheritedFields = defaults.appliedFields.filter { !owned.contains($0) }

        let changes = assignment.excludingFields(preserved).xmpPatch
            .fillingTemplateFields(from: defaults.excludingFields(owned).xmpPatch)
        patch = changes == XMPPatch() ? nil : changes

        var effectiveLocations = locations
        var gpsFields = locations.gpsFields
        for (field, _) in IngestLocationOverrides.fields {
            if preserved.contains(.iptc(field)) {
                effectiveLocations.remove(field)
                gpsFields.remove(field)
                continue
            }
            switch changes.iptc[field] {
            case .set(.text(let text)):
                effectiveLocations.edit(text, for: field)
                effectiveLocations.setApplied(true, for: field)
            case .clear:
                effectiveLocations.edit("", for: field)
                effectiveLocations.setApplied(true, for: field)
            default: break
            }
            if effectiveLocations.isApplied(field) { gpsFields.remove(field) }
        }
        self.locations = effectiveLocations
        preparation = MetadataTemplatePreparation(patch: patch, locationOverrides: effectiveLocations, gpsFields: gpsFields,
                                                  requestedGPSFields: effectiveLocations.requestedGPS, preserved: preserved,
                                                  legacyGPSProjection: assignment.geocodesPhotoMechanicLocations == true,
                                                  locationStyle: assignment.templateVariableStyle)
        self.gpsFields = preparation.gpsFields
    }

    func assignmentRows(in layout: MetadataTemplateLayout) -> [MetadataTemplateField] {
        let required = assignmentFields.union(gpsFields.map(MetadataTemplateField.iptc))
        var seen = Set(inheritedFields)
        let preferred = layout.fields(in: .assignment) + layout.fields(in: .savedDefaults).filter(required.contains)
        return (preferred + MetadataTemplateField.allCases.filter(required.contains)).filter { seen.insert($0).inserted }
    }

    func creatorRows(in order: [MetadataTemplateField]) -> [MetadataTemplateField] {
        let inherited = Set(inheritedFields)
        var seen = Set<MetadataTemplateField>()
        return (order + inheritedFields).filter { inherited.contains($0) && seen.insert($0).inserted }
    }
}

extension Workspace {
    func addIngestAssignmentField(_ field: MetadataTemplateField, in draft: TransferDraft) {
        var state = draft.ingestTemplateState
        state.layout.setSection(.assignment, for: field)
        state.metadata.keepIncomingInIngest(false, for: field)
        if case .iptc(let iptc) = field, iptc.capturePlaceMember != nil, iptc != .countryCode {
            state.locations.enableAutomatic(for: iptc)
            if ingestCreatorDefaults.isApplied(field) {
                let value: String = if case .text(let text) = ingestCreatorDefaults.iptcValue(for: iptc) { text } else { "" }
                state.locations.edit(value, for: iptc)
                state.locations.setApplied(true, for: iptc)
            }
        } else if ingestCreatorDefaults.isApplied(field) {
            state.metadata.copyIngestField(field, from: ingestCreatorDefaults)
        }
        _ = setIngestTemplateState(state, in: draft)
    }

    func removeIngestAssignmentField(_ field: MetadataTemplateField, in draft: TransferDraft) {
        var state = draft.ingestTemplateState
        state.layout.setSection(nil, for: field)
        state.metadata.removeIngestField(field)
        if case .iptc(let iptc) = field { state.locations.remove(iptc) }
        _ = setIngestTemplateState(state, in: draft)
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
