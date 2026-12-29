import AppKit
import FrameReviewCore
import UniformTypeIdentifiers

/// A pickup fixes names after earlier edits settle. Only a receiving app's
/// request for bytes starts the transfer. All members share that one read.
@MainActor
final class ServerPhotoDrag {
    private weak var server: ServerReview?
    let photos: [PhotoCapture]
    let files: [PhotoFile]
    private let handoff: ServerFinderHandoff
    private var transfer: Task<ServerPromisedCopies, Error>?

    private init(_ server: ServerReview, photos: [PhotoCapture]) {
        self.server = server
        self.photos = photos
        files = ReviewPhotoDrag.outboundFiles(for: photos)
        handoff = ServerFinderHandoff(PhotoFileSelection(photos, lease: server.tab.lease), server: server, purpose: .drag)
    }

    static func pickup(_ inputs: PhotoFileSelection, from server: ServerReview) async throws -> ServerPhotoDrag {
        guard server.tab.lease === inputs.lease, server.workspace?.serverReview === server,
              inputs.captures.allSatisfy({ server.tab.byID[$0.id] == $0 }) else { throw XMPStoreError.sourceChanged }
        if let issue = server.finderProblem(for: inputs.captures) { throw RemoteError(issue) }
        let pickup = ServerFinderHandoff(inputs, server: server, purpose: .drag)
        server.finderHandoff = pickup
        defer { server.finderHandoff = nil }
        let read = server.reserveRead(pickup.source.request)
        defer { server.finishRead(read) }
        try await server.waitForImageSources(read)
        guard inputs.captures.allSatisfy({ server.tab.byID[$0.id] == $0 && !$0.hasAmbiguousCompanions })
        else { throw XMPStoreError.sourceChanged }
        return ServerPhotoDrag(server, photos: inputs.captures)
    }

    func providers() -> [NSFilePromiseProvider] {
        files.map { file in
            let delegate = ServerPromiseWriter(drag: self, file: file)
            let type = UTType(filenameExtension: file.url.pathExtension, conformingTo: .data) ?? .data
            let provider = NSFilePromiseProvider(fileType: type.identifier, delegate: delegate)
            // AppKit holds the delegate weakly and can ask for bytes after mouse-up.
            provider.userInfo = delegate
            return provider
        }
    }

    private func copies() async throws -> ServerPromisedCopies {
        if let transfer { return try await transfer.value }
        guard let server, let workspace = server.workspace, workspace.serverReview === server,
              server.tab.lease === handoff.source.request.inputs.lease,
              photos.allSatisfy({ server.tab.byID[$0.id] == $0 }) else { throw XMPStoreError.sourceChanged }
        if let issue = server.finderProblem(for: photos) { throw RemoteError(issue) }
        server.finderHandoff = handoff
        let task = Task { @MainActor [handoff, photos] in
            defer { server.finderHandoff = nil }
            do {
                let staged = try await handoff.prepare(in: server)
                guard staged.originals == photos, !workspace.isQuitting else {
                    await staged.stage.discardInputs()
                    throw XMPStoreError.sourceChanged
                }
                return ServerPromisedCopies(staged)
            } catch {
                handoff.report(error, in: workspace)
                throw error
            }
        }
        transfer = task
        return try await task.value
    }

    func write(_ file: PhotoFile, to url: URL) async throws {
        guard url.isFileURL, url.lastPathComponent == file.url.lastPathComponent else {
            throw RemoteError("The receiving folder needs room for the original filenames. Choose a different folder.")
        }
        let granted = url.startAccessingSecurityScopedResource()
        defer { if granted { url.stopAccessingSecurityScopedResource() } }
        let prepared = try await copies()
        try await prepared.write(file, to: url)
    }
}

@MainActor
private final class ServerPromiseWriter: NSObject, NSFilePromiseProviderDelegate {
    let drag: ServerPhotoDrag
    let file: PhotoFile

    init(drag: ServerPhotoDrag, file: PhotoFile) {
        self.drag = drag
        self.file = file
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        file.url.lastPathComponent
    }

    // AppKit's completion is handed to exactly one task. It has no Sendable annotation.
    private struct Reply: @unchecked Sendable {
        let finish: ((any Error)?) -> Void
    }

    nonisolated func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, writePromiseTo url: URL,
                                         completionHandler: @escaping ((any Error)?) -> Void) {
        let reply = Reply(finish: completionHandler)
        Task { @MainActor in
            do {
                try await drag.write(file, to: url)
                reply.finish(nil)
            } catch { reply.finish(error) }
        }
    }
}

/// Receivers can request promises concurrently, in any order, or only take a
/// subset. Never publish an unrequested sibling or expose the staging URL.
private actor ServerPromisedCopies {
    private let stage: RemoteExportStage
    private var pending: [PhotoFile: PhotoFile]
    private let groups: [Set<String>]
    private var checked = [URL: IngestDirectorySnapshot]()

    init(_ prepared: ServerExportInputs) {
        stage = prepared.stage
        groups = prepared.keep
        var files = [PhotoFile: PhotoFile]()
        for (original, local) in zip(prepared.originals, prepared.captures) {
            for file in original.files {
                files[file] = local.files.first { $0.url.lastPathComponent == file.url.lastPathComponent }
            }
        }
        pending = files
    }

    deinit { stage.remove() }

    func write(_ file: PhotoFile, to destination: URL) throws {
        try Task.checkCancellation()
        guard let copy = pending.removeValue(forKey: file), copy.isCurrent() else { throw XMPStoreError.sourceChanged }
        defer { if pending.isEmpty { stage.remove() } }
        let manager = FileManager.default
        // Finder can grant access to a whole folder. Other receivers may
        // give us just one writable leaf in their own private directory.
        let parent = destination.deletingLastPathComponent()
        if let prior = checked[parent] {
            guard IngestDirectorySnapshot(parent) == prior else { throw XMPStoreError.sourceChanged }
        } else if manager.isReadableFile(atPath: parent.path), let folder = IngestDirectorySnapshot(parent) {
            try RemoteExportStage.checkNames(groups, in: folder)
            checked[parent] = folder
        }
        try manager.copyItem(at: copy.url, to: destination)
        guard manager.contentsEqual(atPath: copy.url.path, andPath: destination.path) else {
            throw RemoteError("Couldn’t verify the copy of \(destination.lastPathComponent). Check the destination.")
        }
    }
}
