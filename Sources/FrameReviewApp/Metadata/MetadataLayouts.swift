import Foundation
import FrameReviewCore

/// The location owns the layout. Templates and clipboard contents own operations.
enum MetadataLocation: String, Codable, CaseIterable, Identifiable, CodingKeyRepresentable {
    case details, batch, paste, ingest, creator

    var id: Self { self }
    var title: String {
        switch self {
        case .details: "Details"
        case .batch: "Batch Edit"
        case .paste: "Paste Metadata"
        case .ingest: "Ingest"
        case .creator: "Creator Details"
        }
    }

    var initial: MetadataTemplateLayout {
        typealias Field = MetadataTemplateField
        let core: [Field] = [.common(.caption), .common(.headline), .common(.keywords)]
        let place: [Field] = [.iptc(.city), .iptc(.stateOrProvince), .iptc(.country), .iptc(.dateCreated)]
        let byline: [Field] = [.common(.creator), .common(.credit), .iptc(.captionWriter), .common(.copyright)]
        switch self {
        case .details:
            return .init(assignment: core, savedDefaults: place + [.iptc(.event), .iptc(.personsShown)] + byline.prefix(2))
        case .batch:
            return .init(assignment: core + [.iptc(.event), .iptc(.city)],
                         savedDefaults: Array(place.dropFirst()) + [.iptc(.personsShown), .common(.creator),
                            .common(.credit), .iptc(.source), .iptc(.captionWriter), .common(.copyright), .iptc(.jobIdentifier)])
        case .paste:
            return .init(assignment: core + [.common(.credit)],
                         savedDefaults: place + [.iptc(.event), .iptc(.personsShown), .common(.creator),
                            .iptc(.source), .iptc(.captionWriter), .common(.copyright)])
        case .ingest:
            return .init(assignment: core + place + [.iptc(.source)],
                         savedDefaults: [.iptc(.objectTitle), .iptc(.event), .iptc(.personsShown), .iptc(.jobIdentifier)]
                            + byline + [.iptc(.rightsUsageTerms), .iptc(.instructions)])
        case .creator:
            return .init(assignment: IngestMetadataPresets.defaultsFields, savedDefaults: [])
        }
    }

    func supports(_ field: MetadataTemplateField) -> Bool {
        switch self {
        case .details: field.inspectorField != nil && (field == .xmpLabel || field.isEditorial)
        case .paste: field.isEditorial
        // A batch layout also serves templates with explicit rating, tag or label rules.
        case .batch: true
        case .ingest, .creator: field != .iptc(.locationAttribution)
        }
    }

    func adapting(_ source: MetadataTemplateLayout) -> MetadataTemplateLayout {
        let main = source.assignment.filter(supports)
        let extra = source.savedDefaults.filter(supports)
        return self == .creator ? .init(assignment: main + extra, savedDefaults: [])
            : .init(assignment: main, savedDefaults: extra)
    }
}

extension MetadataTemplateField {
    init?(_ field: InspectorField) {
        switch field {
        case .capture: return nil
        case .metadata(.label): self = .xmpLabel
        case .metadata(let key):
            guard let common = CaptionTemplateField(rawValue: key.rawValue) else { return nil }
            self = .common(common)
        case .iptc(let key): self = .iptc(key)
        }
    }

    var inspectorField: InspectorField? {
        switch self {
        case .rating: nil
        case .xmpLabel: .metadata(.label)
        case .common(let key): InspectorMetadataField(rawValue: key.rawValue).map(InspectorField.metadata)
        case .iptc(let key): .iptc(key)
        }
    }

    var isEditorial: Bool { inspectorField?.isEditorialSnapshotField == true }
    var displayTitle: String { self == .iptc(.dateCreated) ? "IPTC Date Created" : title }
}

extension MetadataTemplateLayout {
    var shown: [MetadataTemplateField] { assignment + savedDefaults }

    func inspectorRows(editorialOnly: Bool) -> [InspectorField] {
        shown.compactMap(\.inspectorField).filter { !editorialOnly || $0.isEditorialSnapshotField }
    }

    mutating func place(_ field: MetadataTemplateField, in section: MetadataTemplateSection?,
                        before target: MetadataTemplateField? = nil) {
        guard target != field else { return }
        var main = assignment.filter { $0 != field }
        var extra = savedDefaults.filter { $0 != field }
        func insert(_ list: inout [MetadataTemplateField]) {
            list.insert(field, at: target.flatMap { list.firstIndex(of: $0) } ?? list.endIndex)
        }
        switch section {
        case .assignment: insert(&main)
        case .savedDefaults: insert(&extra)
        case nil: break
        }
        self = .init(assignment: main, savedDefaults: extra)
    }
}

