import AppKit
import FrameReviewCore

extension AppMetadata {
    static let helpTitle = "\(displayName) Help"

    @MainActor
    static func showAboutPanel() {
        var options: [NSApplication.AboutPanelOptionKey: Any] = [.applicationName: displayName]
        let description = [subtitle, aboutText]
            .compactMap { $0 }
            .joined(separator: "\n\n")
        if !description.isEmpty {
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            options[.credits] = NSAttributedString(
                string: description,
                attributes: [
                    .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
                    .paragraphStyle: paragraph,
                ]
            )
        }
        NSApp.orderFrontStandardAboutPanel(options: options)
    }
}
