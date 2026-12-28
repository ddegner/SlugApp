import Foundation
import FrameReviewCore

/// Only the layout's small Mac-rendered previews need to survive a read.
/// JPEGs with a camera header use Slug's ordinary server preview cache.
@MainActor
final class ServerPrintPreviews {
    private let folder = FileManager.default.temporaryDirectory.appending(
        path: "Slug-Print-Previews-" + UUID().uuidString, directoryHint: .isDirectory)
    private(set) var images = [Int: PrintPhoto]()

    deinit { try? FileManager.default.removeItem(at: folder) }

    func inspect(_ photos: [PrintPhoto], on server: ServerReview, selection: PrintSelection,
                 media: MediaPipeline) async throws -> [PhotoPrintLayout.Source] {
        let dimensions = try await server.printDimensions(photos, selection: selection)
        var sources = [PhotoPrintLayout.Source]()
        for (index, photo) in photos.enumerated() {
            try Task.checkCancellation()
            if let size = dimensions[index] {
                sources.append(.init(pixels: size, filename: photo.filename))
                continue
            }
            if !FileManager.default.fileExists(atPath: folder.path) {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
            }
            do {
                let preview = folder.appendingPathComponent("\(index).jpg")
                let (source, image) = try await photo.inspectForLayout(using: media, previewURL: preview)
                sources.append(source)
                images[index] = image
            } catch {
                try Task.checkCancellation()
                throw RemoteError("\(photo.filename) — \(error.localizedDescription)")
            }
        }
        return sources
    }
}

extension PrintSelection {
    func contains(_ key: String, in tab: ReviewTab) -> Bool {
        guard lease === tab.lease, let photo = tab.byID[key] else { return false }
        return inputs.contains(photo)
    }
}

extension ServerReview {
    func printSources(_ selection: PrintSelection, indices: Set<Int>? = nil) throws -> [PrintPhoto] {
        try selection.inputs.captures.indices.map { index in
            let photo = selection.photo(at: index)
            guard indices?.contains(index) != false else { return photo }
            guard let request = selection.remote?.download(at: index, from: self) else {
                throw PrintPhotoFailure.unavailable(index: index, filename: photo.filename)
            }
            return PrintPhoto(photo, original: request) { [client] request, folder in
                try await client.download([request], to: folder)
            }
        }
    }

    /// Only JPEG has an authoritative oriented frame size from the same
    /// paired member on every host. Measure other formats with the local decoder.
    fileprivate func printDimensions(
        _ photos: [PrintPhoto], selection: PrintSelection
    ) async throws -> [Int: CGSize] {
        guard supportsCameraInfo else { return [:] }
        var sizes = [Int: CGSize]()
        var pending = [(index: Int, row: RemotePhoto)]()
        func add(_ facts: RemoteCameraFacts, at index: Int) {
            if let pixels = CaptureImageFacts(remote: facts).orientedPixelDimensions {
                sizes[index] = CGSize(width: pixels.width, height: pixels.height)
            }
        }
        for (index, photo) in photos.enumerated() where MediaFileKind.isJPEGExtension(photo.file.url.pathExtension) {
            let key = selection.inputs.captures[index].id
            if let cached = cameraReads.lookup(key, source: photo.file) { add(cached, at: index) }
            else if let row = rows[key] { pending.append((index, row)) }
        }
        for start in stride(from: 0, to: pending.count, by: 12) {
            try Task.checkCancellation()
            let batch = pending[start..<min(start + 12, pending.count)]
            let facts = try await cameraBatch(batch.map(\.row.id), preferJPEG: selection.prefersPairedJPEG)
            for (index, row) in batch {
                if let value = facts[row.id] { add(value, at: index) }
            }
        }
        return sizes
    }
}
