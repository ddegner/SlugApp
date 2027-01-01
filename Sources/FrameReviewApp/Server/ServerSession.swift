import Foundation
import FrameReviewCore

/// Use the same command boundary for SSH and fault-injection tests.
protocol ServerSession: Actor {
    var peerID: String { get }
    func connect() async throws -> RemoteHello
    func disconnect() async
    func anotherVisit() async throws -> any ServerSession
    func previewReader(path: [String], revision: String, primaryWritable: Bool) async -> Self?
    func releaseVisit() async
    func command(_ command: RemoteCommand) async throws -> RemoteReply
    func list(_ path: [String]) async throws -> RemoteFolder
    func listTree(_ path: [String]) async throws -> RemoteFolder
    func rememberListing(_ folder: RemoteFolder) async
    func cachedPreview(_ photo: RemotePhoto, size: Int, preferPrimary: Bool) async -> ReviewImage?
    func images(_ photos: [RemotePhoto], size: Int, preferPrimary: Bool, allowEmbedded: Bool) async throws -> [String: ReviewImage]
    func downloadCopies(_ photos: [RemoteDownload], to folder: URL,
                        expected: IngestDirectorySnapshot?, progress: (@Sendable (Int) async -> Void)?) async throws -> [PhotoFile]
}

extension ServerSession {
    func previewReader(path: [String], revision: String, primaryWritable: Bool) async -> Self? { nil }

    func cachedPreview(_ photo: RemotePhoto, size: Int, preferPrimary: Bool) async -> ReviewImage? { nil }

    /// Match the worker's receipt to the requested photo before advancing
    /// progress or handing the files to another application.
    func downloadCopies(_ photo: RemoteDownload, to folder: URL,
                        expected: IngestDirectorySnapshot? = nil) async throws -> [PhotoFile] {
        let files = try await downloadCopies([photo], to: folder, expected: expected, progress: nil)
        guard files.count == photo.files.count, zip(files, photo.files).allSatisfy({ file, member in
            file.url == folder.appendingPathComponent(member.name) && file.kind == member.kind && file.bytes == member.bytes
        }) else { throw RemoteError("Could not verify the downloaded files.") }
        return files
    }

    func listTree(_ path: [String]) async throws -> RemoteFolder {
        try await RemoteFolder.tree(at: path) { try await self.command($0) }
    }

    func rememberListing(_ folder: RemoteFolder) async {}

    func download(_ photos: [RemoteDownload], to folder: URL) async throws -> [String] {
        try await downloadCopies(photos, to: folder, expected: nil, progress: nil).map(\.url.lastPathComponent)
    }

    /// Inspection and printing share the same revision-checked transfers as Download Selected.
    fileprivate func inspect(_ row: RemotePhoto, with media: MediaPipeline, priority: ReviewImagePriority) async throws -> ReviewImage {
        guard let file = row.files.first, file.kind.isImage, file.bytes > 0,
              file.bytes <= SlugWire.maximumPreviewSourceBytes,
              let source = RemoteDownload(row, types: [.raw, .jpeg, .otherRaster], primaryOnly: true)
        else { throw ReviewMediaError.imageUnavailable }
        return try await source.withTemporaryImage(download: { try await self.download([$0], to: $1) }) { url in
            try await media.inspectDownloadedImage(at: url, kind: file.kind, priority: priority)
        }
    }
}

extension SlugClient: ServerSession {
    func anotherVisit() -> any ServerSession { SlugClient(sharing: self) }
}

extension RemotePhoto {
    /// An inspection reads only this member. A new rating in an XMP sidecar
    /// leaves its pixels current, while rewriting the primary invalidates them.
    func hasSamePrimary(as other: RemotePhoto) -> Bool {
        id == other.id && files.first == other.files.first
    }
}

/// One priority queue and cache for the grid, filmstrip and Preview. Each
/// ordered connection takes just one request at a time.
@MainActor
final class ServerPreviewQueue {
    private struct Request {
        let token: UUID
        let row: RemotePhoto
        let size: Int
        let preferPrimary: Bool
        let focused: Bool
        let priority: ReviewImagePriority
        let reply: CheckedContinuation<ReviewImage?, Error>
        enum Lookup { case none, initial, largerReply }
        var lookup = Lookup.none
        var needsLookup: Bool { lookup != .none }

        var isTiny: Bool { priority == .tinyThumbnail }
        var isThumbnail: Bool { ServerPreviewSize(rawValue: size)?.isThumbnail == true }
        var isVisible: Bool { isTiny || priority == .visible || priority == .preview }

        // While a larger reply is being reduced, let the next Fit travel.
        var transferOrder: ReviewImagePriority { lookup == .largerReply ? .prefetch : priority }

        func sameSource(as other: Request) -> Bool {
            isTiny == other.isTiny && size == other.size && preferPrimary == other.preferPrimary
        }

        func sameRendition(as other: Request) -> Bool { sameSource(as: other) && row == other.row }
    }

    private final class Lane {
        let client: any ServerSession
        var active: [Request] = []
        var running: Task<Void, Never>?

        init(_ client: any ServerSession) { self.client = client }
    }

