import AppKit
import Darwin
import Foundation
import FrameReviewCore
import Testing
@testable import FrameReviewApp

@MainActor
struct ExportWorkflowTests {
    @Test func prelaunchOwnershipAndCancellationDoNotAcceptAReceipt() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        await #expect(throws: POSIXError.self) {
            _ = try await fixture.store.register(fixture.manifest, exporterName: "Local Folder", expectedStagingIdentity: "different directory")
        }
        #expect(try await fixture.store.recent().isEmpty)

        let registered = try await fixture.store.register(fixture.manifest, exporterName: "Local Folder")
        let stopped = try await fixture.store.finishBeforeLaunch(registered.id, message: "Stopped before launch.")
        #expect(stopped.stoppedBeforeLaunch)
        #expect(!FileManager.default.fileExists(atPath: fixture.preparedDirectory.path))
        try fixture.writeResult(fixture.result(fixture.manifest.captures.map { .init(id: $0.id, status: .accepted) }))
        let checked = try await ExportJobStore(root: fixture.root).reconcile(registered.id, runnerReturned: true)
        #expect(checked.pending == fixture.manifest.captures.count)
        #expect(checked.accepted == 0)
        #expect(checked.message == "Stopped before launch.")
    }

    @Test func registeredExportWithoutResultReopensPendingAndStopIsIdempotent() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let registered = try await fixture.store.register(fixture.manifest, exporterName: "Local Folder")
        #expect(registered.outcomes.isEmpty)
        #expect(registered.pending == 3)

        #expect(registered.cooperativeStopRequested == nil)
        let firstStop = try await fixture.store.requestStop(registered.id)
        let repeatedStop = try await fixture.store.requestStop(registered.id)
        #expect(firstStop.cooperativeStopRequested == true)
        #expect(repeatedStop.revision == firstStop.revision)
        #expect(JobStatus.exportOutcome(firstStop).phase == .awaitingResult)
        let marker = fixture.workingDirectory.appending(path: "stop")
        #expect(try Data(contentsOf: marker).isEmpty)
        let checked = try await fixture.store.reconcile(registered.id, runnerReturned: true, runnerIssue: "Exporter stopped.")
        #expect(checked.accepted == 0)
        #expect(checked.failed == 0)
        #expect(checked.pending == 3)
        #expect(checked.message == "Exporter stopped.")
        #expect(FileManager.default.fileExists(atPath: fixture.preparedDirectory.path))

        let reopened = ExportJobStore(root: fixture.root)
        let recent = try await reopened.recent()
        let persisted = try #require(recent.first)
        #expect(recent.map(\.id) == [registered.id])
        #expect(persisted.manifest == fixture.manifest)
        #expect(persisted.runnerReturned)
        #expect(persisted.cooperativeStopRequested == true)
        #expect(persisted.pending == 3)
        #expect(persisted.message == checked.message)
    }

    @Test func malformedForeignAndStaleResultsDoNotRemovePreparedFiles() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let registered = try await fixture.store.register(fixture.manifest, exporterName: "Local Folder")
        let id = fixture.manifest.captures[0].id
        try Data("{\"captures\":".utf8).write(to: fixture.resultFile, options: .atomic)
        let malformed = try await fixture.store.reconcile(registered.id, runnerReturned: true)
        #expect(malformed.outcomes.isEmpty)
        #expect(malformed.pending == 3)
        #expect(malformed.message != nil)

        let invalid = [
            ExportJobResult(jobID: UUID(), extensionIdentifier: registered.manifest.extensionIdentifier,
                            captures: [.init(id: id, status: .accepted)]),
            ExportJobResult(jobID: registered.id, extensionIdentifier: "org.example.foreign",
                            captures: [.init(id: id, status: .accepted)]),
            fixture.result([.init(id: UUID(), status: .accepted)]),
            fixture.result([.init(id: id, status: .accepted), .init(id: id, status: .pending)]),
        ]
        for invalidResult in invalid {
            try fixture.writeResult(invalidResult)
            let checked = try await fixture.store.reconcile(registered.id)
            #expect(checked.accepted == 0)
            #expect(checked.pending == 3)
            #expect(checked.message != nil)
            #expect(FileManager.default.fileExists(atPath: fixture.preparedDirectory.path))
        }
        let reopened = ExportJobStore(root: fixture.root)
        let last = try #require(try await reopened.recent().first)
        #expect(last.pending == 3)
        #expect(last.outcomes.isEmpty)
    }

    @Test func replayPreservesAcceptedResultsAndCleansOnlyThePreparedCopiesWhenComplete() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let unrelated = fixture.workingDirectory.appending(path: "keep.txt")
        try Data("unrelated".utf8).write(to: unrelated)
        let registered = try await fixture.store.register(fixture.manifest, exporterName: "Local Folder")
        let first = fixture.manifest.captures[0].id
        let second = fixture.manifest.captures[1].id
        let third = fixture.manifest.captures[2].id
        let initialAcceptance = ExportCaptureResult(id: first, status: .accepted, outputIdentifier: "output/first")
        let partial = fixture.result([initialAcceptance, .init(id: second, status: .failed, message: "Conflict")])
        try fixture.writeResult(partial)
        let checked = try await fixture.store.reconcile(registered.id)
        #expect(checked.outcomes == partial.captures)
        #expect(checked.accepted == 1)
        #expect(checked.failed == 1)
        #expect(checked.pending == 1)
        #expect(FileManager.default.fileExists(atPath: fixture.preparedDirectory.path))

        let reopened = ExportJobStore(root: fixture.root)
        let loaded = try #require(try await reopened.recent().first)
        #expect(loaded.outcomes == partial.captures)
        #expect(!loaded.canRetry)
        let completed = fixture.result([
            .init(id: third, status: .accepted, outputIdentifier: "output/third"),
            .init(id: first, status: .pending),
            .init(id: second, status: .accepted, outputIdentifier: "output/second"),
        ])
        try fixture.writeResult(completed)
        let final = try await reopened.reconcile(registered.id, runnerReturned: true)
        #expect(final.outcomes.map(\.id) == [first, second, third])
        #expect(final.outcomes[0] == initialAcceptance)
        #expect(final.accepted == 3)
        #expect(final.failed == 0)
        #expect(final.pending == 0)
        #expect(!FileManager.default.fileExists(atPath: fixture.preparedDirectory.path))
        #expect(try Data(contentsOf: unrelated) == Data("unrelated".utf8))
        #expect(FileManager.default.fileExists(atPath: fixture.manifestFile.path))
        #expect(FileManager.default.fileExists(atPath: fixture.resultFile.path))

        try fixture.writeResult(partial)
        let replayed = try await reopened.reconcile(registered.id)
        #expect(replayed.outcomes == final.outcomes)
        let durable = try #require(try await ExportJobStore(root: fixture.root).recent().first)
        #expect(durable.outcomes == final.outcomes)
        #expect(durable.runnerReturned)
    }

    @Test func retryRequiresAReturnedRunnerAndSurvivesReopen() async throws {
        let (fixture, registration) = try await Fixture.retryable()
        defer { fixture.remove() }
        let jobID = fixture.manifest.jobID
        _ = try await fixture.store.register(fixture.manifest, exporterName: "Local Folder", retry: registration)
        let first = fixture.manifest.captures[0].id
        let second = fixture.manifest.captures[1].id
        let accepted = ExportCaptureResult(id: first, status: .accepted, outputIdentifier: "out/frame1")
        try fixture.writeResult(fixture.result([accepted, .init(id: second, status: .failed, message: "Conflict")]))
        let running = try await fixture.store.reconcile(jobID)
        #expect(!running.canRetry)
        try await fixture.store.requestStop(jobID)

        let returned = try await fixture.store.reconcile(jobID, runnerReturned: true, runnerIssue: "First attempt stopped.")
        #expect(returned.canRetry)
        #expect(JobStatus.exportOutcome(returned).phase == .needsAttention)
        let reopened = ExportJobStore(root: fixture.root)
        let recent = try #require(try await reopened.recent().first)
        #expect(recent.canRetry)
        #expect(recent.runnerIssue == "First attempt stopped.")

        let retry = try await reopened.beginRetry(jobID, plugin: registration.plugin)
        #expect(!retry.runnerReturned)
        #expect(!retry.canRetry)
        #expect(retry.cooperativeStopRequested == nil)
        #expect(retry.outcomes.first == accepted)
        #expect(retry.runnerIssue == nil)
        #expect(retry.message == nil)
        #expect(!FileManager.default.fileExists(atPath: fixture.workingDirectory.appending(path: "stop").path))
        #expect(FileManager.default.fileExists(atPath: fixture.preparedDirectory.path))
        try fixture.store.validateRetryReceipt(jobID)
        await #expect(throws: (any Error).self) {
            _ = try await fixture.store.beginRetry(jobID, plugin: registration.plugin)
        }
        let reopenedDuringRetry = try #require(try await fixture.store.recent().first)
        #expect(!reopenedDuringRetry.runnerReturned)

        let updated = fixture.manifest.captures.dropFirst().map {
            ExportCaptureResult(id: $0.id, status: .accepted, outputIdentifier: "out/\($0.id)")
        }
        try fixture.writeResult(fixture.result([accepted] + updated))
        let completed = try await fixture.store.reconcile(jobID, runnerReturned: true)
        #expect(completed.outcomes == [accepted] + updated)
        #expect(JobStatus.exportOutcome(completed).phase == .done)
        #expect(!completed.canRetry)
        #expect(!FileManager.default.fileExists(atPath: fixture.preparedDirectory.path))
    }

    @Test func failedRetryReportsRunnerIssueWhenEveryFrameAlreadyHasAnOutcome() async throws {
        let (fixture, registration) = try await Fixture.retryable(captureCount: 2)
        defer { fixture.remove() }
        let jobID = fixture.manifest.jobID
        _ = try await fixture.store.register(fixture.manifest, exporterName: "Local Folder", retry: registration)
        let accepted = ExportCaptureResult(id: fixture.manifest.captures[0].id, status: .accepted,
                                           outputIdentifier: "out/frame1")
        let failed = ExportCaptureResult(id: fixture.manifest.captures[1].id, status: .failed, message: "Conflict")
        try fixture.writeResult(fixture.result([accepted, failed]))
        let initial = try await fixture.store.reconcile(jobID, runnerReturned: true, runnerIssue: "First attempt stopped.")
        try #require(initial.canRetry)
        #expect(initial.pending == 0)
        #expect(initial.message == nil)

        let receipt = try Data(contentsOf: fixture.resultFile)
        _ = try await fixture.store.beginRetry(jobID, plugin: registration.plugin)
        try fixture.store.validateRetryReceipt(jobID)
        let issue = "The exporter exited before it could update the receipt."
        let returned = try await fixture.store.reconcile(jobID, runnerReturned: true, runnerIssue: issue)
        #expect(try Data(contentsOf: fixture.resultFile) == receipt)
        #expect(returned.outcomes == [accepted, failed])
        #expect(returned.runnerReturned)
        #expect(returned.canRetry)
        #expect(returned.runnerIssue == issue)
        #expect(returned.message == issue)
        #expect(FileManager.default.fileExists(atPath: fixture.preparedDirectory.path))

        let reopened = ExportJobStore(root: fixture.root)
        let saved = try await reopened.record(jobID)
        #expect(saved.message == issue)
        let checked = try await reopened.reconcile(jobID)
        #expect(checked.message == issue)

        _ = try await reopened.beginRetry(jobID, plugin: registration.plugin)
        let finished = ExportCaptureResult(id: failed.id, status: .accepted, outputIdentifier: "out/frame2")
        try fixture.writeResult(fixture.result([accepted, finished]))
        let complete = try await reopened.reconcile(jobID, runnerReturned: true, runnerIssue: "Exporter cleanup failed.")
        #expect(complete.outcomes == [accepted, finished])
        #expect(complete.message == nil)
        #expect(!complete.canRetry)
        #expect(!FileManager.default.fileExists(atPath: fixture.preparedDirectory.path))
    }

    @Test func receiptChangesAfterRetryBeginsCanBeDetectedAndRestoredWithoutRemovingPreparation() async throws {
        let (fixture, registration) = try await Fixture.retryable()
        defer { fixture.remove() }
        let jobID = fixture.manifest.jobID
        _ = try await fixture.store.register(fixture.manifest, exporterName: "Local Folder", retry: registration)
        let accepted = ExportCaptureResult(id: fixture.manifest.captures[0].id, status: .accepted,
                                           outputIdentifier: "out/frame1")
        try fixture.writeResult(fixture.result([accepted]))
        _ = try await fixture.store.reconcile(jobID, runnerReturned: true)
        _ = try await fixture.store.beginRetry(jobID, plugin: registration.plugin)
        let restored = try await fixture.store.finishRetryBeforeLaunch(jobID, message: "Stopped before launch.")
        #expect(restored.runnerReturned)
        #expect(restored.canRetry)

        _ = try await fixture.store.beginRetry(jobID, plugin: registration.plugin)
        let original = try Data(contentsOf: fixture.resultFile)
        try (original + Data("\n".utf8)).write(to: fixture.resultFile, options: .atomic)
        #expect(throws: (any Error).self) { try fixture.store.validateRetryReceipt(jobID) }

        let stopped = try await fixture.store.finishRetryBeforeLaunch(jobID, message: "Result changed before launch.")
        #expect(stopped.runnerReturned)
        #expect(!stopped.canRetry)
        #expect(stopped.outcomes == [accepted])
        #expect(stopped.message == "Result changed before launch.")
        #expect(FileManager.default.fileExists(atPath: fixture.preparedDirectory.path))

        let rechecked = try await fixture.store.reconcile(jobID)
        #expect(rechecked.canRetry)
        _ = try await fixture.store.beginRetry(jobID, plugin: registration.plugin)
        try FileManager.default.removeItem(at: fixture.resultFile)
        #expect(throws: (any Error).self) { try fixture.store.validateRetryReceipt(jobID) }
        let missing = try await fixture.store.finishRetryBeforeLaunch(jobID, message: "Result missing before launch.")
        #expect(missing.runnerReturned)
        #expect(!missing.canRetry)
        #expect(missing.outcomes == [accepted])
        #expect(FileManager.default.fileExists(atPath: fixture.preparedDirectory.path))
    }

    @Test(arguments: [true, false])
    func retryRejectsAllEntriesWhenItsReceiptChangesOrOmitsAnAcceptedCapture(_ changesAcceptance: Bool) async throws {
        let (fixture, registration) = try await Fixture.retryable()
        defer { fixture.remove() }
        let jobID = fixture.manifest.jobID
        _ = try await fixture.store.register(fixture.manifest, exporterName: "Local Folder", retry: registration)
        let accepted = ExportCaptureResult(id: fixture.manifest.captures[0].id, status: .accepted,
                                           outputIdentifier: "out/frame1", message: "Original receipt")
        let failed = ExportCaptureResult(id: fixture.manifest.captures[1].id, status: .failed, message: "Conflict")
        try fixture.writeResult(fixture.result([accepted, failed]))
        let initial = try await fixture.store.reconcile(jobID, runnerReturned: true)
        try #require(initial.canRetry)
        _ = try await fixture.store.beginRetry(jobID, plugin: registration.plugin)
        try fixture.store.validateRetryReceipt(jobID)

        let newAcceptances = fixture.manifest.captures.dropFirst().map {
            ExportCaptureResult(id: $0.id, status: .accepted, outputIdentifier: "out/\($0.id)")
        }
        let changed = ExportCaptureResult(id: accepted.id, status: .accepted, outputIdentifier: "out/rewritten",
                                          message: accepted.message)
        let inconsistentReceipt = (changesAcceptance ? [changed] : []) + newAcceptances
        try fixture.writeResult(fixture.result(inconsistentReceipt))
        let returned = try await fixture.store.reconcile(jobID, runnerReturned: true)
        #expect(returned.runnerReturned)
        #expect(returned.outcomes == initial.outcomes)
        #expect(returned.accepted == 1)
        #expect(!returned.canRetry)
        #expect(returned.message?.contains("Check Result") == true)
        #expect(FileManager.default.fileExists(atPath: fixture.preparedDirectory.path))

        let reopened = ExportJobStore(root: fixture.root)
        let checked = try await reopened.reconcile(jobID)
        #expect(checked.outcomes == initial.outcomes)
        #expect(!checked.canRetry)
        #expect(checked.message == returned.message)
        #expect(FileManager.default.fileExists(atPath: fixture.preparedDirectory.path))

        try fixture.writeResult(fixture.result([accepted] + newAcceptances))
        let recovered = try await reopened.reconcile(jobID)
        #expect(recovered.outcomes == [accepted] + newAcceptances)
        #expect(recovered.message == nil)
        #expect(!FileManager.default.fileExists(atPath: fixture.preparedDirectory.path))
    }

    @Test(arguments: ["missing", "malformed", "omitted", "changedOutput", "changedMessage"])
    func retryRequiresTheOnDiskReceiptToPreservePreviouslyAcceptedOutcomes(_ change: String) async throws {
        let (fixture, registration) = try await Fixture.retryable()
        defer { fixture.remove() }
        let jobID = fixture.manifest.jobID
        _ = try await fixture.store.register(fixture.manifest, exporterName: "Local Folder", retry: registration)
        let accepted = ExportCaptureResult(id: fixture.manifest.captures[0].id, status: .accepted,
                                           outputIdentifier: "out/frame1", message: "Original")
        try fixture.writeResult(fixture.result([accepted]))
        let checked = try await fixture.store.reconcile(jobID, runnerReturned: true)
        #expect(checked.canRetry)
        let lateStop = try await fixture.store.requestStop(jobID)
        #expect(lateStop.cooperativeStopRequested == nil)
        #expect(JobStatus.exportOutcome(lateStop).phase == .awaitingResult)
        switch change {
        case "missing":
            try FileManager.default.removeItem(at: fixture.resultFile)
        case "malformed":
            try Data("{\"captures\":".utf8).write(to: fixture.resultFile, options: .atomic)
        case "omitted":
            try fixture.writeResult(fixture.result([]))
        case "changedOutput":
            try fixture.writeResult(fixture.result([
                .init(id: accepted.id, status: .accepted, outputIdentifier: "out/other", message: accepted.message)
            ]))
        default:
            try fixture.writeResult(fixture.result([
                .init(id: accepted.id, status: .accepted, outputIdentifier: accepted.outputIdentifier, message: "Changed")
            ]))
        }

        await #expect(throws: (any Error).self) {
            _ = try await fixture.store.beginRetry(jobID, plugin: registration.plugin)
        }
        let durable = try #require(try await fixture.store.recent().first)
        #expect(durable.runnerReturned)
        #expect(!durable.canRetry)
        #expect(durable.outcomes == [accepted])
        #expect(FileManager.default.fileExists(atPath: fixture.workingDirectory.appending(path: "stop").path))
        #expect(FileManager.default.fileExists(atPath: fixture.preparedDirectory.path))
        let rechecked = try await fixture.store.reconcile(jobID)
        #expect(!rechecked.canRetry)
        #expect(rechecked.outcomes == [accepted])
    }

    @Test func lockedJobAndChangedExporterCannotBeginRetry() async throws {
        let (fixture, registration) = try await Fixture.retryable()
        defer { fixture.remove() }
        let (other, otherRegistration) = try await Fixture.retryable()
        defer { other.remove() }
        let jobID = fixture.manifest.jobID
        _ = try await fixture.store.register(fixture.manifest, exporterName: "Local Folder", retry: registration)
        let first = fixture.manifest.captures[0].id
        try fixture.writeResult(fixture.result([.init(id: first, status: .accepted, outputIdentifier: "out/frame1")]))
        _ = try await fixture.store.reconcile(jobID, runnerReturned: true)
        try await fixture.store.requestStop(jobID)

        await #expect(throws: (any Error).self) {
            _ = try await fixture.store.beginRetry(jobID, plugin: otherRegistration.plugin)
        }
        let descriptor = open(fixture.workingDirectory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        try #require(flock(descriptor, LOCK_EX | LOCK_NB) == 0)
        await #expect(throws: (any Error).self) {
            _ = try await fixture.store.beginRetry(jobID, plugin: registration.plugin)
        }
        let durable = try #require(try await fixture.store.recent().first)
        #expect(durable.canRetry)
        #expect(FileManager.default.fileExists(atPath: fixture.workingDirectory.appending(path: "stop").path))
    }

    @Test func oldRetryRegistrationCanBeReadWithoutEnablingRetry() async throws {
        let (fixture, registration) = try await Fixture.retryable()
        defer { fixture.remove() }
        let jobID = fixture.manifest.jobID
        _ = try await fixture.store.register(fixture.manifest, exporterName: "Local Folder", retry: registration)
        let accepted = ExportCaptureResult(id: fixture.manifest.captures[0].id, status: .accepted)
        try fixture.writeResult(fixture.result([accepted]))
        let current = try await fixture.store.reconcile(jobID, runnerReturned: true)
        try #require(current.canRetry)

        let recordFile = fixture.root.appending(path: "Records/\(jobID.uuidString).json")
        var fields = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: recordFile)) as? [String: Any])
        var retry = try #require(fields["retry"] as? [String: Any])
        var plugin = try #require(retry["plugin"] as? [String: Any])
        let previousProof = plugin.removeValue(forKey: "packageMembers")
        try #require(previousProof != nil)
        retry["plugin"] = plugin
        fields["retry"] = retry
        try JSONSerialization.data(withJSONObject: fields).write(to: recordFile, options: .atomic)

        let reopened = ExportJobStore(root: fixture.root)
        let saved = try await reopened.record(jobID)
        #expect(saved.outcomes == [accepted])
        #expect(!saved.canRetry)
        let checked = try await reopened.reconcile(jobID)
        #expect(checked.outcomes == [accepted])
        #expect(!checked.canRetry)
        #expect(FileManager.default.fileExists(atPath: fixture.preparedDirectory.path))
    }

    @Test(arguments: [true, false])
    func substitutedJobDirectoryCannotApplyItsResultOrRemoveAnyFiles(_ symlink: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let registered = try await fixture.store.register(fixture.manifest, exporterName: "Local Folder")
        let manager = FileManager.default
        let original = fixture.workingDirectory.deletingLastPathComponent().appending(path: "Moved Original", directoryHint: .isDirectory)
        try manager.moveItem(at: fixture.workingDirectory, to: original)
        let substitute = symlink ? fixture.root.appending(path: "Substitute", directoryHint: .isDirectory) : fixture.workingDirectory
        let substituteFiles = substitute.appending(path: "files", directoryHint: .isDirectory)
        try manager.createDirectory(at: substituteFiles, withIntermediateDirectories: true)
        let sentinel = substituteFiles.appending(path: "keep.txt")
        try Data("keep".utf8).write(to: sentinel)
        let falseResult = fixture.result(fixture.manifest.captures.map { .init(id: $0.id, status: .accepted) })
        try JSONEncoder().encode(falseResult).write(to: substitute.appending(path: "result.json"))
        if symlink { try manager.createSymbolicLink(at: fixture.workingDirectory, withDestinationURL: substitute) }

        if let checked = try? await fixture.store.reconcile(registered.id, runnerReturned: true) {
            #expect(checked.accepted == 0)
            #expect(checked.pending == 3)
        }
        #expect(try Data(contentsOf: sentinel) == Data("keep".utf8))
        #expect(manager.fileExists(atPath: original.appending(path: "files").path))
        let durable = try #require(try await fixture.store.recent().first)
        #expect(durable.accepted == 0)
        #expect(durable.pending == 3)
    }

    @Test(arguments: [false, true])
    func exportKeepsItsOriginalBatchAndClosesSetupAfterAcceptance(nativeWindow: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, tab, source) = try await openBatch(in: fixture)
        defer { workspace.close(tab) }
        let first = tab.captures[0]
        let second = tab.captures[1]
        workspace.select(first.id, surfaceMode: .grid)
        workspace.beginExport()
        let draft = try #require(workspace.exports.draft)
        draft.plugins = [try makeSetupPlugin(in: fixture, folderDestination: false)]
        draft.select(draft.plugins.first?.id)
        draft.destinationText = "/chosen/output"
        workspace.exports.windowVisible = true
        let window = ClosingWindow()
        if nativeWindow { workspace.exportWindow = window }
        var closeCount = 0
        workspace.dismissExportWindow = { closeCount += 1 }

        workspace.select(second.id, surfaceMode: .grid)
        #expect(workspace.currentSelection == [second])
        workspace.beginExport()
        #expect(workspace.exports.draft === draft)
        #expect(draft.captures == [first])
        workspace.close(tab)
        #expect(workspace.activeTab == nil)

        workspace.startExport(draft, runPlugin: { _, manifestURL, resultURL, verifyStage in
            try verifyStage()
            let manifest = try JSONDecoder().decode(ExportJobManifest.self, from: Data(contentsOf: manifestURL))
            let capture = try #require(manifest.captures.first)
            #expect(manifest.captures.count == 1)
            #expect(capture.files.first?.path.hasSuffix("/First.JPG") == true)
            let receipt = ExportJobResult(jobID: manifest.jobID, extensionIdentifier: manifest.extensionIdentifier,
                                          captures: [.init(id: capture.id, status: .accepted, outputIdentifier: "First.JPG")])
            try JSONEncoder().encode(receipt).write(to: resultURL, options: .atomic)
        })
        try await waitForExport(workspace)

        #expect(draft.error == nil)
        #expect(workspace.exports.draft == nil)
        #expect(closeCount == (nativeWindow ? 0 : 1))
        #expect(window.closeCount == (nativeWindow ? 1 : 0))
        #expect(workspace.exports.records.first?.accepted == 1)
        #expect(try Data(contentsOf: source.appending(path: "First.JPG")) == Data("First.JPG".utf8))
        await workspace.writeTask?.value
    }

    private final class ClosingWindow: NSWindow {
        private(set) var closeCount = 0

        override func close() { closeCount += 1 }
    }

    @Test func changedExporterIsRejectedInSetupBeforeStaging() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, tab, _) = try await openBatch(in: fixture)
        defer { workspace.close(tab) }
        workspace.select(tab.captures[0].id, surfaceMode: .grid)
        workspace.beginExport()
        let draft = try #require(workspace.exports.draft)
        let plugin = try makeSetupPlugin(in: fixture, folderDestination: false)
        draft.plugins = [plugin]
        draft.select(plugin.id)
        draft.destinationText = "/chosen/output"
        workspace.exports.windowVisible = true
        workspace.dismissExportWindow = { Issue.record("A rejected setup closed.") }
        try Data("#!/bin/sh\nexit 1\n".utf8).write(to: plugin.executable)
        workspace.startExport(draft, runPlugin: { _, _, _, _ in Issue.record("A changed exporter launched.") })
        try await waitForExport(workspace)
        #expect(workspace.exports.draft === draft)
        #expect(draft.error?.contains("changed") == true)
        #expect(workspace.exports.records.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: workspace.exports.store.jobsRoot.path))
    }

    @Test(arguments: [false, true])
    func exportFlushesTheLatestCaptionForItsFrozenSelection(_ embed: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8, samplesPerPixel: 3,
            hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let jpeg = try #require(bitmap.representation(using: .jpeg, properties: [:]))
        let (workspace, tab, _) = try await openBatch(in: fixture, firstJPEG: jpeg)
        defer { workspace.close(tab) }
        workspace.preferences.metadataWriteMode = .sidecar
        let first = tab.captures[0], second = tab.captures[1]
        workspace.select(first.id, surfaceMode: .grid)
        await workspace.focusedMetadataTask?.value
        try #require(workspace.inspectorDraft(for: first) != nil)
        #expect(!FileManager.default.fileExists(atPath: first.sidecar.path))

        workspace.beginExport()
        let draft = try #require(workspace.exports.draft)
        draft.plugins = [try makeSetupPlugin(in: fixture, folderDestination: false,
                                             acceptedFileKinds: embed ? [.raster] : [.raster, .xmp])]
        draft.select(draft.plugins.first?.id)
        draft.destinationText = "/chosen/output"
        draft.embedSavedXMP = embed
        workspace.exports.windowVisible = true

        let caption = "Caption corrected immediately before export"
        workspace.updateInspectorMetadata(first, in: tab, surfaceMode: .grid) { $0.caption = caption }
        #expect(workspace.hasScheduledMetadataAutosave(for: first))
        workspace.startExport(draft, runPlugin: { _, manifestURL, resultURL, verifyStage in
            try verifyStage()
            let manifest = try JSONDecoder().decode(ExportJobManifest.self, from: Data(contentsOf: manifestURL))
            #expect(manifest.captures.count == 1)
            let capture = try #require(manifest.captures.first)
            #expect(capture.files.contains { $0.kind == .raster && $0.path.hasSuffix("/First.JPG") })
            #expect(capture.files.count == (embed ? 1 : 2))
            let file = try #require(capture.files.first { $0.kind == (embed ? .raster : .xmp) })
            let staged = manifestURL.deletingLastPathComponent().appending(path: file.path)
            let reader = XMPStore()
            let authored = if embed { try await reader.readEmbedded(staged).caption }
                else { try await reader.read(staged).metadata.caption }
            #expect(authored == caption)
            let receipt = ExportJobResult(jobID: manifest.jobID, extensionIdentifier: manifest.extensionIdentifier,
                                          captures: [.init(id: capture.id, status: .accepted, outputIdentifier: "First.JPG")])
            try JSONEncoder().encode(receipt).write(to: resultURL, options: .atomic)
        })
        workspace.select(second.id, surfaceMode: .grid)
        try await waitForExport(workspace)

        #expect(draft.error == nil)
        #expect(workspace.exports.records.first?.accepted == 1)
        #expect(try await workspace.metadata.read(first.sidecar).metadata.caption == caption)
        #expect(try Data(contentsOf: first.primary.url) == jpeg)
        #expect(!FileManager.default.fileExists(atPath: second.sidecar.path))
        _ = await workspace.flushPendingSaves()?.value
    }

    @Test func exportDoesNotRegisterWhenThePendingCaptionCannotBeSaved() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, tab, _) = try await openBatch(in: fixture)
        defer { workspace.close(tab) }
        workspace.preferences.metadataWriteMode = .sidecar
        let first = tab.captures[0]
        workspace.select(first.id, surfaceMode: .grid)
        await workspace.focusedMetadataTask?.value
        let baseline = try #require(workspace.inspectorDraft(for: first))
        workspace.beginExport()
        let draft = try #require(workspace.exports.draft)
        draft.plugins = [try makeSetupPlugin(in: fixture, folderDestination: false)]
        draft.select(draft.plugins.first?.id)
        draft.destinationText = "/chosen/output"
        workspace.exports.windowVisible = true

        let external = XMPStore()
        let otherCaption = "Caption written by another app"
        _ = try await external.apply(XMPPatch(caption: .set(otherCaption)), to: first.sidecar,
                                     expected: baseline.snapshot.version)
        let localCaption = "Local correction waiting to save"
        workspace.updateInspectorMetadata(first, in: tab, surfaceMode: .grid) { $0.caption = localCaption }
        #expect(workspace.hasScheduledMetadataAutosave(for: first))
        workspace.startExport(draft, runPlugin: { _, _, _, _ in Issue.record("An export with unsaved metadata launched.") })
        try await waitForExport(workspace)

        #expect(draft.error?.contains(first.filename) == true)
        #expect(workspace.exports.draft === draft)
        #expect(try await workspace.exports.store.recent().isEmpty)
        #expect(workspace.drafts[first.id]?.value.caption == localCaption)
        #expect(try await external.read(first.sidecar).metadata.caption == otherCaption)
        _ = await workspace.flushPendingSaves()?.value
    }

    @Test(arguments: [true, false])
    func exportRechecksMetadataAdmissionBeforeRegisteringTheJob(_ dirty: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, tab, _) = try await openBatch(in: fixture)
        defer { workspace.close(tab) }
        let capture = tab.captures[0]
        workspace.select(capture.id, surfaceMode: .grid)
        await workspace.focusedMetadataTask?.value
        workspace.beginExport()
        let draft = try #require(workspace.exports.draft)
        draft.plugins = [try makeSetupPlugin(in: fixture, folderDestination: false)]
        draft.select(draft.plugins.first?.id)
        draft.destinationText = "/chosen/output"
        workspace.exports.windowVisible = true
        workspace.dismissExportWindow = { Issue.record("A rejected export closed setup.") }

        workspace.startExport(draft, runPlugin: { _, _, _, _ in Issue.record("A rejected export launched its exporter.") })
        guard case .preparing(let jobID, _, _) = workspace.exports.activity else {
            Issue.record("Export was not preparing.")
            return
        }
        if dirty {
            workspace.updateMetadata(capture) { $0.caption = "A new caption draft" }
            try #require(workspace.drafts[capture.id]?.isDirty == true)
        } else {
            workspace.metadataPending.insert(capture.id)
        }
        try await waitForExport(workspace)

        #expect(workspace.exports.draft === draft)
        #expect(draft.error?.contains(dirty ? "Save the metadata draft for First.JPG" : "Wait for the metadata save for First.JPG") == true)
        #expect(try await workspace.exports.store.recent().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: workspace.exports.store.jobDirectory(jobID).path))
        workspace.metadataPending.remove(capture.id)
        _ = await workspace.flushPendingSaves()?.value
    }

    @Test func handoffAdmissionGatesMetadataOnlyForItsFrozenCaptures() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, tab, _) = try await openBatch(in: fixture)
        defer { workspace.close(tab) }
        let frozen = tab.captures[0]
        let other = tab.captures[1]
        workspace.select(frozen.id, surfaceMode: .grid)
        await workspace.focusedMetadataTask?.value
        try #require(workspace.drafts[frozen.id] != nil)
        workspace.select(other.id, surfaceMode: .grid)
        await workspace.focusedMetadataTask?.value
        try #require(workspace.drafts[other.id] != nil)
        try workspace.admitHandoff([frozen])

        #expect(workspace.transferBlock(for: frozen) != nil)
        #expect(workspace.transferBlock(for: other) == nil)
        workspace.updateMetadata(frozen) { $0.caption = "Edit during acceptance" }
        workspace.updateMetadata(other) { $0.caption = "Unrelated edit" }
        workspace.togglePick(surfaceMode: .grid)
        #expect(workspace.drafts[frozen.id]?.isDirty == false)
        #expect(workspace.drafts[other.id]?.isDirty == true)
        #expect(workspace.saved.marks[other.id]?.picked == true)
        workspace.releaseHandoffAdmission()
        workspace.updateMetadata(frozen) { $0.caption = "Edit after acceptance" }
        #expect(workspace.drafts[frozen.id]?.isDirty == true)
        _ = await workspace.flushPendingSaves()?.value
    }

    @Test(arguments: [true, false])
    func exportKeepsSetupOpenForChangedFilesOrDestination(replaceDestination: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, tab, source) = try await openBatch(in: fixture)
        defer { workspace.close(tab) }
        workspace.select(tab.captures[0].id, surfaceMode: .grid)
        workspace.beginExport()
        let draft = try #require(workspace.exports.draft)
        draft.plugins = [try makeSetupPlugin(in: fixture, folderDestination: true)]
        draft.select(draft.plugins.first?.id)
        let destination = fixture.root.appending(path: "Output", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        try draft.setDestinationFolder(destination)
        workspace.exports.windowVisible = true
        workspace.dismissExportWindow = { Issue.record("A rejected setup closed.") }
        if replaceDestination {
            try FileManager.default.moveItem(at: destination, to: fixture.root.appending(path: "Old Output"))
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        } else {
            try Data("replacement".utf8).write(to: source.appending(path: "First.JPG"), options: .atomic)
        }

        workspace.startExport(draft, runPlugin: { _, _, _, _ in Issue.record("A rejected setup launched an exporter.") })
        try await waitForExport(workspace)

        #expect(workspace.exports.draft === draft)
        #expect(draft.error?.contains(replaceDestination ? "destination changed" : "First.JPG") == true)
        #expect(workspace.exports.records.isEmpty)
        await workspace.focusedMetadataTask?.value
    }

    @Test func aRefusedExporterShowsNeedsAttentionInTheFooter() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, tab, _) = try await openBatch(in: fixture)
        defer { workspace.close(tab) }
        workspace.select(tab.captures[0].id, surfaceMode: .grid)
        workspace.beginExport()
        let draft = try #require(workspace.exports.draft)
        draft.plugins = [try makeSetupPlugin(in: fixture, folderDestination: false)]
        draft.select(draft.plugins.first?.id)
        draft.destinationText = "/chosen/output"
        workspace.startExport(draft, runPlugin: { _, _, _, _ in
            throw ExportPluginRunner.BeforeLaunch(reason: "The exporter changed before launch.")
        })
        try await waitForExport(workspace)
        let record = try #require(workspace.exports.records.first)
        #expect(record.refusedBeforeLaunch == true)
        #expect(record.accepted == 0)
        #expect(workspace.displayedJobStatus?.phase == .needsAttention)
        await workspace.jobLog.flush()
        let errors = await workspace.jobLog.snapshot(matching: .init(jobID: record.id, errorsOnly: true))
        #expect(errors.entries.contains { $0.message == "The exporter changed before launch." })
    }

    @Test func exportWithoutReceiptAwaitsResultAndCanCheckTheSameJobAfterRelaunch() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, tab, _) = try await openBatch(in: fixture)
        defer { workspace.close(tab) }
        workspace.select(tab.captures[0].id, surfaceMode: .grid)
        workspace.beginExport()
        let draft = try #require(workspace.exports.draft)
        draft.plugins = [try makeSetupPlugin(in: fixture, folderDestination: false)]
        draft.select(draft.plugins.first?.id)
        draft.destinationText = "/chosen/output"

        workspace.startExport(draft, runPlugin: { _, _, _, verifyStage in try verifyStage() })
        try await waitForExport(workspace)
        let record = try #require(workspace.exports.records.first)
        #expect(record.runnerReturned)
        #expect(record.accepted == 0)
        #expect(workspace.displayedJobStatus?.id == record.id)
        #expect(workspace.displayedJobStatus?.phase == .awaitingResult)
        await workspace.jobLog.flush()

        let relaunched = Workspace(supportDirectory: fixture.root.appending(path: "Support", directoryHint: .isDirectory))
        let before = await relaunched.jobLog.snapshot(matching: .init(jobID: record.id))
        #expect(Set(before.entries.map(\.step)) == ["Start", "Awaiting export result"])
        #expect(before.entries.allSatisfy { $0.workflow == .export })

        let manifest = record.manifest
        let capture = try #require(manifest.captures.first)
        let receipt = ExportJobResult(jobID: record.id, extensionIdentifier: manifest.extensionIdentifier,
                                      captures: [.init(id: capture.id, status: .accepted, outputIdentifier: "First.JPG")])
        let receiptFile = relaunched.exports.store.jobDirectory(record.id).appending(path: "result.json")
        try JSONEncoder().encode(receipt).write(to: receiptFile, options: .atomic)
        try await relaunched.exports.loadRecord(record.id)
        #expect(relaunched.exports.record(for: record.id)?.accepted == 0)
        #expect(relaunched.exports.record(for: record.id)?.revision == record.revision)
        workspace.checkExportResult(record.id)
        try await waitForExportReceipt(after: record.revision, jobID: record.id, in: workspace)
        #expect(workspace.displayedJobStatus?.id == record.id)
        #expect(workspace.displayedJobStatus?.phase == .done)

        relaunched.checkExportResult(record.id)
        let deadline = ContinuousClock.now + .seconds(5)
        while relaunched.exports.records.first?.accepted != 1 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(relaunched.exports.records.map(\.id) == [record.id])
        #expect(relaunched.exports.records.first?.accepted == 1)
        #expect(relaunched.displayedJobStatus?.phase == .done)
        await relaunched.jobLog.flush()
        let after = await relaunched.jobLog.snapshot(matching: .init(jobID: record.id))
        #expect(after.entries.contains { $0.step == "Check Result" && $0.message.hasPrefix("1 exported") })
    }

    @Test func aCooperativelyStoppedReceiptStaysStoppedAfterChecksAndRelaunch() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, tab, _) = try await openBatch(in: fixture)
        defer { workspace.close(tab) }
        workspace.select(tab.captures[0].id, surfaceMode: .grid)
        workspace.select(tab.captures[1].id, modifiers: .command, surfaceMode: .grid)
        workspace.beginExport()
        let draft = try #require(workspace.exports.draft)
        draft.plugins = [try makeSetupPlugin(in: fixture, folderDestination: false)]
        draft.select(draft.plugins.first?.id)
        draft.destinationText = "/chosen/output"
        let finish = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        defer { finish.continuation.finish() }

        workspace.startExport(draft, runPlugin: { _, manifestURL, resultURL, verifyStage in
            try verifyStage()
            var iterator = finish.stream.makeAsyncIterator()
            guard await iterator.next() != nil else { return }
            let marker = manifestURL.deletingLastPathComponent().appending(path: "stop")
            #expect(try Data(contentsOf: marker).isEmpty)
            let manifest = try JSONDecoder().decode(ExportJobManifest.self, from: Data(contentsOf: manifestURL))
            try #require(manifest.captures.count == 2)
            let result = ExportJobResult(jobID: manifest.jobID, extensionIdentifier: manifest.extensionIdentifier,
                                         captures: [.init(id: manifest.captures[0].id, status: .accepted, outputIdentifier: "one.JPG")])
            try JSONEncoder().encode(result).write(to: resultURL, options: .atomic)
        })
        let deadline = ContinuousClock.now + .seconds(5)
        while workspace.exports.records.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let id = try #require(workspace.exports.records.first?.id)
        var logOpened = false
        var reopenedSetup = false
        workspace.presentJobLogWindow = { logOpened = true }
        workspace.presentExportWindow = { reopenedSetup = true }
        workspace.beginExport()
        #expect(logOpened && !reopenedSetup)
        #expect(workspace.jobLogRequest.jobID == id)

        await workspace.exports.stop(jobID: id)
        finish.continuation.yield(())
        try await waitForExport(workspace)

        let initial = try #require(workspace.exports.record(for: id))
        #expect(initial.accepted == 1 && initial.pending == 1 && initial.failed == 0)
        #expect(initial.cooperativeStopRequested == true)
        #expect(workspace.displayedJobStatus?.phase == .stopped)
        var revision = initial.revision
        for _ in 0..<2 {
            workspace.checkExportResult(id)
            try await waitForExportReceipt(after: revision, jobID: id, in: workspace)
            #expect(workspace.displayedJobStatus?.phase == .stopped)
            revision = try #require(workspace.exports.record(for: id)?.revision)
        }
        await workspace.jobLog.flush()
        let support = fixture.root.appending(path: "Support", directoryHint: .isDirectory)
        let relaunched = Workspace(supportDirectory: support)
        relaunched.checkExportResult(id)
        try await waitForExportReceipt(after: revision, jobID: id, in: relaunched)
        #expect(relaunched.displayedJobStatus?.phase == .stopped)
        await relaunched.jobLog.flush()
        let log = await relaunched.jobLog.snapshot(matching: .init(jobID: id))
        #expect(log.entries.count { $0.step == "Stop requested" } == 1)
        #expect(log.entries.count { $0.step == "Check Result" } == 3)
        #expect(!log.entries.contains { $0.step == "Awaiting export result" })
    }

    @Test func cancellingBeforeRegistrationDoesNotCreateAnExportLogJob() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, tab, _) = try await openBatch(in: fixture)
        defer { workspace.close(tab) }
        workspace.select(tab.captures[0].id, surfaceMode: .grid)
        workspace.beginExport()
        let workflow = workspace.exports
        let draft = try #require(workflow.draft)
        workflow.windowVisible = true
        draft.plugins = [try makeSetupPlugin(in: fixture, folderDestination: false)]
        draft.select(draft.plugins.first?.id)
        draft.destinationText = "/chosen/output"
        workflow.start(draft, runPlugin: { _, _, _, _ in Issue.record("An unregistered job launched.") },
                       admitRegistration: { throw CancellationError() }, onSettled: {})
        let status = try #require(workspace.displayedJobStatus)
        #expect(status.phase == .preparing)
        workspace.stopJob(status)
        workspace.stopJob(status)
        try await waitForExport(workspace)
        #expect(draft.error == "Export preparation stopped.")
        #expect(try await workflow.store.recent().isEmpty)
        await workspace.jobLog.flush()
        let log = await workspace.jobLog.snapshot(matching: .init(jobID: status.id))
        #expect(log.entries.isEmpty)
    }

    @Test func retryTargetsTheRequestedEligibleRecordAfterLoadingAnotherJob() async throws {
        let (fixture, registration) = try await Fixture.retryable(captureCount: 2)
        defer { fixture.remove() }
        let jobLog = JobLog(fileURL: fixture.root.appending(path: "log.ndjson"))
        let workflow = ExportWorkflow(root: fixture.root, jobLog: jobLog)
        let eligibleID = fixture.manifest.jobID
        _ = try await workflow.store.register(fixture.manifest, exporterName: "Local Folder", retry: registration)
        let delivered = fixture.manifest.captures[0].id
        try fixture.writeResult(fixture.result([.init(id: delivered, status: .accepted, outputIdentifier: "first.JPG")]))
        let eligible = try await workflow.store.reconcile(eligibleID, runnerReturned: true)
        try #require(eligible.canRetry)

        let otherID = UUID()
        let otherManifest = ExportJobManifest(jobID: otherID, extensionIdentifier: fixture.manifest.extensionIdentifier,
                                              destination: "/other", captures: fixture.manifest.captures)
        try FileManager.default.createDirectory(at: workflow.store.jobDirectory(otherID), withIntermediateDirectories: false)
        _ = try await workflow.store.register(otherManifest, exporterName: "Local Folder")
        let interrupted = try await workflow.store.requestStop(otherID, interruptingForQuit: true)
        try #require(interrupted.interruptedOnQuit == true)
        try await workflow.loadRecord(eligibleID)
        try await workflow.loadRecord(otherID)

        workflow.retry(otherID) {}
        #expect(workflow.activity == nil)
        workflow.retry(eligibleID) {}
        #expect(workflow.activity == .checkingRetry(eligibleID))
        await workflow.stop(jobID: eligibleID)
        #expect(!workflow.isWorking)
        #expect(try await workflow.store.record(otherID).revision == interrupted.revision)
        await jobLog.flush()
    }

    @Test func aFailedResultCheckDoesNotAppearOnTheNextExport() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let support = fixture.root.appending(path: "Support", directoryHint: .isDirectory)
        let workspace = Workspace(supportDirectory: support)
        let workflow = workspace.exports
        let previousID = fixture.manifest.jobID
        let successorID = UUID()
        let job = workflow.store.jobDirectory(previousID)
        try FileManager.default.createDirectory(at: job, withIntermediateDirectories: true)
        let previous = try await workflow.store.register(fixture.manifest, exporterName: "Local Folder")
        workflow.records = [previous]
        let record = support.appending(path: "Export/Records/\(previousID.uuidString).json")
        try FileManager.default.removeItem(at: record)

        let check = try #require(workflow.checkResult(previousID))
        workflow.activity = .sending(successorID, stopRequested: false)
        await check.value

        #expect(workspace.displayedJobStatus?.id == successorID)
        #expect(workspace.displayedJobStatus?.message == nil)
        #expect(workflow.jobError(for: successorID) == nil)
        #expect(workflow.jobError(for: previousID) != nil)
        await workspace.jobLog.flush()
        let events = await workspace.jobLog.snapshot(matching: .init(errorsOnly: true))
        #expect(events.entries.map(\.jobID) == [previousID])
        #expect(events.entries.first?.step == "Check Result")
        #expect(events.entries.first?.affectedPath == previous.manifest.destination)
    }

    @Test(arguments: [false, true])
    func aDelayedStopFailureDoesNotAppearOnTheNextExport(forQuit: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let support = fixture.root.appending(path: "Support", directoryHint: .isDirectory)
        let workspace = Workspace(supportDirectory: support)
        let workflow = workspace.exports
        let previousID = fixture.manifest.jobID
        let successorID = UUID()
        let job = workflow.store.jobDirectory(previousID)
        try FileManager.default.createDirectory(at: job.appending(path: "stop", directoryHint: .isDirectory),
                                                withIntermediateDirectories: true)
        let previous = try await workflow.store.register(fixture.manifest, exporterName: "Local Folder")
        workflow.records = [previous]
        workflow.activity = .sending(previousID, stopRequested: false)

        let records = support.appending(path: "Export/Records", directoryHint: .isDirectory)
        let lock = open(records.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        try #require(lock >= 0)
        defer { close(lock) }
        try #require(flock(lock, LOCK_EX | LOCK_NB) == 0)
        let stop = Task {
            if forQuit { await workflow.stopForQuit() }
            else { await workflow.stop(jobID: previousID) }
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while workflow.activity != .sending(previousID, stopRequested: true), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let sawStop = workflow.activity == .sending(previousID, stopRequested: true)
        workflow.activity = .sending(successorID, stopRequested: false)
        try #require(flock(lock, LOCK_UN) == 0)
        await stop.value

        #expect(sawStop)
        #expect(try await workflow.store.record(previousID).cooperativeStopRequested == nil)
        #expect(workflow.activity == .sending(successorID, stopRequested: false))
        #expect(workspace.displayedJobStatus?.id == successorID)
        #expect(workspace.displayedJobStatus?.message == nil)
        #expect(workflow.jobError(for: successorID) == nil)
        #expect(workflow.jobError(for: previousID) != nil)
        await workspace.jobLog.flush()
        let events = await workspace.jobLog.snapshot(matching: .init(errorsOnly: true))
        #expect(events.entries.map(\.jobID) == [previousID])
        #expect(events.entries.first?.step == (forQuit ? "Stop Export for Quit" : "Stop Export"))
        #expect(events.entries.first?.affectedPath == previous.manifest.destination)
    }

    private func openBatch(in fixture: Fixture, firstJPEG: Data? = nil) async throws -> (Workspace, ReviewTab, URL) {
        let source = fixture.root.appending(path: "Sources", directoryHint: .isDirectory)
        let support = fixture.root.appending(path: "Support", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try (firstJPEG ?? Data("First.JPG".utf8)).write(to: source.appending(path: "First.JPG"))
        try Data("Second.JPG".utf8).write(to: source.appending(path: "Second.JPG"))
        let workspace = Workspace(supportDirectory: support)
        workspace.transferReservations = [:]
        let tab = ReviewTab(lease: FolderLease(source))
        workspace.tabs = [tab]
        workspace.activeID = tab.id
        tab.isLoading = false
        for try await scan in PhotoLibrary.scan(source) where scan.isComplete {
            tab.replaceCaptures(scan.captures, complete: true, marks: [:], ratings: [:])
        }
        try #require(tab.captures.count == 2)
        return (workspace, tab, source)
    }

    private func makeSetupPlugin(
        in fixture: Fixture, folderDestination: Bool, acceptedFileKinds: [ExportFileKind] = [.raster]
    ) throws -> InstalledExportPlugin {
        let directory = fixture.root.appending(path: "Extensions", directoryHint: .isDirectory)
        let package = directory.appending(path: "Fixture", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        let descriptor = ExportPluginDescriptor(identifier: "example.review-fixture", displayName: "Review Fixture",
                                                destinationLabel: "Destination",
                                                destinationKind: folderDestination ? .folder : nil,
                                                acceptedFileKinds: acceptedFileKinds)
        try JSONEncoder().encode(descriptor).write(to: package.appending(path: "extension.json"))
        let program = package.appending(path: "export")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: program)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: program.path)
        return try #require(try ExportPluginRunner.discover(in: directory).plugins.first)
    }

    private func waitForExport(_ workspace: Workspace) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while workspace.exports.isWorking && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(!workspace.exports.isWorking)
    }

    private func waitForExportReceipt(after revision: Int, jobID: UUID, in workspace: Workspace) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while (workspace.exports.records.first { $0.id == jobID }?.revision ?? -1) <= revision,
              ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require((workspace.exports.records.first { $0.id == jobID }?.revision ?? -1) > revision)
    }

    private struct Fixture {
        let root: URL
        let store: ExportJobStore
        let manifest: ExportJobManifest
        let workingDirectory: URL
        let preparedDirectory: URL
        let manifestFile: URL
        let resultFile: URL

        private init(root: URL, store: ExportJobStore, manifest: ExportJobManifest) {
            self.root = root
            self.store = store
            self.manifest = manifest
            workingDirectory = store.jobDirectory(manifest.jobID)
            preparedDirectory = workingDirectory.appending(path: "files", directoryHint: .isDirectory)
            manifestFile = workingDirectory.appending(path: "manifest.json")
            resultFile = workingDirectory.appending(path: "result.json")
        }

        init() throws {
            root = FileManager.default.temporaryDirectory.appending(path: "frame-review-export-test-\(UUID().uuidString)",
                                                                   directoryHint: .isDirectory)
            store = ExportJobStore(root: root)
            let jobID = UUID()
            workingDirectory = store.jobDirectory(jobID)
            preparedDirectory = workingDirectory.appending(path: "files", directoryHint: .isDirectory)
            manifestFile = workingDirectory.appending(path: "manifest.json")
            resultFile = workingDirectory.appending(path: "result.json")

            var captures: [ExportPreparedCapture] = []
            for sequence in 1...3 {
                let captureID = UUID()
                let name = "Frame\(sequence).JPG"
                let directory = preparedDirectory.appending(path: captureID.uuidString, directoryHint: .isDirectory)
                let bytes = Data("prepared \(sequence)".utf8)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try bytes.write(to: directory.appending(path: name))
                captures.append(.init(id: captureID, files: [
                    .init(path: "files/\(captureID.uuidString)/\(name)", kind: .raster, byteCount: Int64(bytes.count))
                ]))
            }
            manifest = ExportJobManifest(jobID: jobID, extensionIdentifier: "org.framereview.local-folder",
                                         destination: "/chosen/exports", captures: captures)
            try JSONEncoder().encode(manifest).write(to: manifestFile)
        }

        static func retryable(captureCount: Int = 3) async throws -> (Self, ExportRetryRegistration) {
            let manager = FileManager.default
            let root = manager.temporaryDirectory.resolvingSymlinksInPath()
                .appending(path: "frame-review-export-test-\(UUID().uuidString)", directoryHint: .isDirectory)
            var ready = false
            defer { if !ready { try? manager.removeItem(at: root) } }
            let source = root.appending(path: "Source", directoryHint: .isDirectory)
            let extensions = root.appending(path: "Extensions", directoryHint: .isDirectory)
            let package = extensions.appending(path: "Local Folder", directoryHint: .isDirectory)
            try manager.createDirectory(at: source, withIntermediateDirectories: true)
            try manager.createDirectory(at: package, withIntermediateDirectories: true)
            for sequence in 1...captureCount {
                try Data("frame \(sequence)".utf8).write(to: source.appending(path: "Frame\(sequence).JPG"))
            }
            let descriptor = ExportPluginDescriptor(identifier: "org.framereview.local-folder", displayName: "Local Folder",
                                                    destinationLabel: "Destination", acceptedFileKinds: [.raster], supportsRetry: true)
            try JSONEncoder().encode(descriptor).write(to: package.appending(path: "extension.json"))
            let script = package.appending(path: "export")
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: script)
            try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
            let plugin = try #require(try ExportPluginRunner.discover(in: extensions).plugins.first)
            var captures: [PhotoCapture] = []
            for try await scan in PhotoLibrary.scan(source) where scan.isComplete { captures = scan.captures }
            let store = ExportJobStore(root: root)
            let staged = try await ExportJobStager.prepare(captures: captures, descriptor: descriptor, destination: "/output",
                                                           options: [:], jobID: UUID(), jobsRoot: store.jobsRoot)
            let registration = ExportRetryRegistration(staging: staged.retryProof, plugin: plugin.identity, destination: nil)
            ready = true
            return (Self(root: root, store: store, manifest: staged.manifest), registration)
        }

        func result(_ captures: [ExportCaptureResult]) -> ExportJobResult {
            ExportJobResult(jobID: manifest.jobID, extensionIdentifier: manifest.extensionIdentifier, captures: captures)
        }

        func writeResult(_ result: ExportJobResult) throws {
            try JSONEncoder().encode(result).write(to: resultFile, options: .atomic)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }
}

