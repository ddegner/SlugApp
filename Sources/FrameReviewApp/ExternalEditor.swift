import AppKit
import FrameReviewCore
import UniformTypeIdentifiers

struct ExternalEditorSelection {
    let url: URL

    var availableURL: URL? {
        let resolved = url.resolvingSymlinksInPath()
        guard resolved.path != Bundle.main.bundleURL.resolvingSymlinksInPath().path,
              (try? resolved.resourceValues(forKeys: [.isApplicationKey]).isApplication) == true,
              let executable = Bundle(url: resolved)?.executableURL?.resolvingSymlinksInPath(),
              (try? executable.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              FileManager.default.isExecutableFile(atPath: executable.path) else {
            return nil
        }
        return url
    }

    var displayName: String {
        if let bundle = Bundle(url: url) {
            for key in ["CFBundleDisplayName", "CFBundleName"] {
                if let name = bundle.object(forInfoDictionaryKey: key) as? String, !name.isEmpty { return name }
            }
        }
        return url.deletingPathExtension().lastPathComponent
    }
}

extension Workspace {
    var canOpenInEditor: Bool { !hasReviewModal && !isQuitting && focusedCapture != nil }
    var canChooseExternalEditor: Bool { lastPicker == nil && !hasReviewModal && !isQuitting }

    var externalEditor: ExternalEditorSelection? {
        saved.externalEditorPath.map { ExternalEditorSelection(url: URL(filePath: $0, directoryHint: .isDirectory)) }
    }

    func openInEditor() {
        openInEditor { [weak self] source, application, lease in
            Task { @MainActor in
                defer { withExtendedLifetime(lease) {} }
                do {
                    _ = try await NSWorkspace.shared.open(
                        [source], withApplicationAt: application, configuration: NSWorkspace.OpenConfiguration()
                    )
                } catch {
                    self?.notice = "Couldn’t open \(source.lastPathComponent) in \(application.deletingPathExtension().lastPathComponent). \(error.localizedDescription)"
                }
            }
        }
    }

    func openInEditor(launch: @escaping @MainActor (URL, URL, FolderLease) -> Void) {
        guard canOpenInEditor, let photo = focusedCapture?.primary, let lease = activeTab?.lease else { return }
        let open: @MainActor (URL) -> Void = { [weak self] application in
            guard let self, !self.isQuitting else { return }
            guard photo.isCurrent() else {
                self.notice = "The source photo changed. Refresh the folder and open the photo again."
                return
            }
            launch(photo.url, application, lease)
        }

        if let application = externalEditor?.availableURL {
            open(application)
            return
        }
        pickExternalEditor(prompt: "Open Photo", onChoice: open)
    }

    func chooseExternalEditor() { pickExternalEditor(prompt: "Choose Editor") }

    private func pickExternalEditor(prompt: String, onChoice: (@MainActor (URL) -> Void)? = nil) {
        guard canChooseExternalEditor else { return }
        let picker = NSOpenPanel()
        picker.title = "Choose an external editor"
        picker.prompt = prompt
        picker.directoryURL = externalEditor?.availableURL?.deletingLastPathComponent()
            ?? URL(filePath: "/Applications", directoryHint: .isDirectory)
        picker.allowedContentTypes = [.applicationBundle]
        picker.canChooseFiles = true
        picker.canChooseDirectories = false
        picker.allowsMultipleSelection = false
        picker.canCreateDirectories = false
        lastPicker = picker
        picker.begin { [weak self, weak picker] response in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.lastPicker = nil
                guard response == .OK, let chosen = picker?.url else { return }
                guard let application = ExternalEditorSelection(url: chosen).availableURL else {
                    self.notice = "Choose an installed application other than Frame Review."
                    return
                }
                self.saved.externalEditorPath = application.path
                self.saveWorkspace()
                onChoice?(application)
            }
        }
    }
}
