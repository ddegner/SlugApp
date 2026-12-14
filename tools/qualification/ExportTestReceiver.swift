import AppKit
import ImageIO

/// A terminal receipt proves that Launch Services delivered readable test images.
@MainActor final class ExportTestReceiver: NSObject, NSApplicationDelegate {
    func application(_ application: NSApplication, open urls: [URL]) {
        guard !urls.isEmpty, urls.allSatisfy(Self.isTestJPEG) else {
            application.terminate(nil)
            return
        }
        let receipt = Bundle.main.bundleURL.deletingLastPathComponent().appending(path: "received.json")
        do {
            try JSONEncoder().encode(urls.map(\.path)).write(to: receipt, options: .withoutOverwriting)
        } catch {
            NSLog("Could not record the application export test. %@", error.localizedDescription)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { NSApp.terminate(nil) }
    }

    nonisolated static func isTestJPEG(_ url: URL) -> Bool {
        guard url.isFileURL, url.lastPathComponent.hasPrefix("FR-App-QA-"), url.pathExtension == "jpg",
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return false }
        return CGImageSourceCreateImageAtIndex(source, 0, nil) != nil
    }
}

let receiver = ExportTestReceiver()
let app = NSApplication.shared
app.delegate = receiver
DispatchQueue.main.asyncAfter(deadline: .now() + 15) { NSApp.terminate(nil) }
app.run()
