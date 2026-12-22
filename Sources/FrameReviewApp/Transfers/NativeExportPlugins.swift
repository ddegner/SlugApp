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
        case .plugin, .sftp: nil
        }
    }

    var needsApplication: Bool {
        guard case .editor(let app) = target, nativePlugin == .openInApplication else { return false }
        guard let identifier = app.bundleIdentifier else { return true }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier) == nil
    }

    var applicationName: String? {
        switch target {
        case .editor(let app) where app != .other: app.title
        case .application(let path, _): URL(filePath: path).deletingPathExtension().lastPathComponent
        default: nil
        }
    }

    mutating func changeApplication(to url: URL) throws {
        guard nativePlugin == .openInApplication else { return }
        let replacement = try Self.application(url)
        if name == applicationName || (target == .editor(.wordPress) && name == "WordPress")
            || (needsApplication && name == "Choose Application…") { name = replacement.name }
        target = replacement.target
        files = replacement.files
    }

    func applicationURL() throws -> URL {
        let url: URL?
        switch target {
        case .editor(let app) where nativePlugin == .openInApplication:
            url = app.bundleIdentifier.flatMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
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

extension ExternalEditorFiles {
    func originals(for captures: [PhotoCapture]) throws -> [PhotoFile] {
        guard !captures.isEmpty else { throw HandoffAdmissionError(reason: "No photos match \(title).") }
        return try captures.flatMap { capture in
            let matches = files(for: capture)
            guard !matches.isEmpty else {
                throw HandoffAdmissionError(reason: "\(title) is unavailable for \(capture.filename).")
            }
            return matches
        }
    }
}

extension Workspace {
    typealias ExportApplicationLauncher = @MainActor ([URL], URL, FolderLease) async throws -> Void

    @concurrent nonisolated private static func validatedApplication(
        _ item: ExportDestination, for originals: [PhotoFile]
    ) async throws -> URL {
        for file in originals {
            try Task.checkCancellation()
            guard file.isCurrent() else {
                throw HandoffAdmissionError(reason: "\(file.url.lastPathComponent) changed. Refresh the folder.")
            }
        }
        return try item.applicationURL()
    }

    /// Freeze the destination and file choices before waiting on earlier saves.
    func sendToApplication(_ draft: ExportDraft, excluding excluded: Set<String> = [], launch: ExportApplicationLauncher? = nil,
                           openWebsite: (@MainActor (URL) -> Bool)? = nil) async throws {
        try Task.checkCancellation()
        guard !isQuitting, exports.draft === draft, exports.canPerformJobAction,
              let item = draft.destinations.selected, let plugin = item.nativePlugin else {
            throw HandoffAdmissionError(reason: "Finish the current operation first.")
        }
        guard draft.excludedIDs == excluded, draft.eligibleCount > 0 else {
            throw HandoffAdmissionError(reason: "Review the matching photos in Export.")
        }
        if let package = item.nativePackage {
            guard draft.nativePackages.contains(package), package.action == plugin else {
                throw HandoffAdmissionError(reason: "Reload plugins and check this preset.")
            }
        }
        if plugin == .openWebsite {
            let url = try item.websiteURL()
            guard openWebsite?(url) ?? NSWorkspace.shared.open(url) else {
                throw HandoffAdmissionError(reason: "Couldn’t open \(item.name) in the default browser.")
            }
            return
        }
        guard canStartExport else { throw HandoffAdmissionError(reason: "Finish the current operation first.") }
        let jobID = UUID()
        let source = draft.source
        let window = draft.reviewWindow
        let files = item.files ?? .primaryOriginal
        let naming = draft.exportNaming(for: item)
        let tab = tabs.first { $0.lease === source }
        let catalogRoot = tab?.scanRootIdentity
        let move: (source: FolderScanRootIdentity, folder: FolderLease, root: IngestDirectorySnapshot)?
        if item.movesOriginals {
            guard let tab, tab.canWrite, tab.canReviewPhotos, !tab.isLoading, let identity = tab.scanRootIdentity else {
                throw HandoffAdmissionError(reason: "Move and Open needs a writable APFS source folder.")
            }
            guard let settings = item.applicationMove, let folder = draft.destinationFolder,
                  let root = draft.destinationSnapshot, root.url.path == settings.folder?.path,
                  naming.target == settings.subfolderPattern else {
                throw HandoffAdmissionError(reason: "Choose the folder again in Edit Destination.")
            }
            move = (identity, folder, root)
        } else {
            move = nil
        }

        if plugin == .captureOneCatalog {
            guard let tab, catalogRoot != nil, tab.canReviewPhotos, tab.canWrite, !tab.isLoading, !transferReconnectIsKey else {
                throw HandoffAdmissionError(reason: "Reopen Export from the original writable folder.")
            }
        }
        let inputs = exports.reserve(draft, excluding: excluded, destination: move?.folder.url)
        defer { exports.release(inputs) }
        @MainActor func execute() async throws {
            if needsDeliveryMetadataWait(for: inputs.captures) {
                try await awaitMetadataForDelivery(inputs.captures)
            }
            try Task.checkCancellation()
            let captures = inputs.captures
            if plugin == .captureOneCatalog {
                guard let catalogRoot else { throw XMPStoreError.sourceChanged }
                if let block = captures.lazy.compactMap({ self.deliveryHandoffBlock(for: $0) }).first {
                    throw HandoffAdmissionError(reason: block)
                }
                if let behavior = item.catalogBehavior, let pattern = item.catalogName, !pattern.isEmpty {
                    let groups = try await naming.groups(captures)
                    let plan = try await catalogPlan(groups, source: source, root: catalogRoot, window: window,
                                                     files: files, behavior: behavior, jobID: jobID)
                    try Task.checkCancellation()
                    if isQuitting { throw CancellationError() }
                    catalogDelivery.queue = plan[...]
                    startCatalogGroup()
                } else {
                    let inventory = try await CatalogInventory.read(source.url)
                    try Task.checkCancellation()
                    if isQuitting { throw CancellationError() }
                    catalogDelivery.request = try CaptureOneCatalogRequest(
                        sourceRoot: catalogRoot, window: window, source: source, captures: captures, files: files,
                        preferredName: item.catalogName, inventory: inventory, jobID: jobID
                    )
                }
                return
            }

            let originals = try files.originals(for: captures)
            // The move worker already checks the complete group, including the chosen originals.
            let url = try await Self.validatedApplication(item, for: move == nil ? originals : [])
            for capture in captures where files.files(for: capture).contains(where: {
                $0.kind == .raster && PhotoFile.Kind.isJPEGExtension($0.url.pathExtension)
            }) {
                if let reason = jpegDeliveryBlock(for: capture, embedsSavedXMP: false) {
                    throw HandoffAdmissionError(reason: reason)
                }
            }
            @MainActor func open(_ paths: [URL], in folder: FolderLease) async throws {
                if let launch { try await launch(paths, url, folder) }
                else { try await openExternalFiles(paths, url, folder, afterMove: move != nil) }
                recordJobLog(jobID: jobID, workflow: .application, step: "Open in Application",
                             message: "macOS accepted all \(paths.count) files for \(item.name).", affectedPath: folder.url.path)
            }
            try Task.checkCancellation()
            if let move {
                try await moveForApplication(jobID: jobID, selection: captures, originals: originals, naming: naming,
                                             source: source, sourceRoot: move.source, folder: move.folder, root: move.root, open: open)
            } else {
                if let block = captures.lazy.compactMap({ self.deliveryHandoffBlock(for: $0) }).first {
                    throw HandoffAdmissionError(reason: block)
                }
                try await open(originals.map(\.url), in: source)
            }
        }

        do {
            let task = Task { try await execute() }
            if move != nil { exports.applicationMoveTask = task }
            else { exports.applicationOpenTask = task }
            defer {
                if move != nil { exports.applicationMoveTask = nil }
                else { exports.applicationOpenTask = nil }
            }
            try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        } catch {
            if !(error is ExportValuePrompt) {
                let title = move == nil ? item.name : "Move and Open"
                showJobOutcome(JobStatus(id: jobID, workflow: plugin == .captureOneCatalog ? .captureOneCatalog : .application,
                                         phase: error is CancellationError ? .stopped : .failed,
                                         destination: move?.folder.url.path ?? item.name,
                                         message: error.localizedDescription, titleOverride: title))
            }
            throw error
        }
    }
}
