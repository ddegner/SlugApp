import AppKit
import SwiftUI

/// Window activity changes the surrounding UI only. Keep image layers at full opacity.
struct ReviewWindowContrast: Equatable {
    let controls: Double
    let indicators: Double

    init(active: Bool, increased: Bool) {
        controls = active ? 1 : (increased ? 0.88 : 0.70)
        indicators = active ? 1 : (increased ? 0.85 : 0.55)
    }
}

extension EnvironmentValues {
    var reviewWindowContrast: ReviewWindowContrast {
        ReviewWindowContrast(active: appearsActive, increased: colorSchemeContrast == .increased)
    }
}

private struct ReviewWindowControl: ViewModifier {
    @Environment(\.reviewWindowContrast) private var contrast

    func body(content: Content) -> some View {
        content.opacity(contrast.controls)
    }
}

extension View {
    func reviewWindowControl() -> some View { modifier(ReviewWindowControl()) }
}

@MainActor
enum ReviewTheme {
    static let toolbar = gray(0x23)
    static let sidebar = gray(0x1D)
    static let canvas = gray(0x12)
    static let divider = gray(0x2D)
    static let inputBackground = gray(0x17)
    static let inputBorder = gray(0x3B)
    static let selectedTile = gray(0x23)
    static let brackets = gray(0xD0)
    static let lightModeSheetBrackets = gray(0x40)
    static let zoom = gray(0x89)
    static let inactiveText = gray(0xC8)
    static let activeText = gray(0xF8)
    private static let subduedText = gray(0x8E)

    static func isDark(_ appearance: NSAppearance) -> Bool {
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    static func photoCorners(dark: Bool, increasedContrast: Bool) -> (color: NSColor, width: CGFloat) {
        if increasedContrast { return (dark ? .white : .black, 3) }
        return (dark ? brackets : lightModeSheetBrackets, 2)
    }

    static func background(_ color: NSColor, in scheme: ColorScheme, light: some ShapeStyle) -> AnyShapeStyle {
        scheme == .dark ? AnyShapeStyle(Color(nsColor: color)) : AnyShapeStyle(light)
    }

    static func sidebarBackground(in scheme: ColorScheme) -> AnyShapeStyle {
        background(sidebar, in: scheme, light: .regularMaterial)
    }

    static func zoomTint(in scheme: ColorScheme) -> Color? {
        scheme == .dark ? Color(nsColor: zoom) : nil
    }

    static func text(in scheme: ColorScheme, selected: Bool = false) -> Color {
        scheme == .dark ? Color(nsColor: selected ? activeText : inactiveText) : .primary
    }

    static func secondaryText(in scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(nsColor: subduedText) : .secondary
    }

    private static func gray(_ value: UInt8) -> NSColor {
        let component = CGFloat(value) / 255
        return NSColor(srgbRed: component, green: component, blue: component, alpha: 1)
    }
}

struct ReviewSubsectionHeading: View {
    let title: LocalizedStringKey

    init(_ title: LocalizedStringKey) { self.title = title }

    var body: some View {
        Text(title)
            .font(.callout)
            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
    }
}

@MainActor
enum ReviewPasteboard {
    static var destination: NSPasteboard {
        #if FRAME_REVIEW_UI_TEST_HOST
        ProcessInfo.processInfo.environment["FRAME_REVIEW_UI_PASTEBOARD"]
            .map { NSPasteboard(name: .init($0)) } ?? .general
        #else
        NSPasteboard.general
        #endif
    }

    @discardableResult static func copy(_ text: String, to board: NSPasteboard = destination) -> Bool {
        board.clearContents()
        return board.setString(text, forType: .string)
    }
}

extension View {
    func reviewInputOutline(light: some ShapeStyle = Color.clear) -> some View {
        modifier(ReviewInputOutline(light: AnyShapeStyle(light)))
    }
}

private struct ReviewInputOutline: ViewModifier {
    let light: AnyShapeStyle
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content.overlay {
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(ReviewTheme.background(ReviewTheme.inputBorder, in: colorScheme, light: light))
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

struct ReviewToolbarTheme: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    var hideTitle = true
    var hideBackground = false

    func body(content: Content) -> some View {
        Group {
            if hideTitle {
                content.toolbar(removing: .title)
            } else {
                content
            }
        }
        .toolbarBackground(ReviewTheme.background(ReviewTheme.toolbar, in: colorScheme, light: .bar), for: .windowToolbar)
        .toolbarBackgroundVisibility(hideBackground ? .hidden : colorScheme == .dark ? .visible : .automatic, for: .windowToolbar)
    }
}

struct ReviewToolbarShadow: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if colorScheme == .dark {
            LinearGradient(colors: [.black.opacity(0.24), .clear], startPoint: .top, endPoint: .bottom)
                .frame(height: 6)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}
