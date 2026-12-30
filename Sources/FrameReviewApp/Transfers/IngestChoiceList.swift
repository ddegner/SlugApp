import SwiftUI

/// Each column is one Tab stop, even while empty. Moving the cursor never changes a checkmark.
struct IngestChoiceList<Choice: Identifiable, Row: View>: View where Choice.ID == String {
    let section: IngestFocus
    let focus: FocusState<IngestFocus?>.Binding
    let choices: [Choice]
    @Binding var cursorID: String?
    let highlightedField: IngestStartField?
    let revealChoice: (String) -> Void
    let add: () -> Void
    let toggle: (Choice) -> Void
    var reorder: (([String], String?) -> Void)?
    @ViewBuilder let row: (Choice, Bool, @escaping () -> Void) -> Row

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let sources = section == .sources
        let title = sources ? "Sources" : "Destinations"
        let cursor = choices.firstIndex { $0.id == cursorID } ?? choices.startIndex
        let activeID = focus.wrappedValue == section && !choices.isEmpty ? choices[cursor].id : nil
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                IngestHeading(title)
                Spacer()
                PaneIconButton(title: sources ? "Add Folder…" : "Add Destination…", symbol: "plus") {
                    focus.wrappedValue = section
                    add()
                }
                .focusable(true)
            }
            .ingestStartTarget(sources ? .sources : .primaryDestination, highlighted: highlightedField)
            if choices.isEmpty {
                Text(sources ? "Connect a card or add a folder." : "Add a destination folder.")
                    .foregroundStyle(ReviewTheme.secondaryText(in: colorScheme))
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(choices) { choice in
                        row(choice, choice.id == activeID) {
                            cursorID = choice.id
                            focus.wrappedValue = section
                            toggle(choice)
                        }
                        .ingestStartTarget(sources ? .source(choice.id) : .destination(choice.id), highlighted: highlightedField)
                    }
                    .reorderable()
                }
                .reorderContainer(for: Choice.self, isEnabled: reorder != nil && choices.count > 1) { difference in
                    let target: String? = switch difference.destination.position {
                    case .before(let id): id
                    case .end: nil
                    }
                    reorder?(difference.sources, target)
                }
            }
        }
        .focusable(interactions: .edit)
        .focusEffectDisabled(!choices.isEmpty)
        .focused(focus, equals: section)
        .onKeyPress(keys: [.upArrow, .downArrow]) { press in
            guard !choices.isEmpty, press.modifiers.intersection([.shift, .command, .control, .option]).isEmpty else { return .ignored }
            let offset = press.key == .upArrow ? -1 : 1
            cursorID = choices[(cursor + offset + choices.count) % choices.count].id
            return .handled
        }
        .onKeyPress(.space, phases: .down) { press in
            guard press.modifiers.intersection([.shift, .command, .control, .option]).isEmpty else { return .ignored }
            if choices.isEmpty { add() }
            else {
                cursorID = choices[cursor].id
                toggle(choices[cursor])
            }
            return .handled
        }
        .onChange(of: activeID) { _, id in
            if let id { revealChoice(id) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Ingest \(title.lowercased())")
        .accessibilityHint(choices.isEmpty ? "Press Space to add a folder." : "Use the arrow keys to move and Space to check or uncheck a row.")
    }
}

enum IngestChoiceAccessibility {
    static func label(name: String, detail: String?) -> String {
        detail.map { "\(name), \($0)" } ?? name
    }

    static func hint(checked: Bool, isCursor: Bool) -> String {
        guard isCursor else { return "" }
        return "Current row. Press Space to \(checked ? "uncheck" : "check")."
    }
}

struct IngestChoiceRow<Actions: View, Feedback: View>: View {
    let path: String
    let name: String
    let symbol: String
    let detail: String?
    let checked: Bool
    let isCursor: Bool
    let toggle: () -> Void
    @ViewBuilder let actions: () -> Actions
    @ViewBuilder let feedback: () -> Feedback

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.reviewPalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Toggle(isOn: Binding(get: { checked }, set: { if $0 != checked { toggle() } })) {
                    HStack(spacing: 6) {
                        Image(systemName: symbol)
                            .frame(width: 17)
                            .foregroundStyle(palette.secondary)
                            .accessibilityHidden(true)
                        Text(verbatim: name)
                            .fontWeight(checked ? .semibold : .regular)
                            .foregroundStyle(palette.text(focused: isCursor))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 6)
                        if let detail {
                            Text(verbatim: detail)
                                .font(.caption)
                                .foregroundStyle(palette.secondary)
                                .fixedSize()
                        }
                    }
                    .contentShape(Rectangle())
                }
                .toggleStyle(.checkbox)
                .tint(Color(nsColor: .systemGray))
                .focusable(false)
                .accessibilityLabel(IngestChoiceAccessibility.label(name: name, detail: detail))
                .accessibilityHint(IngestChoiceAccessibility.hint(checked: checked, isCursor: isCursor))
                .help(path)
                actions()
            }
            .buttonStyle(.borderless)
            feedback()
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .background {
            if checked {
                RoundedRectangle(cornerRadius: 6).fill(
                    ReviewTheme.background(ReviewTheme.selectedTile, in: colorScheme, light: Color.primary.opacity(0.045))
                )
            }
        }
        .overlay {
            if isCursor && palette.active {
                RoundedRectangle(cornerRadius: 5)
                    .strokeBorder(Color.accentColor, lineWidth: 2)
                    .padding(1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}
