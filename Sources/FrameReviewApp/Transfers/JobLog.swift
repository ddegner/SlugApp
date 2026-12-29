import AppKit
import FrameReviewCore

enum JobLogCopy: Equatable {
    case errors(jobID: UUID? = nil, workflow: JobLogWorkflow? = nil)
    case fullLog

    enum Purpose {
        case log, bugReport
    }

    enum Outcome: Equatable {
        case copied
        case noErrors
        case failed(String)
    }

    @MainActor
    func copy(from log: JobLog, for purpose: Purpose, to board: NSPasteboard = ReviewPasteboard.destination) async -> Outcome {
        let changeCount = board.changeCount
        var text: String
        switch self {
        case .errors(let jobID, let workflow):
            let scope = JobLogQuery(jobID: jobID, workflow: workflow, errorsOnly: true)
            let snapshot = await log.snapshot(matching: scope)
            guard let rows = await JobLogEvent.encodeForClipboard(snapshot.entries) else {
                if let error = snapshot.storageError { return .failed(error) }
                return .noErrors
            }
            text = rows
        case .fullLog:
            do { text = try await log.fullReport() }
            catch { return .failed(error.localizedDescription) }
        }
        if purpose == .bugReport {
            do { text = try await BugReportLog.redactingPaths(in: text) }
            catch { return .failed("Couldn’t hide file paths. Nothing was copied.") }
        }
        guard !Task.isCancelled, board.changeCount == changeCount else {
            return .failed("The log wasn’t copied. Try again.")
        }
        return ReviewPasteboard.copy(text, to: board) ? .copied : .failed("Couldn’t copy the log.")
    }
}

extension FileOperationFailure.Stage {
    var logTitle: String {
        switch self {
        case .plan: "Check plan"
        case .openDestination: "Open destination"
        case .readSource: "Read source"
        case .writeCopy: "Write copy"
        case .verifyCopy: "Check copy"
        case .publishCopy: "Publish copy"
        case .rename: "Rename files"
        case .verifyMove: "Check originals before move"
        case .retireSource: "Move originals to Trash"
        case .writeMetadata: "Write metadata"
        case .journal: "Save transfer record"
        }
    }
}

extension JobLogEvent {
    @concurrent static func encodeForClipboard(_ entries: [Self]) async -> String? { encodedRows(entries) }

    static func encodedRows(_ entries: [Self]) -> String? {
        guard !entries.isEmpty else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let date = Date.ISO8601FormatStyle(includingFractionalSeconds: true, timeZone: .gmt)
        encoder.dateEncodingStrategy = .custom { timestamp, destination in
            try date.format(timestamp).encode(to: destination)
        }
        return entries.compactMap { event in
            (try? encoder.encode(event)).map { String(decoding: $0, as: UTF8.self) }
        }.joined(separator: "\n")
    }

    @MainActor static func copyToPasteboard(_ entries: [Self]) {
        guard let text = encodedRows(entries) else { return }
        ReviewPasteboard.copy(text)
    }
}
