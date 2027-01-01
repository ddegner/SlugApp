import Foundation
import SlugWire

public struct SlugRefusal: LocalizedError, Sendable {
    let reason: String
    public init(reason: String) { self.reason = reason }
    public var errorDescription: String? { reason }
}

/// On each SSH stream a preview and a field batch may travel together,
/// with one FIFO reader matching replies. Everything else runs exclusively.
actor ServerChannel {
    private let queue = DispatchSerialQueue(label: "com.degner.slug.ssh")
    private let replies = DispatchQueue(label: "com.degner.slug.ssh.replies")
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
    private var transport: (any SlugConnection)?
    private(set) var session: UUID?

    private enum Slot {
        case previews, fields, exclusive
    }
    private var active = Set<Slot>()
    private var waiting = [(Slot, CheckedContinuation<Void, Never>)]()

    private func available(_ slot: Slot) -> Bool {
        active.isEmpty || (slot != .exclusive && !active.contains(.exclusive) && !active.contains(slot))
    }

    private func acquire(_ slot: Slot) async {
        if waiting.isEmpty && available(slot) {
            active.insert(slot)
        } else {
            await withCheckedContinuation { waiting.append((slot, $0)) }
        }
    }

    private func release(_ slot: Slot) {
        active.remove(slot)
        while let (next, waiter) = waiting.first, available(next) {
            waiting.removeFirst()
            active.insert(next)
            waiter.resume()
        }
    }

    func open(session: UUID, connect: @Sendable () throws -> any SlugConnection) async throws -> RemoteHello {
        await acquire(.exclusive)
        defer { release(.exclusive) }
        invalidate()
        let transport = try connect()
        let hello: RemoteHello
        do { hello = try SlugProfile.greeting(from: transport) }
        catch { transport.close(); throw error }
        self.transport = transport
        self.session = session
        return hello
    }

    func send(_ command: RemoteCommand, session: UUID) async throws -> RemoteReply {
        try await exchange([command], session: session)[0]
    }

    /// Two adjacent chunks of one file share a round trip. Keep a save,
    /// navigation or cancellation from splitting the pair on the wire.
    func download(_ commands: [RemoteCommand], session: UUID) async throws -> [RemoteReply] {
        guard (1...2).contains(commands.count), commands.allSatisfy({
            if case .download = $0.request { return true }
            return false
        }) else { throw RemoteError("Invalid download request.") }
        return try await exchange(commands, session: session)
    }

    private func exchange(_ commands: [RemoteCommand], session: UUID) async throws -> [RemoteReply] {
        let slot: Slot = switch commands[0].request {
        case .previews: .previews
        case .fields, .marks: .fields
        default: .exclusive
        }
        await acquire(slot)
        defer { release(slot) }
        try Task.checkCancellation()
        guard session == self.session, let transport else { throw RemoteError("Reconnect to Slug Server.") }
        let received: [RemoteReply]
        do {
            let stream = try transport.send(commands[0])
            for next in commands.dropFirst() { _ = try transport.send(next) }
            // Enqueue the read before yielding. Once sent, even a cancelled
            // request must consume its own reply to keep the next one aligned.
            let count = commands.count
            received = try await withCheckedThrowingContinuation { continuation in
                replies.async {
                    do {
                        let results = try (0..<count).map { _ in try SlugWire.read(RemoteReply.self, from: stream) }
                        continuation.resume(returning: results)
                    } catch {
                        try? stream.close()
                        continuation.resume(throwing: error)
                    }
                }
            }
        } catch {
            invalidate()
            throw error
        }
        for case .failure(let message) in received { throw SlugRefusal(reason: message) }
        return received
    }

    func close() async {
        await acquire(.exclusive)
        defer { release(.exclusive) }
        invalidate()
    }

    private func invalidate() {
        transport?.close()
        transport = nil
        session = nil
    }
}