extension ExportWorkflowTests {
    @Test func logRetainsOldActionableExportAfterRotation() async throws {
        let (fixture, registration) = try await Fixture.retryable(captureCount: 2)
        defer { fixture.remove() }
        let original = try await fixture.store.register(fixture.manifest, exporterName: "Local Folder", retry: registration)
        let capture = fixture.manifest.captures[0]
        try fixture.writeResult(fixture.result([.init(id: capture.id, status: .accepted)]))
        let old = try await fixture.store.reconcile(original.id, runnerReturned: true)
        try #require(old.canRetry)
        let reopened = ExportJobStore(root: fixture.root)
        func registerExport(finished: Bool) async throws -> UUID {
            let id = UUID()
            let manifest = ExportJobManifest(jobID: id, extensionIdentifier: fixture.manifest.extensionIdentifier,
                                              destination: "/other", captures: fixture.manifest.captures)
            let directory = reopened.jobDirectory(id)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            _ = try await reopened.register(manifest, exporterName: "Local Folder")
            if finished {
                let result = ExportJobResult(jobID: id, extensionIdentifier: manifest.extensionIdentifier,
                                             captures: manifest.captures.map { .init(id: $0.id, status: .accepted) })
                try JSONEncoder().encode(result).write(to: directory.appending(path: "result.json"))
                let done = try await reopened.reconcile(id, runnerReturned: true)
                try #require(JobStatus.exportOutcome(done).phase == .done)
            }
            return id
        }

        let oldCompleted = try await registerExport(finished: true)
        let oldAwaitingReceipt = try await registerExport(finished: false)
        for _ in 0..<20 { _ = try await registerExport(finished: true) }

        let logURL = fixture.root.appending(path: "rotated-log.ndjson")
        let limits = JobLog.Limits(entries: 1)
        let writer = JobLog(fileURL: logURL, limits: limits)
        writer.record(.init(jobID: old.id, workflow: .export, step: "Start", message: "Test export started."))
        await writer.flush()
        try #require(await writer.snapshot().jobs.map(\.id) == [old.id])
        writer.record(.init(jobID: UUID(), workflow: .application, step: "Later", message: "Rotate the previous export event."))
        await writer.flush()
        let reopenedLog = JobLog(fileURL: logURL, limits: limits)
        let snapshot = await reopenedLog.snapshot()
        try #require(!snapshot.jobs.contains { $0.id == old.id })
        try #require(try await reopened.record(old.id).canRetry)
        let jobs = try await reopened.jobsForLog()
        let catalog = JobLogCatalog(exports: jobs)
        let ids = catalog.jobs(in: snapshot, currentTransfer: nil, currentExports: []).map(\.id)
        #expect(ids.contains(old.id))
        #expect(ids.contains(oldAwaitingReceipt))
        #expect(!ids.contains(oldCompleted))
        #expect(jobs.count == 22)
    }

