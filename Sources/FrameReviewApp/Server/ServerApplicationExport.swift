import AppKit
import FrameReviewCore

extension ServerExportSource {
    static func chooseFolder(for item: ExportDestination, count: Int) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Save Copies"
        panel.message = "Choose where to keep \(count == 1 ? "this photo" : "these \(count) photos") for \(item.name). The originals stay on the server."
        return panel.runModal() == .OK ? panel.url : nil
    }
}

extension Workspace {
    /// Editors can reopen a file later and catalogs reference it indefinitely.
    /// Publish the checked copies before exposing any URL to another process.
    func sendServerCopies(_ draft: ExportDraft, from remote: ServerExportSource, to item: ExportDestination,
                          excluding excluded: Set<String>, launch: ExportApplicationLauncher?) async throws {
        let files = item.files ?? .primaryOriginal
        let naming = draft.exportNaming(for: item)
        let window = draft.reviewWindow
        let catalog = item.nativePlugin == .captureOneCatalog
        let count = draft.eligibleCount
        if !catalog { _ = try item.applicationURL() }
        let folder: FolderLease
        let root: IngestDirectorySnapshot
        if item.movesOriginals {
            guard let settings = item.applicationMove, let lease = draft.destinationFolder,
                  let snapshot = draft.destinationSnapshot, snapshot.url.path == settings.folder?.path,
                  naming.target == settings.subfolderPattern else {
                throw HandoffAdmissionError(reason: "Choose the folder again in Edit Destination.")
            }
            folder = lease
            root = snapshot
        } else {
            guard let url = exports.chooseServerFolder(item, count) else { throw CancellationError() }
            folder = FolderLease(url)
            guard let snapshot = IngestDirectorySnapshot(folder.url) else {
                throw HandoffAdmissionError(reason: "Choose the folder again.")
            }
            root = snapshot
        }
        guard !isQuitting, exports.draft === draft, exports.canPerformJobAction, canStartExport,
              let identity = FolderScanRootIdentity.identity(at: root.url) else { throw CancellationError() }
        let inputs = exports.reserve(draft, excluding: excluded, destination: root.url)
        remote.reserve(inputs)
        let jobID = UUID()
        exports.serverHandoff = JobStatus(id: jobID, workflow: .application, phase: .preparing,
                                         progress: .init(completed: 0, total: count), destination: root.url.path,
                                         canStop: true, titleOverride: "Downloading for \(item.name)")
        defer {
            remote.release()
            exports.release(inputs)
            exports.applicationOpenTask = nil
            exports.serverHandoff = nil
        }
        let task = Task { @MainActor in
            try checkExportTransferConflict()
            let use = ServerExportSource.Use.application(files, allCompanions: item.movesOriginals)
            let staged = try await remote.prepare(inputs, use: use, naming: naming, beside: root) { completed in
                exports.serverHandoff?.progress = .init(completed: completed, total: count)
            }
            defer { staged.stage.remove() }
            let grouped = catalog && item.catalogBehavior != nil && item.catalogName?.isEmpty == false
            var groups = item.movesOriginals || grouped ? try await naming.groups(staged.captures, remote: staged) : []
            let privateDirectory = URL(filePath: PhotoLibrary.canonicalPath(for: exports.store.jobsRoot.deletingLastPathComponent()),
                                       directoryHint: .isDirectory)
            var outputs = Array(repeating: root, count: count)
            if item.movesOriginals {
                var destinations = [String: IngestDirectorySnapshot]()
                for group in groups {
                    let output = try await ExportSubfolder.prepare(group.destination, in: root, excluding: privateDirectory)
                    for photo in group.captures { destinations[photo.id] = output }
                }
                outputs = try staged.captures.map {
                    guard let destination = destinations[$0.id] else { throw XMPStoreError.sourceChanged }
                    return destination
                }
            } else {
                _ = try await ExportSubfolder.prepare(root.url.path, in: root, excluding: privateDirectory)
            }
            try Task.checkCancellation()
            try checkExportTransferConflict()
            guard !isQuitting else { throw CancellationError() }
            exports.serverHandoff?.canStop = false
            exports.serverHandoff?.titleOverride = "Saving copies for \(item.name)"
            let copies = try await staged.stage.publish(staged.captures, to: outputs, keeping: staged.keep)
            recordJobLog(jobID: jobID, workflow: .application, step: "Save Copies",
                         message: "Saved \(copies.count) photos for \(item.name).", affectedPath: root.url.path)
            try Task.checkCancellation()
            guard !isQuitting, IngestDirectorySnapshot(folder.url) == root else { throw XMPStoreError.sourceChanged }
            if catalog {
                if grouped, let behavior = item.catalogBehavior {
                    let local = Dictionary(uniqueKeysWithValues: zip(staged.captures.map(\.id), copies))
                    for index in groups.indices {
                        groups[index].captures = try groups[index].captures.map {
                            guard let copy = local[$0.id] else { throw XMPStoreError.sourceChanged }
                            return copy
                        }
                    }
                    let plan = try await catalogPlan(groups, source: folder, root: identity, window: window,
                                                     files: files, behavior: behavior, jobID: jobID)
                    try Task.checkCancellation()
                    guard !isQuitting else { throw CancellationError() }
                    catalogDelivery.queue = plan[...]
                    startCatalogGroup()
                } else {
                    let inventory = try await CatalogInventory.read(folder.url)
                    try Task.checkCancellation()
                    guard !isQuitting else { throw CancellationError() }
                    catalogDelivery.request = try CaptureOneCatalogRequest(
                        sourceRoot: identity, window: window, source: folder, captures: copies, files: files,
                        preferredName: item.catalogName, inventory: inventory, jobID: jobID)
                }
            } else {
                let originals = try files.originals(for: copies)
                let url = try await Self.validatedApplication(item, for: originals)
                try Task.checkCancellation()
                guard !isQuitting else { throw CancellationError() }
                let paths = originals.map(\.url)
                if let launch { try await launch(paths, url, folder) }
                else { try await openExternalFiles(paths, url, folder, afterMove: false) }
                recordJobLog(jobID: jobID, workflow: .application, step: "Open in Application",
                             message: "macOS accepted all \(paths.count) files for \(item.name).", affectedPath: root.url.path)
            }
        }
        exports.applicationOpenTask = task
        do {
            try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        } catch {
            if !(error is ExportValuePrompt) {
                showJobOutcome(JobStatus(id: jobID, workflow: .application, phase: error is CancellationError ? .stopped : .failed,
                                         destination: root.url.path, message: error.localizedDescription, titleOverride: item.name))
            }
            throw error
        }
    }
}
