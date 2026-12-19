import FrameReviewCore
import SwiftUI
import UniformTypeIdentifiers

final class JobLogExportDocument: WritableDocument {
    static let writableContentTypes: [UTType] = [.data]
    static let defaultFilename = "Job Log.jsonl"
    private let log: JobLog

    init(log: JobLog) { self.log = log }

    func writer(configuration: sending WriteConfiguration) -> sending Writer {
        Writer()
    }

    @MainActor
    func snapshot(contentType: UTType) async throws -> sending JobLog { log }

    struct Writer: DocumentWriter {
        @concurrent
        func write(snapshot: sending JobLog, to destination: sending URL,
                   previous: sending JobLog?, progress: consuming Subprogress) async throws {
            // Keep events recorded while the dialog is open by draining only when saving.
            try await snapshot.save(to: destination)
        }
    }
}
