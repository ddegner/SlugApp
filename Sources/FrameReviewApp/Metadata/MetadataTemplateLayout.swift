import AppKit
import Darwin
import Foundation
import FrameReviewCore
import Observation
import OSLog

enum MetadataTemplateSection: String, CaseIterable, Codable, Identifiable {
    case assignment, savedDefaults

    var id: Self { self }
    var title: String { self == .assignment ? "Assignment" : "Additional Fields" }
}

enum MetadataTemplateField: Hashable, Codable, Identifiable, CaseIterable {
    case common(CaptionTemplateField)
    case iptc(IPTCField)
    case rating, xmpLabel

    static let allCases = CaptionTemplateField.allCases.map(Self.common)
        + IPTCField.allCases.map(Self.iptc) + [.rating, .xmpLabel]

    var id: Self { self }

    var gpsField: IPTCField? {
        guard case .iptc(let field) = self, LocationFieldState.fields.contains(field) else { return nil }
        return field
    }

    var title: String {
        switch self {
        case .common(let field): field.title
        case .iptc(let field) where field.group == .creatorContact: "Creator \(field.title)"
        case .iptc(let field): field.title
        case .rating: "Rating"
        case .xmpLabel: "XMP Label"
        }
    }
}

struct MetadataTemplateLayout: Codable, Equatable {
    static let standard = Self(
        assignment: [.common(.caption), .common(.headline), .iptc(.objectTitle), .common(.keywords), .iptc(.event)],
        savedDefaults: [.common(.creator), .common(.credit), .common(.copyright), .iptc(.contactAddress),
                        .iptc(.contactCity), .iptc(.contactStateOrProvince), .iptc(.contactPostalCode), .iptc(.contactEmail)]
    )

    private(set) var assignment: [MetadataTemplateField]
    private(set) var savedDefaults: [MetadataTemplateField]

    init(assignment: [MetadataTemplateField], savedDefaults: [MetadataTemplateField]) {
        var seen = Set<MetadataTemplateField>()
        self.assignment = assignment.filter { seen.insert($0).inserted }
        self.savedDefaults = savedDefaults.filter { seen.insert($0).inserted }
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        // Preserve known rows when a newer version adds a field this version cannot decode.
        func decodeFields(_ key: CodingKeys) throws -> [MetadataTemplateField] {
            var entries = try values.nestedUnkeyedContainer(forKey: key)
            var fields: [MetadataTemplateField] = []
            while !entries.isAtEnd {
                if let field = try? MetadataTemplateField(from: entries.superDecoder()) { fields.append(field) }
            }
            return fields
        }
        self.init(
            assignment: try values.contains(.assignment) ? decodeFields(.assignment) : Self.standard.assignment,
            savedDefaults: try values.contains(.savedDefaults) ? decodeFields(.savedDefaults) : Self.standard.savedDefaults
        )
    }

    func fields(in section: MetadataTemplateSection) -> [MetadataTemplateField] {
        self[keyPath: Self.fieldsKeyPath(for: section)]
    }

    func section(for field: MetadataTemplateField) -> MetadataTemplateSection? {
        MetadataTemplateSection.allCases.first { fields(in: $0).contains(field) }
    }

    func including(_ required: Set<MetadataTemplateField>) -> Self {
        let additional = MetadataTemplateField.allCases.filter { required.contains($0) && section(for: $0) == nil }
        return Self(assignment: assignment, savedDefaults: savedDefaults + additional)
    }

    mutating func setSection(_ section: MetadataTemplateSection?, for field: MetadataTemplateField) {
        guard self.section(for: field) != section else { return }
        assignment.removeAll { $0 == field }
        savedDefaults.removeAll { $0 == field }
        if let section { self[keyPath: Self.fieldsKeyPath(for: section)].append(field) }
    }

