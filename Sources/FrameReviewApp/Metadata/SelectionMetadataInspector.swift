import FrameReviewCore
import SwiftUI

/// A selection starts with the photos' shared or mixed values. Paste supplies a new
/// starting point for the same controls, including when there is just one photo.
struct EditorialMetadataInspector<Status: View>: View {
    let workspace: Workspace
    let mode: ReviewMode
    let session: SelectionMetadataSession?
    let draft: EditorialMetadataDraft
    let layout: InspectorLayout
    @Binding var extendedMetadataExpanded: Bool
    let fieldFocus: FocusState<InspectorField?>.Binding
    let iptcFocus: FocusState<IPTCEditTarget?>.Binding
    let canEdit: Bool
    let canReorder: Bool
    let isSaving: Bool
    let apply: ReviewCommandAction
    let discard: () -> Void
    let configure: () -> Void
    let move: ([InspectorField], InspectorField?, InspectorFieldCollection) -> Void
    @ViewBuilder let status: () -> Status
    @Environment(\.reviewPaneIsVisible) private var isPaneVisible
    @State private var replacing: Set<InspectorField> = []

    var body: some View {
        let available = draft.availableFields
        VStack(spacing: 0) {
            header(available.intersection(layout.visibleMetadataFields(includingExtended: true)))
            if !draft.isPaste {
                TemplateEditor(workspace: workspace, mode: mode, direct: draft)
                    .padding(.horizontal, 8).padding(.vertical, 4)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    status()
                    let changes = workspace.hiddenChanges(for: draft)
                    HiddenMetadataReview(changes: changes, accepted: draft.acceptedHiddenChanges) {
                        draft.acceptedHiddenChanges = changes
                    } omit: { field in
                        if let key = field.inspectorField { draft.setChecked(false, for: key) }
                    }
                    .disabled(!canEdit)
                    InspectorMetadataFields(layout: layout, isExtendedExpanded: $extendedMetadataExpanded,
                                            editorialOnly: true, checkedFields: draft.checked,
                                            canReorder: canReorder, move: move) { field, title in
                        row(field, title: title, available: available.contains(field))
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            footer
        }
        .font(SidebarTypography.item)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("editorial-metadata-editor")
        .onChange(of: ObjectIdentifier(draft)) { replacing.removeAll() }
    }

    private func header(_ available: Set<InspectorField>) -> some View {
        let allChecked = !draft.checked.isEmpty && available.isSubset(of: draft.checked)
        return HStack(spacing: 4) {
            Text("Metadata").font(SidebarTypography.sectionHeading)
            Spacer()
            Button(allChecked ? "Uncheck All" : "Check All") {
                draft.setAll(!allChecked, within: available)
            }
            .font(.caption)
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .disabled(!canEdit || (available.isEmpty && draft.checked.isEmpty))
            .help(draft.isPaste ? "Toggle all copied fields, including empty fields in Extended Metadata"
                                : "Toggle the fields you edited for this selection")
            InspectorEditButton(title: "Choose fields for Metadata", action: configure)
                .focusable(false)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 2)
    }

    private func row(_ field: InspectorField, title: InspectorFieldTitle, available: Bool) -> some View {
        let checked = draft.checked.contains(field)
        let dimmed = !checked && available
        let value = value(for: field)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Toggle(field.title, isOn: Binding(get: { draft.checked.contains(field) },
                                                   set: { draft.setChecked($0, for: field) }))
                    .labelsHidden()
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .accessibilityLabel(field.title)
                    .focusable(true)
                    .accessibilityIdentifier("include-metadata-\(field.title)")
                    .disabled(!canEdit || !available)
                title.foregroundStyle(dimmed ? .secondary : .primary)
                if checked && value == .empty {
                    Text("Will clear").font(.caption).foregroundStyle(.secondary)
                }
                if !draft.isPaste && canEdit { fieldMenu(field) }
            }
            editor(field, value: value)
                .disabled(!canEdit)
                .opacity(dimmed ? 0.55 : 1)
            if canEdit, !draft.isPaste, draft.edits[field] == nil,
               let suggestion = CreatorSuggestion(field, state: value, defaults: workspace.ingestCreatorDefaults) {
                suggestion.button {
                    guard self.value(for: field) == .empty else { return }
                    set(field, suggestion.value)
                }
            }
            if field == .metadata(.creator), value != .empty, let creators = draft.clipboard?.snapshot.creators,
               creators.count > 1 {
                Text("With " + creators.dropFirst().joined(separator: ", "))
                    .font(.caption).foregroundStyle(.secondary).opacity(checked ? 1 : 0.55)
            }
        }
    }

    private func value(for field: InspectorField) -> SelectionMetadataFieldState {
        session?.value(for: field) ?? draft.value(for: field)
    }

