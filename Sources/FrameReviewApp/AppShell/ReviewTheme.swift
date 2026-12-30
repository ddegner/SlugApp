import AppKit
import SwiftUI

extension Color {
    /// Keep small warnings legible on light surfaces. Label swatches use their original colors.
    static let reviewWarning = Color(nsColor: NSColor(name: nil) { appearance in
        if appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua { return .systemYellow }
        return NSColor(srgbRed: 0.52, green: 0.34, blue: 0.02, alpha: 1)
    })
}

/// Window activity changes the surrounding UI only. Keep image layers at full opacity.
struct ReviewWindowContrast: Equatable {
    let windowActive: Bool
    let increased: Bool
    let controls: Double
    let indicators: Double

    init(active: Bool, increased: Bool, subdued: Bool = false) {
        windowActive = active
        self.increased = increased
        controls = active && !subdued ? 1 : (increased ? 0.90 : 0.78)
        indicators = active && !subdued ? 1 : (increased ? 0.85 : 0.55)
    }
}

extension EnvironmentValues {
    // Folders can soften the grid's marks without deactivating the window or its canvas.
    @Entry var reviewPhotosSubdued = false

    var reviewWindowContrast: ReviewWindowContrast {
        ReviewWindowContrast(active: appearsActive, increased: colorSchemeContrast == .increased, subdued: reviewPhotosSubdued)
    }

    var reviewPalette: ReviewPalette {
        ReviewPalette(dark: colorScheme == .dark, active: appearsActive, increased: colorSchemeContrast == .increased)
    }
}

/// Window and panel colors only. Photographs, preview mattes and print paper have their own backing.
struct ReviewPalette: Equatable {
    let dark: Bool
    let active: Bool
    let increased: Bool

    @MainActor var sheet: NSColor {
        if dark { return ReviewTheme.contactSheet }
        return active ? .white : ReviewTheme.gray(increased ? 0xED : 0xE6)
    }

    @MainActor var preview: NSColor {
        dark ? ReviewTheme.canvas : sheet
    }

    @MainActor private func tone(_ light: UInt8, _ dark: UInt8) -> Color {
        Color(nsColor: ReviewTheme.gray(self.dark ? dark : light))
    }

    @MainActor var primary: Color {
        if increased { return .primary }
        return active ? .primary : tone(0x53, 0x9C)
    }

    @MainActor var secondary: Color {
        if increased { return tone(0x41, 0xBD) }
        return active ? tone(0x5D, 0xA6) : tone(0x5C, 0x93)
    }

    @MainActor var panel: Color {
        if dark { return Color(nsColor: ReviewTheme.sidebar) }
        return Color(nsColor: ReviewTheme.gray(active ? 0xF2 : (increased ? 0xE1 : 0xDA)))
    }

    @MainActor var sidebar: AnyShapeStyle {
        if dark { return AnyShapeStyle(panel) }
        let top = Color(nsColor: ReviewTheme.gray(active ? 0xF6 : (increased ? 0xE5 : 0xDF)))
        return AnyShapeStyle(LinearGradient(colors: [top, panel], startPoint: .top, endPoint: .bottom))
    }

    @MainActor var toolbar: Color {
        if dark { return Color(nsColor: ReviewTheme.toolbar) }
        return Color(nsColor: ReviewTheme.gray(active ? 0xEC : (increased ? 0xDC : 0xD7)))
    }

    @MainActor var toolbarText: Color {
        if dark && active && !increased { return Color(nsColor: ReviewTheme.inactiveText) }
        return secondary
    }

    @MainActor var input: Color {
        dark ? Color(nsColor: ReviewTheme.inputBackground) : Color(nsColor: sheet)
    }

    @MainActor func text(focused: Bool) -> Color {
        active && focused ? primary : secondary
    }

    func selection(focused: Bool) -> Color {
        Color(nsColor: active && focused ? .selectedContentBackgroundColor : .unemphasizedSelectedContentBackgroundColor)
    }

    func selectionText(focused: Bool) -> Color {
        Color(nsColor: active && focused ? .alternateSelectedControlTextColor : .unemphasizedSelectedTextColor)
    }

    var edge: Color {
        if increased { return .primary.opacity(0.45) }
        return (dark ? Color.white : .black).opacity(active ? 0.14 : 0.09)
    }

    var highlight: Color {
        dark ? .clear : .white.opacity(active ? 0.8 : 0.25)
    }
}

struct ReviewSheetBackground: View {
    @Environment(\.reviewPalette) private var palette
    var preview = false

    var body: some View {
        Color(nsColor: preview ? palette.preview : palette.sheet).allowsHitTesting(false)
    }
}

struct ReviewBarBackground: View {
    @Environment(\.reviewPalette) private var palette

    var body: some View {
        palette.panel.overlay(alignment: .top) { palette.highlight.frame(height: 1) }
    }
}

struct ReviewSidebarBackground: View {
    let edge: HorizontalEdge
    @Environment(\.reviewPalette) private var palette

    var body: some View {
        Rectangle().fill(palette.sidebar)
            .overlay(alignment: edge == .leading ? .leading : .trailing) {
                palette.highlight.frame(width: 1)
            }
            .allowsHitTesting(false)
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
    static let contactSheet = gray(0x1C)
    static let canvas = gray(0x12)
    static let divider = gray(0x2D)
    static let inputBackground = gray(0x17)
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

    static func zoomTint(in scheme: ColorScheme) -> Color? {
        scheme == .dark ? Color(nsColor: zoom) : nil
    }

    static func text(in scheme: ColorScheme, selected: Bool = false) -> Color {
        scheme == .dark ? Color(nsColor: selected ? activeText : inactiveText) : .primary
    }

    static func secondaryText(in scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(nsColor: subduedText) : .secondary
    }

    static func gray(_ value: UInt8) -> NSColor {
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
    func reviewInputOutline() -> some View { modifier(ReviewInputOutline()) }
}

private struct ReviewInputOutline: ViewModifier {
    @Environment(\.reviewPalette) private var palette

    func body(content: Content) -> some View {
        content.overlay {
            let shape = RoundedRectangle(cornerRadius: 6)
            if palette.dark {
                shape.strokeBorder(palette.edge).allowsHitTesting(false)
            } else if !palette.active {
                shape.fill(.black.opacity(palette.increased ? 0.07 : 0.10)).allowsHitTesting(false)
            }
        }
    }
}

struct ReviewToolbarTheme: ViewModifier {
    @Environment(\.reviewPalette) private var palette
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
        .toolbarBackground(palette.toolbar, for: .windowToolbar)
        .toolbarBackgroundVisibility(hideBackground ? .hidden : .visible, for: .windowToolbar)
    }
}
