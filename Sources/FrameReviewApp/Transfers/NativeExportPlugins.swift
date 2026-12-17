import AppKit
import FrameReviewCore

/// Native file handoffs use a live folder grant. A website handoff uses only its saved URL.
enum NativeExportPlugin: String, CaseIterable, Identifiable, Codable, Sendable {
    case openInApplication, captureOneCatalog, openWebsite

    var id: Self { self }

    var title: String {
        switch self {
        case .openInApplication: "Open in Application"
        case .captureOneCatalog: "Capture One Catalog"
        case .openWebsite: "Open Website"
        }
    }

    func preset(preferences: ExternalEditorPreferences?) -> ExportDestination {
        let target: ExternalEditorTarget
        switch self {
        case .openInApplication: target = .photoshop
        case .captureOneCatalog: target = .captureOne
        case .openWebsite: return ExportDestination(name: "Website", target: .website(""))
        }
        return ExportDestination(name: target.title, target: .editor(target),
                                 files: preferences?.files(for: target, customPath: nil) ?? .primaryOriginal)
    }
}

extension ExportDestination {
    // Keep the first version's on-disk targets readable. Photoshop is a
    // preconfigured instance of the same plugin as any other macOS app.
    var nativePlugin: NativeExportPlugin? {
        switch target {
        case .editor(.captureOne): .captureOneCatalog
        case .editor, .application: .openInApplication
        case .website: .openWebsite
        case .plugin: nil
        }
    }

    var needsApplication: Bool { target == .editor(.other) }

    var applicationName: String? {
        switch target {
        case .editor(.photoshop): ExternalEditorTarget.photoshop.title
        case .application(let path, _): URL(filePath: path).deletingPathExtension().lastPathComponent
        default: nil
        }
    }

    mutating func changeApplication(to url: URL) throws {
        guard nativePlugin == .openInApplication else { return }
        let replacement = try Self.application(url)
        if name == applicationName || (needsApplication && name == "Choose Application…") { name = replacement.name }
        target = replacement.target
        files = replacement.files
    }

    func applicationURL() throws -> URL {
        let url: URL?
        switch target {
        case .editor(.photoshop):
            url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.adobe.Photoshop")
        case let .application(path, bookmark):
            var stale = false
            let resolved = try? URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI],
                                    relativeTo: nil, bookmarkDataIsStale: &stale)
            // Bookmarks normalize redundant separators and macOS volume aliases.
            // Use the granted URL only while it still identifies the saved location.
            let saved = URL(filePath: path, directoryHint: .isDirectory)
            url = resolved?.standardizedFileURL.path == saved.standardizedFileURL.path ? resolved : nil
        default:
            url = nil
        }
        guard let url, let app = ExternalEditorSelection(url: url).availableURL else {
            throw HandoffAdmissionError(reason: "\(name) is unavailable. Choose the app again in Edit Destination.")
        }
        return app
    }
}

extension Workspace {
    typealias ExportApplicationLauncher = @MainActor ([URL], URL, FolderLease) async throws -> Void

