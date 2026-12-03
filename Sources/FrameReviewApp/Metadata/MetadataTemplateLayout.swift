import AppKit
import Darwin
import Foundation
import FrameReviewCore
import Observation
import OSLog

enum MetadataTemplateSection: String, CaseIterable, Codable, Identifiable {
    case assignment, savedDefaults

    var id: Self { self }
    var title: String { self == .assignment ? "Assignment" : "Saved Defaults" }
}

enum MetadataTemplateField: Hashable, Codable, Identifiable, CaseIterable {
    case common(CaptionTemplateField)
    case iptc(IPTCField)
    case rating, xmpLabel

    static let allCases = CaptionTemplateField.allCases.map(Self.common)
        + IPTCField.allCases.map(Self.iptc) + [.rating, .xmpLabel]

    var id: Self { self }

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

    mutating func setSection(_ section: MetadataTemplateSection?, for field: MetadataTemplateField) {
        guard self.section(for: field) != section else { return }
        assignment.removeAll { $0 == field }
        savedDefaults.removeAll { $0 == field }
        if let section { self[keyPath: Self.fieldsKeyPath(for: section)].append(field) }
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