/// A transfer keeps the worker's original photo ID and each requested member's
/// revision. A JPEG can be downloaded without requesting its paired RAW.
public struct RemoteDownload: Sendable {
    public let id: String
    public let files: [RemoteFile]

    /// Keep the issued ID even when the requested image is the developed member of a pair.
    public init?(_ photo: RemotePhoto, image: PhotoFile) {
        guard let member = photo.files.first(where: {
            $0.kind.isImage && $0.name == image.url.lastPathComponent && $0.kind == image.kind && $0.revision == image.revision
        }) else { return nil }
        id = photo.id
        files = [member]
    }

    /// Include only the reviewed image and companion revisions needed for delivery.
    public init?(_ photo: RemotePhoto, members: [PhotoFile]) {
        id = photo.id
        files = photo.files.filter { file in members.contains {
            file.name == $0.url.lastPathComponent && file.kind == $0.kind &&
                file.revision == $0.revision && file.bytes == $0.bytes
        } }
        guard !photo.ambiguous, files.count == members.count, Set(files.map(\.name)).count == files.count,
              files.contains(where: { $0.kind.isImage }) else { return nil }
    }

    public init?(_ photo: RemotePhoto, types: Set<ExportFileType>, primaryOnly: Bool) {
        id = photo.id
        files = photo.files.matching(types, primaryOnly: primaryOnly ? photo.name : nil)
        guard files.contains(where: { $0.kind.isImage }) else { return nil }
    }
}

private extension RemoteCommand {
    var request: RemoteCommand {
        if case .visit(_, let request) = self { return request }
        return self
    }
}