    private let primary: Lane
    private var thumbnails: Lane?
    private var lanes: [Lane] { if let thumbnails { [primary, thumbnails] } else { [primary] } }
    private var readerOffer: (path: [String], revision: String, writable: Bool)?
    private var opening: Task<Void, Never>?
    private var waiting: [Request] = []
    private var local: Task<Void, Never>?
    private var generation = UUID()
    private let inspectionMedia: MediaPipeline?

    /// A distinct queue shares in-flight original reads across the two panes.
    /// Small previews can still run between the chunks of a large image.
    init(client: any ServerSession, inspectingWith media: MediaPipeline? = nil) {
        primary = Lane(client)
        inspectionMedia = media
    }

    /// Browsing the Contact Sheet alone costs one login. Remember only the
    /// listing identity until a visible Fit needs to overlap thumbnail work.
    func offerReader(for folder: RemoteFolder, primaryWritable: Bool) {
        guard !folder.includesSubfolders, !folder.photos.isEmpty, opening == nil else { return }
        readerOffer = (folder.path, folder.revision, primaryWritable)
    }

    func startReader() {
        guard let offer = readerOffer else { return }
        readerOffer = nil
        let token = generation
        opening = Task { [weak self, client = primary.client] in
            guard let reader = await client.previewReader(path: offer.path, revision: offer.revision,
                                                          primaryWritable: offer.writable) else { return }
            guard let self, generation == token, !Task.isCancelled else {
                await reader.disconnect()
                return
            }
            thumbnails = Lane(reader)
            schedule()
        }
    }

    func keepReaderAlive() {
        guard let thumbnails, thumbnails.running == nil else { return }
        thumbnails.running = Task { [weak self] in
            let reply = try? await thumbnails.client.command(.ping)
            guard let self, self.thumbnails === thumbnails else { return }
            thumbnails.running = nil
            if reply == nil { closeReader() }
            schedule()
        }
    }

    private func lane(for request: Request) -> Lane {
        if let thumbnails, request.isThumbnail { return thumbnails }
        return primary
    }

    private func matches(_ lhs: RemotePhoto, _ rhs: RemotePhoto) -> Bool {
        inspectionMedia != nil ? lhs.hasSamePrimary(as: rhs) : lhs == rhs
    }

