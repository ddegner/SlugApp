import AppKit
import Foundation
import FrameReviewCore
import SwiftUI
import Testing
@testable import FrameReviewApp

struct JobLogTests {
    @Test func reopensReadableEventsAndFiltersByJobWorkflowSeverityTextAndTime() async throws {
        try await withLogPath { path in
            let log = JobLog(fileURL: path)
            let ingest = UUID(), export = UUID()
            let origin = Date(timeIntervalSince1970: 1_750_000_000)
            log.record(.init(jobID: ingest, workflow: .ingest, step: "Start", message: "Opened three files",
                             timestamp: origin))
            log.record(.init(jobID: ingest, workflow: .ingest, severity: .warning, step: "Retry",
                             message: "Backup took longer", timestamp: origin.addingTimeInterval(1)))
            log.record(.init(jobID: ingest, workflow: .ingest, severity: .error, step: "Verify Backup",
                             message: "Hash did not match\nOriginal kept.", affectedPath: "/Volumes/Test/Épreuves.JPG",
                             timestamp: origin.addingTimeInterval(2)))
            log.record(.init(jobID: export, workflow: .export, severity: .error, step: "Check Result",
                             message: "The receipt was missing", timestamp: origin.addingTimeInterval(3)))
            await log.flush()

            let reopening = JobLog(fileURL: path)
            let latest = await reopening.snapshot()
            #expect(latest.storageError == nil)
            #expect(latest.entries.map(\.step) == ["Check Result", "Verify Backup", "Retry", "Start"])
            #expect(latest.jobs.map(\.id) == [export, ingest])
            var query = JobLogQuery(jobID: ingest, workflow: .ingest, errorsOnly: true, search: "epreuves")
            #expect(await reopening.snapshot(matching: query).entries.map(\.step) == ["Verify Backup"])
            query = JobLogQuery(search: ingest.uuidString, order: .oldestFirst)
            #expect(await reopening.snapshot(matching: query).entries.map(\.step) == ["Start", "Retry", "Verify Backup"])
            #expect(await reopening.snapshot(matching: .init(workflow: .export)).entries.map(\.jobID) == [export])
            let opened = try await reopening.openFile()
            #expect(opened == path)

            let raw = try String(contentsOf: path, encoding: .utf8)
            #expect(raw.split(separator: "\n").count == 4)
            #expect(raw.contains("2025-06-15T15:06:42.000Z"))
            #expect(raw.contains("/Volumes/Test/Épreuves.JPG"))
            #expect(raw.contains("Hash did not match\\nOriginal kept."))
        }
    }

    @Test func footerIssuesExcludePastSessionsAndVerifiedJobs() async throws {
        try await withLogPath { path in
            let log = JobLog(fileURL: path)
            let start = Date(timeIntervalSince1970: 10_000)
            let recovered = UUID()
            log.record(.init(jobID: nil, workflow: .ingest, severity: .error, step: "Verify", message: "Old",
                             timestamp: start.addingTimeInterval(-1)))
            log.record(.init(jobID: recovered, workflow: .ingest, severity: .error, step: "Verify", message: "Recovered",
                             timestamp: start))
            log.record(.init(jobID: recovered, workflow: .ingest, step: "Done", message: "Verified",
                             timestamp: start.addingTimeInterval(1)))
            for (offset, photo) in ["A.jpg", "A.jpg", "B.jpg"].enumerated() {
                log.record(.init(jobID: UUID(), workflow: .saveMetadata, severity: .error, step: "Save",
                                 message: "Read-only", affectedPath: photo,
                                 timestamp: start.addingTimeInterval(Double(offset + 2))))
            }
            await log.flush()
            let snapshot = await log.snapshot()
            #expect(snapshot.entries.count == 6)
            #expect(snapshot.currentErrors(since: start).compactMap(\.affectedPath) == ["B.jpg", "A.jpg", "A.jpg"])
        }
    }