    mutating func reorder(_ fields: [MetadataTemplateField], in section: MetadataTemplateSection,
                          derived: Set<MetadataTemplateField> = []) {
        // Derived fields can appear just for this draft. Don't turn those into permanent rows.
        let key = Self.fieldsKeyPath(for: section)
        let existing = Set(self[keyPath: key])
        let ordered = fields.filter { existing.contains($0) || !derived.contains($0) }
        guard Set(ordered).count == ordered.count, existing.isSubset(of: ordered),
              ordered.allSatisfy({ self.section(for: $0) == nil || existing.contains($0) }) else { return }
        self[keyPath: key] = ordered
    }

    mutating func move(_ field: MetadataTemplateField, by offset: Int) {
        guard offset == -1 || offset == 1, let section = section(for: field) else { return }
        let keyPath = Self.fieldsKeyPath(for: section)
        guard let index = self[keyPath: keyPath].firstIndex(of: field),
              self[keyPath: keyPath].indices.contains(index + offset) else { return }
        self[keyPath: keyPath].swapAt(index, index + offset)
    }

    private static func fieldsKeyPath(for section: MetadataTemplateSection) -> WritableKeyPath<Self, [MetadataTemplateField]> {
        section == .assignment ? \.assignment : \.savedDefaults
    }
}

struct BatchTemplateFields {
    let templateToApply: CaptionTemplate
    let preparation: MetadataTemplatePreparation
    let creatorFields: [MetadataTemplateField]
    let layout: MetadataTemplateLayout
    let required: Set<MetadataTemplateField>
    let checked: Set<MetadataTemplateField>
    let applied: Set<MetadataTemplateField>
    let gps: Set<MetadataTemplateField>
    let derived: Set<MetadataTemplateField>
    let lookupAllowed: Bool

    init(layout: MetadataTemplateLayout, template: CaptionTemplate, creatorDefaults: CaptionTemplate = CaptionTemplate(),
         lookupAllowed: Bool) {
        self.lookupAllowed = lookupAllowed
        // Resolve the current photographer's values at apply time. Explicit template fields take precedence.
        creatorFields = template.inheritsCreatorAttribution == true ? IngestMetadataPresets.attributionFields.filter {
            layout.section(for: $0) == nil && !template.isApplied($0) &&
                template.ingestPreservedFields?.contains($0) != true && creatorDefaults.isApplied($0)
        } : []
        var resolved = template
        for field in creatorFields { resolved.copyIngestField(field, from: creatorDefaults) }
        templateToApply = resolved
        preparation = MetadataTemplatePreparation(resolved)
        let authored = preparation.patch.writtenTemplateFields
        let requestedGPS = lookupAllowed ? preparation.requestedGPSFields : []
        gps = Set(requestedGPS.map(MetadataTemplateField.iptc))
        let location = preparation.patch.projectedCapturePlaceFields(preserving: preparation.preservedFields)
        let gpsOutput = lookupAllowed ? preparation.locationFill.projectedFields.subtracting(preparation.preservedFields) : []
        checked = authored.union(gps).union(template.checkedPlaceholders)
        derived = Set(location.union(gpsOutput).map(MetadataTemplateField.iptc)).subtracting(checked)
        applied = authored.union(gps).union(derived)
        required = applied.union(checked).union(template.requestedGPSFields.map(MetadataTemplateField.iptc))
        self.layout = layout.including(required.subtracting(creatorFields))
    }
}

extension XMPPatch {
    var writtenTemplateFields: Set<MetadataTemplateField> {
        let changes: [(CaptionTemplateField, XMPChange<String>)] = [
            (.caption, caption), (.headline, headline), (.creator, creator), (.credit, credit), (.copyright, copyright)
        ]
        var fields = Set(changes.compactMap { field, change in change == .unchanged ? nil : MetadataTemplateField.common(field) })
        if keywords != .unchanged { fields.insert(.common(.keywords)) }
        if rating != .unchanged { fields.insert(.rating) }
        if label != .unchanged { fields.insert(.xmpLabel) }
        if dateCreatedSource != nil { fields.insert(.iptc(.dateCreated)) }
        if !supplementalCategoryEdits.isEmpty { fields.insert(.iptc(.supplementalCategories)) }
        fields.formUnion(iptc.keys.map(MetadataTemplateField.iptc))
        fields.formUnion(iptcAppends.keys.map(MetadataTemplateField.iptc))
        return fields
    }
}