    func image(_ row: RemotePhoto, size: Int, priority: ReviewImagePriority, preferPrimary: Bool = false,
               focused: Bool = false) async throws -> ReviewImage? {
        // A tile can join or borrow a real rendition already on the way.
        // Register for that reply immediately instead of queuing a placeholder behind it.
        if priority == .tinyThumbnail, lanes.contains(where: { lane in
            lane.active.contains { !$0.isTiny && $0.row == row && $0.preferPrimary == preferPrimary }
        }) { return nil }
        let token = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                var request = Request(token: token, row: row, size: size, preferPrimary: preferPrimary,
                                      focused: focused, priority: priority, reply: continuation)
                if let lane = lanes.first(where: { lane in
                    lane.active.contains { $0.sameSource(as: request) && matches($0.row, row) }
                }) {
                    lane.active.append(request)
                } else {
                    // A new viewer can join a lookup already underway or share its miss.
                    if request.isVisible, inspectionMedia == nil {
                        request.lookup = waiting.first {
                            $0.isVisible && $0.sameRendition(as: request)
                        }?.lookup ?? .initial
                    }
                    waiting.append(request)
                    if lanes.contains(where: { !$0.active.isEmpty }) { checkWaitingPreviews() }
                    schedule()
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancel(token) }
        }
    }

    /// A focused browsing request can use a full Fit already paid for.
    /// Join only an active transfer. A cache miss must never start a large decode.
    func availableFullFit(_ row: RemotePhoto, preferPrimary: Bool) async -> ReviewImage? {
        let size = ServerPreviewSize.largeFit.rawValue
        if primary.active.contains(where: { $0.row == row && $0.size == size && $0.preferPrimary == preferPrimary }) {
            return try? await image(row, size: size, priority: .preview, preferPrimary: preferPrimary)
        }
        return await primary.client.cachedPreview(row, size: size, preferPrimary: preferPrimary)
    }

    private func cancel(_ token: UUID) {
        if let index = waiting.firstIndex(where: { $0.token == token }) {
            waiting.remove(at: index).reply.resume(throwing: CancellationError())
            return
        }
        for lane in lanes {
            guard let index = lane.active.firstIndex(where: { $0.token == token }) else { continue }
            lane.active.remove(at: index).reply.resume(throwing: CancellationError())
            if lane.active.isEmpty { lane.running?.cancel() }
            return
        }
    }

    func reset() {
        generation = UUID()
        readerOffer = nil
        opening?.cancel()
        opening = nil
        local?.cancel()
        local = nil
        for lane in lanes {
            lane.running?.cancel()
            lane.running = nil
            for request in lane.active { request.reply.resume(throwing: CancellationError()) }
            lane.active.removeAll()
        }
        closeReader()
        for request in waiting { request.reply.resume(throwing: CancellationError()) }
        waiting.removeAll()
    }

    /// Keep each request in its original place until the cache actually supplies it.
    /// A miss waits for a larger reply or its usual turn. Never race an active transfer.
    private func checkWaitingPreviews() {
        guard local == nil, waiting.contains(where: \.needsLookup) else { return }
        let token = generation
        local = Task { [weak self] in
            guard let self else { return }
            defer { if generation == token { local = nil } }
            while generation == token, let i = waiting.firstIndex(where: \.needsLookup) {
                let request = waiting[i]
                // Clear the group before awaiting. A larger reply can rearm it
                // while the lookup is suspended, even if this viewer cancels.
                for j in waiting.indices where waiting[j].needsLookup && waiting[j].sameRendition(as: request) {
                    waiting[j].lookup = .none
                }
                guard let image = await primary.client.cachedPreview(request.row, size: request.size,
                                                                      preferPrimary: request.preferPrimary),
                      generation == token else { continue }
                // Cancellation, a reset or the network scheduler may have taken the request.
                for j in waiting.indices.reversed() {
                    let pending = waiting[j]
                    if pending.sameRendition(as: request) {
                        waiting.remove(at: j).reply.resume(returning: image)
                    }
                }
            }
        }
    }

    private func schedule() {
        for lane in lanes where lane.running == nil && waiting.contains(where: { self.lane(for: $0) === lane }) {
            start(lane)
        }
    }

    private func start(_ lane: Lane) {
        let token = generation
        lane.running = Task { [weak self] in
            await Task.yield()
            guard let self, token == generation else { return }
            defer {
                if token == generation { lane.running = nil; schedule() }
            }
            guard let first = waiting.lazy.filter({ self.lane(for: $0) === lane }).max(by: {
                $0.transferOrder == $1.transferOrder
                    ? !$0.focused && $1.focused : $0.transferOrder < $1.transferOrder
            }) else { return }
            if first.isVisible && !first.isThumbnail { startReader() }
            // Choose the highest-priority work before attaching viewers. A
            // prefetch or reference pane may have asked for the same row first.
            // The first useful tile should not wait for the entire screen.
            // Small following batches let Fit or a save take the next turn.
            var rows = [first.row]
            if inspectionMedia == nil, first.isThumbnail, !first.focused {
                let limit = first.isTiny ? SlugWire.thumbnailLimit : MediaPipeline.thumbnailBatchSize
                for request in waiting where request.transferOrder == first.transferOrder && first.sameSource(as: request) {
                    if !rows.contains(where: { $0.id == request.row.id }) { rows.append(request.row) }
                    if rows.count == limit { break }
                }
            }
            let requests = waiting
            waiting.removeAll(keepingCapacity: true)
            for request in requests {
                if first.sameSource(as: request), rows.contains(where: { self.matches($0, request.row) }) { lane.active.append(request) }
                else { waiting.append(request) }
            }
            do {
                let images: [String: ReviewImage]
                if let inspectionMedia {
                    let image = try await lane.client.inspect(first.row, with: inspectionMedia, priority: first.priority)
                    images = [first.row.id: image]
                } else {
                    checkWaitingPreviews()
                    images = try await lane.client.images(rows, size: first.size, preferPrimary: first.preferPrimary,
                                                          allowEmbedded: first.isTiny)
                }
                guard token == generation else { return }
                if inspectionMedia == nil, !first.isTiny, first.size > ServerPreviewSize.smallThumbnail.rawValue {
                    for i in waiting.indices {
                        let pending = waiting[i]
                        if pending.isVisible, pending.isThumbnail, pending.size < first.size,
                           pending.preferPrimary == first.preferPrimary,
                           images[pending.row.id] != nil, rows.contains(pending.row) {
                            waiting[i].lookup = .largerReply
                        }
                    }
                    checkWaitingPreviews()
                }
                // A watch or edit may have advanced the main worker's listing.
                // Keep successful rows and retry only missing ones on the main connection.
                if lane === thumbnails, !first.isTiny, lane.active.contains(where: { images[$0.row.id] == nil }) {
                    waiting.insert(contentsOf: lane.active.filter { images[$0.row.id] == nil }, at: 0)
                    lane.active.removeAll { images[$0.row.id] == nil }
                    closeReader()
                }
                for request in lane.active { request.reply.resume(returning: images[request.row.id]) }
            } catch {
                guard token == generation else { return }
                if lane === thumbnails, !lane.active.isEmpty {
                    waiting.insert(contentsOf: lane.active, at: 0)
                    closeReader()
                } else {
                    for request in lane.active { request.reply.resume(throwing: error) }
                }
            }
            lane.active.removeAll()
        }
    }

    private func closeReader() {
        if let thumbnails { Task { await thumbnails.client.disconnect() } }
        thumbnails = nil
    }
}

extension SlugWire {
    /// Each request uses the worker’s limit and keeps the original indices.
    static func batches<Element>(_ items: [Element], size: Int) -> some Sequence<ArraySlice<Element>> {
        stride(from: 0, to: items.count, by: size).lazy.map { start in
            items[start..<min(start + size, items.count)]
        }
    }
}
