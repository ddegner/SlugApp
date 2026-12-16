import FrameReviewCore
import SwiftUI

/// A selection starts with the photos' shared or mixed values. Paste supplies a new
/// starting point for the same controls, including when there is just one photo.
struct EditorialMetadataInspector<Status: View>: View {
    let workspace: Workspace
    let session: SelectionMetadataSession?
    let draft: EditorialMetadataDraft
    let layout: InspectorLayout
    @Binding var extendedMetadataExpanded: Bool
    let fieldFocus: FocusState<InspectorField?>.Binding
    let iptcFocus: FocusState<IPTCEditTarget?>.Binding
    let canEdit: Bool
    let isSaving: Bool
    let apply: () -> Void
    let discard: () -> Void
    let configure: () -> Void
    let move: ([InspectorField], InspectorField?, InspectorFieldCollection) -> Void
    @ViewBuilder let status: () -> Status
    @Environment(\.reviewPaneIsVisible) private var isPaneVisible
    @State private var showExtendedPaste = false
    @State private var replacing: Set<InspectorField> = []

    var body: some View {
        // Promote copied and remembered fields without moving rows while editing.
        let extended = layout.extendedMetadataFields.filter(\.isEditorialSnapshotField)
        let main = layout.metadataFields.filter(\.isEditorialSnapshotField) + extended.filter(isInitiallyRelevant)
        let remaining = extended.filter { !isInitiallyRelevant($0) }
        let expanded = draft.isPaste ? $showExtendedPaste : $extendedMetadataExpanded
        let available = draft.availableFields
        VStack(spacing: 0) {
            header(available)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    status()
                    fields(main, collection: .metadata, available: available)
                    if !remaining.isEmpty {
                        InspectorExtendedMetadata(isExpanded: expanded) {
                            fields(remaining, collection: .extendedMetadata, available: available)
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .environment(\.reviewMetadataFieldOrder, expanded.wrappedValue ? main + remaining : main)
            }
            Divider()
            footer
        }
        .font(SidebarTypography.item)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("editorial-metadata-editor")
        .onChange(of: ObjectIdentifier(draft)) { replacing.removeAll() }
    }

    private func isInitiallyRelevant(_ field: InspectorField) -> Bool {
        guard let clipboard = draft.clipboard else { return false }
        return draft.initialFields.contains(field) || field.selectionValue(in: clipboard.snapshot.values) != nil
    }

    private func header(_ available: Set<InspectorField>) -> some View {
        let allChecked = !available.isEmpty && draft.checked == available
        return HStack {
            Text("Metadata").font(SidebarTypography.sectionHeading)
            Spacer()
            Button(allChecked ? "Uncheck All" : "Check All") {
                draft.setAll(!allChecked)
                if !allChecked && draft.isPaste { showExtendedPaste = true }
            }
            .font(.caption)
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .disabled(!canEdit || available.isEmpty)
            .help(draft.isPaste ? "Toggle all copied fields, including empty fields in Extended Metadata"
                                : "Toggle the fields you edited for this selection")
            if !draft.isPaste {
                Button("Choose metadata fields", systemImage: "pencil", action: configure)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .focusable(false)
            }
        }
        .padding(8)
    }

    private func fields(_ fields: [InspectorField], collection: InspectorFieldCollection,
                        available: Set<InspectorField>) -> some View {
        let canReorder = !draft.isPaste && !workspace.hasReviewModal && !workspace.isQuitting
        return InspectorFieldGrid(fields: fields, isEnabled: canReorder, move: { fields, target in
            if canReorder { move(fields, target, collection) }
        }) { field, title in
            let checked = draft.checked.contains(field)
            let dimmed = !checked && available.contains(field)
            let value = value(for: field)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    Toggle(isOn: Binding(get: { draft.checked.contains(field) },
                                         set: { draft.setChecked($0, for: field) })) {
                        if draft.isPaste {
                            Text(field.title).foregroundStyle(checked ? .primary : .secondary)
                        }
                    }
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .accessibilityLabel(field.title)
                    .accessibilityIdentifier("include-metadata-\(field.title)")
                    .disabled(!canEdit || !available.contains(field))
                    if !draft.isPaste { title }
                    if checked && value == .empty {
                        Text("Will clear").font(.caption).foregroundStyle(.secondary)
                    }
                    if !draft.isPaste && canEdit { fieldMenu(field) }
                }
                editor(field, value: value)
                    .disabled(!canEdit)
                    .opacity(dimmed ? 0.55 : 1)
                if field == .metadata(.creator), value != .empty, let creators = draft.clipboard?.snapshot.creators,
                   creators.count > 1 {
                    Text("With " + creators.dropFirst().joined(separator: ", "))
                        .font(.caption).foregroundStyle(.secondary).opacity(checked ? 1 : 0.55)
                }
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
        if let session { workspace.editSelectionMetadata(field, value: value, in: session.scope) }
        else { draft.edit(field, value: value) }
    }

    private func editKeywords(_ text: String) {
        if let session { workspace.editSelectionKeywords(text, in: session.scope) }
        else { draft.editKeywords(text) }
    }

    private var footer: some View {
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
            Button("Apply", action: apply)
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(isPaneVisible && !editing && draft.canApply ? .defaultAction : nil)
                .disabled(!canEdit || !draft.canApply)
                .help(workspace.shortcutHelp("Apply checked fields to the selected photos", for: .saveMetadata))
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
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let value = valueFor(field)
        let mixed = value == .mixed
        let textColor = ReviewTheme.text(in: colorScheme, selected: fieldFocus.wrappedValue == field)
        switch field {
        case .metadata(.caption), .metadata(.headline):
            InspectorLongText(field.title, text: textBinding(field),
                              placeholder: mixed ? "Multiple values" : nil,
                              isFocused: fieldFocus.wrappedValue == field)
                .accessibilityValue(mixed ? "Multiple values" : text(value))
                .accessibilityIdentifier(field == .metadata(.caption) ? "selection-caption" : "selection-headline")
                .focused(fieldFocus, equals: field)
                .reviewMetadataFocus(.metadata(metadataField(field)), isFocused: fieldFocus.wrappedValue == field) {
                    iptcFocus.wrappedValue = nil
                    fieldFocus.wrappedValue = field
                }
        case .metadata(.keywords):
            let binding = Binding(get: {
                if let keywordInput { return keywordInput }
                if case .shared(.list(let values)) = valueFor(field) { return FlatKeywordInput.editorText(values) }
                return ""
            }, set: { editKeywords($0) })
            TextField(field.title, text: binding, prompt: Text(mixed ? "Multiple values" : "Separate keywords with commas"))
                .foregroundStyle(textColor)
                .textFieldStyle(.roundedBorder)
                .focusEffectDisabled()
                .reviewInputOutline()
                .focused(fieldFocus, equals: field)
                .reviewMetadataFocus(.metadata(metadataField(field)), isFocused: fieldFocus.wrappedValue == field) {
                    iptcFocus.wrappedValue = nil
                    fieldFocus.wrappedValue = field
                }
        case .metadata:
            TextField(field.title, text: textBinding(field),
                      prompt: mixed ? Text("Multiple values") : nil)
                .foregroundStyle(textColor)
                .textFieldStyle(.roundedBorder)
                .focusEffectDisabled()
                .reviewInputOutline()
                .focused(fieldFocus, equals: field)
                .reviewMetadataFocus(.metadata(metadataField(field)), isFocused: fieldFocus.wrappedValue == field) {
                    iptcFocus.wrappedValue = nil
                    fieldFocus.wrappedValue = field
                }
        case .iptc(let iptc):
            if mixed { Text("Multiple values").font(.caption).foregroundStyle(.secondary) }
            IPTCFieldsEditor(value: {
                if case .shared(let value) = valueFor(.iptc($0)) { return value }
                return nil
            }, edit: { field, value in set(.iptc(field), value) }, focus: iptcFocus,
                             visibleField: iptc, showsFieldTitle: false, labelFont: SidebarTypography.item)
                .disclosureGroupStyle(InspectorDisclosureStyle(labelInset: 0, skipsHeaderFocus: true))
        case .capture:
            EmptyView()
        }
    }

    private func metadataField(_ field: InspectorField) -> InspectorMetadataField {
        guard case .metadata(let value) = field else { preconditionFailure("Only metadata controls register here") }
        return value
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
