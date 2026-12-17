import SwiftUI

struct FolderSidebarBranch<RowContent: View>: View {
    let node: FolderSidebarNode
    let source: AnyHashable
    let observesListings: Bool
    var needsInitialAccess = false
    let selected: FolderSidebarView.RowID?
    let listFocused: Bool
    let rowID: (FolderReference) -> FolderSidebarView.RowID
    let expand: (FolderSidebarNode, Bool) -> Void
    let observe: (FolderSidebarNode) async -> Void
    @ViewBuilder let row: (FolderSidebarNode) -> RowContent
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Group {
            if node.children.isEmpty && !needsInitialAccess {
                row(node)
            } else {
                DisclosureGroup(isExpanded: Binding(
                    get: { node.isExpanded }, set: { expand(node, $0) }
                )) {
                    if node.isExpanded {
                        ForEach(node.children) { child in
                            FolderSidebarBranch(node: child, source: source, observesListings: observesListings,
                                                selected: selected, listFocused: listFocused, rowID: rowID,
                                                expand: expand, observe: observe, row: row)
                        }
                    }
                } label: {
                    row(node)
                }
            }
        }
        .foregroundStyle(ReviewTheme.text(in: colorScheme, selected: selected == rowID(node.reference)))
        .tag(rowID(node.reference))
        .listRowBackground(
            RoundedRectangle(cornerRadius: 7)
                .fill(Color.primary.opacity(selected == rowID(node.reference) ? (listFocused ? 0.17 : 0.10) : 0))
                .padding(.horizontal, 4).padding(.vertical, 1)
        )
        .task(id: Request(source: source, isVisible: observesListings)) {
            if observesListings && !needsInitialAccess { await observe(node) }
        }
    }

    private struct Request: Hashable {
        let source: AnyHashable
        let isVisible: Bool
    }
}
