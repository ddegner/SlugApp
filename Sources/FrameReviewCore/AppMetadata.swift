import Foundation

public enum AppMetadata {
    // Unbundled development and qualification tools use the project name.
    public static let displayName = bundleString("CFBundleDisplayName") ?? "Frame Review"
    public static let subtitle = bundleString("AppSubtitle")
    public static let aboutText = bundleString("AppAboutText")
    public static let version = bundleString("CFBundleShortVersionString")
    public static let build = bundleString("CFBundleVersion")

    private static func bundleString(_ key: String) -> String? {
        Bundle.main.object(forInfoDictionaryKey: key) as? String
    }
}
