import Foundation
import FrameReviewCore

struct ServerExportInputs: Sendable {
    let stage: RemoteExportStage
    let captures: [PhotoCapture]
    let originals: [PhotoCapture]
    let keep: [Set<String>]
    let folderName: String
    let parentName: String
    let relativePath: String
    let sourceFolders: [String]
}

/// The draft tracks the whole photo. At submission, follow earlier verified
/// saves only for the approved subset. Never resolve these IDs on another tab.
@MainActor
final class ServerExportSource {
    let request: ServerImageRequest
    private weak var server: ServerReview?
    private let path: [String]
    private let rootName: String

    init(server: ServerReview, inputs: PhotoFileSelection) {
        request = ServerImageRequest(inputs, prefersPairedJPEG: false, wholeCapture: true)
        self.server = server
        path = server.path
        rootName = server.shareName
    }

    enum Use {
        case delivery(Set<ExportFileType>, embed: Bool)
        case application(ExternalEditorFiles, allCompanions: Bool)

        func selection(_ photo: PhotoCapture) -> [PhotoFile] {
            switch self {
            case .delivery(let types, _):
                return photo.files(matching: types)
            case .application(let files, let all):
                // Keep sidecars beside an editor's copies, but open only the
                // images named by the preset. A filing preset carries the group.
                if all { return photo.files }
                let images = files.files(for: photo)
                let raw = images.contains { $0.role == .raw }
                return images + photo.files.filter { $0.kind == .xmp || (raw && $0.kind == .adjustment) }
            }
        }

        func download(_ photo: PhotoCapture, selected: [PhotoFile], fields: Set<ExportMetadataField>) -> [PhotoFile] {
            let metadata = ExportMetadataField.readsXMP(fields)
            let clock = fields.contains(.capturedate)
            var needsXMP = metadata
            if case .delivery(let types, let embed) = self {
                needsXMP = needsXMP || types.sidecarToEmbed(for: photo, requested: embed) != nil
            }
            let hasImage = selected.contains { $0.kind.isImage }
            return photo.files.filter { file in
                selected.contains(file) || (file.kind.isImage && (metadata || clock)) ||
                    (needsXMP && file.kind == .xmp) || (!hasImage && file == photo.primary)
            }
        }
    }

    private func check(_ rows: [RemotePhoto], server: ServerReview) async throws {
        for start in stride(from: 0, to: rows.count, by: 32) {
            try Task.checkCancellation()
            let targets = rows[start..<min(rows.count, start + 32)].map(RemotePhotoVersion.init)
            guard case .ok = try await server.client.command(.checkExport(targets: targets)) else {
                throw RemoteError("Check the photos and try again.")
            }
        }
        guard server.connected, server.workspace?.serverReview === server, server.tab.lease === request.inputs.lease,
              server.path == path else { throw RemoteError("Reconnect to the original server folder.") }
    }

    func prepare(_ inputs: PhotoFileSelection, use: Use, naming: ExportNaming? = nil,
                 beside destination: IngestDirectorySnapshot? = nil,
                 progress: @MainActor (Int) -> Void) async throws -> ServerExportInputs {
        guard let server, server.workspace?.serverReview === server, server.tab.lease === inputs.lease,
              server.path == path, server.supportsExport, !request.failedSave else {
            throw RemoteError("Check the saved photos and try again from the original server folder.")
        }
        if let issue = server.imageReadProblem(for: inputs.captures, allowing: request) { throw RemoteError(issue) }
        let fields = try naming?.validate().fields ?? []
        // A verified edit can settle between the click and this task starting.
        for latest in request.inputs.captures where inputs.captureIDs.contains(latest.id) {
            inputs.advance(latest.id) { _ in latest }
        }
        let active = ServerImageRequest(inputs, prefersPairedJPEG: false, wholeCapture: true)
        server.exportRead = active
        defer { server.exportRead = nil }
        try await server.waitForImageSources(active)
        let photos = inputs.captures
        let rows = try photos.map { photo -> RemotePhoto in
            guard server.tab.byID[photo.id] == photo, let row = server.rows[photo.id],
                  PhotoCapture.remote(row, id: photo.id, directory: photo.directory) == photo else {
                throw RemoteError("\(photo.filename) changed. Check the selection and try again.")
            }
            return row
        }
        server.transferring = true
        defer { server.transferring = false }
        try await check(rows, server: server)
        let stage = try await RemoteExportStage.create(beside: destination)
        do {
            var captures = [PhotoCapture]()
            var keep = [Set<String>]()
            for (index, photo) in photos.enumerated() {
                try Task.checkCancellation()
                let chosen = use.selection(photo)
                let members = use.download(photo, selected: chosen, fields: fields)
                guard !chosen.isEmpty, let download = RemoteDownload(rows[index], members: members) else {
                    throw RemoteError("Check the requested files for \(photo.filename).")
                }
                let folder = try await stage.folder(at: index)
                let files = try await server.client.downloadCopies([download], to: folder)
                captures.append(try await RemoteExportStage.verify(files, for: download, in: folder))
                keep.append(Set(chosen.map { $0.url.lastPathComponent }))
                progress(index + 1)
            }
            // A sidecar or companion may have arrived during a long transfer.
            try await check(rows, server: server)
            return ServerExportInputs(stage: stage, captures: captures, originals: photos, keep: keep,
                                      folderName: path.last ?? rootName,
                                      parentName: path.isEmpty ? "" : path.dropLast().last ?? rootName,
                                      relativePath: ServerFolder.pathText(path),
                                      sourceFolders: rows.map { ServerFolder.pathText(path + $0.relativeFolder) })
        } catch {
            await stage.discardInputs()
            try Task.checkCancellation()
            throw error
        }
    }
}
