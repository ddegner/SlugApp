import SwiftUI

struct PreviewFilmstripFocus: ViewModifier {
    let focus: () -> Void
    @Environment(\.reviewFocusCoordinator) private var coordinator
    @Environment(\.reviewPaneIsVisible) private var isVisible
    @State private var owner = UUID()

    func body(content: Content) -> some View {
        content
            .background {
                ReviewNativeFocusAttachment(includesTextEditors: false) { [weak coordinator] control in
                    coordinator?.attachPhotoNavigation(control, owner: owner)
                }
                .allowsHitTesting(false).accessibilityHidden(true)
            }
            .onChange(of: isVisible, initial: true) { _, visible in
                coordinator?.registerPhotoNavigation(owner: owner, isVisible: visible, focus: focus)
            }
            .onDisappear { coordinator?.unregisterPhotoNavigation(owner: owner) }
    }
}
