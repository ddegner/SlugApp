import AppKit
import SwiftUI

@MainActor
enum ReviewTheme {
    static let toolbar = gray(0x23)
    static let sidebar = gray(0x1D)
    static let canvas = gray(0x12)
    static let divider = gray(0x2D)
    static let selectedTile = gray(0x23)
    static let brackets = gray(0xD0)
    static let zoom = gray(0x89)

    static func isDark(_ appearance: NSAppearance) -> Bool {
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    static func background(_ color: NSColor, in scheme: ColorScheme, light: some ShapeStyle) -> AnyShapeStyle {
        scheme == .dark ? AnyShapeStyle(Color(nsColor: color)) : AnyShapeStyle(light)
    }

    static func zoomTint(in scheme: ColorScheme) -> Color? {
        scheme == .dark ? Color(nsColor: zoom) : nil
    }

    private static func gray(_ value: UInt8) -> NSColor {
        let component = CGFloat(value) / 255
        return NSColor(srgbRed: component, green: component, blue: component, alpha: 1)
    }
}

struct ReviewToolbarTheme: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content
            .toolbar(removing: .title)
            .toolbarBackground(ReviewTheme.background(ReviewTheme.toolbar, in: colorScheme, light: .bar), for: .windowToolbar)
            .toolbarBackgroundVisibility(colorScheme == .dark ? .visible : .automatic, for: .windowToolbar)
    }
}

struct ReviewToolbarShadow: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if colorScheme == .dark {
            LinearGradient(colors: [.black.opacity(0.39), .clear], startPoint: .top, endPoint: .bottom)
                .frame(height: 9)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}
