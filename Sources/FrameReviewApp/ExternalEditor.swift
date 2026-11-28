import AppKit
import FrameReviewCore
import UniformTypeIdentifiers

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
    var externalEditorTarget: ExternalEditorTarget {
        get { saved.externalEditorPreferences?.target ?? .other }
        set {
            var preferences = saved.externalEditorPreferences ?? ExternalEditorPreferences()
            preferences.target = newValue
            saved.externalEditorPreferences = preferences
            saveWorkspace()
        }
    }

    var externalEditorFiles: ExternalEditorFiles {
        get { externalEditorFiles(for: externalEditorTarget) }
        set {
            var preferences = saved.externalEditorPreferences ?? ExternalEditorPreferences()
            preferences.setFiles(newValue, for: externalEditorTarget, customPath: saved.externalEditorPath)
            saved.externalEditorPreferences = preferences
            saveWorkspace()
        }
    }

    func externalEditorFiles(for target: ExternalEditorTarget) -> ExternalEditorFiles {
        saved.externalEditorPreferences?.files(for: target, customPath: saved.externalEditorPath) ?? .primaryOriginal
    }

    var externalEditorScope: ExternalEditorScope {
        get { externalEditorScope(for: externalEditorTarget) }
        set {
            var preferences = saved.externalEditorPreferences ?? ExternalEditorPreferences()
            preferences.setScope(newValue, for: externalEditorTarget, customPath: saved.externalEditorPath)
            saved.externalEditorPreferences = preferences
            saveWorkspace()
        }
    }

    private func externalEditorScope(for target: ExternalEditorTarget) -> ExternalEditorScope {
        saved.externalEditorPreferences?.scope(for: target, customPath: saved.externalEditorPath)
            ?? (target == .captureOne ? .selectedPhotos : .focusedPhoto)
    }

    var canOpenInEditor: Bool {
        if externalEditorTarget == .captureOne { return canBeginCaptureOneCatalog }
        guard !hasReviewModal, !isQuitting, captureOneCatalogStatus == nil else { return false }
        return externalEditorScope == .focusedPhoto ? focusedCapture != nil : !currentSelection.isEmpty
    }
    var canChooseExternalEditor: Bool { lastPicker == nil && !hasReviewModal && !isQuitting }

    var externalEditor: ExternalEditorSelection? {
        let url: URL?
        switch externalEditorTarget {
        case .photoshop:
            url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.adobe.Photoshop")
        case .captureOne:
            url = try? CaptureOneCatalog.installedApplication()
        case .other:
            var stale = false
            let bookmarkURL = saved.externalEditorBookmark.flatMap {
                try? URL(resolvingBookmarkData: $0, options: [.withSecurityScope, .withoutUI],
                         relativeTo: nil, bookmarkDataIsStale: &stale)
            }
            url = bookmarkURL ?? saved.externalEditorPath.map { URL(filePath: $0, directoryHint: .isDirectory) }
        }
        return url.map(ExternalEditorSelection.init)
    }

    func openInEditor() {
        openInEditor { [weak self] sources, application, lease in
            Task { @MainActor in
                defer { withExtendedLifetime(lease) {} }
                let scoped = application.startAccessingSecurityScopedResource()
                defer { if scoped { application.stopAccessingSecurityScopedResource() } }
                do {
                    let configuration = NSWorkspace.OpenConfiguration()
                    configuration.allowsRunningApplicationSubstitution = false
                    _ = try await NSWorkspace.shared.open(
                        sources, withApplicationAt: application, configuration: configuration
                    )
                } catch {
                    let subject = sources.count == 1 ? sources[0].lastPathComponent : "\(sources.count) files"
                    let editor = ExternalEditorSelection(url: application).displayName
                    self?.notice = "Couldn’t open \(subject) in \(editor). \(error.localizedDescription)"
                }
            }
        }
    }

    func openInEditor(launch: @escaping @MainActor ([URL], URL, FolderLease) -> Void) {
        guard canOpenInEditor, let lease = activeTab?.lease else { return }
        let target = externalEditorTarget
        if target == .captureOne {
            beginCaptureOneCatalog()
            return
        }

        let focused = focusedCapture.map { [$0] } ?? []
        let selected = currentSelection
        let open: @MainActor (URL) -> Void = { [weak self] application in
            guard let self, !self.isQuitting else { return }
            let scope = self.externalEditorScope(for: target)
            let files = self.externalEditorFiles(for: target)
            let captures = scope == .focusedPhoto ? focused : selected
            let originals = captures.flatMap(files.files(for:))
            guard !originals.isEmpty else {
                self.notice = "There are no files matching \(files.title) in the photos you chose."
                return
            }
            if let changed = originals.first(where: { !$0.isCurrent() }) {
                self.notice = "The source photo changed (\(changed.url.lastPathComponent)). Refresh the folder and try again."
                return
            }
            launch(originals.map(\.url), application, lease)
        }

        if let application = externalEditor?.availableURL {
            open(application)
        } else if target == .other {
            pickExternalEditor(prompt: "Open Photos", onChoice: open)
        } else {
            notice = "\(target.title) is unavailable. Choose an installed app in Settings → External Editor."
        }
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
                if self.saved.externalEditorPath == nil, var preferences = self.saved.externalEditorPreferences {
                    let files = preferences.files(for: .other, customPath: nil)
                    let scope = preferences.scope(for: .other, customPath: nil)
                    preferences.setFiles(files, for: .other, customPath: application.path)
                    preferences.setScope(scope, for: .other, customPath: application.path)
                    self.saved.externalEditorPreferences = preferences
                }
                self.saved.externalEditorPath = application.path
                self.saved.externalEditorBookmark = try? application.bookmarkData(
                    options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                    includingResourceValuesForKeys: nil, relativeTo: nil
                )
                self.saveWorkspace()
                onChoice?(application)
            }
        }
    }
}
