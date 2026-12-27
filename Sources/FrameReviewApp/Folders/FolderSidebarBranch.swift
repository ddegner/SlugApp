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

struct FolderSidebarBranch<RowContent: View>: View {
    let node: FolderSidebarNode
    let source: AnyHashable
    let observesListings: Bool
    var needsInitialAccess = false
    let rowID: (FolderReference) -> FolderSidebarView.RowID
    let expand: (FolderSidebarNode, Bool) -> Void
    let observe: (FolderSidebarNode) async -> Void
    @ViewBuilder let row: (FolderSidebarNode) -> RowContent

    var body: some View {
        let id = rowID(node.reference)
        Group {
            if node.children.isEmpty && !needsInitialAccess {
                row(node)
            } else {
                DisclosureGroup(isExpanded: Binding(
                    get: { node.isExpanded }, set: { expand(node, $0) }
                )) {
                    if node.isExpanded {
                        ForEach(node.children) { child in
                            FolderSidebarBranch(node: child, source: source, observesListings: observesListings, rowID: rowID,
                                                expand: expand, observe: observe, row: row)
                        }
                    }
                } label: {
                    row(node)
                }
            }
        }
        .modifier(FolderSidebarRowStyle(row: id))
        .tag(id)
        .task(id: Request(source: source, isVisible: observesListings)) {
            if observesListings && !needsInitialAccess { await observe(node) }
            else { node.clearAuthorization() }
        }
    }

    private struct Request: Hashable {
        let source: AnyHashable
        let isVisible: Bool
    }
}
