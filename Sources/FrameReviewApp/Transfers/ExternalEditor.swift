import AppKit
import FrameReviewCore

struct ExternalEditorSelection {
    let url: URL

    var availableURL: URL? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let resolved = url.resolvingSymlinksInPath()
        guard resolved.path != Bundle.main.bundleURL.resolvingSymlinksInPath().path,
              (try? resolved.resourceValues(forKeys: [.isApplicationKey]).isApplication) == true,
              let executable = Bundle(url: resolved)?.executableURL?.resolvingSymlinksInPath(),
              (try? executable.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              let attributes = try? FileManager.default.attributesOfItem(atPath: executable.path),
              let permissions = attributes[.posixPermissions] as? NSNumber,
              permissions.intValue & 0o111 != 0 else {
            return nil
        }
        return url
    }

    var displayName: String {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        if let bundle = Bundle(url: url) {
            for key in ["CFBundleDisplayName", "CFBundleName"] {
                if let name = bundle.object(forInfoDictionaryKey: key) as? String, !name.isEmpty { return name }
            }
        }
        return url.deletingPathExtension().lastPathComponent
    }
}

extension Workspace {
    /// Launch Services must accept the entire URL array before we can close a destination job.
    func openExternalFiles(_ sources: [URL], _ application: URL, _ lease: FolderLease, afterMove: Bool) async throws {
        defer { withExtendedLifetime(lease) {} }
        let scoped = application.startAccessingSecurityScopedResource()
        defer { if scoped { application.stopAccessingSecurityScopedResource() } }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.allowsRunningApplicationSubstitution = false
        do {
            _ = try await NSWorkspace.shared.open(sources, withApplicationAt: application, configuration: configuration)
        } catch {
            let subject = sources.count == 1 ? sources[0].lastPathComponent : "\(sources.count) files"
            let editor = ExternalEditorSelection(url: application).displayName
            let location = afterMove ? "Files moved to \(lease.url.path). " : ""
            throw HandoffAdmissionError(reason: "\(location)Couldn’t open \(subject) in \(editor). \(error.localizedDescription)")
        }
        // Launch Services may update the last-used attribute even on read-only handoffs.
        let names = Set(sources.map(\.lastPathComponent))
        for tab in tabs where tab.lease === lease {
            scheduleRefresh(tab, change: names.count > 256 ? .fullScan : .files(names), immediately: true)
        }
    }
}
