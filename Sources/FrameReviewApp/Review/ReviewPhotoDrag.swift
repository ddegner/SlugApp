import AppKit
import FrameReviewCore
import ImageIO
import UniformTypeIdentifiers

@MainActor
final class ReviewPhotoDrag: NSObject, NSDraggingSource {
    private(set) var selection: (captures: [PhotoCapture], lease: FolderLease)?

    func begin(from view: NSView, event: NSEvent, captures: [PhotoCapture], lease: FolderLease, image: NSImage?) {
        guard !captures.isEmpty, selection == nil else { return }
        selection = (captures, lease)
        let point = view.convert(event.locationInWindow, from: nil)
        let size = NSSize(width: 96, height: 70)
        let preview = Self.dragImage(image ?? NSWorkspace.shared.icon(forFile: captures[0].primary.url.path),
                                     count: captures.count, size: size)
        let items = Self.fileURLs(for: captures).enumerated().map { index, url in
            let item = NSDraggingItem(pasteboardWriter: url as NSURL)
            item.setDraggingFrame(NSRect(x: point.x - 18, y: point.y - 25, width: size.width, height: size.height),
                                  contents: index == 0 ? preview : nil)
            return item
        }
        view.beginDraggingSession(with: items, event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        // Finder may copy or open these originals. A move is explicit and handled at Frame Review destinations.
        context == .withinApplication ? [.copy, .move] : [.copy, .generic]
    }

    func ignoreModifierKeys(for session: NSDraggingSession) -> Bool { true }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        selection = nil
    }

    static func fileURLs(for captures: [PhotoCapture]) -> [URL] {
        var seen = Set<URL>()
        return captures.flatMap { capture in
            [capture.primary] + capture.files.filter {
                $0 != capture.primary && ($0.kind.isImage || $0.kind == .xmp)
            }
        }.map(\.url).filter { seen.insert($0).inserted }
    }