    @Test func activitySurvivesLogCompactionAndReopeningUntilAcknowledged() async throws {
        try await withLogPath { path in
            let log = JobLog(fileURL: path, limits: .init(entries: 6))
            let start = Date(timeIntervalSince1970: 10_000)
            let job = UUID()
            func compare() async {
                let snapshot = await log.snapshot()
                let footer = await log.footerSummary(since: start)
                #expect(footer.errors == snapshot.currentErrors(since: start))
                #expect(footer.storageError == snapshot.storageError)
            }
            let done = JobLogEvent(jobID: job, workflow: .saveMetadata, step: "Done", message: "Saved", timestamp: start)
            let error = JobLogEvent(jobID: job, workflow: .saveMetadata, severity: .error, step: "Save",
                                    message: "Read-only", timestamp: start)
            // Out-of-order delivery and a timestamp tie. The later insertion wins the tie.
            for event in [done, error, JobLogEvent(jobID: nil, workflow: .application, severity: .error,
                                                   step: "Old", message: "Earlier session", timestamp: start.addingTimeInterval(-1))] {
                log.record(event)
            }
            await log.flush()
            await compare()
            #expect(await log.footerSummary(since: start).errors == [error])
            log.record(done)
            await log.flush()
            await compare()
            #expect(await log.footerSummary(since: start).errors.isEmpty)
            let unresolved = JobLogEvent(jobID: nil, workflow: .application, severity: .error, step: "Unresolved",
                                         message: "Check the saved file", timestamp: start)
            log.record(unresolved)
            await log.flush()
            #expect(await log.footerSummary(since: start).errors.count == 1)
            for index in 0..<9 {
                log.record(.init(jobID: nil, workflow: .application, step: "Progress", message: String(index)))
                await log.flush()
                #expect(await log.footerSummary(since: start).errors == [unresolved])
            }
            #expect(await log.snapshot().currentErrors(since: start).isEmpty)
            let reopened = JobLog(fileURL: path)
            #expect(await reopened.footerSummary(since: start).errors == [unresolved])
            log.setAcknowledgedIssues([unresolved.id])
            for index in 0..<8 {
                log.record(.init(jobID: nil, workflow: .application, step: "Progress", message: String(index)))
            }
            await log.flush()
            #expect(await log.footerSummary(since: start).errors.isEmpty)
            log.record(error)
            await log.flush()
            await compare()
            try await log.clear()
            await compare()
            #expect(await log.footerSummary(since: start).errors.isEmpty)
        }
    }

    @Test func acknowledgementKeepsHistoryAndOnlyCoversShownOccurrences() async throws {
        try await withLogPath { path in
            let log = JobLog(fileURL: path)
            let start = Date(timeIntervalSince1970: 10_000)
            let job = UUID()
            func warning(id: UUID = UUID(), time: TimeInterval) -> JobLogEvent {
                JobLogEvent(jobID: job, workflow: .ingest, severity: .warning, step: "Temporary copy cleanup",
                            message: "Review the temporary copy.", affectedPath: "/Fixtures/Épreuve.jpg",
                            timestamp: start.addingTimeInterval(time), id: id, attention: .untilAcknowledged)
            }
            let first = warning(time: 2)
            let second = warning(time: 3)
            log.record(first)
            log.record(second)
            log.record(.init(jobID: job, workflow: .ingest, severity: .warning, step: "Stopped",
                             message: "Verified copies kept.", timestamp: start.addingTimeInterval(4)))
            log.record(.init(jobID: job, workflow: .ingest, step: "Done", message: "Verified",
                             timestamp: start.addingTimeInterval(5)))
            await log.flush()

            let shown = JobLogSnapshot.groupIssues(await log.footerSummary(since: start).occurrences)
            let row = try #require(shown.first)
            #expect(shown.count == 1)
            #expect(row.event == second)
            #expect(row.occurrenceIDs == [second.id, first.id])

            // This occurrence arrived after the click's snapshot, with an earlier timestamp.
            let later = warning(time: 1)
            log.record(later)
            await log.flush()
            let current = await log.footerSummary(since: start).occurrences
            let visible = JobLogSnapshot.groupIssues(current, excluding: Set(row.occurrenceIDs))
            #expect(visible.map(\.event) == [later])
            let saved = await JobLog(fileURL: path).snapshot()
            #expect(Set(saved.entries.map(\.id)).isSuperset(of: [first.id, second.id, later.id]))
            #expect(saved.entries.count == 5)
        }
    }

