import Foundation
import FrameReviewCore

/// Use the same command boundary for SSH and fault-injection tests.
protocol ServerSession: Actor {
    var peerID: String { get }
    func connect() async throws -> RemoteHello
    func disconnect() async
    func anotherVisit() async throws -> any ServerSession
    func releaseVisit() async
    func command(_ command: RemoteCommand) async throws -> RemoteReply
    func list(_ path: [String]) async throws -> RemoteFolder
    func listTree(_ path: [String]) async throws -> RemoteFolder
    func rememberListing(_ folder: RemoteFolder) async
    func cachedThumbnail(_ photo: RemotePhoto, size: Int, preferPrimary: Bool) async -> ReviewImage?
    func images(_ photos: [RemotePhoto], size: Int, preferPrimary: Bool) async throws -> [String: ReviewImage]
    func downloadCopies(_ photos: [RemoteDownload], to folder: URL,
                        expected: IngestDirectorySnapshot?, progress: (@Sendable (Int) async -> Void)?) async throws -> [PhotoFile]
}

extension ServerSession {
    func cachedThumbnail(_ photo: RemotePhoto, size: Int, preferPrimary: Bool) async -> ReviewImage? { nil }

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

/// One request at a time on the ordered channel. Preserve priority and share an
/// outstanding tile among the grid, filmstrip and Preview. Never queue a whole scroll.
@MainActor
final class ServerPreviewQueue {
    static let thumbnailBatchSize = 4

    private struct Request {
        let token: UUID
        let row: RemotePhoto
        let size: Int
        let preferPrimary: Bool
        let focused: Bool
        let priority: ReviewImagePriority
        let reply: CheckedContinuation<ReviewImage?, Error>
        var checkCache: Bool

        var visibleThumbnail: Bool {
            (priority == .visible || priority == .preview) && ServerPreviewSize(rawValue: size)?.isThumbnail == true
        }

        func sameRendition(as other: Request) -> Bool {
            size == other.size && preferPrimary == other.preferPrimary && row == other.row
        }
    }
    private var waiting: [Request] = []
    private var active: [Request] = []
    private var running: Task<Void, Never>?
    private var local: Task<Void, Never>?
    private var generation = UUID()
    private let client: any ServerSession
    private let inspectionMedia: MediaPipeline?

    /// A distinct queue shares in-flight original reads across the two panes.
    /// Small previews can still run between the chunks of a large image.
    init(client: any ServerSession, inspectingWith media: MediaPipeline? = nil) {
        self.client = client
        inspectionMedia = media
    }

    private func matches(_ lhs: RemotePhoto, _ rhs: RemotePhoto) -> Bool {
        inspectionMedia != nil ? lhs.hasSamePrimary(as: rhs) : lhs == rhs
    }

    func image(_ row: RemotePhoto, size: Int, priority: ReviewImagePriority, preferPrimary: Bool = false,
               focused: Bool = false) async throws -> ReviewImage? {
        let token = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                var request = Request(token: token, row: row, size: size, preferPrimary: preferPrimary,
                                      focused: focused, priority: priority, reply: continuation, checkCache: false)
                if active.contains(where: { $0.size == size && $0.preferPrimary == preferPrimary && matches($0.row, row) }) {
                    active.append(request)
                } else {
                    // A new viewer can join a lookup already underway or share its miss.
                    request.checkCache = request.visibleThumbnail && inspectionMedia == nil && !waiting.contains {
                        $0.visibleThumbnail && !$0.checkCache && $0.sameRendition(as: request)
                    }
                    waiting.append(request)
                    if !active.isEmpty { checkWaitingThumbnails() }
                    schedule()
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancel(token) }
        }
    }

    private func cancel(_ token: UUID) {
        if let index = waiting.firstIndex(where: { $0.token == token }) {
            waiting.remove(at: index).reply.resume(throwing: CancellationError())
        } else if let index = active.firstIndex(where: { $0.token == token }) {
            active.remove(at: index).reply.resume(throwing: CancellationError())
            if active.isEmpty { running?.cancel() }
        }
    }

    func reset() {
        generation = UUID()
        running?.cancel()
        running = nil
        local?.cancel()
        local = nil
        for request in waiting + active { request.reply.resume(throwing: CancellationError()) }
        waiting.removeAll()
        active.removeAll()
    }

    /// Keep each request in its original place until the cache actually supplies it.
    /// A miss waits for a larger reply or its usual turn. Never race an active transfer.
    private func checkWaitingThumbnails() {
        guard local == nil, waiting.contains(where: \.checkCache) else { return }
        let token = generation
        local = Task { [weak self] in
            guard let self else { return }
            defer { if generation == token { local = nil } }
            while generation == token, let i = waiting.firstIndex(where: \.checkCache) {
                let request = waiting[i]
                // Clear the group before awaiting. A larger reply can rearm it
                // while the lookup is suspended, even if this viewer cancels.
                for j in waiting.indices where waiting[j].checkCache && waiting[j].sameRendition(as: request) {
                    waiting[j].checkCache = false
                }
                guard let image = await client.cachedThumbnail(request.row, size: request.size,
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
        guard running == nil, !waiting.isEmpty else { return }
        let token = generation
        running = Task { [weak self] in
            await Task.yield()
            guard let self, token == generation else { return }
            defer {
                if token == generation { running = nil; schedule() }
            }
            guard let first = waiting.max(by: {
                $0.priority == $1.priority ? (!$0.focused && $1.focused) : $0.priority < $1.priority
            }) else { return }
            func sameSource(_ request: Request) -> Bool {
                request.size == first.size && request.preferPrimary == first.preferPrimary
            }
            // Choose the highest-priority work before attaching viewers. A
            // prefetch or reference pane may have asked for the same row first.
            // The first useful tile should not wait for the entire screen.
            // Small following batches let Fit or a save take the next turn.
            var rows = [first.row]
            if inspectionMedia == nil, ServerPreviewSize(rawValue: first.size)?.isThumbnail == true, !first.focused {
                for request in waiting where request.priority == first.priority && sameSource(request) {
                    if !rows.contains(where: { $0.id == request.row.id }) { rows.append(request.row) }
                    if rows.count == Self.thumbnailBatchSize { break }
                }
            }
            let requests = waiting
            waiting.removeAll(keepingCapacity: true)
            for request in requests {
                if sameSource(request), rows.contains(where: { self.matches($0, request.row) }) { active.append(request) }
                else { waiting.append(request) }
            }
            do {
                let images: [String: ReviewImage]
                if let inspectionMedia {
                    let image = try await client.inspect(first.row, with: inspectionMedia, priority: first.priority)
                    images = [first.row.id: image]
                } else {
                    checkWaitingThumbnails()
                    images = try await client.images(rows, size: first.size, preferPrimary: first.preferPrimary)
                }
                guard token == generation else { return }
                if inspectionMedia == nil, first.size > ServerPreviewSize.smallThumbnail.rawValue {
                    for i in waiting.indices {
                        let pending = waiting[i]
                        if pending.visibleThumbnail, pending.size < first.size,
                           pending.preferPrimary == first.preferPrimary,
                           images[pending.row.id] != nil, rows.contains(pending.row) {
                            waiting[i].checkCache = true
                        }
                    }
                    checkWaitingThumbnails()
                }
                for request in active { request.reply.resume(returning: images[request.row.id]) }
            } catch {
                guard token == generation else { return }
                for request in active { request.reply.resume(throwing: error) }
            }
            active.removeAll()
        }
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
