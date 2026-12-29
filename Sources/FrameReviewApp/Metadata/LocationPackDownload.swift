import Foundation
import FrameReviewCore

enum LocationPackDownload {
    // Frame Review's SQLite pack reader enforces the same limit.
    private static let maximumByteCount: Int64 = 1_000_000_000

    static func install(country: String, into library: LocationPackLibrary,
                        status: @escaping @MainActor @Sendable (String) -> Void) async throws -> [OfflinePlacePack] {
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: folder) }
        let file = folder.appending(path: "Cities.sqlite")
        try await OvertureCityPack.download(country: country, to: file) { progress in
            switch progress {
            case .checking(let done, let count):
                await status("Checking coverage… \(done) of \(count)")
            case .downloading(let done, let total):
                let size = ByteCountFormatter.string(fromByteCount: Int64(total), countStyle: .file)
                await status("Downloading \(size)… \(done * 100 / total)%")
            }
        }
        try Task.checkCancellation()
        await status("Installing city pack…")
        return try await library.install(from: file, expectingCountry: country)
    }

    static func url(from text: String) -> URL? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: text),
              components.scheme?.lowercased() == "https", let host = components.host, !host.isEmpty,
              host.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
              components.port.map({ (1...65_535).contains($0) }) ?? true,
              components.user == nil, components.password == nil else { return nil }
        return components.url
    }

    static func install(from url: URL, into library: LocationPackLibrary) async throws -> [OfflinePlacePack] {
        guard Self.url(from: url.absoluteString) != nil else { throw Issue.invalidURL }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        let (files, continuation) = AsyncThrowingStream<TemporaryPack, Error>.makeStream()
        let delegate = DownloadDelegate(continuation: continuation)
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let task = session.downloadTask(with: url)
        continuation.onTermination = { termination in
            if case .cancelled = termination { task.cancel() }
        }
        try Task.checkCancellation()
        task.resume()
        var downloads = files.makeAsyncIterator()
        guard let download = try await downloads.next() else { throw CancellationError() }
        defer { withExtendedLifetime(download) {} }
        try Task.checkCancellation()
        return try await library.install(from: download.url)
    }

    // URLSession removes its temporary file after the delegate returns.
    private final class TemporaryPack: Sendable {
        let url: URL

        init(moving source: URL) throws {
            url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".sqlite")
            try FileManager.default.moveItem(at: source, to: url)
        }

        deinit { try? FileManager.default.removeItem(at: url) }
    }

    private final class DownloadDelegate: NSObject, URLSessionDownloadDelegate {
        private let continuation: AsyncThrowingStream<TemporaryPack, Error>.Continuation

        init(continuation: AsyncThrowingStream<TemporaryPack, Error>.Continuation) {
            self.continuation = continuation
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            guard let url = request.url, LocationPackDownload.url(from: url.absoluteString) != nil else {
                completionHandler(nil)
                return
            }
            completionHandler(request)
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
            guard max(totalBytesWritten, totalBytesExpectedToWrite) > LocationPackDownload.maximumByteCount else { return }
            continuation.finish(throwing: Issue.tooLarge)
            downloadTask.cancel()
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                        didFinishDownloadingTo location: URL) {
            do {
                guard let response = downloadTask.response as? HTTPURLResponse, let url = response.url,
                      LocationPackDownload.url(from: url.absoluteString) != nil else { throw Issue.invalidResponse }
                guard response.statusCode == 200 else { throw Issue.httpStatus(response.statusCode) }
                let fileSize = try location.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                guard fileSize > 0 else { throw Issue.invalidResponse }
                guard response.expectedContentLength <= LocationPackDownload.maximumByteCount,
                      fileSize <= LocationPackDownload.maximumByteCount else { throw Issue.tooLarge }
                continuation.yield(try TemporaryPack(moving: location))
            } catch {
                continuation.finish(throwing: error)
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            continuation.finish(throwing: error)
        }
    }

    private enum Issue: LocalizedError {
        case invalidURL, invalidResponse, httpStatus(Int), tooLarge

        var errorDescription: String? {
            switch self {
            case .invalidURL: "Enter an HTTPS link to a location pack."
            case .invalidResponse: "The link did not return a location pack."
            case .httpStatus(let code): "The download server returned HTTP \(code)."
            case .tooLarge: "The location pack exceeds the 1 GB limit."
            }
        }
    }
}