public actor SlugClient {
    private let media: MediaPipeline
    private let channel: ServerChannel
    private var visit: UUID?
    private var session = UUID()
    public private(set) var peerID = ""
    private var namespace = ""
    private var listingKey = ""
    private var rendersEveryPreview = false
    private var generation = UUID()

    private let profileID: UUID?

    public init(media: MediaPipeline, profileID: UUID? = nil) {
        self.media = media
        self.profileID = profileID
        channel = ServerChannel()
    }

    /// Another listing on this connection. Keep cancellation, preview keys
    /// and download generations local to their originating review.
    public init(sharing client: isolated SlugClient) {
        media = client.media
        channel = client.channel
        profileID = client.profileID
        peerID = client.peerID
        session = client.session
        namespace = client.namespace
        rendersEveryPreview = client.rendersEveryPreview
        visit = UUID()
    }

    public func releaseVisit() async {
        _ = try? await channel.send(.releaseVisit(id: visit), session: session)
    }

    private func scoped(_ command: RemoteCommand) -> RemoteCommand {
        visit.map { .visit(id: $0, request: command) } ?? command
    }

    public func connect() async throws -> RemoteHello {
        let profile = try SlugProfile.load(id: profileID)
        let token = UUID()
        session = token
        visit = nil
        let hello = try await channel.open(session: token) { try SlugTransport(profile: profile) }
        guard session == token else { throw CancellationError() }
        if let expected = profile.approvedRoot, hello.root != expected {
            await disconnect()
            throw RemoteError("This connection reached a different shared folder. Check the pairing with the administrator.")
        }
        rendersEveryPreview = false
        peerID = profile.namespace
        namespace = [profile.namespace, hello.root, hello.renderer].joined(separator: "|")
        return hello
    }

    public func disconnect() async {
        session = UUID()
        generation = UUID()
        await channel.close()
    }

    public func command(_ command: RemoteCommand) async throws -> RemoteReply {
        let requested = session
        let result = try await channel.send(scoped(command), session: requested)
        guard requested == session else { throw CancellationError() }
        return result
    }

    private func listingCacheKey(for path: [String]) -> String {
        namespace + "|" + path.joined(separator: "/")
    }

    /// A second worker has its own issued photo IDs. Join only the exact
    /// listing already on screen, without updating the main listing cache.
    public func previewReader(path: [String], revision: String, primaryWritable: Bool) async -> SlugClient? {
        guard !Task.isCancelled, listingKey == listingCacheKey(for: path) else { return nil }
        let token = generation
        let reader = SlugClient(media: media, profileID: profileID)
        do {
            try await reader.join(path, revision: revision, matching: namespace, primaryWritable: primaryWritable)
            try Task.checkCancellation()
            guard generation == token else { throw CancellationError() }
            return reader
        } catch {
            await reader.disconnect()
            return nil
        }
    }

    private func join(_ path: [String], revision: String, matching expected: String, primaryWritable: Bool) async throws {
        let hello = try await connect()
        try Task.checkCancellation()
        // A writer may have left between greetings. Never hold the only
        // write grant on a connection that sends no edits.
        guard primaryWritable || !hello.writable, namespace == expected,
              case .unchanged = try await command(.list(path: path, known: revision))
        else { throw CancellationError() }
        listingKey = listingCacheKey(for: path)
    }

    public func list(_ path: [String]) async throws -> RemoteFolder {
        let token = UUID()
        generation = token
        let key = listingCacheKey(for: path)
        let cached = await media.serverListing(for: key)
        let result = try await command(.list(path: path, known: cached?.revision))
        let folder: RemoteFolder
        switch result {
        case .unchanged:
            guard let cached else { throw RemoteError("Incomplete folder listing.") }
            folder = cached
        case .folder(let received): folder = received
        default: throw RemoteError("Incomplete folder listing.")
        }
        guard token == generation else { throw CancellationError() }
        try folder.validate(at: path)
        listingKey = key
        if folder.revision != cached?.revision { await media.storeServerListing(folder, key: key) }
        return folder
    }

    public func listTree(_ path: [String]) async throws -> RemoteFolder {
        let token = UUID()
        generation = token
        let folder = try await RemoteFolder.tree(at: path) { try await self.command($0) }
        guard token == generation else { throw CancellationError() }
        // The photo ID already binds the owning directory. Reuse the same
        // preview for a photo at the top level in either view.
        listingKey = listingCacheKey(for: path)
        return folder
    }

    public func rememberListing(_ folder: RemoteFolder) async {
        guard !folder.includesSubfolders else { return }
        let key = listingCacheKey(for: folder.path)
        guard key == listingKey else { return }
        await media.storeServerListing(folder, key: key)
    }

    /// A local hit can finish a waiting view without taking a turn on the SSH stream.
    public func cachedPreview(_ photo: RemotePhoto, size: Int, preferPrimary: Bool) async -> ReviewImage? {
        let token = generation, current = session, key = listingKey
        guard ServerPreviewSize(rawValue: size) != nil, !key.isEmpty, !Task.isCancelled else { return nil }
        let image = await media.serverImage(photo, namespace: key, size: size, preferPrimary: preferPrimary)
        guard let image, await channel.session == current, generation == token, session == current,
              key == listingKey, !Task.isCancelled else { return nil }
        return image
    }

    public func images(_ photos: [RemotePhoto], size: Int, preferPrimary: Bool = false,
                       allowEmbedded: Bool = false) async throws -> [String: ReviewImage] {
        let token = generation, current = session, key = listingKey
        guard await channel.session == current else { throw RemoteError("Connection required.") }
        if allowEmbedded && rendersEveryPreview { return [:] }
        let batch = try await media.cachedServerPreviews(photos, namespace: key, size: size, preferPrimary: preferPrimary)
        var results = batch.images
        try Task.checkCancellation()
        guard generation == token, session == current else { throw CancellationError() }
        if !batch.missing.isEmpty {
            let revisions = Dictionary(uniqueKeysWithValues: batch.missing.map { ($0.id, $0.revision) })
            let request = RemoteCommand.previews(ids: batch.missing.map(\.id), size: size,
                                                 preferPrimary: preferPrimary, revisions: revisions, allowEmbedded: allowEmbedded ? true : nil)
            switch try await command(request) {
            case .thumbnails(let thumbnails) where allowEmbedded:
                for photo in batch.missing {
                    try Task.checkCancellation()
                    if let value = thumbnails[photo.id] { results[photo.id] = CameraPreview.tiny(value) }
                }
            case .previews(let data):
                // Earlier workers ignore the optional hint and return the requested
                // size. Keep that image and skip the extra pass on this connection.
                if allowEmbedded { rendersEveryPreview = true }
                for photo in batch.missing {
                    if let bytes = data[photo.id] {
                        results[photo.id] = await media.serverImage(photo, namespace: key, size: size,
                                                                    preferPrimary: preferPrimary, received: bytes)
                    }
                }
            default: throw RemoteError("No preview response.")
            }
        }
        guard generation == token, session == current else { throw CancellationError() }
        return results
    }

    public func download(_ photos: [RemotePhoto], companions: Bool, to folder: URL) async throws -> [String] {
        let types: Set<ExportFileType> = companions ? Set(ExportFileType.allCases) : [.raw, .jpeg, .otherRaster]
        return try await download(photos.compactMap { RemoteDownload($0, types: types, primaryOnly: !companions) }, to: folder)
    }

    public func download(_ photos: [RemoteDownload], to folder: URL) async throws -> [String] {
        try await downloadCopies(photos, to: folder).map(\.url.lastPathComponent)
    }

    public func downloadCopies(_ photos: [RemoteDownload], to folder: URL,
                               expected: IngestDirectorySnapshot? = nil,
                               progress: (@Sendable (Int) async -> Void)? = nil) async throws -> [PhotoFile] {
        let token = generation
        return try await RemoteDownload.write(photos, to: folder, expected: expected, progress: progress) { requests in
            guard token == generation else { throw RemoteError("Transfer interrupted.") }
            let replies = try await channel.download(requests.map(scoped), session: session)
            guard token == generation else { throw RemoteError("Transfer interrupted.") }
            return replies
        }
    }
}

