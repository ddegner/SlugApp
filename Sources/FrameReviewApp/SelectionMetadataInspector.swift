import FrameReviewCore
import SwiftUI

struct SelectionMetadataInspector: View {
    let workspace: Workspace
    let session: SelectionMetadataSession
    let fields: [InspectorField]
    let fieldFocus: FocusState<InspectorField?>.Binding
    let iptcFocus: FocusState<IPTCEditTarget?>.Binding
    let configure: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @State private var replacing: Set<InspectorField> = []

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 11) {
                    HStack {
                        Text("Edit Metadata").font(SidebarTypography.sectionHeading)
                        Spacer()
                        Button("Choose metadata fields", systemImage: "pencil", action: configure)
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                    }
                    if let source = session.pasteSourceName {
                        EditorialPasteBanner(source: source, discard: discard)
                    }
                    if let message = session.message {
                        Text(message).font(.callout).foregroundStyle(.secondary)
                            .accessibilityIdentifier("selection-metadata-message")
                    }
                    if session.canDiscardPreviousDraft {
                        Button("Discard Previous Draft", role: .destructive) {
                            workspace.discardPreviousSelectionMetadataEdits(in: session.scope)
                        }
                        .controlSize(.small)
                    }
                    if let execution = session.execution, let result = execution.result, !result.isSuccessful {
                        BatchTemplateIssuesView(result: result)
                    }
                    if !session.isLoading {
                        ForEach(fields.filter(\.isSelectionEditorialField)) { field in
                            fieldEditor(field)
                        }
                    }
                }
                .font(SidebarTypography.item)
                .padding(8)
            }
            Divider()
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
                    if session.isSaving {
                        ProgressView().controlSize(.small)
                            .accessibilityLabel("Applying metadata")
                    } else if session.isLoading {
                        ProgressView().controlSize(.small)
                            .accessibilityLabel("Reading metadata")
                    } else if session.canRetry {
                        Button("Retry") { workspace.retrySelectionMetadata(in: session.scope) }
                    } else if session.message != nil {
                        Button("Reload") { workspace.reloadSelectionMetadata(in: session.scope) }
                    }
                    if !session.isSaving, session.isDirty, session.pasteSourceName == nil {
                        Button("Discard", action: discard)
                    }
                    Spacer(minLength: 0)
                }
            }
            .controlSize(.small)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
        }
        .onChange(of: session.isDirty) { _, dirty in
            if !dirty { replacing.removeAll() }
        }
    }

    private func discard() {
        workspace.discardSelectionMetadataEdits(in: session.scope)
        replacing.removeAll()
    }

    private func fieldEditor(_ field: InspectorField) -> some View {
        let value = session.value(for: field)
        let mixed = value == .mixed
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Text(field.title)
                Spacer()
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
                }
            }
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

    @ViewBuilder
    private func editor(_ field: InspectorField, value: SelectionMetadataFieldState, mixed: Bool) -> some View {
        let textColor = ReviewTheme.text(in: colorScheme, selected: fieldFocus.wrappedValue == field)
        switch field {
        case .metadata(.caption):
            ZStack(alignment: .topLeading) {
                if mixed {
                    Text("Multiple values").font(.callout).foregroundStyle(.secondary)
                        .padding(.leading, 8).padding(.top, 6).allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                TextEditor(text: textBinding(field))
                    .foregroundStyle(textColor)
                    .scrollContentBackground(.hidden)
                    .frame(height: 54)
                    .metadataProofreading(.spellingAndGrammar, text: text(value))
                    .padding(3)
                    .accessibilityLabel("Caption")
                    .accessibilityValue(mixed ? "Multiple values" : text(value))
                    .accessibilityIdentifier("selection-caption")
                    .focused(fieldFocus, equals: field)
            }
            .background(.background, in: RoundedRectangle(cornerRadius: 6))
            .reviewInputOutline(light: .quaternary)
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
                .reviewInputOutline()
                .focused(fieldFocus, equals: field)
        case .metadata:
            TextField(field.title, text: textBinding(field),
                      prompt: mixed ? Text("Multiple values") : nil)
                .foregroundStyle(textColor)
                .textFieldStyle(.roundedBorder)
                .reviewInputOutline()
                .focused(fieldFocus, equals: field)
        case .iptc(let iptc):
            if mixed { Text("Multiple values").font(.caption).foregroundStyle(.secondary) }
            IPTCFieldsEditor(value: {
                if case .shared(let value) = session.value(for: .iptc($0)) { return value }
                return nil
            }, edit: { field, value in set(.iptc(field), value) }, focus: iptcFocus,
                             visibleField: iptc, showsFieldTitle: false, labelFont: SidebarTypography.item)
        case .capture:
            EmptyView()
        }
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
