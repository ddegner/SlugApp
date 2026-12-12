import SwiftUI

extension View {
    func transferField() -> some View {
        background(Color(nsColor: .textBackgroundColor).opacity(0.65), in: RoundedRectangle(cornerRadius: 9))
            .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(.primary.opacity(0.15), lineWidth: 1) }
    }
}

/// Keep the disclosure and the template menu separate so choosing a preset never opens the form.
struct TransferTemplatePicker: View {
    let action: String
    let symbol: String
    let detail: String
    let result: String
    @Binding var expanded: Bool
    let titles: [String]
    let selected: Int?
    let choose: (Int) -> Void
    @State private var hovering = false
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 0) {
            Button { expanded.toggle() } label: {
                HStack(spacing: 10) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .frame(width: 12).foregroundStyle(.secondary)
                    Image(systemName: symbol)
                        .font(.system(size: 21)).foregroundStyle(.cyan)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: detail).foregroundStyle(.secondary).font(.system(size: 12))
                        Text(verbatim: result.isEmpty ? "…" : result).font(.system(size: 14, weight: .semibold))
                    }
                    .lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 10)
                .frame(height: 56)
                .background(.primary.opacity(hovering ? 0.045 : 0))
                .contentShape(Rectangle())
            }
            .onHover { hovering = $0 }
            .buttonStyle(.plain)
            .focused($focused)
            .focusEffectDisabled()
            .keyboardShortcut("d", modifiers: [.shift, .command])
            .accessibilityLabel(expanded ? "Hide \(action) options" : "Show \(action) options")
            .accessibilityValue(detail + ", " + result)
            .help(detail + "\n" + result + "\n⇧⌘D")
            Divider().frame(height: 33)
            Menu {
                ForEach(titles.indices, id: \.self) { index in
                    Button {
                        choose(index)
                    } label: {
                        if index == selected {
                            Label(titles[index], systemImage: "checkmark")
                        } else {
                            Text(verbatim: titles[index])
                        }
                    }
                    .keyboardShortcut(shortcut(index))
                }
            } label: {
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 40, height: 52).contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width: 44)
            .disabled(titles.isEmpty)
            .accessibilityLabel("Choose \(action) template")
            .help("Choose \(action) template")
        }
        .transferField()
        .background {
            // SwiftUI menus only register their key equivalents while open.
            ForEach(titles.indices.prefix(5), id: \.self) { index in
                Button("") { choose(index) }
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
            if focused {
                RoundedRectangle(cornerRadius: 9).strokeBorder(Color.accentColor.opacity(0.8), lineWidth: 1.5)
                    .allowsHitTesting(false)
            }
        }
    }

    private func shortcut(_ index: Int) -> KeyboardShortcut? {
        guard index < 5 else { return nil }
        return KeyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .command)
    }
}

struct TransferNameField: View {
    let title: String
    @Binding var pattern: String
    let choices: [String]
    @State private var selection: TextSelection?
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 9) {
            HStack(spacing: 4) {
                TextField(title, text: $pattern, selection: $selection)
                    .textFieldStyle(.plain)
                    .focused($focused)
                    .autocorrectionDisabled()
                Menu {
                    ForEach(choices, id: \.self) { option in
                        Button(option) {
                            selection = nil
                            pattern = option
                        }
                    }
                    Divider()
                    Button("New \(title)…") {
                        selection = nil
                        pattern = ""
                        focused = true
                    }
                } label: {
                    Image(systemName: "chevron.up.chevron.down").frame(width: 24, height: 28)
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width: 27)
                .accessibilityLabel("Choose \(title)")
            }
            .frame(height: 34)
            .padding(.leading, 10).padding(.trailing, 4)
            .transferField()
            Menu {
                Button("Slug") { insert("{slug}") }
                Button("Date") { insert("{date}") }
            } label: {
                Image(systemName: "curlybraces").frame(width: 20)
            }
            .menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("Insert variable")
            .help("Insert a variable into the \(title.lowercased())")
        }
    }

    private func insert(_ value: String) {
        var text = pattern
        var range = text.endIndex..<text.endIndex
        if focused, let selection, case .selection(let selected) = selection.indices,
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