extension RemoteDownload {
    /// Only a single requested image lives here. Release its bytes as soon as
    /// the reader finishes, including on cancellation or a refused transfer.
    @concurrent public func withTemporaryImage<Value: Sendable>(
        download: @Sendable (RemoteDownload, URL) async throws -> [String],
        read: @Sendable (URL) async throws -> Value
    ) async throws -> Value {
        guard files.count == 1, let file = files.first, file.kind.isImage, file.bytes > 0,
              SlugWire.isLeaf(file.name) else { throw ReviewMediaError.imageUnavailable }
        try Task.checkCancellation()
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appending(path: "Slug-Image-" + UUID().uuidString, directoryHint: .isDirectory)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: folder) }
        let names = try await download(self, folder)
        try Task.checkCancellation()
        guard names == [file.name] else { throw ReviewMediaError.imageUnavailable }
        return try await read(folder.appendingPathComponent(file.name))
    }

    /// Publish a file only after receiving its exact size at the requested revision.
    static func write(_ photos: [RemoteDownload], to folder: URL, expected: IngestDirectorySnapshot? = nil,
                      progress: (@Sendable (Int) async -> Void)? = nil, isolation: isolated (any Actor)? = #isolation,
                      download: ([RemoteCommand]) async throws -> [RemoteReply]) async throws -> [PhotoFile] {
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        // Anchor both publication and cleanup to the directory the caller
        // approved, even if a folder is replaced during an SSH round trip.
        let changed = RemoteError("The download folder changed. Choose the destination again.")
        guard let directory = IngestDirectorySnapshot(folder), expected == nil || expected == directory else { throw changed }
        let parent = open(directory.url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { throw changed }
        defer { close(parent) }
        var state = stat()
        guard fstat(parent, &state) == 0, state.st_dev == directory.device, state.st_ino == directory.inode else {
            throw changed
        }
        var completed = [PhotoFile]()
        do {
            for (index, row) in photos.enumerated() {
                for item in row.files {
                    try Task.checkCancellation()
                    guard IngestDirectorySnapshot(folder) == directory else { throw changed }
                    guard SlugWire.isLeaf(item.name) else { throw RemoteError("Invalid download name.") }
                    let destination = folder.appendingPathComponent(item.name)
                    guard !FileManager.default.fileExists(atPath: destination.path) else {
                        throw RemoteError("\(item.name) already exists. Existing files are left alone.")
                    }
                    let partial = ".slug-" + UUID().uuidString
                    let fd = openat(parent, partial, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                    guard fd >= 0 else { throw RemoteError("Cannot create a download in \(folder.lastPathComponent).") }
                    let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                    var original = stat()
                    defer {
                        var remaining = stat()
                        if fstatat(parent, partial, &remaining, AT_SYMLINK_NOFOLLOW) == 0,
                           remaining.st_ino == original.st_ino, remaining.st_dev == original.st_dev {
                            unlinkat(parent, partial, 0)
                        }
                    }
                    guard fstat(fd, &original) == 0 else { throw changed }
                    var offset: Int64 = 0
                    var complete = false
                    while !complete {
                        try Task.checkCancellation()
                        func request(_ start: Int64) -> RemoteCommand {
                            .download(id: row.id, name: item.name, revision: item.revision, offset: start)
                        }
                        var requests = [request(offset)]
                        if item.bytes - offset > Int64(SlugWire.chunk) {
                            requests.append(request(offset + Int64(SlugWire.chunk)))
                        }
                        let replies = try await download(requests)
                        try Task.checkCancellation()
                        guard replies.count == requests.count else { throw RemoteError("Transfer interrupted.") }
                        for (index, reply) in replies.enumerated() {
                            guard case .chunk(let data, let end) = reply, !complete,
                                  data.count <= SlugWire.chunk, !data.isEmpty || end,
                                  index + 1 == replies.count || data.count == SlugWire.chunk,
                                  Int64(data.count) <= item.bytes - offset else { throw RemoteError("Transfer interrupted.") }
                            try output.write(contentsOf: data)
                            offset += Int64(data.count)
                            complete = end
                        }
                    }
                    try Task.checkCancellation()
                    guard offset == item.bytes else { throw RemoteError("Incomplete download of \(item.name).") }
                    try output.synchronize()
                    // Keep the identity of the file we wrote. A later handoff must
                    // never pick up an unrelated file that now has the same name.
                    var info = stat()
                    guard fstat(fd, &info) == 0, info.st_size == item.bytes else {
                        throw RemoteError("Could not verify the copy of \(item.name).")
                    }
                    try output.close()
                    try Task.checkCancellation()
                    var ready = stat()
                    guard IngestDirectorySnapshot(folder) == directory,
                          fstatat(parent, partial, &ready, AT_SYMLINK_NOFOLLOW) == 0,
                          ready.st_ino == info.st_ino, ready.st_dev == info.st_dev, ready.st_nlink == 1 else { throw changed }
                    guard renameatx_np(parent, partial, parent, item.name, UInt32(RENAME_EXCL)) == 0 else {
                        throw RemoteError("Could not save \(item.name). Existing files are left alone.")
                    }
                    let written = PhotoFile(url: destination, kind: item.kind, fileState: info)
                    guard let published = PhotoFile(url: destination, kind: item.kind), published.matchesAfterMove(written) else {
                        throw RemoteError("The copy of \(item.name) changed as it was saved.")
                    }
                    completed.append(published)
                }
                await progress?(index + 1)
            }
            return completed
        } catch {
            if photos.count == 1, photos[0].files.count == 1 { throw error }
            throw RemoteError("\(completed.count) files downloaded. \(error.localizedDescription)")
        }
    }
}
