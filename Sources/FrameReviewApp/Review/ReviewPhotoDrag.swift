import AppKit
import FrameReviewCore
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class ReviewPhotoDrag: NSObject, NSDraggingSource {
    private(set) var selection: (captures: [PhotoCapture], lease: FolderLease)?

    func begin(from view: NSView, event: NSEvent, grabbed capture: PhotoCapture, captures: [PhotoCapture],
               lease: FolderLease, image: NSImage?) {
        guard !captures.isEmpty, selection == nil else { return }
        selection = (captures, lease)
        let point = view.convert(event.locationInWindow, from: nil)
        let files = Self.outboundFiles(for: captures)
        let labels = Self.previewLabels(filename: capture.filename, photoCount: captures.count, files: files)
        let thumbnail = image ?? NSWorkspace.shared.icon(forFile: capture.primary.url.path)
        let preview = PhotoDragPreview(thumbnail: thumbnail, stacked: captures.count > 1,
                                       title: labels.title, detail: labels.detail)
        let colorScheme: ColorScheme = ReviewTheme.isDark(view.effectiveAppearance) ? .dark : .light
        let renderer = ImageRenderer(content: preview.environment(\.colorScheme, colorScheme))
        renderer.scale = view.window?.backingScaleFactor ?? 1
        let dragImage = renderer.nsImage
        let size = dragImage?.size ?? NSSize(width: 44, height: 44)
        let frame = NSRect(origin: NSPoint(x: point.x - 18, y: point.y - size.height / 2), size: size)
        let items = files.enumerated().map { index, file in
            let item = NSDraggingItem(pasteboardWriter: file.url as NSURL)
            item.setDraggingFrame(frame, contents: index == 0 ? (dragImage ?? thumbnail) : nil)
            return item
        }
        view.beginDraggingSession(with: items, event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        ReviewFileDrag.sourceOperations(in: context)
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        selection = nil
    }

    static func outboundFiles(for captures: [PhotoCapture]) -> [PhotoFile] {
        var seen = Set<URL>()
        return captures.flatMap { capture in
            [capture.primary] + capture.files.filter {
                $0 != capture.primary && ($0.kind.isImage || $0.kind == .xmp)
            }
        }.filter { seen.insert($0.url).inserted }
    }

    static func previewLabels(filename: String, photoCount: Int, files: [PhotoFile]) -> (title: String, detail: String?) {
        let title = photoCount == 1 ? filename : "\(photoCount.formatted()) photos"
        guard photoCount > 1 || files.count > 1 else { return (title, nil) }

        var rawCounts: [String: Int] = [:]
        var rasterCounts: [String: Int] = [:]
        var xmpCount = 0
        for file in files {
            switch file.kind {
            case .raw:
                rawCounts[file.url.pathExtension.uppercased(), default: 0] += 1
            case .raster:
                let suffix = file.url.pathExtension
                let format = PhotoFile.Kind.isJPEGExtension(suffix) ? "JPG" : suffix.uppercased()
                rasterCounts[format, default: 0] += 1
            case .xmp:
                xmpCount += 1
            case .adjustment, .audio:
                break
            }
        }

        func label(_ format: String, count: Int) -> String {
            count == 1 ? format : "\(count.formatted())\u{00A0}\(format)"
        }

        let formats = rawCounts.sorted { $0.key < $1.key } + rasterCounts.sorted { $0.key < $1.key }
        let formatLabels = formats.map { label($0.key, count: $0.value) }
        if photoCount > 1 {
            let labels = xmpCount == 0 ? formatLabels : formatLabels + [label("XMP", count: xmpCount)]
            return (title, labels.joined(separator: ", "))
        }
        let images = formatLabels.joined(separator: " + ")
        return (title, xmpCount == 0 ? images : "\(images) · \(label("XMP", count: xmpCount))")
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
}

private enum NativePhotoDropItem {
    case file(FolderLease)
    case image(Data)
    case promise(NSFilePromiseReceiver)
    case unsupported

    @MainActor static func read(from pasteboard: NSPasteboard) -> [Self] {
        let objects = pasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self, NSURL.self, NSPasteboardItem.self],
                                            options: [.urlReadingFileURLsOnly: true]) ?? []
        return objects.map { object in
            if let promise = object as? NSFilePromiseReceiver { return .promise(promise) }
            if let url = object as? URL, url.isFileURL { return .file(FolderLease(url)) }
            if let item = object as? NSPasteboardItem,
               let type = item.types.first(where: { DroppedPhotoStaging.supportsImageType($0.rawValue) }),
               let data = item.data(forType: type) { return .image(data) }
            return .unsupported
        }
    }

    var needsStaging: Bool {
        switch self {
        case .image, .promise: true
        case .file, .unsupported: false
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
              values.isRegularFile == true, values.isSymbolicLink != true,
              let kind = PhotoFile.Kind.from(extension: url.pathExtension) else {
            throw HandoffAdmissionError(reason: "The promise did not deliver a supported photo (\(url.lastPathComponent)).")
        }
        if kind == .xmp { return FolderLease(url) }
        guard kind.isImage,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(source) > 0 else {
            throw HandoffAdmissionError(reason: "The promise did not deliver a supported photo (\(url.lastPathComponent)).")
        }
        return FolderLease(url)
    }
}

struct PhotoDropDestination {
    let requestedURL: URL?
    let lease: FolderLease?
    let identity: FolderScanRootIdentity?
    let problem: String?

    @MainActor init(_ url: URL?, workspace: Workspace) {
        requestedURL = url
        guard let url else {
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
        !isQuitting && !hasReviewModal && !runningTransfer && dropTransferTask == nil && reviewFileReplayID == nil
    }

    func capturesForDragging(_ capture: PhotoCapture, in mode: ReviewMode? = nil) -> [PhotoCapture] {
        guard let tab = activeTab, tab.selection.contains(capture.id) else { return [capture] }
        return tab.selectedCaptures(in: mode ?? activeReviewMode)
    }

    func receiveNativePhotoDrop(_ sender: any NSDraggingInfo, into destination: PhotoDropDestination, opensFolders: Bool, move: Bool) -> Bool {
        if let source = (sender.draggingSource as? ReviewPhotoDrag)?.selection {
            return startPhotoDrop(destination, opensFolders: opensFolders, move: move, selection: source,
                                  receive: { ReceivedPhotoDrop() })
        }
        return receivePhotoDrop(sender.draggingPasteboard, destination: destination, opensFolders: opensFolders, move: move)
    }

    func receivePhotoDrop(_ pasteboard: NSPasteboard, into destination: URL?, opensFolders: Bool, move: Bool) -> Bool {
        receivePhotoDrop(pasteboard, destination: PhotoDropDestination(destination, workspace: self), opensFolders: opensFolders, move: move)
    }

    private func receivePhotoDrop(
        _ pasteboard: NSPasteboard, destination: PhotoDropDestination, opensFolders: Bool, move: Bool
    ) -> Bool {
        guard canAcceptPhotoDrop, destination.requestedURL != nil || opensFolders else { return false }
        let items = NativePhotoDropItem.read(from: pasteboard)
        guard !items.isEmpty else { return false }
        let staging: URL?
        do {
            staging = try items.contains(where: \.needsStaging) ? DroppedPhotoStaging.directory() : nil
        } catch {
            reportDropFailure(error, at: destination.requestedURL, title: "Receive Drop")
            return false
        }

        let (promises, publish) = AsyncStream<Result<FolderLease, Error>>.makeStream()
        let queue = OperationQueue()
        queue.qualityOfService = .userInitiated
        var pending = 0
        if let staging {
            let receivePromise: @Sendable (URL, Error?) -> Void = { url, error in
                if let error {
                    publish.yield(.failure(error))
                } else {
                    publish.yield(Result { try DroppedPhotoStaging.checkPromisedFile(url, in: staging) })
                }
            }
            for case let .promise(promise) in items {
                promise.receivePromisedFiles(atDestination: staging, options: [:], operationQueue: queue, reader: receivePromise)
                pending += max(1, promise.fileNames.isEmpty ? promise.fileTypes.count : promise.fileNames.count)
            }
        }
        let promisedCount = pending
        return startPhotoDrop(destination, opensFolders: opensFolders, move: move, staging: staging) {
            defer { publish.finish() }
            var received = ReceivedPhotoDrop()
            for (index, item) in items.enumerated() {
                switch item {
                case .file(let file):
                    received.files.append(file)
                case .image(let data):
                    guard let staging else { continue }
                    do {
                        let file = try await Task.detached(priority: .userInitiated) {
                            try DroppedPhotoStaging.stageImage(data, number: index + 1, in: staging)
                        }.value
                        received.stagedFiles.append(file)
                    } catch {
                        received.failures.append(error.localizedDescription)
                    }
                case .promise: break
                case .unsupported: received.failures.append("A dropped item was not a photo or folder.")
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
        guard canAcceptPhotoDrop, destination != nil || opensFolders else { return false }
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
        selection: (captures: [PhotoCapture], lease: FolderLease)? = nil,
        receive: @escaping @MainActor () async -> ReceivedPhotoDrop
    ) -> Bool {
        let folder = destination.requestedURL
        guard canAcceptPhotoDrop, folder != nil || opensFolders else {
            if let staging { try? FileManager.default.removeItem(at: staging) }
            return false
        }
        let id = UUID()
        dropJobStatus = JobStatus(id: id, workflow: .application, phase: .preparing, destination: folder?.path,
                                  titleOverride: move ? "Moving Photos" : "Receiving Drop")
        dropTransferTask = Task {
            defer {
                dropTransferTask = nil
                dropJobStatus = nil
                if let staging { try? FileManager.default.removeItem(at: staging) }
            }
            var received = await receive()
            guard !isQuitting, !hasReviewModal else { return }
            let folders = received.files.filter {
                let values = try? $0.url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
                return values?.isDirectory == true && values?.isPackage != true
            }
            if !folders.isEmpty {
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
            await transferDroppedPhotos(received, selection: selection, into: destination,
                                        move: move && folders.isEmpty, id: id)
        }
        return true
    }

    func duplicateSelectedPhotos(_ explicitCaptures: [PhotoCapture]? = nil) {
        guard let tab = activeTab, tab.canWrite, dropTransferTask == nil, !runningTransfer, !hasReviewModal, !isQuitting else { return }
        let captures = explicitCaptures ?? currentSelection
        guard !captures.isEmpty else { return }
        let id = UUID()
        let lease = tab.lease
        dropJobStatus = JobStatus(id: id, workflow: .application, phase: .preparing,
                                  destination: lease.url.path, titleOverride: "Duplicating Photos")
        dropTransferTask = Task {
            defer {
                dropJobStatus = nil
                dropTransferTask = nil
            }
            do {
                try await self.awaitMetadataForDelivery(captures)
                guard !isQuitting, self.activeTab === tab, self.operations != nil, !self.runningTransfer else { return }
                let latest = captures.compactMap { tab.byID[$0.id] }
                guard latest.count == captures.count else { return }
                for capture in latest {
                    guard let operations else { return }
                    let group = PhotoCopyGroup(files: capture.files.map(\.url), reviewedCapture: capture)
                    let preview = try await operations.previewPhotoTransfer(groups: [group], destination: capture.directory)
                    guard let plan = try await operations.confirmPhotoTransfer(preview, choices: keepBothChoices(for: preview)) else {
                        return
                    }
                    let result = try await operations.run(jobID: plan.id)
                    guard result.isComplete else {
                        throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: capture.filename])
                    }
                }
                if !tab.isLoading { scan(tab) }
                showJobOutcome(JobStatus(id: id, workflow: .application, phase: .done, destination: lease.url.path,
                                         titleOverride: "Photos Duplicated"))
                withExtendedLifetime(lease) {}
            } catch {
                reportDropFailure(error, at: lease.url, title: "Duplicate Photos", id: id)
            }
        }
    }

    private func transferDroppedPhotos(
        _ received: ReceivedPhotoDrop, selection: (captures: [PhotoCapture], lease: FolderLease)?,
        into destination: PhotoDropDestination, move: Bool, id: UUID
    ) async {
        let title = move ? "Move Photos" : "Copy Photos"
        var diagnostic = JobLogEvent.Context(action: title)
        var failureStage = FileOperationFailure.Stage.plan
        var failures = received.failures
        do {
            guard let lease = destination.lease, let identity = destination.identity,
                  FolderScanRootIdentity.identity(at: lease.url) == identity else {
                throw HandoffAdmissionError(reason: destination.problem ?? "Open a destination folder before dropping photos.")
            }
            let destinationURL = lease.url.resolvingSymlinksInPath()
            var groups: [PhotoCopyGroup] = []
            var originalGroupCount = 0
            if let selection {
                try await awaitMetadataForDelivery(selection.captures)
                guard !isQuitting, !hasReviewModal, !runningTransfer else { return }
                let captures = selection.captures.map { original in
                    tabs.lazy.compactMap { $0.byID[original.id] }.first ?? original
                }
                for capture in captures where !move || capture.directory.resolvingSymlinksInPath().path != destinationURL.path {
                    guard !capture.hasAmbiguousCompanions else {
                        throw HandoffAdmissionError(reason: "Resolve the ambiguous companions for \(capture.filename) before copying it.")
                    }
                    if move, let reason = deliveryHandoffBlock(for: capture) {
                        throw HandoffAdmissionError(reason: reason)
                    }
                    groups.append(PhotoCopyGroup(files: capture.files.map(\.url), reviewedCapture: capture))
                }
                originalGroupCount = groups.count
            } else {
                groups = photoCopyGroups(for: received.files, excluding: move ? destinationURL : nil, failures: &failures)
                if move {
                    let requested = groups
                    groups = try await Task.detached(priority: .userInitiated) {
                        try requested.map { group in
                            let anchor = group.files.first { PhotoFile.Kind.from(extension: $0.pathExtension)?.isImage == true }
                            guard let anchor, let capture = try PhotoLibrary.currentCapture(containing: anchor),
                                  Set(group.files.map { $0.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent($0.lastPathComponent) })
                                    .isSubset(of: Set(capture.files.map(\.url))) else {
                                throw HandoffAdmissionError(reason: "Couldn’t verify the companions for \(group.files[0].lastPathComponent).")
                            }
                            return PhotoCopyGroup(files: capture.files.map(\.url), reviewedCapture: capture)
                        }
                    }.value
                }
                originalGroupCount = groups.count
                groups += photoCopyGroups(for: received.stagedFiles, excluding: destinationURL, failures: &failures)
            }
            if !failures.isEmpty { throw HandoffAdmissionError(reason: failures.joined(separator: "\n")) }
            guard !groups.isEmpty else {
                if !failures.isEmpty { throw HandoffAdmissionError(reason: failures.joined(separator: "\n")) }
                return
            }
            guard let operations, FolderScanRootIdentity.identity(at: lease.url) == identity else {
                throw HandoffAdmissionError(reason: "The destination changed while receiving the drop.")
            }
            defer { withExtendedLifetime((received, selection, lease)) {} }
            let preview = try await operations.previewPhotoTransfer(groups: groups, destination: lease.url)
            let duplicate = !move && groups.allSatisfy { group in
                group.files.first?.deletingLastPathComponent().resolvingSymlinksInPath().path == destinationURL.path
            }
            let choices: [Int: PhotoTransferConflictChoice]? = if duplicate { keepBothChoices(for: preview) } else {
                await choosePhotoTransferConflicts(preview, allowsSkip: false)
            }
            guard let choices,
                  !isQuitting, !hasReviewModal, !runningTransfer else { return }
            let skippedPhotos = choices.values.count(where: { $0 == .skip })
            guard let plan = try await operations.confirmPhotoTransfer(preview, choices: choices) else {
                showJobOutcome(JobStatus(id: id, workflow: .application, phase: .done, destination: lease.url.path,
                                         titleOverride: move ? "No Photos Moved" : "No Photos Copied"))
                return
            }
            diagnostic.transferID = plan.id
            recordJobLog(jobID: id, workflow: .application, step: "Start",
                         message: "\(plan.items.count) files", affectedPath: lease.url.path, context: diagnostic)
            let movedGroups = Set(plan.items.lazy.filter { move && $0.group < originalGroupCount }.map(\.group))
            let history: ReviewHistoryAction?
            if !movedGroups.isEmpty {
                let members = plan.items.filter { movedGroups.contains($0.group) }
                let parents = Set(members.map { $0.source.deletingLastPathComponent() })
                let initialLeases = received.files + [selection?.lease, lease].compactMap { $0 }
                let leases = access.authorizations(for: parents, retaining: initialLeases)
                history = beginReviewAction(movedGroups.count == 1 ? "photo move" : "move of \(movedGroups.count) photos",
                                            leases: leases, targets: reviewFileTargets(members))
            } else {
                history = beginReviewAction("Copy Photos", leases: [lease],
                                            targets: Set(plan.items.map { CopyDestinations.captureID(for: $0.destination) }))
            }
            defer { if let history, !history.settled { reviewUndoHistory.finish(history, with: nil) } }
            dropJobStatus = JobStatus(id: id, workflow: .application, phase: .running,
                                      progress: .init(completed: 0, total: plan.items.count),
                                      destination: lease.url.path, titleOverride: move ? "Moving Photos" : "Copying Photos")
            failureStage = .writeCopy
            let (copy, destinations) = try await operations.runReportingProgress(jobID: plan.id) { [weak self] result in
                Task { @MainActor [weak self] in
                    guard self?.dropJobStatus?.id == id else { return }
                    self?.dropJobStatus?.progress = .init(completed: result.completedCount, total: result.totalCount)
                }
            }
            diagnostic.transfer = .init(primary: .init(completed: destinations.primary.completed, total: destinations.primary.total),
                                        backup: nil, backupPath: nil)
            if movedGroups.isEmpty, let history, copy.items.contains(where: \.canUndoCopy) {
                reviewUndoHistory.finish(history, with: .copies(copy.id))
            }
            guard copy.isComplete else {
                let failed = copy.items.first { $0.status == .failed }
                diagnostic.failure = failed?.failure
                diagnostic.role = failed?.role
                diagnostic.sourcePath = failed?.source.path
                throw HandoffAdmissionError(reason: failed?.error ?? "Some files could not be copied.")
            }
            if !movedGroups.isEmpty, let history {
                failureStage = .verifyMove
                let receipt = try await operations.fileHistoryReceipt(for: copy, groups: movedGroups)
                let log = jobLog
                failureStage = .retireSource
                try await operations.trashVerifiedCopySources(copy, groups: movedGroups) { member in
                    log.record(.init(jobID: id, workflow: .application, severity: .info,
                                     step: "Verified move source retired", message: member.source.path,
                                     affectedPath: member.trashLocation?.path ?? member.source.path))
                }
                updateMarksAfterRename(copy, tabs: tabs, selectionTab: nil, movedGroups: receipt.relocatedCaptureGroups)
                reviewUndoHistory.finish(history, with: .files(ReviewFileHistory(receipt)))
            }
            let finished = movedGroups.isEmpty ? "Photos Copied" : "Photos Moved"
            let skipped = skippedPhotos == 1 ? "Skipped 1 photo." : "Skipped \(skippedPhotos) photos."
            let result = "\(copy.completedCount) files verified."
            showJobOutcome(JobStatus(id: id, workflow: .application, phase: failures.isEmpty ? .done : .needsAttention,
                                     destination: lease.url.path,
                                     message: failures.isEmpty ? (skippedPhotos > 0 ? "\(result) \(skipped)" : result) : failures.joined(separator: "\n"),
                                     titleOverride: finished), context: diagnostic)
            let touchedSources = Set(copy.items.filter { move && $0.group < originalGroupCount }
                .map { $0.source.deletingLastPathComponent().resolvingSymlinksInPath() })
            refreshMovedPhotoFolders(touchedSources.union([destinationURL]))
        } catch {
            if diagnostic.failure == nil { diagnostic.failure = .init(stage: failureStage, error: error) }
            reportDropFailure(error, at: destination.requestedURL, title: title, id: id, context: diagnostic)
        }
    }

    func refreshMovedPhotoFolders(_ touched: Set<URL>) {
        for tab in tabs where !tab.isLoading {
            let folder = tab.lease.url.resolvingSymlinksInPath()
            if touched.contains(where: {
                Self.includesDirectory($0.pathComponents, under: folder.pathComponents, includingSubfolders: tab.includesSubfolders)
            }) { scan(tab) }
        }
    }

    private func keepBothChoices(for preview: PhotoTransferPreview) -> [Int: PhotoTransferConflictChoice] {
        Dictionary(uniqueKeysWithValues: preview.conflicts.map { ($0.id, .keepBoth) })
    }

    private func choosePhotoTransferConflicts(_ preview: PhotoTransferPreview, allowsSkip: Bool) async -> [Int: PhotoTransferConflictChoice]? {
        var choices: [Int: PhotoTransferConflictChoice] = [:]
        var applyToAll: PhotoTransferConflictChoice?
        for (index, conflict) in preview.conflicts.enumerated() {
            guard !isQuitting, !Task.isCancelled, !hasReviewModal, !runningTransfer else { return nil }
            if let applyToAll, applyToAll != .replace || conflict.replacementBlock == nil {
                choices[conflict.id] = applyToAll
                continue
            }
            guard let (choice, appliesToAll) = await presentPhotoTransferConflict(conflict, in: preview.destination,
                                                                              allowsSkip: allowsSkip,
                                                                              offersApplyToAll: index + 1 < preview.conflicts.count) else {
                return nil
            }
            choices[conflict.id] = choice
            if appliesToAll { applyToAll = choice }
        }
        return choices
    }

    private func presentPhotoTransferConflict(_ conflict: PhotoTransferConflict, in folder: URL, allowsSkip: Bool,
                                          offersApplyToAll: Bool) async -> (PhotoTransferConflictChoice, Bool)? {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "“\(conflict.filename)” conflicts with a name in “\(folder.lastPathComponent)”."
        if let block = conflict.replacementBlock {
            alert.informativeText = block.localizedDescription
        } else {
            alert.informativeText = "Replace moves the earlier files to the Trash. Each choice applies to the photo and its companion files."
        }
        let keepBoth = alert.addButton(withTitle: "Keep Both")
        alert.addButton(withTitle: "Stop").keyEquivalent = "\u{1b}"
        if conflict.replacementBlock == nil { alert.addButton(withTitle: "Replace").hasDestructiveAction = true }
        alert.showsSuppressionButton = offersApplyToAll
        alert.suppressionButton?.title = "Apply to All"

        var skip = allowsSkip && NSEvent.modifierFlags.contains(.option)
        var skipAtActivation: Bool?
        func updateKeepBothButton() {
            keepBoth.title = skip ? "Skip" : "Keep Both"
            keepBoth.keyEquivalentModifierMask = skip ? .option : []
        }
        updateKeepBothButton()
        let monitor = allowsSkip ? NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .leftMouseDown, .leftMouseUp, .keyDown]) { event in
            if event.type == .flagsChanged {
                skip = event.modifierFlags.contains(.option)
                updateKeepBothButton()
            } else if event.window === alert.window,
                      event.type == .keyDown || keepBoth.bounds.contains(keepBoth.convert(event.locationInWindow, from: nil)) {
                // The sheet can finish after the user releases Option.
                skipAtActivation = event.modifierFlags.contains(.option)
            }
            return event
        } : nil
        let window = keyReviewWindow == .preview ? previewWindow : contactSheetWindow
        photoTransferConflictAlert = alert
        defer {
            if let monitor { NSEvent.removeMonitor(monitor) }
            photoTransferConflictAlert = nil
        }
        let response: NSApplication.ModalResponse
        if let window, window.isVisible, window.attachedSheet == nil {
            response = await alert.beginSheetModal(for: window)
        } else {
            response = alert.runModal()
        }
        let applyToAll = alert.suppressionButton?.state == .on
        switch response {
        case .alertFirstButtonReturn: return ((skipAtActivation ?? skip) ? .skip : .keepBoth, applyToAll)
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

    private func photoCopyGroups(for sources: [FolderLease], excluding destination: URL?,
                                 failures: inout [String]) -> [PhotoCopyGroup] {
        var seen = Set<URL>()
        var caseSensitivity: [URL: Bool] = [:]
        var stems: [String] = []
        var files: [String: [URL]] = [:]
        for source in sources where seen.insert(source.url).inserted {
            let file = source.url
            let parent = file.deletingLastPathComponent().resolvingSymlinksInPath()
            if parent.path == destination?.path { continue }
            guard let kind = PhotoFile.Kind.from(extension: file.pathExtension), kind.isImage || kind == .xmp else {
                failures.append("Unsupported dropped file: \(file.lastPathComponent)")
                continue
            }
            let caseSensitive = caseSensitivity[parent] ?? PhotoLibrary.caseSensitiveNames(at: parent)
            caseSensitivity[parent] = caseSensitive
            let stem = PhotoLibrary.captureID(for: parent.appending(path: file.lastPathComponent), caseSensitive: caseSensitive)
            if files[stem] == nil { stems.append(stem) }
            files[stem, default: []].append(file)
        }
        return stems.compactMap { stem in
            guard let members = files[stem] else { return nil }
            guard members.contains(where: { PhotoFile.Kind.from(extension: $0.pathExtension)?.isImage == true }) else {
                failures.append("Drop \(members[0].lastPathComponent) together with its photo.")
                return nil
            }
            return PhotoCopyGroup(files: members)
        }
    }

    private func reportDropFailure(_ error: Error, at folder: URL?, title: String, id: UUID = UUID(),
                                   context: JobLogEvent.Context = .init()) {
        showJobOutcome(JobStatus(id: id, workflow: .application, phase: .failed, destination: folder?.path,
                                 message: error.localizedDescription, titleOverride: title), context: context)
    }
}
