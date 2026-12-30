import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct FolderSidebarIcon: View {
    let includesSubfolders: Bool
    var isHovered = false
    var sidebarFocused = false
    @Environment(\.appearsActive) private var appearsActive
    @State private var isPointerHovered = false
    private static let image = NSWorkspace.shared.icon(for: .folder)

    private var showsColor: Bool { appearsActive && (sidebarFocused || isHovered || isPointerHovered) }

    var body: some View {
        ZStack {
            if includesSubfolders {
                icon.offset(x: 2, y: -1.5)
                icon.offset(x: -2, y: 1.5)
            } else {
                icon
            }
        }
        .frame(width: 18, height: 18)
        .contentShape(Rectangle())
        .onHover { isPointerHovered = $0 }
        .accessibilityHidden(true)
    }

    private var icon: some View {
        let size: CGFloat = includesSubfolders ? 14 : 18
        return Image(nsImage: Self.image)
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
            .saturation(showsColor ? 1 : 0)
    }
}