/// Edits are local to a visit to the layout sheet. Each tab has its own undo stack.
struct MetadataLayoutDraft {
    typealias Layout = MetadataTemplateLayout
    let original: [MetadataLocation: Layout]
    private(set) var layouts: [MetadataLocation: Layout]
    private var past: [MetadataLocation: [Layout]] = [:]
    private var future: [MetadataLocation: [Layout]] = [:]
    var location: MetadataLocation

    init(location: MetadataLocation, layouts: [MetadataLocation: Layout]) {
        self.location = location
        self.original = layouts
        self.layouts = layouts
    }

    var current: Layout { layouts[location] ?? location.initial }
    var canUndo: Bool { past[location]?.isEmpty == false }
    var canRedo: Bool { future[location]?.isEmpty == false }
    var changed: [MetadataLocation] { MetadataLocation.allCases.filter { original[$0] != layouts[$0] } }

    mutating func update(_ operation: (inout Layout) -> Void) {
        var next = current
        operation(&next)
        next = location.adapting(next)
        guard next != current else { return }
        past[location, default: []].append(current)
        future[location] = nil
        layouts[location] = next
    }

    @discardableResult
    mutating func copy(from source: Layout) -> Int {
        update { $0 = source }
        return source.shown.count - current.shown.count
    }

    mutating func undo() {
        guard let restored = past[location]?.popLast() else { return }
        future[location, default: []].append(current)
        layouts[location] = restored
    }

    mutating func redo() {
        guard let restored = future[location]?.popLast() else { return }
        past[location, default: []].append(current)
        layouts[location] = restored
    }
}

extension Workspace {
    func metadataLayout(for location: MetadataLocation) -> MetadataTemplateLayout {
        if let saved = preferences.metadataLayouts?[location] { return location.adapting(saved) }
        let previous = preferences.inspectorLayout?.editorLayout
        switch location {
        case .details: return previous ?? location.initial
        case .batch, .paste:
            if location == .batch, let legacyTemplateLayout { return location.adapting(legacyTemplateLayout) }
            if let previous, previous != MetadataLocation.details.initial { return location.adapting(previous) }
        case .ingest:
            if let previous = legacyIngestLayout, previous != .standard,
               !IngestMetadataPresets.templates.contains(where: { $0.ingestLayout == previous }) {
                return location.adapting(previous)
            }
        case .creator:
            if let order = saved.creatorDefaultsOrder {
                return location.adapting(.init(assignment: order, savedDefaults: []))
            }
        }
        return location.initial
    }

    var metadataLayouts: [MetadataLocation: MetadataTemplateLayout] {
        Dictionary(uniqueKeysWithValues: MetadataLocation.allCases.map { ($0, metadataLayout(for: $0)) })
    }

    func saveMetadataLayouts(_ draft: MetadataLayoutDraft) {
        guard !draft.changed.isEmpty else { return }
        // Preserve another window's edits to tabs untouched by this sheet.
        var layouts = metadataLayouts
        for key in draft.changed { layouts[key] = draft.layouts[key] }
        preferences.metadataLayouts = layouts
        savePreferences()
    }

    func moveMetadataRows(_ rows: [InspectorField], before target: InspectorField?,
                          section: MetadataTemplateSection, location: MetadataLocation) {
        var layouts = MetadataLayoutDraft(location: location, layouts: metadataLayouts)
        layouts.update { layout in
            var order = layout.fields(in: section)
            if order.moveSidebarItems(rows.compactMap(MetadataTemplateField.init),
                                      before: target.flatMap(MetadataTemplateField.init), by: \.self) {
                layout.reorder(order, in: section)
            }
        }
        saveMetadataLayouts(layouts)
    }

    func metadataExpanded(_ location: MetadataLocation, in window: ReviewWindow) -> Bool {
        preferences.metadataDisclosures?[location]?.contains(window)
            ?? (location != .ingest && extendedMetadataWindows.contains(window))
    }

    func expandMetadata(_ expanded: Bool, at location: MetadataLocation, in window: ReviewWindow) {
        var disclosures = preferences.metadataDisclosures ?? [:]
        var windows = disclosures[location] ?? (location == .ingest ? [] : extendedMetadataWindows)
        if expanded { windows.insert(window) } else { windows.remove(window) }
        disclosures[location] = windows
        preferences.metadataDisclosures = disclosures
        savePreferences()
    }
}