    /// Freeze the preset while metadata saves complete. A closed picker or
    /// a different selection must never cause a delayed launch.
    func sendToApplication(_ draft: ExportDraft, launch: ExportApplicationLauncher? = nil,
                           openWebsite: (@MainActor (URL) -> Bool)? = nil) async throws {
        guard exports.draft === draft, canStartExport, exports.canPerformJobAction,
              let item = draft.destinations.selected, let plugin = item.nativePlugin else {
            throw HandoffAdmissionError(reason: "Finish the current operation first.")
        }
        if plugin != .openWebsite, needsDeliveryMetadataWait(for: draft.captures) {
            try await awaitMetadataForDelivery(draft.captures)
        }
        try Task.checkCancellation()
        guard exports.draft === draft, draft.destinations.selected == item, exports.canPerformJobAction,
              canStartExport else { throw CancellationError() }

        if let package = item.nativePackage {
            guard draft.nativePackages.contains(package), package.action == plugin else {
                throw HandoffAdmissionError(reason: "Reload plugins and check this preset.")
            }
        }
        if plugin != .openWebsite {
            for capture in draft.captures {
                if let reason = deliveryHandoffBlock(for: capture) {
                    throw HandoffAdmissionError(reason: reason)
                }
            }
        }
        switch plugin {
        case .openWebsite:
            let url = try item.websiteURL()
            guard openWebsite?(url) ?? NSWorkspace.shared.open(url) else {
                throw HandoffAdmissionError(reason: "Couldn’t open \(item.name) in the default browser.")
            }
        case .openInApplication:
            let files = item.files ?? .primaryOriginal
            let url = try item.applicationURL()
            let originals = draft.captures.flatMap(files.files(for:))
            guard !originals.isEmpty else {
                throw HandoffAdmissionError(reason: "No photos match \(files.title).")
            }
            for capture in draft.captures where files.files(for: capture).contains(where: {
                $0.kind == .raster && PhotoFile.Kind.isJPEGExtension($0.url.pathExtension)
            }) {
                if let reason = jpegDeliveryBlock(for: capture, embedsSavedXMP: false) {
                    throw HandoffAdmissionError(reason: reason)
                }
            }
            if let changed = originals.first(where: { !$0.isCurrent() }) {
                throw HandoffAdmissionError(reason: "\(changed.url.lastPathComponent) changed. Refresh the folder.")
            }
            let paths: [URL]
            let folder: FolderLease
            if item.movesOriginals {
                (paths, folder) = try await moveForApplication(draft, item: item, originals: originals)
                guard !isQuitting else { throw CancellationError() }
            } else {
                paths = originals.map(\.url)
                folder = draft.source
            }
            if let launch { try await launch(paths, url, folder) }
            else { try await openExternalFiles(paths, url, folder, afterMove: item.movesOriginals) }
        case .captureOneCatalog:
            let files = item.files ?? .primaryOriginal
            guard let tab = activeTab, tab.lease === draft.source, tab.canReviewPhotos,
                  tab.canWrite, !tab.isLoading, !transferReconnectIsKey, transferCommitTask == nil else {
                throw HandoffAdmissionError(reason: "Reopen Export from the original writable folder.")
            }
            if let behavior = item.catalogBehavior, let pattern = item.catalogName, !pattern.isEmpty {
                let matches = draft.captures.filter { !files.files(for: $0).isEmpty }
                guard !matches.isEmpty else { throw HandoffAdmissionError(reason: "No photos match \(files.title).") }
                let naming = draft.exportNaming(for: item)
                let groups = try await naming.groups(matches)
                try Task.checkCancellation()
                guard exports.draft === draft, draft.destinations.selected == item,
                      tab === activeTab, canStartExport, exports.canPerformJobAction,
                      matches == draft.captures.filter({ !files.files(for: $0).isEmpty }) else { throw CancellationError() }
                let plan = try catalogPlan(groups, tab: tab, window: draft.reviewWindow, files: files, behavior: behavior)
                // Check the entire selection before the first catalog can be created.
                let allOriginals = plan.flatMap { $0.request.originals }
                let changed = try await Task.detached(priority: .userInitiated) {
                    try CaptureOneSelectionValidation.changedCapture(in: matches, originals: allOriginals)
                }.value
                try Task.checkCancellation()
                if let changed { throw HandoffAdmissionError(reason: "\(changed.filename) changed. Refresh the folder.") }
                guard exports.draft === draft, draft.destinations.selected == item,
                      tab === activeTab, canStartExport, exports.canPerformJobAction,
                      matches.allSatisfy({ tab.byID[$0.id] == $0 }) else { throw CancellationError() }
                try startCatalogGroup(CatalogExportQueue(plan))
            } else {
                try presentCaptureOneCatalog(tab: tab, window: draft.reviewWindow, captures: draft.captures,
                                             files: files, preferredName: item.catalogName)
                catalogDelivery.request?.batchID = UUID()
            }
        }
    }
}
