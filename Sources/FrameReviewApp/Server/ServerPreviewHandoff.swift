import AppKit
import FrameReviewCore
import Observation

/// Preview may read or edit a document long after Launch Services accepts it.
/// Keep the photographer's copies in the chosen folder, even on a failed open.
@MainActor @Observable
final class ServerPreviewHandoff {
    let request: ServerImageRequest
    private(set) var status: JobStatus?
    @ObservationIgnored private var task: Task<Void, Never>?

    init(_ inputs: PhotoFileSelection) {
        request = ServerImageRequest(inputs, prefersPairedJPEG: true)
    }

    static func chooseFolder(_ count: Int) -> URL? {
        let panel = NSOpenPanel()
        panel.title = ShortcutCommand.systemPreview.title
        let subject = count == 1 ? "a copy" : "\(count.formatted()) copies"
        panel.message = "Choose where to save \(subject) for Preview. Edits in Preview stay on this Mac."
        panel.prompt = "Save & Open"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        return panel.runModal() == .OK ? panel.url : nil
    }

    func stop() {
        guard status?.canStop == true else { return }
        status?.phase = .stopping
        status?.canStop = false
        task?.cancel()
    }

    func start(in workspace: Workspace, server: ServerReview, destination: FolderLease,
               application: URL, launch: Workspace.ExportApplicationLauncher?) -> Task<Void, Never> {
        let count = request.inputs.captures.count
        var job = JobStatus(id: UUID(), workflow: .application, phase: .preparing,
                            destination: destination.url.path, canStop: true, titleOverride: "Preparing photos for Preview")
        status = job
        let running = Task {
            defer {
                server.previewHandoff = nil
                task = nil
            }
            var copies = [PhotoFile]()
            do {
                try await server.waitForImageSources(request)
                let downloads = try request.inputs.captures.indices.map { index in
                    guard let download = request.download(at: index, from: server) else {
                        throw RemoteError("\(request.inputs.captures[index].filename) changed. Check the photos and try again.")
                    }
                    return download
                }
                server.transferring = true
                defer { server.transferring = false }
                job.phase = .running
                job.titleOverride = "Downloading for Preview"
                for download in downloads {
                    try Task.checkCancellation()
                    job.progress = .init(completed: copies.count, total: count)
                    job.message = download.files[0].name
                    status = job
                    let files = try await server.client.downloadCopies([download], to: destination.url)
                    guard files.count == 1, let copy = files.first, copy.url == destination.url.appendingPathComponent(download.files[0].name),
                          copy.kind == download.files[0].kind, copy.bytes == download.files[0].bytes else {
                        throw RemoteError("Couldn’t verify the downloaded image.")
                    }
                    copies.append(copy)
                }
                try await Self.checkCopies(copies)
                try Task.checkCancellation()
                job.progress = .init(completed: count, total: count)
                job.titleOverride = "Opening in macOS Preview"
                job.canStop = false
                job.message = nil
                status = job
                let urls = copies.map(\.url)
                if let launch { try await launch(urls, application, destination) }
                else { try await workspace.openExternalFiles(urls, application, destination, afterMove: false) }
            } catch {
                let stopped = Task.isCancelled && job.canStop
                job.phase = stopped ? .stopped : .failed
                job.canStop = false
                job.progress = .init(completed: copies.count, total: count)
                job.titleOverride = stopped ? "Download Stopped" : "Couldn’t Open in Preview"
                let receipt = "\(copies.count) of \(count) saved in \(destination.url.path)."
                job.message = stopped ? receipt : "\(error.localizedDescription) \(receipt)"
                workspace.showJobOutcome(job)
            }
        }
        task = running
        return running
    }

    @concurrent private static func checkCopies(_ copies: [PhotoFile]) async throws {
        for file in copies {
            try Task.checkCancellation()
            guard file.isCurrent() else {
                throw RemoteError("The downloaded copy of \(file.url.lastPathComponent) changed before it could open.")
            }
        }
    }
}

extension Workspace {
    func openServerCopiesInPreview(_ inputs: PhotoFileSelection, application: URL,
                                   chooseFolder: @MainActor (Int) -> URL?, launch: ExportApplicationLauncher?) -> Task<Void, Never>? {
        guard !isQuitting, let server = serverReview, server.tab.lease === inputs.lease,
              inputs.captures.allSatisfy({ server.tab.byID[$0.id] == $0 }) else {
            notice = "The server photos changed. Check the selection and try again."
            return nil
        }
        if let problem = server.imageReadProblem(for: inputs.captures) {
            notice = problem
            return nil
        }
        // The folder panel can run the event loop and finish an earlier save.
        let handoff = ServerPreviewHandoff(inputs)
        server.previewHandoff = handoff
        guard let folder = chooseFolder(inputs.captures.count), folder.isFileURL, !isQuitting else {
            server.previewHandoff = nil
            return nil
        }
        return handoff.start(in: self, server: server, destination: FolderLease(folder), application: application, launch: launch)
    }
}