    private func fieldMenu(_ field: InspectorField) -> some View {
        Menu {
            Button("Clear for Selected") {
                if field == .metadata(.keywords) { draft.reset(field) }
                set(field, nil)
                replacing.remove(field)
            }
            Button("Reset Field") {
                if let session { workspace.resetSelectionMetadataField(field, in: session.scope) }
                replacing.remove(field)
            }
            .disabled(draft.edits[field] == nil && !replacing.contains(field)
                && !(field == .metadata(.keywords) && draft.keywordInput != nil))
        } label: {
            Image(systemName: "ellipsis").imageScale(.small)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("\(field.title) actions")
        .focusable(false)
    }

    @ViewBuilder
    private func editor(_ field: InspectorField, value: SelectionMetadataFieldState) -> some View {
        if value == .failed {
            Text("Unavailable").font(.callout).foregroundStyle(.secondary)
        } else if value == .mixed && field.requiresSelectionReplacement && !replacing.contains(field) {
            HStack {
                Text("Multiple values").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Replace") { replacing.insert(field) }.controlSize(.small)
            }
        } else {
            EditorialFieldEditor(field: field, fieldFocus: fieldFocus, iptcFocus: iptcFocus,
                                 valueFor: self.value, set: set, keywordInput: draft.keywordInput,
                                 editKeywords: editKeywords)
        }
    }

    private func set(_ field: InspectorField, _ value: IPTCValue?) {
        // Text fields can commit their existing value on Tab. Only edits and
        // explicit Clear actions (nil) should change which fields are checked.
        if let value {
            let proposed = field.normalizedSelectionValue(value).map(SelectionMetadataFieldState.shared) ?? .empty
            guard proposed != self.value(for: field) else { return }
        }
        if let session { workspace.editSelectionMetadata(field, value: value, in: session.scope) }
        else { draft.edit(field, value: value) }
    }

    private func editKeywords(_ text: String) {
        if let session { workspace.editSelectionKeywords(text, in: session.scope) }
        else { draft.editKeywords(text) }
    }

    private var footer: some View {
        let canApply = canEdit && apply.isEnabled
        let clears = draft.checked.count { value(for: $0) == .empty }
        let editing = fieldFocus.wrappedValue != nil || iptcFocus.wrappedValue != nil
        return HStack(spacing: 8) {
            if draft.hasInvalidKeywords {
                Text("Check keyword quotes").font(.caption).foregroundStyle(.orange)
            } else if clears > 0 {
                Text(clears == 1 ? "Clears 1 field" : "Clears \(clears) fields")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button("Discard", action: discard)
                .disabled(isSaving || !draft.canDiscard)
            let count = session?.scope.count ?? 1
            Button(draft.isPaste ? "Apply" : "Apply to \(count.formatted()) Frames", action: apply.perform)
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(isPaneVisible && !editing && canApply ? .defaultAction : nil)
                .disabled(!canApply)
                .accessibilityHint(apply.disabledReason ?? "")
                .help(apply.disabledReason ?? workspace.shortcutHelp("Apply checked fields to the selected photos", for: .saveMetadata))
        }
        .controlSize(.small)
        .padding(8)
    }
}

struct EditorialFieldEditor: View {
    let field: InspectorField
    let fieldFocus: FocusState<InspectorField?>.Binding
    let iptcFocus: FocusState<IPTCEditTarget?>.Binding
    let valueFor: (InspectorField) -> SelectionMetadataFieldState
    let set: (InspectorField, IPTCValue?) -> Void
    let keywordInput: String?
    let editKeywords: (String) -> Void

    var body: some View {
        let mixed = valueFor(field) == .mixed
        switch field {
        case .metadata(let key):
            let focused = fieldFocus.wrappedValue == field
            InspectorMetadataInput(field: key, text: key == .keywords ? keywordBinding : textBinding(field),
                                   isFocused: focused, isMixed: mixed)
                .accessibilityIdentifier("selection-\(key.rawValue)")
                .focused(fieldFocus, equals: field)
                .reviewMetadataFocus(.metadata(key), isFocused: focused) {
                    iptcFocus.wrappedValue = nil
                    fieldFocus.wrappedValue = field
                }
        case .iptc(let iptc):
            if mixed { Text("Multiple values").font(.caption).foregroundStyle(.secondary) }
            InspectorIPTCInput(field: iptc, focus: iptcFocus, value: {
                if case .shared(let value) = valueFor(.iptc($0)) { return value }
                return nil
            }, edit: { field, value in set(.iptc(field), value) })
        case .capture:
            EmptyView()
        }
    }

    private var keywordBinding: Binding<String> {
        Binding(get: { keywordText }, set: { if $0 != keywordText { editKeywords($0) } })
    }

    private var keywordText: String {
        if let keywordInput { return keywordInput }
        if case .shared(.list(let values)) = valueFor(field) { return FlatKeywordInput.editorText(values) }
        return ""
    }

    private func text(_ value: SelectionMetadataFieldState) -> String {
        if case .shared(.text(let text)) = value { return text }
        return ""
    }

    private func textBinding(_ field: InspectorField) -> Binding<String> {
        Binding(get: { text(valueFor(field)) },
                set: { set(field, .text($0)) })
    }
}

private extension InspectorField {
    var requiresSelectionReplacement: Bool {
        switch self {
        case .iptc(let field):
            switch field.kind {
            case .orderedList, .unorderedList, .orderedRecords, .unorderedRecords: true
            default: false
            }
        default: false
        }
    }
}