    @Test func snapshotIncludesCompletionWaitingInTheNextBatch() async throws {
        try await withLogPath { path in
            let log = JobLog(fileURL: path, limits: .init(pending: 10, entries: 12, bytes: 20_000,
                                                         coalescingMilliseconds: 10_000))
            let id = UUID()
            log.record(.init(jobID: id, workflow: .saveMetadata, severity: .error,
                             step: "Needs attention", message: "Embedding interrupted."))
            await log.flush()
            log.record(.init(jobID: id, workflow: .saveMetadata, step: "Done", message: "Embedded and verified."))
            let snapshot = await log.snapshot(matching: .init(jobID: id))
            #expect(snapshot.entries.map(\.step) == ["Done", "Needs attention"])
            #expect(snapshot.currentErrors(since: .distantPast).isEmpty)
            let reopened = await JobLog(fileURL: path).snapshot()
            #expect(reopened.entries.map(\.id) == snapshot.entries.map(\.id))
        }
    }

    @Test func pendingResultWarningResolvesOnCompletion() async throws {
        try await withLogPath { path in
            let log = JobLog(fileURL: path)
            let job = UUID()
            let start = Date(timeIntervalSince1970: 10_000)
            let pending = JobLogEvent(jobID: job, workflow: .export, severity: .warning, step: "Awaiting result",
                                      message: "Check result in Log.", timestamp: start, attention: .untilJobCompletes)
            log.record(pending)
            await log.flush()
            #expect(await log.footerSummary(since: start).occurrences == [pending])
            log.record(.init(jobID: job, workflow: .export, step: "Done", message: "Verified",
                             timestamp: start.addingTimeInterval(1)))
            await log.flush()
            #expect(await log.footerSummary(since: start).occurrences.isEmpty)
            #expect(await log.snapshot().entries.count == 2)
        }
    }

