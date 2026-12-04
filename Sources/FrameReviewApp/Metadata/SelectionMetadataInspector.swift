import FrameReviewCore
import SwiftUI

struct SelectionMetadataInspector<Marks: View>: View {
    let workspace: Workspace
    let session: SelectionMetadataSession
    @Binding var layout: InspectorLayout
    var revealsCaption = false
    let fieldFocus: FocusState<InspectorField?>.Binding
    let iptcFocus: FocusState<IPTCEditTarget?>.Binding
    let marks: Marks
    let configure: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @State private var replacing: Set<InspectorField> = []

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 11) {
                    HStack {
                        Text("\(session.scope.count.formatted()) Photos Selected").font(SidebarTypography.sectionHeading)
                        Spacer()
                        Button("Choose metadata fields", systemImage: "pencil", action: configure)
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .focusable(false)
                    }
                    marks
                    if let source = session.pasteSourceName {
                        EditorialPasteBanner(source: source, discard: discard)
                    }
                    if let message = session.message {
                        Text(message).font(.callout).foregroundStyle(.secondary)
                            .accessibilityIdentifier("selection-metadata-message")
                    }
                    if let execution = session.execution, let result = execution.result, !result.isSuccessful {
                        BatchTemplateIssuesView(result: result)
                    }
                    Text("Metadata").font(SidebarTypography.sectionHeading)
                    fieldGrid(displayedLayout.metadataFields, collection: .metadata)
                    InspectorExtendedMetadata(isExpanded: Binding(
                        get: { layout.isExtendedMetadataExpanded },
                        set: { layout.setExtendedMetadataExpanded($0) }
                    )) {
                        fieldGrid(displayedLayout.extendedMetadataFields, collection: .extendedMetadata)
                    }
                    actions
                }
                .font(SidebarTypography.item)
                .padding(8)
                .environment(\.reviewMetadataFieldOrder, displayedLayout.visibleMetadataFields)
            }
        }
        .onChange(of: session.scope) { _, _ in replacing.removeAll() }
        .onChange(of: session.isDirty) { _, dirty in
            if !dirty { replacing.removeAll() }
        }
    }

    private var displayedLayout: InspectorLayout {
        var displayed = layout
        if revealsCaption { displayed.setShown(true, field: .metadata(.caption), section: .metadata) }
        return displayed
    }

    @ViewBuilder
    private var actions: some View {
        if session.isDirty || session.canRetry || session.message != nil {
            VStack(alignment: .leading, spacing: 4) {
                if session.hasInvalidKeywords {
                    Text("Check keyword quotes").font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    if session.canEdit || session.canSave {
                        Button("Save to \(session.scope.count.formatted()) Photos") {
                            workspace.saveSelectionMetadata(in: session.scope)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!session.canSave)
                        .accessibilityIdentifier("save-selection-metadata")
                        .help(workspace.shortcutHelp("Save the edited fields to the selected frames", for: .saveMetadata))
                    }
                    if session.canRetry {
                        Button("Retry") { workspace.retrySelectionMetadata(in: session.scope) }
                    } else if session.message != nil, !session.isSaving {
                        Button("Reload") { workspace.reloadSelectionMetadata(in: session.scope) }
                    }
                    if !session.isSaving, session.isDirty, session.pasteSourceName == nil {
                        Button("Discard", action: discard)
                    }
                    Spacer(minLength: 0)
                }
            }
            .controlSize(.small)
        }
    }

    private func discard() {
        workspace.discardSelectionMetadataEdits(in: session.scope)
        replacing.removeAll()
    }

    private var permitsReordering: Bool { !workspace.hasReviewModal && !workspace.isQuitting }

    private func fieldGrid(_ fields: [InspectorField], collection: InspectorFieldCollection) -> some View {
        InspectorFieldGrid(fields: fields.filter(\.isSelectionEditorialField), isEnabled: permitsReordering,
                           move: { fields, target in
            guard permitsReordering else { return }
            layout.moveFields(fields, before: target, in: collection)
        }) { field, title in
            fieldEditor(field, title: title)
        }
    }

    private func fieldEditor(_ field: InspectorField, title: InspectorFieldTitle) -> some View {
        let value = session.value(for: field)
        let mixed = value == .mixed
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                title
                if session.edits[field] == .clear {
                    Text("Will clear").font(.caption).foregroundStyle(.secondary)
                }
                if session.canEdit, workspace.activeTab?.canWrite == true {
                    Menu {
                        Button("Clear for Selected") {
                            workspace.resetSelectionMetadataField(field, in: session.scope)
                            set(field, nil)
                            replacing.remove(field)
                        }
                        Button("Reset Field") {
                            workspace.resetSelectionMetadataField(field, in: session.scope)
                            replacing.remove(field)
                        }
                        .disabled(session.edits[field] == nil && !replacing.contains(field)
                            && !(field == .metadata(.keywords) && session.keywordInput != nil))
                    } label: {
                        Image(systemName: "ellipsis").imageScale(.small)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .accessibilityLabel("\(field.title) actions")
                    .focusable(false)
                }
            }
            Group {
                if value == .failed {
                    Text("Unavailable").font(.callout).foregroundStyle(.secondary)
                } else if mixed && field.requiresSelectionReplacement && !replacing.contains(field) {
                    HStack {
                        Text("Multiple values").font(.callout).foregroundStyle(.secondary)
                        Spacer()
                        Button("Replace") { replacing.insert(field) }.controlSize(.small)
                    }
                } else {
                    editor(field, value: value, mixed: mixed)
                }
            }
            .disabled(!session.canEdit || workspace.activeTab?.canWrite != true)
        }
    }

    @ViewBuilder
    private func editor(_ field: InspectorField, value: SelectionMetadataFieldState, mixed: Bool) -> some View {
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
                if let keywordInput = session.keywordInput { return keywordInput }
                if case .shared(.list(let values)) = session.value(for: field) { return FlatKeywordInput.editorText(values) }
                return ""
            }, set: { input in
                workspace.editSelectionKeywords(input, in: session.scope)
            })
            TextField(field.title, text: binding, prompt: Text("Separate keywords with commas"))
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
                if case .shared(let value) = session.value(for: .iptc($0)) { return value }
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
        Binding(get: { text(session.value(for: field)) },
                set: { set(field, .text($0)) })
    }

    private func set(_ field: InspectorField, _ value: IPTCValue?) {
        workspace.editSelectionMetadata(field, value: value, in: session.scope)
    }

}

private extension InspectorField {
    var isSelectionEditorialField: Bool {
        switch self {
        case .capture, .metadata(.label): false
        case .metadata: true
        case .iptc(let field): field.group != .review
        }
    }

    var requiresSelectionReplacement: Bool {
        switch self {
        case .metadata(.keywords): true
        case .iptc(let field):
            switch field.kind {
            case .orderedList, .unorderedList, .orderedRecords, .unorderedRecords: true
            default: false
            }
        default: false
        }
    }
}

struct EditorialPasteBanner: View {
    let source: String
    let discard: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Replace Metadata").font(.callout.weight(.semibold))
            Text("From \(source). Empty source fields clear existing values.")
                .font(.caption).foregroundStyle(.secondary)
            Button("Discard Paste", action: discard).controlSize(.small)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("editorial-paste-preview")
    }
}