    private static func dragImage(_ image: NSImage, count: Int, size: NSSize) -> NSImage {
        NSImage(size: size, flipped: false) { _ in
            let picture = NSRect(x: 3, y: 4, width: 73, height: 59)
            if count > 1 {
                NSColor.windowBackgroundColor.setFill()
                NSBezierPath(roundedRect: picture.offsetBy(dx: 5, dy: 4), xRadius: 4, yRadius: 4).fill()
            }
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(roundedRect: picture, xRadius: 4, yRadius: 4).addClip()
            NSColor.windowBackgroundColor.setFill()
            picture.fill()
            let scale = min(picture.width / max(1, image.size.width), picture.height / max(1, image.size.height))
            let width = image.size.width * scale, height = image.size.height * scale
            image.draw(in: NSRect(x: picture.midX - width / 2, y: picture.midY - height / 2, width: width, height: height))
            NSGraphicsContext.restoreGraphicsState()
            let text = String(count) as NSString
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.white
            ]
            let textSize = text.size(withAttributes: attributes)
            let badge = NSRect(x: size.width - max(20, textSize.width + 10), y: 48,
                               width: max(20, textSize.width + 10), height: 20)
            NSColor.systemRed.setFill()
            NSBezierPath(roundedRect: badge, xRadius: 10, yRadius: 10).fill()
            text.draw(at: NSPoint(x: badge.midX - textSize.width / 2, y: badge.midY - textSize.height / 2),
                      withAttributes: attributes)
            return true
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

private struct PhotoDropDestination {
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

    func capturesForDragging(_ capture: PhotoCapture) -> [PhotoCapture] {
        guard activeTab?.selection.contains(capture.id) == true else { return [capture] }
        return currentSelection
    }

    func receiveNativePhotoDrop(_ sender: any NSDraggingInfo, into destination: URL?, opensFolders: Bool, move: Bool) -> Bool {
        if let source = (sender.draggingSource as? ReviewPhotoDrag)?.selection {
            return startPhotoDrop(into: destination, opensFolders: opensFolders, move: move, selection: source,
                                  receive: { ReceivedPhotoDrop() })
        }
        return receivePhotoDrop(sender.draggingPasteboard, into: destination, opensFolders: opensFolders, move: move)
    }

    func receivePhotoDrop(_ pasteboard: NSPasteboard, into destination: URL?, opensFolders: Bool, move: Bool) -> Bool {
        guard canAcceptPhotoDrop, destination != nil || opensFolders else { return false }
        let items = NativePhotoDropItem.read(from: pasteboard)
        guard !items.isEmpty else { return false }
        let staging: URL?
        do {
            staging = try items.contains(where: \.needsStaging) ? DroppedPhotoStaging.directory() : nil
        } catch {
            reportDropFailure(error, at: destination, title: "Receive Drop")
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
        return startPhotoDrop(into: destination, opensFolders: opensFolders, move: move, staging: staging) {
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
        return startPhotoDrop(into: destination, opensFolders: opensFolders, move: move) {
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
        into folder: URL?, opensFolders: Bool, move: Bool, staging: URL? = nil,
        selection: (captures: [PhotoCapture], lease: FolderLease)? = nil,
        receive: @escaping @MainActor () async -> ReceivedPhotoDrop
    ) -> Bool {
        guard canAcceptPhotoDrop, folder != nil || opensFolders else {
            if let staging { try? FileManager.default.removeItem(at: staging) }
            return false
        }
        let destination = PhotoDropDestination(folder, workspace: self)
        let id = UUID()
        let moving = move && !opensFolders
        dropJobStatus = JobStatus(id: id, workflow: .application, phase: .preparing, destination: folder?.path,
                                  titleOverride: moving ? "Moving Photos" : "Receiving Drop")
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
            await transferDroppedPhotos(received, selection: selection, into: destination, move: moving, id: id)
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
                    let policy = PhotoCopyCollisionPolicy.unique
                    guard let operations else { return }
                    let group = PhotoCopyGroup(files: capture.files.map(\.url), reviewedCapture: capture)
                    let preview = try await operations.previewPhotoCopy(groups: [group], destination: capture.directory,
                                                                        conflicts: policy)
                    let plan = try await operations.materializePhotoCopy(preview)
                    try await operations.persist(plan)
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
                for capture in captures where capture.directory.resolvingSymlinksInPath() != destinationURL {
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
                groups = photoCopyGroups(for: received.files, into: destinationURL, failures: &failures)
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
                groups += photoCopyGroups(for: received.stagedFiles, into: destinationURL, failures: &failures)
            }
            if move, !failures.isEmpty { throw HandoffAdmissionError(reason: failures.joined(separator: "\n")) }
            guard !groups.isEmpty else {
                if !failures.isEmpty { throw HandoffAdmissionError(reason: failures.joined(separator: "\n")) }
                return
            }
            guard let operations, FolderScanRootIdentity.identity(at: lease.url) == identity else {
                throw HandoffAdmissionError(reason: "The destination changed while receiving the drop.")
            }
            defer { withExtendedLifetime((received, selection, lease)) {} }
            let preview = try await operations.previewPhotoCopy(groups: groups, destination: lease.url, conflicts: .unique)
            let plan = try await operations.confirmPhotoCopy(preview, after: nil)
            let movedGroups = Set(0..<originalGroupCount)
            let history: ReviewHistoryAction?
            if move, !movedGroups.isEmpty {
                let members = plan.items.filter { movedGroups.contains($0.group) }
                let parents = Set(members.map { $0.source.deletingLastPathComponent() })
                let initialLeases = received.files + [selection?.lease, lease].compactMap { $0 }
                let leases = access.authorizations(for: parents, retaining: initialLeases)
                history = beginReviewAction(originalGroupCount == 1 ? "photo move" : "move of \(originalGroupCount) photos",
                                            leases: leases, targets: reviewFileTargets(members))
            } else {
                history = nil
            }
            defer { if let history { reviewUndoHistory.finish(history, with: nil) } }
            dropJobStatus = JobStatus(id: id, workflow: .application, phase: .running,
                                      progress: .init(completed: 0, total: plan.items.count),
                                      destination: lease.url.path, titleOverride: move ? "Moving Photos" : "Copying Photos")
            let (copy, _) = try await operations.runReportingProgress(jobID: plan.id, stopOnCopyFailure: move) { [weak self] result in
                Task { @MainActor [weak self] in
                    guard self?.dropJobStatus?.id == id else { return }
                    self?.dropJobStatus?.progress = .init(completed: result.completedCount, total: result.totalCount)
                }
            }
            guard copy.isComplete else {
                throw HandoffAdmissionError(reason: copy.items.first { $0.status == .failed }?.error ?? "Some files could not be copied.")
            }
            if let history {
                let receipt = try await operations.fileHistoryReceipt(for: copy, groups: movedGroups)
                let log = jobLog
                try await operations.trashVerifiedCopySources(copy, groups: movedGroups) { member in
                    log.record(.init(jobID: id, workflow: .application, severity: .info,
                                     step: "Verified move source retired", message: member.source.lastPathComponent,
                                     affectedPath: member.source.path))
                }
                updateMarksAfterRename(copy, tabs: tabs, selectionTab: nil, movedGroups: movedGroups)
                reviewUndoHistory.finish(history, with: .files(ReviewFileHistory(receipt)))
            }
            let finished = move && originalGroupCount > 0 ? "Photos Moved" : "Photos Copied"
            showJobOutcome(JobStatus(id: id, workflow: .application, phase: failures.isEmpty ? .done : .needsAttention,
                                     destination: lease.url.path, message: failures.isEmpty ? nil : failures.joined(separator: "\n"),
                                     titleOverride: finished))
            let touchedSources = Set(copy.items.filter { move && $0.group < originalGroupCount }
                .map { $0.source.deletingLastPathComponent().resolvingSymlinksInPath() })
            for tab in tabs where !tab.isLoading {
                let folder = tab.lease.url.resolvingSymlinksInPath()
                if (touchedSources.union([destinationURL])).contains(where: {
                    Self.includesDirectory($0.pathComponents, under: folder.pathComponents, includingSubfolders: tab.includesSubfolders)
                }) { scan(tab) }
            }
        } catch {
            reportDropFailure(error, at: destination.requestedURL, title: title, id: id)
        }
    }

    private func photoCopyGroups(for sources: [FolderLease], into destination: URL,
                                 failures: inout [String]) -> [PhotoCopyGroup] {
        var seen = Set<URL>()
        var caseSensitivity: [URL: Bool] = [:]
        var stems: [String] = []
        var files: [String: [URL]] = [:]
        for source in sources where seen.insert(source.url).inserted {
            let file = source.url
            let parent = file.deletingLastPathComponent().resolvingSymlinksInPath()
            if parent == destination { continue }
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

    private func reportDropFailure(_ error: Error, at folder: URL?, title: String, id: UUID = UUID()) {
        showJobOutcome(JobStatus(id: id, workflow: .application, phase: .failed, destination: folder?.path,
                                 message: error.localizedDescription, titleOverride: title))
    }
}
