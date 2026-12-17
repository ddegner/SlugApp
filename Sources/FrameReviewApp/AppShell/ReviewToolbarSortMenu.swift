import SwiftUI

struct ReviewToolbarSortMenu: View {
    let workspace: Workspace
    let tab: ReviewTab?
    let surfaceMode: ReviewMode

    var body: some View {
        Menu {
            ForEach(workspace.sortMenuGroups, id: \.first?.id) { group in
                Section {
                    ForEach(group) { choice in
                        sortChoice(choice)
                    }
                }
            }
        } label: {
            ReviewToolbarLabel("Sort", systemImage: "arrow.up.and.down.text.horizontal")
        }
        .menuIndicator(.hidden)
        .modifier(ReviewToolbarMenuAppearance())
        .accessibilityLabel("Sort")
        .accessibilityValue(activeOrder ?? "")
        .help(activeOrder.map { "Sort by \($0)" } ?? "Sort photos")
    }

    private var activeOrder: String? {
        tab.map {
            let title = workspace.reviewSortTitle(for: $0)
            return $0.reverse ? "\(title), reversed" : title
        }
    }

    @ViewBuilder
    private func sortChoice(_ choice: ReviewSortMenuChoice) -> some View {
        if let command = choice.command {
            let action = workspace.reviewCommandAction(command, surfaceMode: surfaceMode)
            Group {
                if choice.isChecked(in: tab) != nil {
                    Toggle(choice.title, isOn: Binding(get: { action.isChecked }, set: { _ in action.perform() }))
                } else {
                    Button(choice.title, action: action.perform)
                }
            }
            .keyboardShortcut(workspace.shortcutLibrary.binding(for: command)?.swiftUIShortcut)
            .disabled(!action.isEnabled)
            .help(action.disabledReason ?? choice.title)
            .accessibilityHint(action.disabledReason ?? "")
        } else if let tab, let preset = choice.preset {
            let action = workspace.customSortAction(preset, in: tab)
            Toggle(choice.title, isOn: Binding(get: { action.isChecked }, set: { _ in action.perform() }))
                .disabled(!action.isEnabled)
                .help(action.disabledReason ?? choice.title)
                .accessibilityHint(action.disabledReason ?? "")
        }
    }
}
