import FrameReviewCore
import Observation

/// Shared by direct selection edits and pastes. Checking controls inclusion independently
/// of the text being edited, so unchecking a field never loses a proposed value.
@MainActor @Observable
final class EditorialMetadataDraft {
    let clipboard: EditorialClipboard?
    var acceptedHiddenChanges: HiddenMetadataChanges?
    private(set) var checked: Set<InspectorField>
    private(set) var edits: [InspectorField: SelectionMetadataFieldEdit] = [:]
    private(set) var keywordInput: String?

    init(clipboard: EditorialClipboard? = nil, fields: Set<InspectorField> = []) {
        self.clipboard = clipboard
        checked = clipboard == nil ? [] : fields.intersection(InspectorField.editorialFields)
    }

    var isPaste: Bool { clipboard != nil }

    private var invalidKeywords: Bool {
        guard let keywordInput else { return false }
        return FlatKeywordInput.parseEditorText(keywordInput) == nil
    }

    var hasInvalidKeywords: Bool { checked.contains(.metadata(.keywords)) && invalidKeywords }

    // A selection's original fields may contain different values on every photo.
    // Only an explicit edit can supply a replacement. Check All must never flatten them.
    var availableFields: Set<InspectorField> {
        if isPaste { return Set(InspectorField.editorialFields) }
        var fields = Set(edits.keys)
        if invalidKeywords { fields.insert(.metadata(.keywords)) }
        return fields
    }

    var canApply: Bool { !checked.isEmpty && !hasInvalidKeywords }
    var hasPendingChanges: Bool { !checked.isEmpty || !edits.isEmpty || invalidKeywords }
    var canDiscard: Bool { isPaste || hasPendingChanges }

    func value(for field: InspectorField, original: SelectionMetadataFieldState = .empty) -> SelectionMetadataFieldState {
        switch edits[field] {
        case .set(let value): return .shared(value)
        case .clear: return .empty
        case nil:
            guard let clipboard else { return original }
            return field.selectionValue(in: clipboard.snapshot.values).map(SelectionMetadataFieldState.shared) ?? .empty
        }
    }

    func setChecked(_ enabled: Bool, for field: InspectorField) {
        if enabled {
            guard availableFields.contains(field) else { return }
            checked.insert(field)
        } else {
            checked.remove(field)
        }
    }

    func setAll(_ enabled: Bool, within shown: Set<InspectorField>? = nil) {
        if enabled { checked.formUnion(availableFields.intersection(shown ?? availableFields)) }
        else { checked.removeAll() }
    }

    func reset(_ field: InspectorField) {
        checked.remove(field)
        edits[field] = nil
        if field == .metadata(.keywords) { keywordInput = nil }
    }

    func edit(_ field: InspectorField, value: IPTCValue?, original: SelectionMetadataFieldState = .empty) {
        guard field.isEditorialSnapshotField, field.acceptsSelectionValue(value) else { return }
        // Deleting a replacement for a mixed value restores the placeholder.
        // The explicit Clear action passes nil instead.
        if !isPaste, original == .mixed, value == .text("") {
            reset(field)
            return
        }
        let normalized = value.flatMap { input -> IPTCValue? in
            if field == .metadata(.caption), case .text(let text) = input {
                return field.normalizedSelectionValue(.text(normalizeCaptionLineEndings(text)))
            }
            if field == .metadata(.keywords), case .list(let items) = input {
                return field.normalizedSelectionValue(.list(items.filter { !$0.isEmpty }))
            }
            return field.normalizedSelectionValue(input)
        }
        if !isPaste, (normalized.map(SelectionMetadataFieldState.shared) ?? .empty) == original {
            reset(field)
            return
        }
        edits[field] = normalized.map(SelectionMetadataFieldEdit.set) ?? .clear
        checked.insert(field)
    }

    func editKeywords(_ input: String, original: SelectionMetadataFieldState = .empty) {
        let field = InspectorField.metadata(.keywords)
        if !isPaste, input.isEmpty, original == .mixed {
            reset(field)
            return
        }
        if let items = FlatKeywordInput.parseEditorText(input) {
            edit(field, value: .list(items), original: original)
        } else {
            checked.insert(field)
        }
        keywordInput = input
    }

    var patch: XMPPatch {
        var patch = XMPPatch()
        for field in checked {
            if let edit = edits[field] {
                field.applySelectionEdit(edit, to: &patch)
            } else if let clipboard {
                let value = field.selectionValue(in: clipboard.snapshot.values)
                field.applySelectionEdit(value.map(SelectionMetadataFieldEdit.set) ?? .clear, to: &patch)
            }
        }
        return patch
    }

    func preview(on destination: XMPMetadata) -> XMPMetadata {
        var result = destination
        for field in checked {
            let value = value(for: field)
            switch field {
            case .capture: break
            case .metadata(.keywords):
                if case .shared(.list(let items)) = value { result.keywords = items }
                else { result.keywords = [] }
            case .metadata(let key):
                guard let path = key.textPath else { continue }
                if case .shared(.text(let text)) = value { result[keyPath: path] = text }
                else { result[keyPath: path] = nil }
            case .iptc(let key):
                if case .shared(let iptc) = value { result.iptc[key] = iptc }
                else { result.iptc[key] = nil }
            }
        }
        return result
    }
}
