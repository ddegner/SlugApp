import AppKit
import FrameReviewCore
import UniformTypeIdentifiers

extension Workspace {
    var canOpenInEditor: Bool { !hasReviewModal && !isQuitting && focusedCapture != nil }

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

        if let path = saved.externalEditorPath {
            var isDirectory = ObjCBool(false)
            if FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue {
                open(URL(filePath: path, directoryHint: .isDirectory))
                return
            }
        }
        pickExternalEditor(prompt: "Open Photo", onChoice: open)
    }

    func chooseExternalEditor() { pickExternalEditor(prompt: "Choose Editor") }

    private func pickExternalEditor(prompt: String, onChoice: (@MainActor (URL) -> Void)? = nil) {
        guard lastPicker == nil, !hasReviewModal, !isQuitting else { return }
        let picker = NSOpenPanel()
        picker.title = "Choose an external editor"
        picker.prompt = prompt
        picker.directoryURL = URL(filePath: "/Applications", directoryHint: .isDirectory)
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
                guard response == .OK, let application = picker?.url else { return }
                guard application.resolvingSymlinksInPath() != Bundle.main.bundleURL.resolvingSymlinksInPath() else {
                    self.notice = "Choose another application as the external editor."
                    return
                }
                self.saved.externalEditorPath = application.path
                self.saveWorkspace()
                onChoice?(application)
            }
        }
    }
}
