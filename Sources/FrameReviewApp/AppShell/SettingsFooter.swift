import SwiftUI

/// Keep actions available while scrolling the fields or commands above them.
struct SettingsFooter<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        HStack(spacing: 8, content: content)
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            .overlay(alignment: .top) { Divider() }
    }
}