    @MainActor @Test func jobObservationFollowsReplacementsAndReleasesTheWorkspace() async throws {
        let root = testTemporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        weak var released: Workspace?
        do {
            let workspace = testWorkspace(supportDirectory: root)
            released = workspace
            func waitForVisibleIDs(_ ids: Set<UUID>) async throws {
                let deadline = ContinuousClock.now.advanced(by: .seconds(2))
                while workspace.jobActivityClock.visibleIDs != ids && ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(5))
                }
                try #require(workspace.jobActivityClock.visibleIDs == ids)
            }
            let first = JobStatus(id: UUID(), workflow: .ingest, phase: .preparing)
            workspace.dropJobStatus = first
            workspace.monitorJobActivity()
            #expect(workspace.jobActivityClock.visibleIDs == [first.id])
            for _ in 0..<3 {
                let next = JobStatus(id: UUID(), workflow: .saveMetadata, phase: .running)
                workspace.dropJobStatus = next
                try await waitForVisibleIDs([next.id])
            }
            workspace.dropJobStatus = nil
            try await waitForVisibleIDs([])
        }
        #expect(released == nil)
    }

    @MainActor @Test func activityClockDelaysBriefWorkAndShowsIngestImmediately() {
        let clock = ReviewJobActivityClock()
        let copy = JobStatus(id: UUID(), workflow: .copyPhotos, phase: .running)
        let export = JobStatus(id: UUID(), workflow: .export, phase: .preparing)
        let ingest = JobStatus(id: UUID(), workflow: .ingest, phase: .preparing)
        let metadata = JobStatus(id: UUID(), workflow: .saveMetadata, phase: .running)
        let start = ContinuousClock.now
        clock.update(active: [copy], now: start)
        #expect(clock.visibleIDs.isEmpty)
        clock.update(active: [copy, export, ingest, metadata], now: start.advanced(by: .milliseconds(499)))
        #expect(clock.visibleIDs == [ingest.id])
        clock.update(active: [copy, export, ingest, metadata], now: start.advanced(by: .milliseconds(500)))
        #expect(clock.visibleIDs == [copy.id, ingest.id])
        clock.update(active: [export, metadata], now: start.advanced(by: .milliseconds(999)))
        #expect(clock.visibleIDs == [export.id, metadata.id])
        clock.update(active: [])
    }

    @Test func exportsAnExactLogAndClearsOnlyItsOwnEntries() async throws {
        try await withLogPath { path in
            let log = JobLog(fileURL: path)
            let export = path.deletingLastPathComponent().appending(path: "Saved.jsonl")
            #expect(await log.snapshot().totalEntryCount == 0)
            log.record(.init(jobID: UUID(), workflow: .ingest, severity: .error, step: "Failure",
                             message: "A photo could not be read"))
            let hidden = await log.snapshot(matching: .init(workflow: .export))
            #expect(hidden.entries.isEmpty && hidden.totalEntryCount == 1)
            try await log.save(to: export)
            let exported = try Data(contentsOf: export)
            #expect(exported == (try Data(contentsOf: path)))
            try await log.clear()
            #expect(await log.snapshot().entries.isEmpty)
            #expect(await log.snapshot().totalEntryCount == 0)
            #expect((try Data(contentsOf: path)).isEmpty)
            #expect(try Data(contentsOf: export) == exported)
            log.record(.init(jobID: nil, workflow: .application, step: "Next", message: "Saved"))
            await log.flush()
            #expect(await JobLog(fileURL: path).snapshot().entries.map(\.step) == ["Next"])
        }
    }

    @Test func retainsRecentRowsOnDiskAndRepairsAnIncompleteFinalLineOnNextWrite() async throws {
        try await withLogPath { path in
            let limits = JobLog.Limits(pending: 20, entries: 6, bytes: 3_000)
            let initial = JobLog(fileURL: path, limits: limits)
            let id = UUID()
            let epoch = Date(timeIntervalSince1970: 1_750_000_010)
            for index in 0..<16 {
                initial.record(.init(jobID: id, workflow: .copyPhotos, step: "Verify \(index)",
                                     message: String(repeating: "x", count: 245),
                                     timestamp: epoch.addingTimeInterval(Double(index))))
            }
            await initial.flush()

            let original = try Data(contentsOf: path)
            #expect(original.count <= limits.bytes)
            let truncated = original + Data("{\"step\":\"Interrupted".utf8)
            try truncated.write(to: path)
            let reopened = JobLog(fileURL: path, limits: limits)
            let retained = await reopened.snapshot()
            #expect(retained.entries.first?.step == "Verify 15")
            #expect(retained.entries.count <= limits.entries && retained.entries.count > 1)
            #expect(!retained.entries.contains { $0.step == "Verify 0" })
            reopened.record(.init(jobID: id, workflow: .copyPhotos, step: "Done", message: "Verified"))
            await reopened.flush()

            let repaired = try Data(contentsOf: path)
            #expect(repaired.last == 0x0a && repaired.count <= limits.bytes)
            #expect(!String(decoding: repaired, as: UTF8.self).contains("Interrupted"))
            let readback = await JobLog(fileURL: path, limits: limits).snapshot()
            #expect(readback.entries.first?.step == "Done")
            #expect(readback.entries.count <= limits.entries)
        }
    }

    @Test func publishesBatchedUpdatesAndCreatesAnEmptyLogOnRequest() async throws {
        try await withLogPath { path in
            let log = JobLog(fileURL: path)
            #expect(!FileManager.default.fileExists(atPath: path.path))
            let opened = try await log.openFile()
            let contents = try Data(contentsOf: opened)
            #expect(opened == path && contents.isEmpty)
            let observations = log.changes()
            var iterator = observations.makeAsyncIterator()
            #expect(await iterator.next() != nil)
            log.record(.init(jobID: UUID(), workflow: .rename, step: "Finish", message: "Verified"))
            await log.flush()
            #expect(await iterator.next() != nil)
            #expect(await log.snapshot().entries.map(\.step) == ["Finish"])
        }
    }

    @Test func aSaturatedMailboxKeepsErrorsAndPersistsTheOmittedCount() async throws {
        try await withLogPath { path in
            let log = JobLog(fileURL: path, limits: .init(pending: 2, entries: 10, bytes: 10_000,
                                                         coalescingMilliseconds: 10_000))
            let id = UUID()
            log.record(.init(jobID: id, workflow: .ingest, step: "Old Progress", message: "Working"))
            log.record(.init(jobID: id, workflow: .ingest, severity: .error, step: "Primary Verify", message: "Unreadable"))
            log.record(.init(jobID: id, workflow: .ingest, severity: .error, step: "Backup Verify", message: "Unreachable"))
            log.record(.init(jobID: id, workflow: .ingest, step: "Latest Progress", message: "Working"))
            await log.flush()
            let snapshot = await JobLog(fileURL: path).snapshot()
            #expect(Set(snapshot.entries.map(\.step)) == ["Primary Verify", "Backup Verify", "Log buffer"])
            #expect(snapshot.entries.first { $0.workflow == .application }?.message == "2 events could not be logged.")
        }
    }

    @Test(arguments: [false, true])
    func recoveredGroupsKeepOneArchivedExportFailure(_ legacyID: Bool) async throws {
        try await withLogPath { path in
            let id = UUID()
            let limits = JobLog.Limits(entries: 2)
            let initial = JobLog(fileURL: path, limits: limits)
            let prior = JobLogEvent(jobID: id, workflow: .export, severity: .error, step: "Failed",
                                    message: "Refused.", id: legacyID ? UUID() : id)
            initial.record(prior)
            for _ in 0..<2 { initial.record(.init(jobID: nil, workflow: .ingest, step: "Start", message: "Copying.")) }
            await initial.flush()

            let log = JobLog(fileURL: path, limits: limits)
            try #require(await log.snapshot(matching: .init(jobID: id)).entries.isEmpty)
            let detail = JobLogEvent(jobID: id, workflow: .export, step: "Failed", message: "First group.")
            let terminal = JobLogEvent(jobID: id, workflow: .export, severity: .error, step: "Failed", message: "Refused.", id: id)
            for _ in 0..<2 {
                try await log.recordReport([detail, terminal])
                let entries = await log.snapshot(matching: .init(jobID: id)).entries
                #expect(entries.map(\.id) == [detail.id])
                let footer = await log.footerSummary(since: .distantPast)
                #expect(footer.occurrences.map(\.id) == [prior.id])
            }
        }
    }

    @Test func preservesAnOutsideFileIfTheLogPathIsASymbolicLink() async throws {
        try await withLogPath { path in
            let original = path.deletingLastPathComponent().appending(path: "Fixture.txt")
            let bytes = Data("outside fixture".utf8)
            try bytes.write(to: original)
            try FileManager.default.createSymbolicLink(at: path, withDestinationURL: original)
            let log = JobLog(fileURL: path)
            log.record(.init(jobID: UUID(), workflow: .export, step: "Finish", message: "Logged"))
            await log.flush()
            let storageError = await log.snapshot().storageError
            #expect(storageError != nil)
            #expect(await log.footerSummary(since: .distantPast).storageError == storageError)
            await #expect(throws: (any Error).self) { try await log.openFile() }
            let after = try Data(contentsOf: original)
            #expect(after == bytes)
        }
    }

    @MainActor @Test func footerCanFocusAJobAndWindowMenuRestoresAllJobs() async throws {
        let root = testTemporaryDirectory.appending(path: "frame-review-log-\(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = testWorkspace(supportDirectory: root)
        var opens = 0
        workspace.presentJobLogWindow = { opens += 1 }
        let id = UUID()
        workspace.openJobLog(jobID: id)
        #expect(workspace.jobLogRequest.jobID == id)
        let firstRequest = workspace.jobLogRequest
        workspace.openJobLog(jobID: id)
        #expect(workspace.jobLogRequest != firstRequest)
        workspace.openJobLog()
        #expect(workspace.jobLogRequest.jobID == nil && opens == 3)
        workspace.recordJobLog(jobID: id, workflow: .ingest, step: "Start", message: "Accepted")
        await workspace.jobLog.flush()
        #expect(await workspace.jobLog.snapshot(matching: .init(jobID: id)).entries.map(\.step) == ["Start"])
        let opened = try await workspace.jobLog.openFile()
        #expect(opened == root.appending(path: "Jobs.log"))
    }

    @MainActor @Test func changingLogScopeCancelsItsReconnectPanel() async throws {
        let root = testTemporaryDirectory.appending(path: "frame-review-log-\(UUID())", directoryHint: .isDirectory)
        let photos = root.appending(path: "Photos", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let photo = photos.appending(path: "Frame.JPG")
        try Data([1]).write(to: photo)
        let workspace = testWorkspace(supportDirectory: root.appending(path: "Support"))
        let operations = try #require(workspace.operations)
        let rename = try await operations.planRename(groups: [[photo]], recipe: RenameRecipe(prefix: "Renamed_"))
        let window = NSWindow()
        workspace.jobLogWindow = window
        var raises = 0
        workspace.presentJobLogWindow = { raises += 1 }
        let currentJob = rename.id
        workspace.openJobLog(jobID: currentJob)
        let currentRequest = workspace.jobLogRequest
        let rawReconnect = workspace.beginTransferReconnect(
            photos, for: .init(rename), isSelected: { true }, report: { _ in }
        )
        let reconnect = try #require(rawReconnect)

        workspace.openJobLog()

        #expect(raises == 2)
        #expect(workspace.jobLogRequest == currentRequest)
        #expect(workspace.transferReconnectRequest?.id == reconnect.id)

        workspace.cancelTransferReconnect(reconnect)
        let requests: [(UUID?, JobLogWorkflow?)] = [(currentJob, nil), (UUID(), nil), (nil, .export)]
        for (job, workflow) in requests {
            let activeRaw = workspace.beginTransferReconnect(
                photos, for: .init(rename), isSelected: { true }, report: { _ in }
            )
            let activeReconnect = try #require(activeRaw)
            let previousRequest = workspace.jobLogRequest

            workspace.openJobLog(jobID: job, workflow: workflow)

            #expect(workspace.jobLogRequest != previousRequest)
            #expect(workspace.jobLogRequest.jobID == job)
            #expect(workspace.jobLogRequest.workflow == workflow)
            #expect(workspace.transferReconnectRequest?.id != activeReconnect.id)
            #expect(workspace.transferReconnectRequest == nil)
        }
        #expect(raises == 5)
    }

    @Test func logExporterDrainsEventsRecordedAfterOpeningAndIgnoresUIFilters() async throws {
        try await withLogPath { path in
            let log = JobLog(fileURL: path,
                             limits: .init(pending: 32, entries: 64, bytes: 65_536, coalescingMilliseconds: 10_000))
            let document = JobLogExportDocument(log: log)
            #expect(JobLogExportDocument.defaultFilename == "Job Log.jsonl")
            // Even an early SwiftUI snapshot must not freeze the log before confirmation.
            let snapshot = try await document.snapshot(contentType: .data)
            let token = "while-dialog-open-\(UUID().uuidString)"
            log.record(.init(jobID: UUID(), workflow: .ingest, severity: .info, step: "Live Step", message: token))
            let uiFilter = JobLogQuery(workflow: .export, errorsOnly: true)

            let destination = path.deletingLastPathComponent().appending(path: "Exported.jsonl")
            let progress = ProgressManager(totalCount: 1)
            try await JobLogExportDocument.Writer().write(snapshot: snapshot, to: destination, previous: nil,
                                                          progress: progress.subprogress(assigningCount: 1))
            let exportedText = try String(contentsOf: destination, encoding: .utf8)
            #expect(exportedText.split(separator: "\n").filter { $0.contains(token) }.count == 1)
            #expect(await log.snapshot(matching: uiFilter).entries.isEmpty)
        }
    }

    @Test func logExporterPreservesTheLiveLogAndReportsWriteFailures() async throws {
        try await withLogPath { path in
            let log = JobLog(fileURL: path)
            log.record(.init(jobID: nil, workflow: .application, step: "Before", message: "Existing event"))
            await log.flush()
            let document = JobLogExportDocument(log: log)
            let snapshot = try await document.snapshot(contentType: .data)
            let progress = ProgressManager(totalCount: 2)
            // Selecting the live log as the destination must retain its append behavior.
            try await JobLogExportDocument.Writer().write(snapshot: snapshot, to: path, previous: nil,
                                                          progress: progress.subprogress(assigningCount: 1))
            log.record(.init(jobID: nil, workflow: .application, step: "After", message: "Later event"))
            await log.flush()
            #expect(await log.snapshot().entries.map(\.step) == ["After", "Before"])
            await #expect(throws: (any Error).self) {
                try await JobLogExportDocument.Writer().write(snapshot: snapshot, to: path.appending(path: "Missing.jsonl"),
                                                              previous: nil, progress: progress.subprogress(assigningCount: 1))
            }
        }
    }

    @Test @MainActor func bugReportCopiesRetainedErrorsAcrossJobsAndRespectsLogWindowScope() async throws {
        try await withLogPath { path in
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            let log = JobLog(fileURL: path, limits: .init(coalescingMilliseconds: 10_000))
            let first = UUID(), second = UUID()
            log.record(.init(jobID: first, workflow: .ingest, step: "Start", message: "Preparing"))
            log.record(.init(jobID: first, workflow: .ingest, severity: .warning, step: "Retry", message: "Waiting"))
            log.record(.init(jobID: first, workflow: .ingest, severity: .error, step: "Verify", message: "Read failed",
                             affectedPath: "/Volumes/Card/photo.jpg"))
            log.record(.init(jobID: second, workflow: .export, severity: .error, step: "Send", message: "Offline"))

            let result = await JobLogCopy.errors().copy(from: log, for: .bugReport, to: board)
            #expect(result == .copied)
            let text = try #require(board.string(forType: .string))
            let rows = try text.split(separator: "\n").map { line in
                try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
            }
            #expect(rows.compactMap { $0["message"] as? String } == ["Offline", "Read failed"])
            #expect(rows.last?["affectedPath"] as? String == "[path]")

            let filtered = JobLogCopy.errors(jobID: first, workflow: .ingest)
            #expect(await filtered.copy(from: log, for: .log, to: board) == .copied)
            let local = try #require(board.string(forType: .string))
            #expect(local.contains("/Volumes/Card/photo.jpg"))
            #expect(!local.contains("Offline"))
            #expect(await log.snapshot().totalEntryCount == 4)
        }
    }

    @Test @MainActor func bothBugReportCopiesHidePathsWithoutChangingTheLog() async throws {
        try await withLogPath { path in
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            let log = JobLog(fileURL: path)
            let job = UUID()
            let photo = "/Users/Photographer/Private Job/Élodie 01.jpg"
            let source = "/Volumes/Private Card/Original.RAF"
            let error = JobLogEvent(
                jobID: job, workflow: .copyPhotos, severity: .error, step: "Write copy",
                message: "I/O error for Élodie 01.jpg at \(photo). 2/3 copied.", affectedPath: photo,
                context: .init(action: "Copy \(source)",
                               failure: .init(stage: .writeCopy, error: FileOperationError.io(path, ENOSPC)),
                               sourcePath: source, transfer: .init(primary: .init(completed: 2, total: 3),
                                                                  backup: nil, backupPath: "Private Backup"),
                               verifiedPaths: ["Private Client/proofs.xmp", "Secret Portrait.tiff"]))
            log.record(.init(jobID: job, workflow: .application, step: "Verified metadata",
                             message: "/private/tmp/Private Folder/draft.jpg"))
            log.record(error)
            for request in [JobLogCopy.errors(), .fullLog] {
                #expect(await request.copy(from: log, for: .bugReport, to: board) == .copied)
                let text = try #require(board.string(forType: .string))
                for part in ["Photographer", "Private", "Élodie", "Original.RAF", "proofs.xmp", "Secret Portrait"] {
                    #expect(!text.contains(part))
                }
                let lines = text.split(separator: "\n")
                #expect(lines.count == (request == .fullLog ? 3 : 1))
                if request == .fullLog {
                    #expect(text.contains("Frame Review Job Log"))
                    #expect(text.contains("Verified metadata"))
                }
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .custom { source in
                    try Date.ISO8601FormatStyle(includingFractionalSeconds: true, timeZone: .gmt)
                        .parse(source.singleValueContainer().decode(String.self))
                }
                let line = try #require(lines.last)
                let copy = try decoder.decode(JobLogEvent.self, from: Data(line.utf8))
                #expect(copy.id == error.id && copy.jobID == job)
                #expect(copy.step == "Write copy")
                #expect(copy.message == "I/O error for [path] at [path]. 2/3 copied.")
                #expect(copy.affectedPath == "[path]")
                #expect(copy.context?.action == "Copy [path]")
                #expect(copy.context?.sourcePath == "[path]")
                #expect(copy.context?.transfer?.backupPath == "[path]")
                #expect(copy.context?.verifiedPaths == ["[path]", "[path]"])
                #expect(copy.context?.failure == error.context?.failure)
                #expect(copy.context?.transfer?.primary.completed == 2)
            }
            #expect(await JobLogCopy.fullLog.copy(from: log, for: .log, to: board) == .copied)
            let local = try #require(board.string(forType: .string))
            #expect(local.contains(photo) && local.contains(source))
            #expect(await log.snapshot().entries.contains(error))
            #expect(try String(contentsOf: path, encoding: .utf8).contains(photo))
        }
    }

    @Test func bugReportHandlesPathsInFreeTextAndRejectsInvalidRows() async throws {
        let report = #"""
        {"storageError":"Cannot open \/Users\/Photographer\/Private Folder\/Jobs.log"}
        {"step":"Open ~/Private Images","message":"Failed at file:///Volumes/Private%20Disk/A.jpg","context":{"action":"Open C:\\Private\\draft.jpg"}}
        {"step":"Rename","message":"Source: /private/tmp/a\nDestination: /Volumes/Private Disk/B"}
        """#
        let text = try await BugReportLog.redactingPaths(in: report)
        #expect(!text.localizedCaseInsensitiveContains("private"))
        #expect(text.contains("Rename"))
        #expect(text.split(separator: "\n").count == 3)
        await #expect(throws: (any Error).self) {
            try await BugReportLog.redactingPaths(in: report + "\ninvalid row /Users/Private")
        }
    }

    @Test @MainActor func emptyOrUnreadableErrorsLeaveTheClipboardAlone() async throws {
        try await withLogPath { path in
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            try #require(board.setString("Keep this", forType: .string))
            let log = JobLog(fileURL: path)
            log.record(.init(jobID: nil, workflow: .application, step: "Done", message: "Saved"))
            #expect(await JobLogCopy.errors().copy(from: log, for: .bugReport, to: board) == .noErrors)
            let unreadable = JobLog(fileURL: path.appending(path: "Jobs.log"))
            let failure = await JobLogCopy.errors().copy(from: unreadable, for: .bugReport, to: board)
            guard case .failed = failure else {
                Issue.record("An unreadable log must be distinguished from an empty one.")
                return
            }
            #expect(board.string(forType: .string) == "Keep this")
        }
    }

    @Test func fullClipboardReportIncludesHiddenAndPendingEntriesWithTheirContext() async throws {
        try await withLogPath { path in
            let log = JobLog(fileURL: path, limits: .init(coalescingMilliseconds: 10_000))
            let undo = UUID()
            let copy = UUID()
            log.record(.init(jobID: undo, workflow: .application, step: "Publishing undo",
                             message: "Legacy file event", affectedPath: "/Volumes/Fixture/Hidden.xmp"))
            log.record(.init(jobID: undo, workflow: .application, step: "Undid", message: "Verified"))

            let compact = JobLogQuery(jobID: undo, includesFileEvents: false)
            #expect(await log.snapshot(matching: compact).entries.map(\.step) == ["Undid"])
            var search = compact
            search.search = "Hidden.xmp"
            #expect(await log.snapshot(matching: search).entries.map(\.step) == ["Publishing undo"])

            log.record(.init(jobID: copy, workflow: .copyPhotos, severity: .error, step: "Publish copy",
                             message: "Destination changed", affectedPath: "/Volumes/Fixture/Destination.jpg",
                             context: .init(failure: .init(stage: .publishCopy, error: FileOperationError.io(path, ENOSPC)),
                                            transferID: copy, role: .primary)))
            let pasted = try await log.fullReport()
            let lines = pasted.split(separator: "\n")
            try #require(lines.count == 4)
            let header = try #require(JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any])
            #expect(header["type"] as? String == "Frame Review Job Log")
            #expect(header["retainedEntries"] as? Int == 3)
            #expect((header["macOS"] as? String)?.isEmpty == false)
            let savedBytes = try Data(contentsOf: path)
            #expect(Data((lines.dropFirst().joined(separator: "\n") + "\n").utf8) == savedBytes)
            let reopened = await JobLog(fileURL: path).snapshot()
            let failure = try #require(reopened.entries.first { $0.jobID == copy })
            #expect(failure.context?.transferID == copy)
            #expect(failure.context?.failure?.systemCode == Int(ENOSPC))
        }
    }

    private func withLogPath(isolation: isolated (any Actor)? = #isolation, _ body: (URL) async throws -> Void) async throws {
        let root = testTemporaryDirectory.appending(path: "frame-review-log-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await body(root.appending(path: "Jobs.log"))
    }
}
