import AppKit
import SwiftUI

/// The browser owns the open folder. Each window has its own keyboard position.
struct FolderSidebarHighlights: Equatable {
    var opened: FolderSidebarView.RowID?
    var selection: FolderSidebarView.RowID?
    var hasFocus = false

    var keyboard: FolderSidebarView.RowID? { hasFocus ? selection : nil }

    func background(for row: FolderSidebarView.RowID) -> Color {
        if row == keyboard { return Color(nsColor: .selectedContentBackgroundColor) }
        if row == opened { return Color(nsColor: .unemphasizedSelectedContentBackgroundColor) }
        return .clear
    }
}

extension EnvironmentValues {
    @Entry var folderSidebarHighlights = FolderSidebarHighlights()
}

struct FolderSidebarRowStyle: ViewModifier {
    let row: FolderSidebarView.RowID
    @Environment(\.folderSidebarHighlights) private var highlights
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content
            .foregroundStyle(row == highlights.keyboard ? Color(nsColor: .alternateSelectedControlTextColor)
                : ReviewTheme.text(in: colorScheme, selected: row == highlights.opened))
            .listRowBackground(
                RoundedRectangle(cornerRadius: 7)
                    .fill(highlights.background(for: row))
                    .padding(.horizontal, 4).padding(.vertical, 1)
            )
    }
}

/// The native outline owns indentation, disclosure controls and row selection for every source.
struct FolderSidebarBranch<Node: Identifiable, RowContent: View>: View {
    let node: Node
    let rowID: (Node) -> FolderSidebarView.RowID
    let children: (Node) -> [Node]
    let disclosure: (Node) -> Binding<Bool>?
    let request: (Node) -> AnyHashable?
    let observe: @MainActor (Node) async -> Void
    @ViewBuilder let row: (Node) -> RowContent

    var body: some View {
        let id = rowID(node)
        Group {
            if let expanded = disclosure(node) {
                DisclosureGroup(isExpanded: expanded) {
                    if expanded.wrappedValue {
                        ForEach(children(node)) { child in
                            FolderSidebarBranch(node: child, rowID: rowID, children: children, disclosure: disclosure,
                                                request: request, observe: observe, row: row)
                        }
                    }
                } label: {
                    row(node)
                }
            } else {
                row(node)
            }
        }
        .modifier(FolderSidebarRowStyle(row: id))
        .tag(id)
        .task(id: request(node)) { await observe(node) }
    }
}
