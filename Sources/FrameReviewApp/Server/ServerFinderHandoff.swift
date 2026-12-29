import AppKit
import FrameReviewCore
import Observation

/// Finder needs real file URLs that remain usable after the server disconnects.
@MainActor @Observable
final class ServerFinderHandoff {
    enum Purpose {
        case copy, reveal, drag

        var title: String {
            switch self {
            case .copy: "Download and Copy…"
            case .reveal: "Download and Reveal in Finder…"
            case .drag: "Downloading dragged photos"
            }
        }

        @MainActor func chooseFolder(count: Int) -> URL? {
            let panel = NSOpenPanel()
            panel.title = title
            let subject = count == 1 ? "this photo and its" : "these \(count.formatted()) photos and their"
            panel.message = "Choose where to keep \(subject) companion files. The originals stay on the server."
            panel.prompt = self == .copy ? "Save & Copy" : "Save & Reveal"
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            return panel.runModal() == .OK ? panel.url : nil
        }
    }

    let source: ServerExportSource
    let purpose: Purpose
    private(set) var status: JobStatus?
    @ObservationIgnored private var download: Task<ServerExportInputs, Error>?

    init(_ inputs: PhotoFileSelection, server: ServerReview, purpose: Purpose) {
        source = ServerExportSource(server: server, inputs: inputs)
        self.purpose = purpose
    }

    func stop() {
        guard status?.canStop == true else { return }
        status?.phase = .stopping
        status?.canStop = false
        download?.cancel()
    }

    func prepare(in server: ServerReview, destination: IngestDirectorySnapshot? = nil) async throws -> ServerExportInputs {
        guard server.finderHandoff === self, let workspace = server.workspace, !workspace.isQuitting else {
            throw CancellationError()
        }
        let inputs = source.request.inputs
        let count = inputs.captures.count
        let title = switch purpose {
        case .copy: "Downloading for the clipboard"
        case .reveal: "Downloading for Finder"
        case .drag: purpose.title
        }
        status = JobStatus(id: UUID(), workflow: .application, phase: .preparing,
                           progress: .init(completed: 0, total: count), destination: destination?.url.path,
                           canStop: true, titleOverride: title)
        let work = Task { @MainActor in
            try Task.checkCancellation()
            if let destination {
                await workspace.loadPhotoTransferHistory()
                let targets = inputs.captures.lazy.flatMap(\.files).map { destination.url.appendingPathComponent($0.url.lastPathComponent) }
                if let issue = workspace.newTransferPlanBlock(for: targets) { throw RemoteError(issue) }
            }
            return try await source.prepare(inputs, use: .delivery(Set(ExportFileType.allCases), embed: false),
                                            beside: destination) { completed in
                guard status?.phase != .stopping else { return }
                status?.phase = .running
                status?.progress = .init(completed: completed, total: count)
            }
        }
        download = work
        defer {
            download = nil
            status?.canStop = false
        }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    func report(_ error: Error, in workspace: Workspace) {
        guard var job = status, !workspace.isQuitting else { return }
        job.phase = error is CancellationError ? .stopped : .failed
        job.message = error is CancellationError ? "Download stopped." : error.localizedDescription
        job.canStop = false
        workspace.showJobOutcome(job)
    }
}

extension Workspace {
    func finderAction(_ kind: ServerFinderHandoff.Purpose, photos: [PhotoCapture], in tab: ReviewTab) -> ReviewCommandAction {
        guard tab.isRemote else {
            return .init(isEnabled: !photos.isEmpty && (kind == .reveal || !photos.contains(where: \.hasAmbiguousCompanions))) {
                if kind == .reveal { self.revealPhotos(photos) }
                else { self.copyToClipboard(photos) }
            }
        }
        guard let server = serverReview, server.tab === tab else { return .unavailable }
        let issue = server.finderProblem(for: photos)
        let lease = tab.lease
        var action = ReviewCommandAction(isEnabled: issue == nil, reason: issue) {
            let inputs = PhotoFileSelection(photos, lease: lease)
            self.saveServerPhotos(inputs, for: kind)
        }
        action.title = kind.title
        return action
    }

    @discardableResult
    func saveServerPhotos(_ inputs: PhotoFileSelection, for kind: ServerFinderHandoff.Purpose,
                          board: NSPasteboard = ReviewPasteboard.destination,
                          chooseFolder: (@MainActor (Int) -> URL?)? = nil,
                          reveal: @escaping @MainActor ([URL]) -> Void = { NSWorkspace.shared.activateFileViewerSelecting($0) })
        -> Task<Bool, Never>? {
        guard kind != .drag, let server = serverReview, server.tab.lease === inputs.lease, !isQuitting, !hasReviewModal,
              inputs.captures.allSatisfy({ server.tab.byID[$0.id] == $0 }) else { return nil }
        if let issue = server.finderProblem(for: inputs.captures) { notice = issue; return nil }
        let job = ServerFinderHandoff(inputs, server: server, purpose: kind)
        server.finderHandoff = job
        let changeCount = kind == .copy ? board.changeCount : nil
        if kind == .copy { transferWorkflow.pendingClipboard = inputs }
        let choose = chooseFolder ?? kind.chooseFolder(count:)
        guard let url = choose(inputs.captures.count), url.isFileURL, !isQuitting else {
            server.finderHandoff = nil
            return nil
        }
        let lease = FolderLease(url)
        job.source.reserve(inputs)
        return Task { @MainActor in
            defer {
                job.source.release()
                server.finderHandoff = nil
                withExtendedLifetime(lease) {}
            }
            do {
                guard let destination = IngestDirectorySnapshot(lease.url) else {
                    throw RemoteError("Choose the folder again.")
                }
                let prepared = try await job.prepare(in: server, destination: destination)
                defer { prepared.stage.remove() }
                try Task.checkCancellation()
                guard !isQuitting else { throw CancellationError() }
                let targets = prepared.captures.lazy.flatMap(\.files).map { destination.url.appendingPathComponent($0.url.lastPathComponent) }
                if let issue = newTransferPlanBlock(for: targets) { throw RemoteError(issue) }
                let copies = try await prepared.stage.publish(prepared.captures,
                    to: Array(repeating: destination, count: prepared.captures.count), keeping: prepared.keep)
                guard !isQuitting else { return false }
                if kind == .reveal {
                    reveal(copies.map { $0.primary.url })
                } else {
                    guard transferWorkflow.pendingClipboard === inputs, board.changeCount == changeCount else {
                        postReviewStatus("Copies saved. The clipboard changed.")
                        return false
                    }
                    guard ReviewPasteboard.writePhotos(copies, to: board) else {
                        throw RemoteError("Copies saved. Couldn’t copy them to the clipboard.")
                    }
                }
                return true
            } catch {
                job.report(error, in: self)
                return false
            }
        }
    }
}

extension ServerReview {
    func finderProblem(for photos: [PhotoCapture]) -> String? {
        guard supportsExport else { return "Update Slug Server to download files for Finder." }
        guard finderHandoff == nil else { return "Finish the current Finder transfer first." }
        return imageReadProblem(for: photos)
    }
}
