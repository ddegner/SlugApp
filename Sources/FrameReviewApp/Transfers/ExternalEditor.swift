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

    func canOpenInEditor(in mode: ReviewMode) -> Bool {
        canOpenInEditor(for: selection(in: mode))
    }

    func canOpenInEditor(for captures: [PhotoCapture]) -> Bool {
        if externalEditorTarget == .captureOne { return canBeginCaptureOneCatalog(for: captures) }
        return !hasReviewModal && !isQuitting && captureOneCatalogStatus == nil && !captures.isEmpty
    }
    var canChooseExternalEditor: Bool { folderPicker == nil && !hasReviewModal && !isQuitting }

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

    func openInEditor(in mode: ReviewMode) {
        openInEditor(in: mode, launch: launchExternalEditor)
    }

    func launchExternalEditor(_ sources: [URL], _ application: URL, _ lease: FolderLease) {
        Task { [weak self] in
            do { try await self?.openExternalFiles(sources, application, lease, afterMove: false) }
            catch { self?.notice = error.localizedDescription }
        }
    }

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

    func openInEditor(in mode: ReviewMode? = nil, launch: @escaping @MainActor ([URL], URL, FolderLease) -> Void) {
        let mode = mode ?? activeReviewMode
        guard canOpenInEditor(in: mode), let lease = activeTab?.lease else { return }
        let target = externalEditorTarget
        if target == .captureOne {
            beginCaptureOneCatalog(in: mode)
            return
        }

        let selected = selection(in: mode)
        let open: @MainActor (URL) -> Void = { [weak self] application in
            guard let self, !self.isQuitting else { return }
            let files = self.externalEditorFiles(for: target)
            let originals = selected.flatMap(files.files(for:))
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
            pickExternalEditor(owner: .review(keyReviewWindow), prompt: "Open Photos", onChoice: open)
        } else {
            notice = "\(target.title) is unavailable. Choose an installed app in Settings → External Editor."
        }
    }

    func chooseExternalEditor() { pickExternalEditor(owner: .settings, prompt: "Choose Editor") }

    private func pickExternalEditor(owner: ExternalEditorPickerRequest.Owner, prompt: String,
                                    onChoice: (@MainActor (URL) -> Void)? = nil) {
        guard canChooseExternalEditor else { return }
        externalEditorPicker = ExternalEditorPickerRequest(
            owner: owner, prompt: prompt,
            directory: externalEditor?.availableURL?.deletingLastPathComponent()
                ?? URL(filePath: "/Applications", directoryHint: .isDirectory),
            onChoice: onChoice
        )
    }

    func cancelExternalEditorPicker(_ request: ExternalEditorPickerRequest) {
        guard externalEditorPicker?.id == request.id else { return }
        externalEditorPicker = nil
    }

    func finishExternalEditorPicker(_ request: ExternalEditorPickerRequest, result: Result<[URL], any Error>) {
        guard externalEditorPicker?.id == request.id else { return }
        externalEditorPicker = nil
        guard !isQuitting else { return }
        let chosen: URL
        do {
            guard let first = try result.get().first else { return }
            chosen = first
        } catch {
            if !isUserCancelledError(error) { notice = error.localizedDescription }
            return
        }
        let scoped = chosen.startAccessingSecurityScopedResource()
        defer { if scoped { chosen.stopAccessingSecurityScopedResource() } }
        guard let application = ExternalEditorSelection(url: chosen).availableURL else {
            notice = "Choose another installed application."
            return
        }
        if saved.externalEditorPath == nil, var preferences = saved.externalEditorPreferences {
            let files = preferences.files(for: .other, customPath: nil)
            preferences.setFiles(files, for: .other, customPath: application.path)
            saved.externalEditorPreferences = preferences
        }
        saved.externalEditorPath = application.path
        saved.externalEditorBookmark = try? application.bookmarkData(
            options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
            includingResourceValuesForKeys: nil, relativeTo: nil
        )
        saveWorkspace()
        request.onChoice?(application)
    }
}
