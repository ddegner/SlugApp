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
    var remote: ServerReview? = nil
    var remoteKeys = [String]()
    @ViewBuilder let status: () -> Status
    @State private var replacing: Set<InspectorField> = []
    @State private var retainedRows: Set<InspectorField> = []
    @FocusState private var applyFocused: Bool
    @Environment(\.reviewPaneIsVisible) private var isVisible

    private var windowRole: ReviewWindow { mode.window }

    var body: some View {
        let available = draft.availableFields
        VStack(spacing: 0) {
            header(available.intersection(layout.visibleMetadataFields(includingExtended: true)))
            if !draft.isPaste && (remote == nil || remote?.supportsBatchTemplates == true && remote?.writable == true) {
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
                                            editorialOnly: true, checkedFields: draft.checked.union(retainedRows),
                                            isPaste: draft.isPaste,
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
        .onExitCommand {
            guard let window = workspace.windowRouter.window(for: windowRole), window.isKeyWindow else { return }
            workspace.focusCoordinator(for: windowRole).handleMetadataEscape(
                in: window, repeating: NSApp.currentEvent?.isARepeat == true
            )
        }
        .onChange(of: ObjectIdentifier(draft)) { replacing.removeAll() }
        .onChange(of: extendedMetadataExpanded) { retainedRows.removeAll() }
        .task(id: isVisible) {
            guard draft.isPaste, isVisible else { return }
            let focus = workspace.focusCoordinator(for: windowRole)
            guard focus.pendingPasteApply === draft else { return }
            focus.pendingPasteApply = nil
            if canEdit && apply.isEnabled { applyFocused = true }
        }
    }

    private func header(_ available: Set<InspectorField>) -> some View {
        let allChecked = !draft.checked.isEmpty && available.isSubset(of: draft.checked)
        return HStack(spacing: 4) {
            if draft.isPaste {
                ControlGroup {
                    Button("Check All", systemImage: "checkmark.square") {
                        retainedRows.removeAll()
                        draft.setAll(true, within: available)
                        focusAfterChoice()
                    }
                    .help("Check all fields, including empty fields that will clear existing values")
                    .disabled(available.isEmpty)
                    Button("Check Populated Fields", systemImage: "checklist") {
                        retainedRows.removeAll()
                        draft.checkPopulated(within: available)
                        focusAfterChoice()
                    }
                    .help("Check only fields with values, including Extended Metadata")
                    .disabled(available.isEmpty)
                    Button("Uncheck All", systemImage: "square") {
                        retainedRows.removeAll()
                        draft.setAll(false)
                    }
                    .help("Uncheck all fields and keep the proposed values")
                    .disabled(draft.checked.isEmpty)
                }
                .labelStyle(.iconOnly)
                .controlSize(.small)
                .disabled(!canEdit)
                .fixedSize()
                Spacer()
            } else {
                Text("Metadata").font(SidebarTypography.sectionHeading)
                Spacer()
                Button(allChecked ? "Uncheck All" : "Check All") {
                    draft.setAll(!allChecked, within: available)
                }
                .font(.caption)
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .disabled(!canEdit || (available.isEmpty && draft.checked.isEmpty))
                .help("Toggle the fields you edited for this selection")
            }
            InspectorEditButton(title: "Choose fields for Metadata", action: configure)
                .focusable(false)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 2)
    }

    // Only explicit choices move focus. Typing can also check a field and must keep its insertion point.
    private func focusAfterChoice() {
        guard draft.isPaste, canEdit, draft.canApply, !workspace.needsHiddenReview(draft) else { return }
        applyFocused = true
    }

    private func row(_ field: InspectorField, title: InspectorFieldTitle, available: Bool) -> some View {
        let checked = draft.checked.contains(field)
        let dimmed = !checked && available
        let mutedPaste = dimmed && draft.isPaste
        let value = value(for: field)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Toggle(field.title, isOn: Binding(get: { draft.checked.contains(field) }, set: {
                    // Keep an individually unchecked row in place for correction or rechecking.
                    if draft.isPaste && !extendedMetadataExpanded && !$0 { retainedRows.insert(field) }
                    draft.setChecked($0, for: field)
                    if NSApp.currentEvent?.type != .keyDown { focusAfterChoice() }
                }))
                    .labelsHidden()
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .accessibilityLabel(field.title)
                    .focusable(true)
                    .accessibilityIdentifier("include-metadata-\(field.title)")
                    .disabled(!canEdit || !available)
                title.foregroundStyle(dimmed ? .secondary : .primary)
                if checked && value == .empty {
                    Text("Will clear").font(.caption).foregroundStyle(.orange)
                }
                if !draft.isPaste && canEdit { fieldMenu(field) }
            }
            editor(field, value: value)
                .disabled(!canEdit)
                .opacity(dimmed ? 0.55 : 1)
                .background(.gray.opacity(mutedPaste ? 0.22 : 0), in: RoundedRectangle(cornerRadius: 6))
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
        if let remote { return remote.value(for: field, keys: remoteKeys) }
        return session?.value(for: field) ?? draft.value(for: field)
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
                else if remote != nil { draft.reset(field) }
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
            let proposed = value.nonemptyEdit.map(SelectionMetadataFieldState.shared) ?? .empty
            guard proposed != self.value(for: field) else { return }
        }
        if let remote { remote.editFromDetails(field, value: value, keys: remoteKeys, mode: mode) }
        else if let session { workspace.editSelectionMetadata(field, value: value, in: session.scope) }
        else { draft.edit(field, value: value) }
    }

    private func editKeywords(_ text: String) {
        if let remote { remote.editFromDetails(.metadata(.keywords), value: .text(text), keys: remoteKeys, mode: mode) }
        else if let session { workspace.editSelectionKeywords(text, in: session.scope) }
        else { draft.editKeywords(text) }
    }

    private var footer: some View {
        let canApply = canEdit && apply.isEnabled
        let clears = draft.checked.count { value(for: $0) == .empty }
        let count = session?.scope.count ?? max(1, remoteKeys.count)
        let applyTitle = draft.isPaste || count == 1 ? "Apply" : "Apply to \(count.formatted()) Photos"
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
            Button(applyTitle, action: applyFields)
                .buttonStyle(.borderedProminent)
                .focusable(true)
                .focused($applyFocused)
                .onKeyPress(phases: [.down, .repeat]) { press in
                    guard draft.isPaste, canApply, let chord = ShortcutChord(keyPress: press) else { return .ignored }
                    if chord == ShortcutChord(key: "return") || chord == workspace.shortcutLibrary.binding(for: .saveMetadata) {
                        if press.phase == .down { applyFields() }
                        return .handled
                    }
                    return .ignored
                }
                .disabled(!canApply)
                .accessibilityHint(apply.disabledReason ?? "")
                .help(apply.disabledReason ?? workspace.shortcutHelp(
                    count == 1 ? "Apply checked fields to this photo" : "Apply checked fields to \(count.formatted()) photos",
                    for: .saveMetadata))
        }
        .controlSize(.small)
        .padding(8)
    }

    private func applyFields() {
        if draft.isPaste && applyFocused { workspace.focusPhoto(in: windowRole) }
        apply.perform()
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