    @Test func checkingAnExportResultReservesActionsUntilItSettles() async throws {
        let (fixture, registration) = try await Fixture.retryable(captureCount: 2)
        defer { fixture.remove() }
        let jobLog = JobLog(fileURL: fixture.root.appending(path: "log.ndjson"))
        let workflow = ExportWorkflow(root: fixture.root, jobLog: jobLog)
        let id = fixture.manifest.jobID
        _ = try await workflow.store.register(fixture.manifest, exporterName: "Local Folder", retry: registration)
        try fixture.writeResult(fixture.result([.init(id: fixture.manifest.captures[0].id, status: .accepted)]))
        let previous = try await workflow.store.reconcile(id, runnerReturned: true)
        try #require(previous.canRetry)
        try await workflow.loadRecord(id)

        let otherID = UUID()
        let check = try #require(workflow.checkResult(id))
        #expect(workflow.checkingResultID == id)
        #expect(!workflow.isWorking)
        #expect(workflow.checkResult(id) == nil)
        #expect(workflow.checkResult(otherID) == nil)
        workflow.retry(id) {}
        #expect(workflow.activity == nil)
        await check.value
        #expect(workflow.checkingResultID == nil)
        #expect(workflow.canPerformJobAction)
        #expect(workflow.record(for: id)?.canRetry == true)
        #expect(workflow.record(for: id)?.revision == previous.revision + 1)
        #expect(workflow.jobError(for: otherID) == nil)
        workflow.retry(id) {}
        #expect(workflow.activity == .checkingRetry(id))
        #expect(workflow.checkResult(id) == nil)
        await workflow.stop(jobID: id)
    }

    @Test func stoppedRetryDoesNotRepublishPriorPhotoFailures() async throws {
        let (fixture, registration) = try await Fixture.retryable(captureCount: 2)
        defer { fixture.remove() }
        let jobLog = JobLog(fileURL: fixture.root.appending(path: "log.ndjson"))
        let workflow = ExportWorkflow(root: fixture.root, jobLog: jobLog)
        let id = fixture.manifest.jobID
        _ = try await workflow.store.register(fixture.manifest, exporterName: "Local Folder", retry: registration)
        try fixture.writeResult(fixture.result([.init(id: fixture.manifest.captures[0].id, status: .failed, message: "Prior conflict")]))
        try #require(try await workflow.store.reconcile(id, runnerReturned: true).canRetry)
        try await workflow.loadRecord(id)

        var outcomeCount = 0
        workflow.retry(id, onOutcome: { _ in outcomeCount += 1 }, onSettled: {})
        try #require(workflow.activity == .checkingRetry(id))
        await workflow.stop(jobID: id)
        #expect(outcomeCount == 0)
        #expect(try await workflow.store.record(id).canRetry)
    }
}
