import AppKit
import Foundation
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
            #expect(snapshot.currentErrors(since: start).compactMap(\.affectedPath) == ["B.jpg", "A.jpg"])
        }
    }

    @Test func compactFooterMatchesRetainedNewestFirstLogAcrossChanges() async throws {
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
            log.record(.init(jobID: nil, workflow: .application, severity: .error, step: "Unresolved",
                             message: "Keep until evicted", timestamp: start))
            await log.flush()
            #expect(await log.footerSummary(since: start).errors.count == 1)
            for index in 0..<9 {
                log.record(.init(jobID: nil, workflow: .application, step: "Progress", message: String(index)))
                await log.flush()
                await compare()
            }
            #expect(await log.footerSummary(since: start).errors.isEmpty)
            log.record(error)
            await log.flush()
            await compare()
            try await log.clear()
            await compare()
            #expect(await log.footerSummary(since: start).errors.isEmpty)
        }
    }

    @MainActor @Test func activityClockHonorsEachJobStartAndReusesTheMetadataDelay() {
        let clock = ReviewJobActivityClock()
        let ordinary = JobStatus(id: UUID(), workflow: .ingest, phase: .running)
        let later = JobStatus(id: UUID(), workflow: .export, phase: .preparing)
        let metadata = JobStatus(id: UUID(), workflow: .saveMetadata, phase: .running)
        let start = ContinuousClock.now
        clock.update(active: [ordinary], now: start)
        clock.update(active: [ordinary, later, metadata], now: start.advanced(by: .milliseconds(499)))
        #expect(clock.visibleIDs == [metadata.id])
        clock.update(active: [ordinary, later, metadata], now: start.advanced(by: .milliseconds(500)))
        #expect(clock.visibleIDs == [ordinary.id, metadata.id])
        clock.update(active: [later], now: start.advanced(by: .milliseconds(999)))
        #expect(clock.visibleIDs == [later.id])
        clock.update(active: [])
    }

    @Test func exportsAnExactLogAndClearsOnlyItsOwnEntries() async throws {
        try await withLogPath { path in
            let log = JobLog(fileURL: path)
            let export = path.deletingLastPathComponent().appending(path: "Saved.jsonl")
            log.record(.init(jobID: UUID(), workflow: .ingest, severity: .error, step: "Failure",
                             message: "A photo could not be read"))
            try await log.save(to: export)
            let exported = try Data(contentsOf: export)
            #expect(exported == (try Data(contentsOf: path)))
            try await log.clear()
            #expect(await log.snapshot().entries.isEmpty)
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
        let root = FileManager.default.temporaryDirectory.appending(path: "frame-review-log-\(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = Workspace(supportDirectory: root)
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

    @MainActor @Test func changingLogScopeCancelsItsReconnectPanel() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "frame-review-log-\(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = Workspace(supportDirectory: root)
        let window = NSWindow()
        workspace.jobLogWindow = window
        var raises = 0
        workspace.presentJobLogWindow = { raises += 1 }
        let currentJob = UUID()
        let panel = NSOpenPanel()
        workspace.openJobLog(jobID: currentJob)
        let currentRequest = workspace.jobLogRequest
        workspace.transferReconnectOwner = window
        workspace.transferReconnectPanel = panel

        workspace.openJobLog()

        #expect(raises == 2)
        #expect(workspace.jobLogRequest == currentRequest)
        #expect(workspace.transferReconnectPanel === panel)
        #expect(workspace.transferReconnectOwner === window)

        let requests: [(UUID?, JobLogWorkflow?)] = [(currentJob, nil), (UUID(), nil), (nil, .export)]
        for (job, workflow) in requests {
            workspace.transferReconnectOwner = window
            workspace.transferReconnectPanel = panel
            let previousRequest = workspace.jobLogRequest

            workspace.openJobLog(jobID: job, workflow: workflow)

            #expect(workspace.jobLogRequest != previousRequest)
            #expect(workspace.jobLogRequest.jobID == job)
            #expect(workspace.jobLogRequest.workflow == workflow)
            #expect(workspace.transferReconnectPanel == nil)
            #expect(workspace.transferReconnectOwner == nil)
        }
        #expect(raises == 5)
    }

    @MainActor @Test func saveLogSheetDrainsEventsEnqueuedWhileOpenEvenWhenHiddenByUIFilters() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appending(path: "frame-review-log-save-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let log = JobLog(fileURL: root.appending(path: "Jobs.log"),
                         limits: .init(pending: 32, entries: 64, bytes: 65_536, coalescingMilliseconds: 10_000))
        let window = SheetOwnerWindow(contentRect: NSRect(x: -2000, y: -2000, width: 480, height: 320),
                                      styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let destination = root.appending(path: "Exported.jsonl")
        let uiFilter = JobLogQuery(workflow: .export, errorsOnly: true)
        var presentedWindow: NSWindow?
        var presentedTitle: String?
        var presentedFilename: String?
        var confirmHandler: (@MainActor (URL?) -> Void)?
        var reportedError: String?
        var completed = false
        var saved = false

        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 180),
                             styleMask: [.titled], backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false

        JobLogView.beginSaveLog(
            in: window,
            log: log,
            onError: { reportedError = $0 },
            presentSheet: { owner, title, filename, completion in
                presentedWindow = owner
                presentedTitle = title
                presentedFilename = filename
                confirmHandler = completion
                window.stubAttachedSheet = sheet
            },
            onComplete: { didSave in
                saved = didSave
                completed = true
            }
        )

        #expect(presentedWindow === window)
        #expect(presentedTitle == "Save Log")
        #expect(presentedFilename == "Frame Review Log.jsonl")
        #expect(window.attachedSheet === sheet)

        // Duplicate invocation while a sheet is attached is ignored.
        var duplicateOpened = false
        JobLogView.beginSaveLog(in: window, log: log, onError: { _ in }, presentSheet: { _, _, _, _ in
            duplicateOpened = true
        })
        #expect(!duplicateOpened)

        // Enqueue a unique info event while the sheet is open; UI filters hide it, and the coalescing timer has not fired.
        let token = "while-sheet-open-\(UUID().uuidString)"
        log.record(.init(jobID: UUID(), workflow: .ingest, severity: .info, step: "Live Step", message: token))

        // Confirm the sheet to trigger confirm-time queue drain and export.
        window.stubAttachedSheet = nil
        confirmHandler?(destination)
        for _ in 0..<40 where !completed {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(completed)
        #expect(saved)
        #expect(reportedError == nil)

        let exportedText = try String(contentsOf: destination, encoding: .utf8)
        let matchingLines = exportedText.split(separator: "\n").filter { $0.contains(token) }
        #expect(matchingLines.count == 1)
        #expect(await log.snapshot(matching: uiFilter).entries.isEmpty)

        // Canceling writes nothing to a fresh destination.
        let canceledDestination = root.appending(path: "Canceled.jsonl")
        completed = false
        saved = true
        JobLogView.beginSaveLog(
            in: window,
            log: log,
            onError: { reportedError = $0 },
            presentSheet: { _, _, _, completion in completion(nil) },
            onComplete: { didSave in
                saved = didSave
                completed = true
            }
        )
        #expect(completed)
        #expect(!saved)
        #expect(!FileManager.default.fileExists(atPath: canceledDestination.path))
    }

    @MainActor
    private final class SheetOwnerWindow: NSWindow {
        var stubAttachedSheet: NSWindow?
        override var attachedSheet: NSWindow? { stubAttachedSheet ?? super.attachedSheet }
    }

    private func withLogPath(_ body: (URL) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "frame-review-log-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await body(root.appending(path: "Jobs.log"))
    }
}
