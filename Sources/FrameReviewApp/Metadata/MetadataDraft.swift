import Foundation
import FrameReviewCore

extension PhotoCapture {
    /// A sidecar can be rebased independently. Every other member must still
    /// match the revision the photographer reviewed, including a paired JPEG.
    func matchesEditTarget(_ current: PhotoCapture) -> Bool {
        guard !current.hasAmbiguousCompanions, current.id == id, current.sidecar == sidecar else { return false }
        return current == self || Set(current.files.filter { $0.kind != .xmp }) == Set(files.filter { $0.kind != .xmp })
    }
}

struct MetadataDraft: Equatable, Sendable {
    var capture: PhotoCapture
    var snapshot: XMPSnapshot
    var baseline: XMPMetadata
    var value: XMPMetadata
    var invalidKeywordInput: String? = nil

    var source: PhotoFile { capture.primary }

    func matches(_ current: PhotoCapture) -> Bool {
        capture.matchesEditTarget(current)
    }

    var edits: InspectorEdits { InspectorEdits(from: baseline, to: value) }
    var isDirty: Bool { invalidKeywordInput != nil || (value != baseline && !edits.isEmpty) }
}

typealias InspectorEdits = [InspectorField: SelectionMetadataFieldEdit]

extension InspectorField {
    func draftValue(in metadata: XMPMetadata) -> IPTCValue? {
        switch self {
        case .capture: nil
        case .metadata(.keywords): .list(metadata.keywords)
        case .metadata(let field): field.textPath.flatMap { metadata[keyPath: $0] }.map(IPTCValue.text)
        case .iptc(let field): metadata.iptc[field]
        }
    }

    func edit(in metadata: XMPMetadata) -> SelectionMetadataFieldEdit {
        if self == .metadata(.keywords) {
            return .set(.list(metadata.keywords.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }))
        }
        return draftValue(in: metadata).map(SelectionMetadataFieldEdit.set) ?? .clear
    }
}

extension InspectorEdits {
    init(from before: XMPMetadata, to after: XMPMetadata) {
        self.init()
        for key in InspectorMetadataField.allCases {
            let field = InspectorField.metadata(key)
            let edit = field.edit(in: after)
            if edit != field.edit(in: before) { self[field] = edit }
        }
        if before.iptc != after.iptc {
            for key in Set(before.iptc.keys).union(after.iptc.keys) where before.iptc[key] != after.iptc[key] {
                self[.iptc(key)] = InspectorField.iptc(key).edit(in: after)
            }
        }
    }

    var patch: XMPPatch {
        var patch = XMPPatch()
        for (field, edit) in self { field.applySelectionEdit(edit, to: &patch) }
        return patch
    }

    func applying(to metadata: XMPMetadata) -> XMPMetadata {
        var result = metadata
        for (field, edit) in self {
            let value: IPTCValue? = if case .set(let value) = edit { value } else { nil }
            switch field {
            case .capture: break
            case .metadata(.keywords):
                if case .list(let items) = value { result.keywords = items }
                else { result.keywords = [] }
            case .metadata(let key):
                guard let path = key.textPath else { continue }
                if case .text(let text) = value { result[keyPath: path] = text }
                else { result[keyPath: path] = nil }
            case .iptc(let key): result.iptc[key] = value
            }
        }
        return result
    }
}
