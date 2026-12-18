import Foundation
import FrameReviewCore

enum InspectorSection: String, Codable, CaseIterable, Identifiable, Sendable {
    case photoInfo, marks, metadata, histogram

    var id: Self { self }

    var title: String {
        switch self {
        case .photoInfo: "Photo Info"
        case .marks: "Marks"
        case .metadata: "Metadata"
        case .histogram: "Histogram"
        }
    }

    var hasFieldPicker: Bool { self == .photoInfo || self == .metadata }
}

enum InspectorMetadataField: String, Codable, CaseIterable, Sendable {
    case caption, headline, keywords, creator, credit, copyright, label

    var title: String { self == .label ? "XMP Label" : rawValue.capitalized }

    var textPath: WritableKeyPath<XMPMetadata, String?>? {
        switch self {
        case .caption: \.caption
        case .headline: \.headline
        case .creator: \.creator
        case .credit: \.credit
        case .copyright: \.copyright
        case .label: \.label
        case .keywords: nil
        }
    }
}

enum InspectorField: Codable, Hashable, Identifiable, Sendable {
    case capture(CaptureInfoField)
    case metadata(InspectorMetadataField)
    case iptc(IPTCField)

    var id: Self { self }

    var title: String {
        switch self {
        case .capture(let field): field.title
        case .metadata(let field): field.title
        case .iptc(.dateCreated): "IPTC Date Created"
        case .iptc(let field): field.title
        }
    }

    var needsFullWidth: Bool {
        switch self {
        case .capture(.camera), .capture(.lens), .metadata, .iptc: true
        default: false
        }
    }

    func value(captureInfo: CaptureInfo, metadata: XMPMetadata?) -> String? {
        switch self {
        case .capture(let field):
            captureInfo[field]
        case .metadata(.keywords):
            metadata?.keywords.filter { !$0.isEmpty }.joined(separator: ", ")
        case .metadata(let field):
            field.textPath.flatMap { metadata?[keyPath: $0] }
        case .iptc(let field):
            iptcText(field, metadata?.iptc[field])
        }
    }

    private func iptcText(_ field: IPTCField, _ value: IPTCValue?) -> String? {
        switch value {
        case .text(let text):
            field.controlledValues.first(where: { $0.uri == text })?.label ?? text
        case .list(let entries):
            entries.joined(separator: ", ")
        case .records(let records):
            records.map { record in
                field.recordFields.compactMap { member in
                    switch record.fields[member] {
                    case .text(let text) where !text.isEmpty: "\(member.title): \(text)"
                    case .list(let values) where !values.isEmpty: "\(member.title): \(values.joined(separator: ", "))"
                    default: nil
                    }
                }.joined(separator: " · ")
            }.filter { !$0.isEmpty }.joined(separator: "\n")
        case nil:
            nil
        }
    }
}

enum InspectorFieldCollection: String, Sendable {
    case photoInfo, metadata, extendedMetadata
}

struct InspectorLayout: Codable, Equatable {
    static let maximumSummaryFields = 3

    private(set) var order: [InspectorSection] = [.marks, .metadata, .photoInfo, .histogram]
    private(set) var expanded: Set<InspectorSection> = []
    private(set) var photoInfoFields: [InspectorField] = [
        .captureDate, .captureTime, .shutterSpeed, .aperture, .iso, .focalLength,
        .dimensions, .fileSize, .camera, .lens
    ].map(InspectorField.capture)
    private(set) var metadataFields: [InspectorField] = [.metadata(.caption), .metadata(.headline), .metadata(.keywords)]
    private(set) var summaryFields: [InspectorField] = [.capture(.captureDate), .capture(.captureTime)]
    private var extendedMetadataOrder: [InspectorField] = Self.shortList

    private static let shortList = MetadataLocation.details.initial.savedDefaults.compactMap(\.inspectorField)
    private static let legacyCatalog = InspectorMetadataField.allCases.map(InspectorField.metadata)
        + IPTCField.allCases.filter { $0.group != .review }.map(InspectorField.iptc)

