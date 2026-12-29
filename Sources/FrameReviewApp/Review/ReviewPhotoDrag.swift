import AppKit
import FrameReviewCore
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class ReviewPhotoDrag: NSObject, NSDraggingSource {
    private(set) var selection: PhotoFileSelection?

    func begin(from view: NSView, event: NSEvent, grabbed capture: PhotoCapture, captures: [PhotoCapture],
               lease: FolderLease, workspace: Workspace, image: NSImage?) {
        guard !captures.isEmpty, selection == nil, !captures.contains(where: \.hasAmbiguousCompanions) else { return }
        if !lease.url.isFileURL {
            guard let server = workspace.serverReview, server.tab.lease === lease else { return }
            let inputs = PhotoFileSelection(captures, lease: lease)
            selection = inputs
            Task {
                do {
                    let drag = try await ServerPhotoDrag.pickup(inputs, from: server)
                    guard !workspace.isQuitting, view.window === event.window, NSEvent.pressedMouseButtons & 1 != 0 else {
                        selection = nil
                        return
                    }
                    start(from: view, event: event, grabbed: capture, captures: drag.photos, image: image, remote: drag)
                } catch {
                    selection = nil
                    if !(error is CancellationError) { workspace.notice = error.localizedDescription }
                }
            }
            return
        }
        let frozen = workspace.freezePhotoDrag(captures, lease: lease)
        selection = frozen
        workspace.acceptFileCommand(frozen)
        // AppKit publishes URLs at drag start. Internal drops resolve them again at the destination.
        Task {
            defer { workspace.finishFileCommand(frozen) }
            do {
                let current = try await workspace.currentPhotosForPasteboard(frozen)
                guard !workspace.isQuitting, view.window === event.window, NSEvent.pressedMouseButtons & 1 != 0 else {
                    selection = nil
                    return
                }
                start(from: view, event: event, grabbed: capture, captures: current, image: image)
            } catch {
                selection = nil
                workspace.notice = error.localizedDescription
            }
        }
    }

    private func start(from view: NSView, event: NSEvent, grabbed capture: PhotoCapture, captures: [PhotoCapture],
                       image: NSImage?, remote: ServerPhotoDrag? = nil) {
        let point = view.convert(event.locationInWindow, from: nil)
        let files = remote?.files ?? Self.outboundFiles(for: captures)
        let labels = Self.previewLabels(filename: capture.filename, photoCount: captures.count, files: files)
        let thumbnail = image ?? (remote == nil ? NSWorkspace.shared.icon(forFile: capture.primary.url.path) :
            NSWorkspace.shared.icon(for: UTType(filenameExtension: capture.primary.url.pathExtension) ?? .image))
        let preview = PhotoDragPreview(thumbnail: thumbnail, stacked: captures.count > 1,
                                       title: labels.title, detail: labels.detail)
        let colorScheme: ColorScheme = ReviewTheme.isDark(view.effectiveAppearance) ? .dark : .light
        let renderer = ImageRenderer(content: preview.environment(\.colorScheme, colorScheme))
        renderer.scale = view.window?.backingScaleFactor ?? 1
        let dragImage = renderer.nsImage
        let size = dragImage?.size ?? NSSize(width: 44, height: 44)
        let frame = NSRect(origin: NSPoint(x: point.x - 18, y: point.y - size.height / 2), size: size)
        let writers: [any NSPasteboardWriting]
        if let remote { writers = remote.providers() }
        else { writers = files.map { $0.url as NSURL } }
        let items = writers.enumerated().map { index, writer in
            let item = NSDraggingItem(pasteboardWriter: writer)
            item.setDraggingFrame(frame, contents: index == 0 ? (dragImage ?? thumbnail) : nil)
            return item
        }
        view.beginDraggingSession(with: items, event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        if selection?.lease.url.isFileURL == false { return context == .outsideApplication ? .copy : [] }
        return ReviewFileDrag.sourceOperations(in: context)
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        selection = nil
    }

    static func outboundFiles(for captures: [PhotoCapture]) -> [PhotoFile] {
        var seen = Set<URL>()
        var files: [PhotoFile] = []
        for capture in captures {
            if seen.insert(capture.primary.url).inserted { files.append(capture.primary) }
            for file in capture.files where seen.insert(file.url).inserted { files.append(file) }
        }
        return files
    }

    static func previewLabels(filename: String, photoCount: Int, files: [PhotoFile]) -> (title: String, detail: String?) {
        let title = photoCount == 1 ? filename : "\(photoCount.formatted()) photos"
        guard photoCount > 1 || files.count > 1 else { return (title, nil) }

        var rawCounts: [String: Int] = [:]
        var rasterCounts: [String: Int] = [:]
        var companions: [String: Int] = [:]
        for file in files {
            switch file.role {
            case .raw:
                rawCounts[file.url.pathExtension.uppercased(), default: 0] += 1
            case .developedImage:
                let suffix = file.url.pathExtension
                let format = PhotoFile.Kind.isJPEGExtension(suffix) ? "JPG" : suffix.uppercased()
                rasterCounts[format, default: 0] += 1
            case .sidecar, .audio:
                companions[file.url.pathExtension.uppercased(), default: 0] += 1
            }
        }

        func label(_ format: String, count: Int) -> String {
            count == 1 ? format : "\(count.formatted())\u{00A0}\(format)"
        }

        let formats = rawCounts.sorted { $0.key < $1.key } + rasterCounts.sorted { $0.key < $1.key }
        let formatLabels = formats.map { label($0.key, count: $0.value) }
        let extras = companions.sorted { $0.key < $1.key }.map { label($0.key, count: $0.value) }
        if photoCount > 1 { return (title, (formatLabels + extras).joined(separator: ", ")) }
        return (title, ([formatLabels.joined(separator: " + ")] + extras).joined(separator: " · "))
    }
}

private struct PhotoDragPreview: View {
    let thumbnail: NSImage
    let stacked: Bool
    let title: String
    let detail: String?
    private let textWidth: CGFloat = 131

    var body: some View {
        HStack(spacing: 8) {
            ZStack(alignment: .topTrailing) {
                if stacked {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(.tertiary)
                        .frame(width: 42, height: 36)
                }
                Image(nsImage: thumbnail)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 42, height: 36)
                    .background(.quaternary)
                    .clipShape(.rect(cornerRadius: 4))
                    .padding([.top, .trailing], stacked ? 3 : 0)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .allowsTightening(true)
                    .frame(maxWidth: textWidth, alignment: .leading)
                if let detail {
                    Text(verbatim: detail)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(width: textWidth, alignment: .leading)
                }
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
        .background(Color(nsColor: .windowBackgroundColor), in: .rect(cornerRadius: 9))
        .overlay {
            RoundedRectangle(cornerRadius: 9).strokeBorder(Color(nsColor: .separatorColor))
        }
    }
}

private struct ReceivedPhotoDrop {
    var files: [FolderLease] = []
    var stagedFiles: [FolderLease] = []
    var failures: [String] = []

    @concurrent func folders() async -> [FolderLease] {
        files.filter {
            guard !Task.isCancelled else { return false }
            let values = try? $0.url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
            return values?.isDirectory == true && values?.isPackage != true
        }
    }
}

private enum DroppedPhotoStaging {
    static func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "FrameReview-Drop-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        return url
    }

    static func supportsImageType(_ identifier: String) -> Bool {
        guard let type = UTType(identifier), type.conforms(to: .image),
              let suffix = type.preferredFilenameExtension else { return false }
        return PhotoFile.Kind.from(extension: suffix)?.isImage == true
    }

    static func stageImage(_ data: Data, number: Int, in directory: URL) throws -> FolderLease {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0,
              let identifier = CGImageSourceGetType(source), supportsImageType(identifier as String),
              let type = UTType(identifier as String), let suffix = type.preferredFilenameExtension else {
            throw HandoffAdmissionError(reason: "The dropped data is not a supported photo.")
        }
        let file = directory.appending(path: "Dropped Photo \(number).\(suffix)")
        try data.write(to: file, options: [.withoutOverwriting])
        return FolderLease(file)
    }

    static func checkPromisedFile(_ url: URL, in directory: URL) throws -> FolderLease {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard url.deletingLastPathComponent().resolvingSymlinksInPath() == directory.resolvingSymlinksInPath(),
              values.isRegularFile == true, values.isSymbolicLink != true else {
            throw HandoffAdmissionError(reason: "The promise did not deliver a regular file (\(url.lastPathComponent)).")
        }
        return FolderLease(url)
    }
}

struct PhotoDropDestination {
    let requestedURL: URL?
    let remote: ServerDropTarget?
    let lease: FolderLease?
    let identity: FolderScanRootIdentity?
    let problem: String?

    @MainActor init(_ url: URL?, workspace: Workspace) {
        requestedURL = url
        remote = url.flatMap { ServerDropTarget($0, in: workspace) }
        guard let url, url.isFileURL else {
            lease = nil
            identity = nil
            problem = nil
            return
        }
        do {
            if let opened = workspace.tabs.first(where: { $0.lease.url == url }) {
                lease = opened.lease
            } else {
                lease = FolderLease(url, parent: try workspace.access.authorization(for: url))
            }
            identity = FolderScanRootIdentity.identity(at: url)
            problem = identity == nil ? "The destination is unavailable." : nil
        } catch {
            lease = nil
            identity = nil
            problem = error.localizedDescription
        }
    }
}

@MainActor
extension Workspace {
    var canAcceptPhotoDrop: Bool {
        serverReview == nil && !isQuitting && !hasReviewModal && canUseFileWorker && reviewFileReplayID == nil
    }

    func canReceiveDrop(at url: URL?) -> Bool {
        if serverReview == nil { return canAcceptPhotoDrop && url?.isFileURL != false }
        guard let url, !isQuitting, canUseFileWorker, reviewFileReplayID == nil else { return false }
        return ServerDropTarget(url, in: self) != nil
    }

    /// Resolve once at the command boundary. An explicit click always owns its target.
    func fileTargets(in mode: ReviewMode, clicked: PhotoCapture? = nil) -> [PhotoCapture] {
        guard let tab = activeTab, tab.canReviewPhotos else { return [] }
        // File commands require a selection among thumbnails. All single-photo
        // inspection views use the displayed candidate, including Light Table.
        let inspecting = !tab.usesThumbnailSelection(in: mode)
        if let clicked {
            guard tab.byID[clicked.id] == clicked else { return [] }
            guard !inspecting, tab.selection.contains(clicked.id),
                  tab.positions(in: mode)[clicked.id] != nil else { return [clicked] }
        } else if inspecting {
            guard let frame = tab.editingTarget(in: mode).photo else { return [] }
            if previewWindow?.isVisible == true, !permitsPreviewMark(in: mode, for: frame) { return [] }
            return [frame]
        }
        return tab.selectedCaptures(in: mode)
    }

    func capturesForDragging(_ capture: PhotoCapture, in mode: ReviewMode? = nil) -> [PhotoCapture] {
        let photos = fileTargets(in: mode ?? activeReviewMode, clicked: capture)
        if !capture.primary.url.isFileURL {
            guard let server = serverReview, server.finderProblem(for: photos) == nil else { return [] }
        }
        return photos
    }

    func receiveNativePhotoDrop(_ sender: any NSDraggingInfo, into destination: PhotoDropDestination, opensFolders: Bool, move: Bool) -> Bool {
        if let source = (sender.draggingSource as? ReviewPhotoDrag)?.selection {
            return receivePhotoDrop(source, into: destination, move: move)
        }
        return receivePhotoDrop(sender.draggingPasteboard, destination: destination, opensFolders: opensFolders, move: move)
    }

    func freezePhotoDrag(_ captures: [PhotoCapture], lease: FolderLease) -> PhotoFileSelection {
        let selection = PhotoFileSelection(captures, lease: lease)
        // Include a save that finishes while the mouse is still held down.
        transferWorkflow.pendingDrop = selection
        return selection
    }

    func receivePhotoDrop(_ selection: PhotoFileSelection, into destination: PhotoDropDestination, move: Bool) -> Bool {
        if !selection.lease.url.isFileURL {
            return !move && destination.remote?.copy(selection) == true
        }
        let inputs = PhotoFileSelection(selection.captures, lease: selection.lease, duplicateInPlace: selection.duplicateInPlace)
        return startPhotoDrop(destination, opensFolders: false, move: move, selection: inputs) { ReceivedPhotoDrop() }
    }

    func receivePhotoDrop(_ pasteboard: NSPasteboard, into destination: URL?, opensFolders: Bool, move: Bool) -> Bool {
        receivePhotoDrop(pasteboard, destination: PhotoDropDestination(destination, workspace: self), opensFolders: opensFolders, move: move)
    }

    private func receivePhotoDrop(
        _ pasteboard: NSPasteboard, destination: PhotoDropDestination, opensFolders: Bool, move: Bool
    ) -> Bool {
        guard canReceiveDrop(at: destination.requestedURL), destination.requestedURL != nil || opensFolders,
              destination.remote == nil || !move else { return false }
        let items = pasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self, NSURL.self, NSPasteboardItem.self],
                                           options: [.urlReadingFileURLsOnly: true]) ?? []
        guard !items.isEmpty else { return false }
        var received = ReceivedPhotoDrop()
        var images: [(Int, Data)] = []
        var receivers: [NSFilePromiseReceiver] = []
        for (index, object) in items.enumerated() {
            if let promise = object as? NSFilePromiseReceiver {
                receivers.append(promise)
            } else if let url = object as? URL, url.isFileURL {
                received.files.append(FolderLease(url))
            } else if let item = object as? NSPasteboardItem,
                      let type = item.types.first(where: { DroppedPhotoStaging.supportsImageType($0.rawValue) }),
                      let data = item.data(forType: type) {
                images.append((index + 1, data))
            } else {
                received.failures.append("A dropped item could not be opened.")
            }
        }
        if images.isEmpty && receivers.isEmpty {
            return startPhotoDrop(destination, opensFolders: opensFolders, move: move, files: received.files) { received }
        }
        let staging: URL
        do {
            staging = try DroppedPhotoStaging.directory()
        } catch {
            reportDropFailure(error, at: destination.requestedURL, title: "Receive Drop")
            return false
        }

        let (promises, publish) = AsyncStream<Result<FolderLease, Error>>.makeStream()
        var pending = 0
        if !receivers.isEmpty {
            let queue = OperationQueue()
            queue.qualityOfService = .userInitiated
            let receivePromise: @Sendable (URL, Error?) -> Void = { url, error in
                if let error {
                    publish.yield(.failure(error))
                } else {
                    publish.yield(Result { try DroppedPhotoStaging.checkPromisedFile(url, in: staging) })
                }
            }
            for promise in receivers {
                promise.receivePromisedFiles(atDestination: staging, options: [:], operationQueue: queue, reader: receivePromise)
                pending += max(1, promise.fileNames.isEmpty ? promise.fileTypes.count : promise.fileNames.count)
            }
        }
        let promisedCount = pending
        return startPhotoDrop(destination, opensFolders: opensFolders, move: move, staging: staging, files: received.files) {
            defer { publish.finish() }
            for (number, data) in images {
                do {
                    let file = try await Task.detached(priority: .userInitiated) {
                        try DroppedPhotoStaging.stageImage(data, number: number, in: staging)
                    }.value
                    received.stagedFiles.append(file)
                } catch {
                    received.failures.append(error.localizedDescription)
                }
            }
            var remaining = promisedCount
            if remaining > 0 {
                for await file in promises {
                    switch file {
                    case .success(let lease): received.stagedFiles.append(lease)
                    case .failure(let error): received.failures.append(error.localizedDescription)
                    }
                    remaining -= 1
                    if remaining == 0 { break }
                }
            }
            return received
        }
    }

    func receivePhotoDrop(_ providers: [NSItemProvider], into destination: URL?, opensFolders: Bool, move: Bool) -> Bool {
        guard canReceiveDrop(at: destination), destination != nil || opensFolders, serverReview == nil || !move else { return false }
        let accepted = providers.filter {
            $0.canLoadObject(ofClass: NSURL.self) || $0.canLoadObject(ofClass: DroppedFileURL.self)
        }
        guard !accepted.isEmpty else { return false }
        let (stream, continuation) = AsyncStream<(Int, FolderLease?)>.makeStream()
        for (index, provider) in accepted.enumerated() {
            let receive: @Sendable (URL?) -> Void = { url in
                continuation.yield((index, url.flatMap { $0.isFileURL ? FolderLease($0) : nil }))
            }
            if provider.canLoadObject(ofClass: NSURL.self) {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in receive(url) }
            } else {
                _ = provider.loadObject(ofClass: DroppedFileURL.self) { object, _ in
                    receive((object as? DroppedFileURL)?.url)
                }
            }
        }
        let count = accepted.count
        return startPhotoDrop(PhotoDropDestination(destination, workspace: self), opensFolders: opensFolders, move: move) {
            defer { continuation.finish() }
            var files = Array<FolderLease?>(repeating: nil, count: count)
            var remaining = count
            for await (index, file) in stream {
                files[index] = file
                remaining -= 1
                if remaining == 0 { break }
            }
            let received = files.compactMap { $0 }
            return ReceivedPhotoDrop(files: received, failures: received.count == count ? [] : ["A dropped file could not be opened."])
        }
    }

    @discardableResult
    private func startPhotoDrop(
        _ destination: PhotoDropDestination, opensFolders: Bool, move: Bool, staging: URL? = nil,
        selection: PhotoFileSelection? = nil, files: [FolderLease] = [],
        receive: @escaping @MainActor () async -> ReceivedPhotoDrop
    ) -> Bool {
        let folder = destination.requestedURL
        guard canReceiveDrop(at: folder), folder != nil || opensFolders,
              serverReview == nil || (!move && destination.remote?.current == true) else {
            if let staging { try? FileManager.default.removeItem(at: staging) }
            return false
        }
        let history = destination.remote == nil
            ? beginReviewAction("Receive Drop", leases: [destination.lease].compactMap { $0 }, targets: [])
            : nil
        let id = history?.id ?? UUID()
        let upload = destination.remote?.reserveUpload(id)
        guard destination.remote == nil || upload != nil else {
            if let staging { try? FileManager.default.removeItem(at: staging) }
            return false
        }
        func dropSourceCandidates(_ files: [FolderLease]) -> PhotoFileSelection? {
            guard let first = files.first else { return nil }
            let matches = reviewedSourceCandidates(for: files.map(\.url))
            return matches.isEmpty ? nil : PhotoFileSelection(matches, lease: first)
        }
        let initial = selection ?? dropSourceCandidates(files)
        func accept(_ inputs: PhotoFileSelection, provisional: Bool = false) {
            acceptFileCommand(inputs, transferID: id, access: move ? .removal : .read,
                              explicitFiles: selection == nil, provisional: provisional)
        }
        if let initial { accept(initial, provisional: selection == nil && !files.isEmpty) }
        let status = JobStatus(id: id, workflow: .application, phase: .preparing, destination: folder?.path,
                                  titleOverride: move && selection != nil ? "Moving Photos" : "Receiving Drop")
        transferWorkflow.enqueueFileJob(status) { [self] in
            var inputs = initial
            defer {
                upload?.files.finish()
                if let history, !history.settled { reviewUndoHistory.finish(history, with: nil) }
                transferWorkflow.reservations?[id] = nil
                if let inputs { finishFileCommand(inputs) }
                if let staging { try? FileManager.default.removeItem(at: staging) }
            }
            if selection == nil, let preliminary = inputs, !files.isEmpty {
                let exact = await Self.filterMatchingMembersOffMain(candidates: preliminary.captures, files: files.map(\.url))
                if exact.isEmpty {
                    finishFileCommand(preliminary)
                    inputs = nil
                } else {
                    let exactIDs = Set(exact.map(\.id))
                    let targetSelection = exact == preliminary.captures ? preliminary : PhotoFileSelection(exact, lease: preliminary.lease)
                    if let cmd = metadataSaves.fileCommands.removeValue(forKey: ObjectIdentifier(preliminary)) {
                        let recomputedProblem = exact.lazy.compactMap { cmd.provisionalProblems[$0.id] }.first
                        // Narrow barrier first (releases any waiters only on non-matching same-name photos).
                        metadataSaves.worker.narrowFileBarrier(cmd.barrier, to: exact, problem: recomputedProblem)
                        // Filter the frozen admission-time selection writes (never re-read live writes after await).
                        let filteredEarlier = cmd.earlierByCapture.filter { !$0.captureIDs.isDisjoint(with: exactIDs) }
                        metadataSaves.fileCommands[ObjectIdentifier(targetSelection)] = .init(
                            targetSelection, barrier: cmd.barrier, earlierByCapture: filteredEarlier
                        )
                        // Release frozen autosave snapshots for excluded same-name candidates (zero premature flush),
                        // and flush ONLY the pre-existing snapshots frozen at admission for confirmed drop targets.
                        for (captureID, snapshot) in cmd.provisionalAutosaves {
                            if exactIDs.contains(captureID) {
                                submitFrozenProvisionalAutosave(snapshot, aheadOfBarrier: cmd.barrier.id)
                            } else {
                                releaseProvisionalAutosave(snapshot, barrierID: cmd.barrier.id)
                            }
                        }
                    }
                    inputs = targetSelection
                }
            }
            var received = await receive()
            // Providers can identify their files only on delivery. A queued
            // successor cannot be made a dependency of the current worker.
            if files.isEmpty, inputs == nil, let first = received.files.first {
                let matches = await reviewedSourcesOffMain(for: received.files.map(\.url))
                if !matches.isEmpty {
                    let delivered = PhotoFileSelection(matches, lease: first)
                    accept(delivered)
                    inputs = delivered
                    if transferWorkflow.fileJobs.count > 1,
                       let command = metadataSaves.fileCommands[ObjectIdentifier(delivered)],
                       command.hasEarlierDependencies {
                        received.failures.append("The dropped files arrived during another change to these photos. Check the files before dropping them again.")
                    }
                }
            }
            let folders = await received.folders()
            if Task.isCancelled {
                reportDropFailure(CancellationError(), at: folder, title: "Receive Drop", id: id)
                return
            }
            guard !isQuitting || upload != nil else { return }
            if !folders.isEmpty {
                if destination.remote != nil && (!opensFolders || folders.count != received.files.count || !received.stagedFiles.isEmpty) {
                    reportDropFailure(RemoteError("Drop files to upload, or drop a folder on the Contact Sheet to open it."),
                                      at: folder, title: "Receive Drop", id: id)
                    return
                }
                if opensFolders { openDroppedFolders(folders) }
                else { received.failures.append("Drop folders on the contact sheet to open them.") }
                let folderURLs = Set(folders.map(\.url))
                received.files.removeAll { folderURLs.contains($0.url) }
            }
            let hasFiles = !received.files.isEmpty || !received.stagedFiles.isEmpty || selection != nil
            guard hasFiles else {
                if !received.failures.isEmpty {
                    reportDropFailure(HandoffAdmissionError(reason: received.failures.joined(separator: "\n")),
                                      at: folder, title: "Receive Drop", id: id)
                }
                return
            }
            if let upload {
                defer { withExtendedLifetime(received) {} }
                do {
                    if !received.failures.isEmpty { throw RemoteError(received.failures.joined(separator: "\n")) }
                    let input: PhotoDropPlan.Input
                    if let selection {
                        input = .photos(try await currentPhotosForPasteboard(selection))
                    } else {
                        if let inputs { try await awaitEarlierMetadata(for: inputs) }
                        input = .files(received.files.map(\.url))
                    }
                    let source = try await RemoteUpload.prepare(input, staged: received.stagedFiles.map(\.url))
                    try Task.checkCancellation()
                    upload.files.yield(source)
                    await upload.task.value
                } catch {
                    reportDropFailure(error, at: folder, title: "Upload Files", id: id)
                }
            } else if let history {
                await transferDroppedPhotos(received, selection: selection, inputs: inputs, into: destination,
                                            move: move && folders.isEmpty, history: history)
            }
        }
        return true
    }

    func duplicatePhotosAction(in mode: ReviewMode) -> ReviewCommandAction {
        guard let tab = activeTab, tab.canWrite, canAcceptPhotoDrop else { return .unavailable }
        guard let photos = deliverySelection(in: mode, loadingHistory: true) else { return .unavailable }
        let lease = tab.lease
        return .init(isEnabled: true) {
            let ids = Set(photos.map(\.id))
            @MainActor func duplicate(_ current: [PhotoCapture]) {
                guard tab.lease === lease else { return }
                let request = PhotoFileSelection(current, lease: lease, duplicateInPlace: true)
                _ = self.receivePhotoDrop(request, into: PhotoDropDestination(lease.url, workspace: self), move: false)
            }
            if !self.deferPhotoCommand(retaining: photos, in: tab, matching: ids.contains, resume: duplicate) {
                duplicate(photos)
            }
        }
    }

    func reserveDrop(_ plan: FileJob, for drop: PhotoDropPlan) async throws {
        let paths = plan.items.flatMap { [$0.source, $0.destination] }
        if let reason = newTransferPlanBlock(for: paths, excluding: plan.id) { throw HandoffAdmissionError(reason: reason) }
        if await hasUnfinishedMetadataEditOffMain(removing: drop.filesToRemove(in: plan)) {
            throw HandoffAdmissionError(reason: "Finish the metadata edits before moving or replacing these files.")
        }
        transferWorkflow.reservations?[plan.id] = TransferReservation(
            captureIDs: Set(paths.map { CopyDestinations.captureID(for: $0) }), kind: .copy)
    }

    private func transferDroppedPhotos(
        _ received: ReceivedPhotoDrop, selection: PhotoFileSelection?, inputs: PhotoFileSelection?,
        into destination: PhotoDropDestination, move: Bool, history: ReviewHistoryAction
    ) async {
        let id = history.id
        let subject = received.files.contains { PhotoFile.Kind.from(extension: $0.url.pathExtension)?.isImage != true }
            ? "Files" : "Photos"
        let title = selection?.duplicateInPlace == true ? "Duplicate Photos" : (move ? "Move " : "Copy ") + subject
        history.name = title
        var diagnostic = JobLogEvent.Context(action: title)
        var failureStage = FileOperationFailure.Stage.plan
        do {
            if !received.failures.isEmpty { throw HandoffAdmissionError(reason: received.failures.joined(separator: "\n")) }
            guard let lease = destination.lease, let identity = destination.identity else {
                throw HandoffAdmissionError(reason: destination.problem ?? "Open a destination folder before dropping files.")
            }
            await loadPhotoTransferHistory()
            if let inputs { try await awaitEarlierMetadata(for: inputs) }
            let sources = selection?.captures.flatMap(\.files).map(\.url) ?? received.files.map(\.url)
            if move {
                let parents = Set(sources.map { $0.deletingLastPathComponent() })
                let retained = received.files + [selection?.lease].compactMap { $0 }
                history.retainDropSources(access.authorizations(for: parents, retaining: retained))
            }
            let input: PhotoDropPlan.Input = selection.map { .photos($0.captures) } ?? .files(sources)
            guard let operations, let drop = try await PhotoDropPlan.prepare(
                input, staged: received.stagedFiles.map(\.url), move: move, destination: lease.url, identity: identity
            ) else {
                throw HandoffAdmissionError(reason: "The destination changed while receiving the drop.")
            }
            let groups = drop.groups
            guard !groups.isEmpty else { return }
            for group in groups {
                if let capture = group.reviewedCapture, let reason = executionHandoffBlock(for: capture) {
                    throw HandoffAdmissionError(reason: reason)
                }
            }
            defer { withExtendedLifetime((received, selection, lease)) {} }
            let reserve: @Sendable (FileJob) async throws -> Void = { [self] plan in
                try await reserveDrop(plan, for: drop)
            }
            let plan: FileJob
            if selection?.duplicateInPlace == true {
                plan = try await operations.planDuplicates(groups, jobID: id, beforeCommit: reserve)
            } else {
                let preview = try await operations.previewPhotoTransfer(groups: groups, destination: lease.url, jobID: id)
                let duplicate = !preview.conflicts.isEmpty && drop.copyInPlace
                let choices: [Int: PhotoTransferConflictChoice]? = if duplicate { preview.keepBothChoices } else {
                    await choosePhotoTransferConflicts(preview)
                }
                guard let choices else { throw CancellationError() }
                let order = selection == nil ? sources + received.stagedFiles.map(\.url) : []
                guard let accepted = try await operations.confirmPhotoTransfer(
                    preview, choices: choices, finderOrder: order, beforeCommit: reserve
                ) else {
                    throw FileOperationError.noFiles
                }
                plan = accepted
            }
            diagnostic.transferID = plan.id
            recordJobLog(jobID: id, workflow: .application, step: "Start",
                         message: "\(plan.items.count) files", affectedPath: lease.url.path, context: diagnostic)
            let members = plan.items.filter { drop.movingGroups.contains($0.group) }
            let movedGroups = Set(members.lazy.map(\.group))
            let affected = holdReviewForChanges(at: members.map(\.source) + plan.items.map(\.destination))
            defer { resumeReview(affected) }
            if !movedGroups.isEmpty {
                history.name = plan.isFileDrop ? "Move Files" : (movedGroups.count == 1 ? "photo move" : "move of \(movedGroups.count) photos")
            }
            dropJobStatus = JobStatus(id: id, workflow: .application, phase: .running,
                                      progress: .init(completed: 0, total: plan.items.count),
                                      destination: lease.url.path, titleOverride: (move ? "Moving " : "Copying ") + subject)
            failureStage = .writeCopy
            let copy = try await runPhotoTransfer(plan, operations: operations, statusID: id, history: history)
            let primary = copy.copyDestinations.primary
            diagnostic.transfer = .init(primary: .init(completed: primary.completed, total: primary.total),
                                        backup: nil, backupPath: nil)
            guard copy.isComplete else {
                let failed = copy.items.first { $0.status == .failed }
                diagnostic.failure = failed?.failure
                diagnostic.role = failed?.role
                diagnostic.sourcePath = failed?.source.path
                throw HandoffAdmissionError(reason: failed?.error ?? "Some files could not be copied.")
            }
            if movedGroups.isEmpty {
                await retainVerifiedCopies(copy, history: history)
            } else {
                failureStage = .retireSource
                try await finishPhotoMove(copy, operations: operations, history: history, statusID: id, groups: movedGroups)
            }
            let finished = subject + (movedGroups.isEmpty ? " Copied" : " Moved")
            showJobOutcome(JobStatus(id: id, workflow: .application, phase: .done,
                                     destination: lease.url.path, message: "\(copy.completedCount) files done.",
                                     titleOverride: finished), context: diagnostic)
        } catch {
            if diagnostic.failure == nil { diagnostic.failure = .init(stage: failureStage, error: error) }
            reportDropFailure(error, at: destination.requestedURL, title: title, id: id, context: diagnostic)
        }
    }

    private func choosePhotoTransferConflicts(_ preview: PhotoTransferPreview) async -> [Int: PhotoTransferConflictChoice]? {
        var choices: [Int: PhotoTransferConflictChoice] = [:]
        var applyToAll: PhotoTransferConflictChoice?
        for (index, conflict) in preview.conflicts.enumerated() {
            guard !isQuitting, !Task.isCancelled, !hasReviewModal, canUseFileWorker else { return nil }
            if let applyToAll, applyToAll != .replace || conflict.replacementBlock == nil {
                choices[conflict.id] = applyToAll
                continue
            }
            guard let (choice, appliesToAll) = await presentPhotoTransferConflict(conflict, in: preview.destination,
                                                                              offersApplyToAll: index + 1 < preview.conflicts.count) else {
                return nil
            }
            choices[conflict.id] = choice
            if appliesToAll { applyToAll = choice }
        }
        return choices
    }

    private func presentPhotoTransferConflict(_ conflict: PhotoTransferConflict, in folder: URL,
                                          offersApplyToAll: Bool) async -> (PhotoTransferConflictChoice, Bool)? {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "“\(conflict.filename)” conflicts with a name in “\(folder.lastPathComponent)”."
        if let block = conflict.replacementBlock {
            alert.informativeText = block.localizedDescription
        } else {
            alert.informativeText = "Replace moves the earlier files to the Trash."
        }
        alert.addButton(withTitle: "Keep Both")
        alert.addButton(withTitle: "Stop").keyEquivalent = "\u{1b}"
        if conflict.replacementBlock == nil { alert.addButton(withTitle: "Replace").hasDestructiveAction = true }
        alert.showsSuppressionButton = offersApplyToAll
        alert.suppressionButton?.title = "Apply to All"

        let window = keyReviewWindow == .preview ? previewWindow : contactSheetWindow
        photoTransferConflictAlert = alert
        defer { photoTransferConflictAlert = nil }
        let response: NSApplication.ModalResponse
        if let window, window.isVisible, window.attachedSheet == nil {
            response = await alert.beginSheetModal(for: window)
        } else {
            response = alert.runModal()
        }
        let applyToAll = alert.suppressionButton?.state == .on
        switch response {
        case .alertFirstButtonReturn: return (.keepBoth, applyToAll)
        case .alertThirdButtonReturn where conflict.replacementBlock == nil: return (.replace, applyToAll)
        default: return nil
        }
    }

    func cancelPhotoTransferConflict() {
        guard let conflictWindow = photoTransferConflictAlert?.window else { return }
        if let parent = conflictWindow.sheetParent {
            parent.endSheet(conflictWindow, returnCode: .cancel)
        } else if NSApp.modalWindow === conflictWindow {
            NSApp.abortModal()
        }
    }

    private func reportDropFailure(_ error: Error, at folder: URL?, title: String, id: UUID = UUID(),
                                   context: JobLogEvent.Context = .init()) {
        let stopped = error is CancellationError
        showJobOutcome(JobStatus(id: id, workflow: .application, phase: stopped ? .stopped : .failed,
                                 destination: folder?.path, message: stopped ? "Stopped." : error.localizedDescription,
                                 titleOverride: title), context: context)
    }
}
