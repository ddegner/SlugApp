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

/// Keep the exact selection from the editor command through the picker and save.
/// Only verified metadata publications can advance its file snapshots.
@MainActor
final class EditorHandoff {
    private(set) var captures: [PhotoCapture]
    private let positions: [PhotoCapture.ID: Int]
    let source: FolderLease
    let errorRevision: UInt64
    var task: Task<Void, Never>?

    init(_ captures: [PhotoCapture], source: FolderLease, errorRevision: UInt64) {
        self.errorRevision = errorRevision
        self.captures = captures
        positions = Dictionary(captures.enumerated().map { ($0.element.id, $0.offset) },
                               uniquingKeysWith: { first, _ in first })
        self.source = source
    }

    func advanceCapture(_ id: PhotoCapture.ID, updating update: (PhotoCapture) -> PhotoCapture) {
        guard let index = positions[id] else { return }
        captures[index] = update(captures[index])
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
        guard transferWorkflow.editorHandoff == nil else { return false }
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
        let request = openInEditor(in: mode) { [weak self] files, application, lease in
            try await self?.openExternalFiles(files, application, lease, afterMove: false)
        }
        if let request, case .review(let role) = request.owner {
            presentExternalEditorPicker(request, in: reviewWindow(for: role))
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

    /// Register the selection before requesting a panel. The window owns presentation.
    @discardableResult
    func openInEditor(in mode: ReviewMode? = nil, launch: @escaping ExportApplicationLauncher) -> ExternalEditorPickerRequest? {
        let mode = mode ?? activeReviewMode
        let selected = selection(in: mode)
        guard canOpenInEditor(for: selected), let lease = activeTab?.lease else { return nil }
        let target = externalEditorTarget
        if target == .captureOne {
            beginCaptureOneCatalog(in: mode)
            return nil
        }

        let application = externalEditor?.availableURL
        guard application != nil || target == .other else {
            notice = "\(target.title) is unavailable. Choose an installed app in Settings → External Editor."
            return nil
        }
        // Check before presenting a picker. A focused read can clear this error
        // before a choice returns or the asynchronous delivery starts.
        let files = externalEditorFiles(for: target)
        for capture in selected where !files.files(for: capture).isEmpty {
            let entry = marksStore.entry(for: capture.id)
            if !entry.isPending, let error = entry.error {
                notice = "\(capture.filename). \(error)"
                return nil
            }
        }
        let handoff = EditorHandoff(selected, source: lease, errorRevision: marksStore.errorRevision)
        transferWorkflow.editorHandoff = handoff
        let open: @MainActor (URL?) -> Void = { [weak self, weak handoff] application in
            guard let self, let handoff, self.transferWorkflow.editorHandoff === handoff else { return }
            guard let application, !self.isQuitting else {
                self.transferWorkflow.editorHandoff = nil
                return
            }
            handoff.task = Task {
                defer { self.transferWorkflow.editorHandoff = nil }
                do {
                    try await self.deliverToEditor(handoff, files: files, application: application, launch: launch)
                } catch is CancellationError {
                    return
                } catch {
                    self.notice = error.localizedDescription
                }
            }
        }
        if let application {
            open(application)
            return nil
        }
        let role: ReviewWindow = mode == .grid ? .contactSheet : .preview
        return requestExternalEditor(owner: .review(role), onChoice: open)
    }

    private func deliverToEditor(_ handoff: EditorHandoff, files: ExternalEditorFiles, application: URL,
                                 launch: ExportApplicationLauncher) async throws {
        let matches: (PhotoCapture) -> Bool = { !files.files(for: $0).isEmpty }
        let selected = handoff.captures.filter(matches)
        guard !selected.isEmpty else {
            throw HandoffAdmissionError(reason: "There are no files matching \(files.title) in the photos you chose.")
        }
        if needsDeliveryMetadataWait(for: selected) {
            try await awaitMetadataForDelivery(selected)
        }
        try Task.checkCancellation()
        guard !isQuitting else { throw CancellationError() }
        let captures = handoff.captures.filter(matches)
        let originals = captures.flatMap(files.files(for:))
        try await Self.validateEditorFiles(originals, application: application)
        try Task.checkCancellation()
        guard !isQuitting else { throw CancellationError() }
        guard captures == handoff.captures.filter(matches) else {
            throw HandoffAdmissionError(reason: "The photos changed while preparing the editor. Try again.")
        }
        for capture in captures {
            if let reason = deliveryHandoffBlock(for: capture) {
                throw HandoffAdmissionError(reason: reason)
            }
            if marksStore.entry(for: capture.id).lastFailureRevision > handoff.errorRevision {
                throw HandoffAdmissionError(reason: "Metadata could not be verified for \(capture.filename). Check the photo and try again.")
            }
            if files.files(for: capture).contains(where: { PhotoFile.Kind.isJPEGExtension($0.url.pathExtension) }),
               let reason = jpegDeliveryBlock(for: capture, embedsSavedXMP: false) {
                throw HandoffAdmissionError(reason: reason)
            }
        }
        try await launch(originals.map(\.url), application, handoff.source)
    }

    @concurrent nonisolated private static func validateEditorFiles(_ originals: [PhotoFile], application: URL) async throws {
        for file in originals {
            try Task.checkCancellation()
            guard file.isCurrent() else {
                throw HandoffAdmissionError(reason: "The source photo changed (\(file.url.lastPathComponent)). Refresh the folder and try again.")
            }
        }
        guard ExternalEditorSelection(url: application).availableURL != nil else {
            throw HandoffAdmissionError(reason: "The editor is unavailable. Choose another app in Settings → Review → External Editor.")
        }
    }

    func chooseExternalEditor(in window: NSWindow?) {
        if let request = requestExternalEditor(owner: .settings) {
            presentExternalEditorPicker(request, in: window)
        }
    }

    func requestExternalEditor(owner: ExternalEditorPickerRequest.Owner,
                               onChoice: (@MainActor (URL?) -> Void)? = nil) -> ExternalEditorPickerRequest? {
        guard canChooseExternalEditor else { onChoice?(nil); return nil }
        let request = ExternalEditorPickerRequest(
            owner: owner, prompt: owner == .settings ? "Choose Editor" : "Open Photos",
            directory: externalEditor?.availableURL?.deletingLastPathComponent()
                ?? URL(filePath: "/Applications", directoryHint: .isDirectory),
            onChoice: onChoice
        )
        externalEditorPicker = request
        return request
    }

    private func presentExternalEditorPicker(_ request: ExternalEditorPickerRequest, in window: NSWindow?) {
        guard let window, window.isVisible, window.attachedSheet == nil else {
            cancelExternalEditorPicker(request)
            return
        }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canCreateDirectories = false
        panel.directoryURL = request.directory
        panel.prompt = request.prompt
        panel.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                if response == .OK { self?.finishExternalEditorPicker(request, result: .success(panel.urls)) }
                else { self?.cancelExternalEditorPicker(request) }
            }
        }
    }

    func cancelExternalEditorPicker(_ request: ExternalEditorPickerRequest) {
        guard externalEditorPicker?.id == request.id else { return }
        externalEditorPicker = nil
        request.onChoice?(nil)
    }

    func finishExternalEditorPicker(_ request: ExternalEditorPickerRequest, result: Result<[URL], any Error>) {
        guard externalEditorPicker?.id == request.id else { return }
        externalEditorPicker = nil
        var accepted = false
        defer { if !accepted { request.onChoice?(nil) } }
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
        accepted = true
        request.onChoice?(application)
    }
}