    /// Read a pre-library sidebar once as a starting layout. Photo Info is independent.
    var editorLayout: MetadataTemplateLayout {
        MetadataLocation.details.adapting(.init(assignment: metadataFields.compactMap(MetadataTemplateField.init),
            savedDefaults: extendedMetadataFields.compactMap(MetadataTemplateField.init)))
    }

    func displaying(_ layout: MetadataTemplateLayout) -> Self {
        var result = self
        result.metadataFields = layout.assignment.compactMap(\.inspectorField)
        result.extendedMetadataOrder = layout.savedDefaults.compactMap(\.inspectorField)
        return result
    }

    var extendedMetadataFields: [InspectorField] {
        extendedMetadataOrder.filter { !metadataFields.contains($0) }
    }

    func visibleMetadataFields(includingExtended: Bool) -> [InspectorField] {
        metadataFields + (includingExtended ? extendedMetadataFields : [])
    }

    init() {}

    private enum CodingKeys: String, CodingKey {
        case order, expanded, photoInfoFields, metadataFields, summaryFields
        case extendedMetadataOrder
    }

    init(from decoder: any Decoder) throws {
        self.init()
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let savedOrder = try values.decodeIfPresent([InspectorSection].self, forKey: .order) ?? order
        order = Self.unique(savedOrder + order)
        expanded = try values.decodeIfPresent(Set<InspectorSection>.self, forKey: .expanded) ?? expanded
        photoInfoFields = Self.unique(try values.decodeIfPresent([InspectorField].self, forKey: .photoInfoFields) ?? photoInfoFields)
        metadataFields = Self.unique(try values.decodeIfPresent([InspectorField].self, forKey: .metadataFields) ?? metadataFields)
        let savedSummary = try values.decodeIfPresent([InspectorField].self, forKey: .summaryFields) ?? summaryFields
        summaryFields = Array(Self.unique(savedSummary).filter(photoInfoFields.contains).prefix(Self.maximumSummaryFields))
        let saved = Self.unique(try values.decodeIfPresent([InspectorField].self, forKey: .extendedMetadataOrder) ?? [])
        // Older builds serialized the entire catalog, including the primary fields.
        // Keep explicitly reordered extras, but don't perpetuate the automatic tail.
        let catalog = Self.legacyCatalog
        let missing = MetadataLocation.details.initial.assignment.compactMap(\.inspectorField).filter { !metadataFields.contains($0) }
        if saved.isEmpty || saved == catalog {
            extendedMetadataOrder = missing + Self.shortList
        } else if saved.count > catalog.count / 2 {
            let moved = saved.difference(from: catalog).insertions.compactMap { change -> InspectorField? in
                if case .insert(_, let field, _) = change { return field }
                return nil
            }
            let retain = Set(Self.shortList + missing + moved)
            extendedMetadataOrder = Self.unique(saved.filter(retain.contains) + missing + Self.shortList)
        } else {
            extendedMetadataOrder = Self.unique(missing + saved)
        }
    }

    mutating func moveFields(_ fields: [InspectorField], before target: InspectorField?, in collection: InspectorFieldCollection) {
        switch collection {
        case .photoInfo:
            _ = photoInfoFields.moveSidebarItems(fields, before: target, by: \.self)
        case .metadata:
            _ = metadataFields.moveSidebarItems(fields, before: target, by: \.self)
        case .extendedMetadata:
            _ = extendedMetadataOrder.moveSidebarItems(fields, before: target, by: \.self)
        }
    }

    func fields(in section: InspectorSection, editorialOnly: Bool = false) -> [InspectorField] {
        switch section {
        case .photoInfo: photoInfoFields
        case .metadata: editorialOnly ? metadataFields.filter(\.isEditorialSnapshotField) : metadataFields
        default: []
        }
    }

