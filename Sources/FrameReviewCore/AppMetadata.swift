import Foundation

public enum AppMetadata {
    public static let displayName = bundleString("CFBundleDisplayName") ?? "Slug:"
    public static let subtitle = bundleString("AppSubtitle")
    public static let aboutText = bundleString("AppAboutText")
    public static let version = bundleString("CFBundleShortVersionString")
    public static let build = bundleString("CFBundleVersion")
    public static let shortcutGuideURL = Bundle.module.url(
        forResource: "Slug-Photo-Review-Shortcuts", withExtension: "pdf", subdirectory: "Resources"
    )

    private static func bundleString(_ key: String) -> String? {
        Bundle.main.object(forInfoDictionaryKey: key) as? String
    }
}
