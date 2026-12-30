import SwiftUI

extension View {
    func transferField() -> some View { modifier(TransferFieldSurface()) }
}

private struct TransferFieldSurface: ViewModifier {
    @Environment(\.reviewPalette) private var palette

    func body(content: Content) -> some View {
        content.background(palette.input, in: RoundedRectangle(cornerRadius: 9))
            .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(palette.edge, lineWidth: 1) }
    }
}

/// An exact match is checked in the menu. Only a changed or new template needs a save button.
@MainActor
struct TransferTemplateChoices<Template: Equatable> {
    let values: [Template]
    let selectedIndex: Int?
    let saveTitle: LocalizedStringKey?

    init(_ draft: RenameDraft, saved: [RenameTemplate]?) where Template == RenameTemplate {
        self.init(draft.renameTemplates(saved ?? []), current: draft.renameTemplate) { $0.pattern == $1.pattern }
    }

    init(_ draft: CopyDraft, saved: [CopyPhotoPreset]?) where Template == CopyPhotoOptions {
        self.init(draft.copyTemplates(saved ?? []), current: draft.copyOptions) { $0.sameDestination(as: $1) }
    }

    private init(_ values: [Template], current: Template, matches: (Template, Template) -> Bool) {
        self.values = values
        selectedIndex = values.firstIndex(of: current)
        if selectedIndex != nil {
            saveTitle = nil
        } else {
            saveTitle = values.contains { matches($0, current) } ? "Update Template" : "Save Template"
        }
    }
}

/// Copy and Rename recall the entire template while editing a single pattern.
struct TransferNameField<Template: Equatable>: View {
    let title: String
    @Binding var pattern: String
    let templates: TransferTemplateChoices<Template>
    let templateName: (Template) -> String
    let choose: (Template) -> Void
    var filename = false
    @State private var selection: TextSelection?
    @FocusState private var focused: Bool
    @Environment(\.appearsActive) private var appearsActive

    private var templateMenu: some View {
        Menu {
            ForEach(templates.values.enumerated(), id: \.offset) { index, template in
                let name = templateName(template)
                Button {
                    selection = nil
                    choose(template)
                } label: {
                    if index == templates.selectedIndex {
                        Label(name, systemImage: "checkmark")
                    } else {
                        Text(verbatim: name)
                    }
                }
                .keyboardShortcut(shortcut(index))
            }
        } label: {
            Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 12, weight: .semibold))
                .frame(width: 25, height: 28).contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width: 28)
        .disabled(templates.values.isEmpty)
        .accessibilityLabel("Choose \(filename ? "rename" : "copy") template")
        .help("Choose \(filename ? "rename" : "copy") template")
    }

    var body: some View {
        if filename {
            HStack {
                Text("Filename")
                Spacer()
                variables
            }
            editor
        } else {
            HStack(spacing: 9) {
                editor
                variables
            }
            .onAppear { focused = true }
        }
    }

    private var variables: some View {
        Menu {
            Button("Date") { insert("{date}") }
            if filename {
                Button("Original Name") { insert("{original}") }
                Button("Sequence") { insert("{sequence}") }
            }
            Button("Slug") { insert("{slug}") }
        } label: {
            if filename { Text("Variables") }
            else { Image(systemName: "curlybraces").frame(width: 20) }
        }
        .menuIndicator(filename ? .visible : .hidden)
        .fixedSize()
        .accessibilityLabel("Insert variable")
    }

    private var editor: some View {
        HStack(spacing: 4) {
            TextField(title, text: $pattern, selection: $selection)
                .font(filename ? .body.monospaced() : .body)
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
                .focused($focused)
            templateMenu
        }
        .frame(height: 34)
        .padding(.leading, 10)
        .padding(.trailing, 4)
        .transferField()
        .background {
            // SwiftUI menus only register their key equivalents while open.
            ForEach(templates.values.prefix(5).enumerated(), id: \.offset) { index, template in
                Button("") {
                    selection = nil
                    choose(template)
                }
                    .keyboardShortcut(shortcut(index))
                    .buttonStyle(.plain)
                    .focusable(false)
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
                    .frame(width: 0, height: 0)
                    .clipped()
            }
        }
        .overlay {
            if focused && appearsActive {
                RoundedRectangle(cornerRadius: 9).strokeBorder(Color.accentColor.opacity(0.8), lineWidth: 1.5)
                    .allowsHitTesting(false)
            }
        }
    }

    private func shortcut(_ index: Int) -> KeyboardShortcut? {
        guard index < 5 else { return nil }
        return KeyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .command)
    }

    private func insert(_ value: String) {
        var text = pattern
        var range = text.endIndex..<text.endIndex
        if let selection, case .selection(let selected) = selection.indices,
           selected.upperBound <= text.endIndex {
            range = selected
        }
        let offset = text.distance(from: text.startIndex, to: range.lowerBound)
        text.replaceSubrange(range, with: value)
        let caret = text.index(text.startIndex, offsetBy: offset + value.count)
        pattern = text
        focused = true
        selection = TextSelection(insertionPoint: caret)
    }
}
