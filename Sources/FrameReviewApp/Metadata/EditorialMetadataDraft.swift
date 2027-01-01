import FrameReviewCore
import Observation

extension IPTCValue {
    // An empty editor clears the field. Keep literal spaces and structured entries.
    var nonemptyEdit: Self? {
        switch self {
        case .text(let text): text.isEmpty ? nil : self
        case .list(let entries): entries.isEmpty ? nil : self
        case .records(let records): records.isEmpty ? nil : self
        }
    }

    // Ignore whitespace for automatic checks without rewriting the photographer's text.
    var isPopulatedForPaste: Bool {
        switch self {
        case .text(let text): text.contains { !$0.isWhitespace }
        case .list(let items): items.contains { item in item.contains { !$0.isWhitespace } }
        case .records(let records): records.contains { $0.fields.values.contains(where: \.isPopulatedForPaste) }
        }
    }
}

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

    func restoreSubmittedValues(_ changes: InspectorEdits) {
        edits = changes
        checked = Set(changes.keys)
        keywordInput = nil
    }

    /// A delayed failure can return fields that the photographer hasn't edited again.
    func recover(_ changes: InspectorEdits) {
        for (field, edit) in changes where edits[field] == nil && !checked.contains(field) {
            if field == .metadata(.keywords), keywordInput != nil { continue }
            edits[field] = edit
            checked.insert(field)
        }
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
            return field.selectionState(in: clipboard.snapshot.values)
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

    func checkPopulated(within shown: Set<InspectorField>) {
        guard isPaste else { return }
        checked = availableFields.intersection(shown).filter { field in
            // Keep incomplete input selected so the editor can explain why Apply is unavailable.
            if field == .metadata(.keywords), invalidKeywords { return true }
            guard case .shared(let value) = value(for: field) else { return false }
            return value.isPopulatedForPaste
        }
    }

    func reset(_ field: InspectorField) {
        checked.remove(field)
        edits[field] = nil
        if field == .metadata(.keywords) { keywordInput = nil }
    }

    func edit(_ field: InspectorField, value: IPTCValue?, original: SelectionMetadataFieldState = .empty,
              singlePhoto: Bool = false) {
        guard field.isEditorialSnapshotField || (singlePhoto && !isPaste && field == .metadata(.label)),
              field.acceptsSelectionValue(value) else { return }
        // Deleting a replacement for a mixed value restores the placeholder.
        // The explicit Clear action passes nil instead.
        if !isPaste, original == .mixed, value == .text("") {
            reset(field)
            return
        }
        let normalized = value.flatMap { input -> IPTCValue? in
            if field == .metadata(.caption), case .text(let text) = input {
                return IPTCValue.text(normalizeCaptionLineEndings(text)).nonemptyEdit
            }
            if field == .metadata(.keywords), case .list(let items) = input {
                return IPTCValue.list(items.filter { !$0.isEmpty }).nonemptyEdit
            }
            return input.nonemptyEdit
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

    var checkedEdits: InspectorEdits {
        var result: InspectorEdits = [:]
        for field in checked {
            if let edit = edits[field] { result[field] = edit }
            else if let clipboard {
                let value = field.selectionValue(in: clipboard.snapshot.values)
                result[field] = value.map(SelectionMetadataFieldEdit.set) ?? .clear
            }
        }
        return result
    }

    var patch: XMPPatch { checkedEdits.patch }
}