    mutating func setExpanded(_ isExpanded: Bool, section: InspectorSection) {
        if isExpanded { expanded.insert(section) }
        else { expanded.remove(section) }
    }

    mutating func setShown(_ shown: Bool, field: InspectorField, section: InspectorSection) {
        switch section {
        case .photoInfo:
            Self.setMembership(shown, field, in: &photoInfoFields)
            if !shown { summaryFields.removeAll { $0 == field } }
        case .metadata:
            Self.setMembership(shown, field, in: &metadataFields)
            if !shown, !extendedMetadataOrder.contains(field) { extendedMetadataOrder.insert(field, at: 0) }
        default:
            break
        }
    }

    mutating func moveField(_ field: InspectorField, before target: InspectorField?, in section: InspectorSection) {
        switch section {
        case .photoInfo:
            _ = photoInfoFields.moveSidebarItems([field], before: target, by: \.self)
        case .metadata:
            _ = metadataFields.moveSidebarItems([field], before: target, by: \.self)
        default:
            break
        }
    }

    mutating func moveFields(fromOffsets source: IndexSet, toOffset destination: Int, in section: InspectorSection,
                             editorialOnly: Bool = false) {
        switch section {
        case .photoInfo:
            Self.moveFields(fromOffsets: source, toOffset: destination, in: &photoInfoFields)
        case .metadata where editorialOnly:
            // Offsets refer to the visible rows. Leave single-photo fields in their saved positions.
            var visible = fields(in: .metadata, editorialOnly: true)
            Self.moveFields(fromOffsets: source, toOffset: destination, in: &visible)
            let indices = metadataFields.indices.filter { metadataFields[$0].isEditorialSnapshotField }
            for (index, field) in zip(indices, visible) { metadataFields[index] = field }
        case .metadata:
            Self.moveFields(fromOffsets: source, toOffset: destination, in: &metadataFields)
        default:
            break
        }
    }

    private static func moveFields(fromOffsets source: IndexSet, toOffset destination: Int, in fields: inout [InspectorField]) {
        let valid = IndexSet(source.filter { fields.indices.contains($0) })
        guard !valid.isEmpty else { return }
        let clamped = max(0, min(destination, fields.count))
        fields.move(fromOffsets: valid, toOffset: clamped)
    }

    func canPin(_ field: InspectorField) -> Bool {
        photoInfoFields.contains(field) && (summaryFields.contains(field) || summaryFields.count < Self.maximumSummaryFields)
    }

    mutating func setPinned(_ pinned: Bool, field: InspectorField) {
        guard !pinned || canPin(field) else { return }
        Self.setMembership(pinned, field, in: &summaryFields)
    }

    mutating func move(_ sections: [InspectorSection], before target: InspectorSection?) {
        _ = order.moveSidebarItems(sections, before: target, by: \.self)
    }

    mutating func step(_ section: InspectorSection, by offset: Int) {
        guard let index = order.firstIndex(of: section), order.indices.contains(index + offset) else { return }
        order.swapAt(index, index + offset)
    }

    func summary(captureInfo: CaptureInfo, metadata: XMPMetadata?) -> String {
        summaryFields.compactMap { field in
            guard let text = field.value(captureInfo: captureInfo, metadata: metadata)?
                .split(whereSeparator: \.isWhitespace).joined(separator: " "),
                  !text.isEmpty else { return nil }
            let compact = text.count > 42 ? String(text.prefix(41)) + "…" : text
            return field == .capture(.iso) ? "ISO \(compact)" : compact
        }.joined(separator: " · ")
    }

    private static func setMembership(_ included: Bool, _ field: InspectorField, in fields: inout [InspectorField]) {
        if included, !fields.contains(field) { fields.append(field) }
        if !included { fields.removeAll { $0 == field } }
    }

    private static func unique<Item: Hashable>(_ items: [Item]) -> [Item] {
        var seen: Set<Item> = []
        return items.filter { seen.insert($0).inserted }
    }
}
