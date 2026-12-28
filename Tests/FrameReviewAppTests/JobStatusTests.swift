import Foundation
import FrameReviewCore
import Observation
import os
import SwiftUI
import Testing
@testable import FrameReviewApp

@MainActor
struct JobStatusTests {
    @Test func metadataWarningsAndFileChoicesUseTheSameRoleNames() throws {
        let raw = MetadataReadOrder.Source.raw.title
        let developed = MetadataReadOrder.Source.developedImage.title
        let sidecar = MetadataReadOrder.Source.sidecar.title
        #expect(CommandOption.raw.title == raw)
        #expect(CommandOption.developedImage.title == developed)
        #expect(CommandOption.xmp.title == sidecar)
        #expect(CopyPhotoComponents.rawOnly.title == raw)
        #expect(CopyPhotoComponents.developedOnly.title == developed)
        #expect(CopyPhotoComponents.jpegOnly.title == "\(developed) (JPEG only)")
        #expect(ExternalEditorFiles.jpegOnly.title == CopyPhotoComponents.jpegOnly.title)
        #expect(ExternalEditorFiles.rawOnly.title == raw)
        #expect(ExternalEditorFiles.developedOnly.title == developed)
        #expect(ServerFileSelection.companionsTitle.contains(sidecar))
        #expect(PairedJPEGMetadataImportMode.destinationWarning == "Choose \(sidecar) or \(raw) as the destination. The paired \(developed) file is the source.")
        #expect(XMPStoreError.sidecarOverridesEmbeddedMetadata.localizedDescription.hasPrefix("\(sidecar) supplies"))

        var preferences = ReviewPreferences()
        preferences.metadataWriteMode = .jpeg
        let warning = try #require(preferences.metadataWarning)
        #expect(warning.message == "If \(sidecar) says Untagged, Slug will still show Untagged after you tag the \(developed) file.")
        for (policy, excluded) in [(MetadataWritePolicy.jpeg, raw), (.raw, developed)] {
            preferences.metadataWriteMode = policy
            preferences.metadataReadOrder = MetadataReadOrder.default.readingDestinationsFirst(policy)
            let missing = try #require(preferences.metadataWarning)
            #expect(missing.message.contains("only \(excluded) files"))
            #expect(missing.message.contains("Select \(sidecar)"))
            #expect(missing.suggestedOrder == nil)
        }
    }

    @Test func metadataSettingsExplainTheActiveChoiceWithoutChangingIt() async throws {
        _ = NSApplication.shared
        let (workspace, root) = makeWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        workspace.settingsPane = .metadata
        workspace.preferences.metadataReadOrder = .default
        workspace.preferences.metadataWriteMode = .default
        #expect(workspace.preferences.metadataWarning == nil)
        workspace.preferences.writeXMPSidecars = false
        let warning = try #require(workspace.preferences.metadataWarning)
        #expect(warning.message.contains("Untagged"))
        #expect(warning.suggestedOrder == .jpegSidecarRAW)
        #expect(workspace.preferences.metadataReadOrder == .default)
        #expect(workspace.preferences.metadataWriteMode == .jpeg)
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let frame = NSRect(x: 0, y: 0, width: 660, height: WorkspaceSettingsPane.metadata.height)
            let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.appearance = NSAppearance(named: appearance)
            let host = NSHostingView(rootView: SettingsView(workspace: workspace))
            window.contentView = host
            host.frame = frame
            host.layoutSubtreeIfNeeded()
            await Task.yield()
            host.layoutSubtreeIfNeeded()
            #expect(host.fittingSize.width <= frame.width && host.fittingSize.height <= frame.height)
            if let directory = ProcessInfo.processInfo.environment["SLUG_SETTINGS_QA_DIRECTORY"] {
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let image = try #require(bitmap.representation(using: .png, properties: [:]))
                try image.write(to: URL(fileURLWithPath: directory).appendingPathComponent(appearance.rawValue + ".png"))
            }
        }
    }

    @Test func stopNamesTheSpecificActionAndKeepsTheSameTargetWhileStopping() {
        for name in ["Copy Folders", "Move Folders", "Duplicate Folder", "Undo", "Redo"] {
            var job = JobStatus(id: UUID(), workflow: .application, phase: .running, titleOverride: name)
            #expect(job.stopLabel == "Stop " + name)
            job.phase = .stopping
            #expect(job.stopLabel == "Stop " + name)
        }
        let export = JobStatus(id: UUID(), workflow: .export, phase: .running)
        #expect(export.stopLabel == "Stop Export")
    }

    @Test func stoppingDropDoesNotCancelIndependentUndoOrPrint() async throws {
        let (workspace, root) = makeWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let drop = JobStatus(id: UUID(), workflow: .application, phase: .preparing)
        workspace.transferWorkflow.enqueueFileJob(drop) { try? await Task.sleep(for: .seconds(3)) }
        workspace.reviewUndoTask = Task { try? await Task.sleep(for: .seconds(3)) }
        workspace.printTask = Task { try? await Task.sleep(for: .seconds(3)) }
        defer { workspace.reviewUndoTask?.cancel(); workspace.printTask?.cancel() }
        workspace.stopJob(drop)
        #expect(workspace.dropTransferTask?.isCancelled == true)
        #expect(workspace.reviewUndoTask?.isCancelled == false)
        #expect(workspace.printTask?.isCancelled == false)
        #expect(workspace.dropJobStatus?.phase == .stopping)
    }

    @Test func oldPreferencesUseTheNewDefaultWithoutLosingExistingChoices() throws {
        let old = Data(#"{"autoAdvance":false,"thumbnailSize":141,"showInspector":true,"preferPairedJPEG":false}"#.utf8)
        var preferences = try JSONDecoder().decode(ReviewPreferences.self, from: old)
        #expect(preferences.metadataWriteMode == .sidecarAndJPEG)
        #expect(preferences.thumbnailSize == 141)
        #expect(preferences.showInspector)

        preferences.embedInRAWs = true
        #expect(preferences.metadataWriteMode == .sidecarRAWAndJPEG)
        preferences.embedInDevelopedImages = false
        #expect(preferences.metadataWriteMode == .sidecarAndRAW)
        preferences.embedInRAWs = false
        #expect(preferences.metadataWriteMode == .sidecar)
        preferences.embedInDevelopedImages = true
        #expect(preferences.metadataWriteMode == .sidecarAndJPEG)
    }

    @Test(arguments: MetadataWritePolicy.allCases)
    func destinationTogglesProtectTheLastRequestedSaveLocation(_ policy: MetadataWritePolicy) {
        let keys: [WritableKeyPath<ReviewPreferences, Bool>] = [\.writeXMPSidecars, \.embedInRAWs, \.embedInDevelopedImages]
        var preferences = ReviewPreferences()
        for key in keys {
            preferences.metadataWriteMode = policy
            let canChange = keys.contains { $0 != key && preferences[keyPath: $0] }
            #expect(preferences.canToggleDestination(key) == canChange)
            preferences[keyPath: key].toggle()
            #expect((preferences.metadataWriteMode != policy) == canChange)
        }
    }

    @Test(arguments: MetadataWritePolicy.allCases)
    func explicitlySavedMetadataPolicySurvivesUpgrade(_ policy: MetadataWritePolicy) throws {
        let saved = Data("""
            {"autoAdvance":false,"thumbnailSize":141,"showInspector":true,"preferPairedJPEG":false,
             "metadataWritePreference":"\(policy.rawValue)"}
            """.utf8)
        let decoded = try JSONDecoder().decode(ReviewPreferences.self, from: saved)
        #expect(decoded.metadataWriteMode == policy)
        let restored = try JSONDecoder().decode(ReviewPreferences.self, from: JSONEncoder().encode(decoded))
        #expect(restored.metadataWriteMode == policy)
        #expect(!restored.autoAdvance && !restored.preferPairedJPEG)
    }

    @Test func overlappingMetadataAndExportKeepTheirOwnStopTargets() async throws {
        let (workspace, root) = makeWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let exportID = UUID()
        let embeddingID = UUID()
        workspace.exports.activity = .preparing(exportID, completed: 2, total: 8)
        let progress = MetadataEmbeddingProgress(
            jobID: embeddingID, format: .jpeg, destination: root.path, total: 4
        )
        let first = UUID()
        let (stream, gate) = AsyncStream<Void>.makeStream()
        let saving = workspace.enqueueMetadata(.save(first, .sidecar), captures: []) { _ in
            for await _ in stream { break }
        }
        let embedding = workspace.enqueueMetadata(.embed(progress), captures: []) { _ in }
        try await waitForJobProgress(workspace, [first, embeddingID])

        let statuses = workspace.displayedJobStatuses
        #expect(statuses.map(\.id) == [exportID, first, embeddingID])
        #expect(statuses.map(\.canStop) == [true, false, true])
        #expect(statuses.map(\.isQueued) == [false, false, true])
        workspace.stopJob(try #require(statuses.last))
        #expect(progress.stopRequested)
        #expect(workspace.exports.activity == .preparing(exportID, completed: 2, total: 8))

        gate.finish()
        await saving.value
        await embedding.value
        let successorID = UUID()
        workspace.exports.activity = .sending(successorID, stopRequested: false)
        await workspace.exports.stop(jobID: exportID)
        #expect(workspace.exports.activity == .sending(successorID, stopRequested: false))
        await workspace.historyTask?.value
    }

    @Test func completedMetadataJobsReleaseTheirTargetsWhileTheQueueIsBusy() async {
        let (workspace, root) = makeWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = workspace.enqueueMetadata(.save(UUID(), .sidecar), captures: []) { _ in }
        weak var released: PendingMetadataEdit?
        released = workspace.metadataSaves.acceptedEdits.first
        let (stream, gate) = AsyncStream<Void>.makeStream()
        let later = workspace.enqueueMetadata(.save(UUID(), .sidecar), captures: []) { _ in
            for await _ in stream { break }
        }
        await first.value
        #expect(released == nil)
        #expect(workspace.metadataSaves.acceptedEdits.count == 1)
        gate.finish()
        await later.value
    }

    @Test func quickMetadataSuccessDoesNotFlashAndSlowEditsKeepTheirQueuePositions() async throws {
        let (workspace, root) = makeWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        workspace.monitorJobActivity()
        let quick = UUID()
        let task = workspace.enqueueMetadata(.save(quick, .sidecar), captures: []) { _ in }
        #expect(workspace.displayedJobStatuses.isEmpty)
        await task.value
        #expect(workspace.displayedJobStatuses.isEmpty)
        #expect(!workspace.jobActivityClock.visibleIDs.contains(quick))

        let first = UUID(), second = UUID()
        let (stream, gate) = AsyncStream<Void>.makeStream()
        var order: [UUID] = []
        workspace.enqueueMetadata(.save(first, .sidecar), captures: []) { _ in
            for await _ in stream { break }
            order.append(first)
        }
        let later = workspace.enqueueMetadata(.save(second, .sidecar), captures: []) { _ in order.append(second) }
        try await waitForJobProgress(workspace, [first, second])
        #expect(order.isEmpty)
        #expect(workspace.displayedJobStatuses.map(\.id) == [first, second])
        #expect(workspace.displayedJobStatuses.map(\.isQueued) == [false, true])
        gate.finish()
        await later.value
        #expect(order == [first, second])
        #expect(workspace.displayedJobStatuses.isEmpty)
        workspace.reportMetadataSaveIssue("Outside edit", at: root)
        #expect(workspace.displayedJobStatus?.phase == .needsAttention)
    }

    @Test func footerTracksActiveProgressSeparatelyFromCompletedJobs() async throws {
        let (workspace, root) = makeWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let progressChanged = OSAllocatedUnfairLock(initialState: false)
        let issuesChanged = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking { _ = workspace.footerProgress } onChange: {
            progressChanged.withLock { $0 = true }
        }
        withObservationTracking {
            _ = workspace.reviewActivity.issueCount
            _ = workspace.reviewActivity.issues
        } onChange: {
            issuesChanged.withLock { $0 = true }
        }

        let success = JobStatus(id: UUID(), workflow: .copyPhotos, phase: .done)
        workspace.showJobOutcome(success)
        #expect(workspace.displayedJobStatus == success)
        workspace.dismissJobOutcome(success.id)
        #expect(!issuesChanged.withLock { $0 })

        workspace.showJobOutcome(JobStatus(id: UUID(), workflow: .export, phase: .failed))
        #expect(issuesChanged.withLock { $0 })
        #expect(!progressChanged.withLock { $0 })
        let active = JobStatus(id: UUID(), workflow: .saveMetadata, phase: .running)
        workspace.dropJobStatus = active
        #expect(progressChanged.withLock { $0 })
        #expect(workspace.footerProgress == nil)
        try await waitForJobProgress(workspace, [active.id])
        #expect(workspace.footerProgress == active)
        await workspace.jobLog.flush()
    }

    @Test func issueCountIgnoresReplacementsAndAcknowledgmentOnlyCoversDisplayedOccurrences() {
        let job = JobStatus(id: UUID(), workflow: .captureOneCatalog, phase: .awaitingVerification)
        let activity = ReviewActivityState(restored: [job])
        let restored = activity.issues
        #expect(restored.map(\.id) == [job.id])
        let countChanged = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking { _ = activity.issueCount } onChange: {
            countChanged.withLock { $0 = true }
        }

        let event = JobLogEvent(jobID: job.id, workflow: job.workflow, severity: .warning,
                                step: job.phase.title, message: "Verify again.", attention: .untilJobCompletes)
        activity.show(job, event: event)
        #expect(activity.issues.map(\.id) == [event.id])
        let detailsChanged = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking { _ = activity.issues } onChange: {
            detailsChanged.withLock { $0 = true }
        }
        // The log catches up with the immediate warning without changing the displayed group.
        activity.apply(.init(occurrences: [event], storageError: nil))
        activity.acknowledge(restored)
        #expect(!detailsChanged.withLock { $0 })
        let displayed = activity.issues
        let repeated = JobLogEvent(jobID: job.id, workflow: job.workflow, severity: .warning,
                                   step: event.step, message: event.message, attention: .untilJobCompletes)
        activity.apply(.init(occurrences: [repeated, event], storageError: nil))
        #expect(detailsChanged.withLock { $0 })
        #expect(activity.issues.first?.occurrenceIDs == [repeated.id, event.id])
        activity.acknowledge(displayed)
        #expect(activity.issues.first?.occurrenceIDs == [repeated.id])
        #expect(!countChanged.withLock { $0 })
        activity.acknowledge(activity.issues)
        #expect(countChanged.withLock { $0 })
        #expect(activity.issueCount == 0)
    }

    @Test func releasingActivityStopsMonitoringAndCancelsPendingExpirations() async throws {
        let root = testTemporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let log = JobLog(fileURL: root.appending(path: "Jobs.log"))
        weak var released: ReviewActivityState?
        let expiration: Task<Void, Never>
        do {
            let activity = ReviewActivityState()
            released = activity
            activity.monitor(log)
            log.record(.init(jobID: nil, workflow: .application, severity: .error, step: "Read", message: "Offline"))
            await log.flush()
            let deadline = ContinuousClock.now + .seconds(2)
            while activity.issueCount == 0 && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            try #require(activity.issues.first?.event.message == "Offline")
            let success = JobStatus(id: UUID(), workflow: .copyPhotos, phase: .done)
            activity.show(success, event: .init(jobID: success.id, workflow: success.workflow, step: "Done", message: "Copied"))
            expiration = try #require(activity.expirations[success.id])
        }
        #expect(released == nil)
        #expect(expiration.isCancelled)
    }

    @Test(arguments: [JobLogWorkflow.saveMetadata, .batchMetadata, .embedMetadata])
    func verifiedMetadataIsSilentAndCannotDismissAnotherFailure(_ workflow: JobLogWorkflow) async {
        let (workspace, root) = makeWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let failure = JobStatus(id: UUID(), workflow: workflow, phase: .needsAttention, message: "Outside edit")
        let success = JobStatus(id: UUID(), workflow: workflow, phase: .done, message: "Verified")
        workspace.showJobOutcome(failure)
        workspace.showJobOutcome(success)
        #expect(workspace.displayedJobStatuses == [failure])
        #expect(workspace.reviewActivity.expirations[success.id] == nil)
        let log = await workspace.jobLog.snapshot(matching: .init(jobID: success.id))
        #expect(log.entries.map(\.message) == ["Verified"])
        #expect(log.entries.first?.step == "Done")
    }

    @Test func unrelatedSuccessExpiresWithoutDismissingAnUnresolvedJob() async {
        let (workspace, root) = makeWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let ingest = JobStatus(id: UUID(), workflow: .ingest, phase: .needsAttention, message: "Reconnect the backup.")
        let export = JobStatus(id: UUID(), workflow: .export, phase: .failed)
        let copy = JobStatus(id: UUID(), workflow: .copyPhotos, phase: .done)
        workspace.showJobOutcome(ingest)
        workspace.showJobOutcome(export)
        workspace.showJobOutcome(copy)
        #expect(workspace.displayedJobStatuses == [copy, export, ingest])

        await workspace.reviewActivity.expirations[copy.id]?.value
        #expect(workspace.displayedJobStatuses == [export, ingest])
        workspace.showJobOutcome(JobStatus(id: export.id, workflow: .export, phase: .done))
        #expect(workspace.displayedJobStatuses.map(\.id) == [export.id, ingest.id])
        let supersededExpiry = workspace.reviewActivity.expirations[export.id]
        let updatedExport = JobStatus(id: export.id, workflow: .export, phase: .failed, message: "Receipt changed.")
        workspace.showJobOutcome(updatedExport)
        await supersededExpiry?.value
        #expect(workspace.displayedJobStatuses == [updatedExport, ingest])
        workspace.dismissJobOutcome(ingest.id)
        #expect(workspace.displayedJobStatuses.map(\.id) == [export.id])
        workspace.dismissJobOutcome(export.id)
        #expect(workspace.displayedJobStatuses.isEmpty)
        await workspace.historyTask?.value
    }

    @Test func acknowledgmentSurvivesRelaunchAndOnlyClosesTheDisplayedJob() throws {
        let suite = testDefaultsDomain("StatusTests.\(UUID())")
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let activity = ReviewActivityState(defaults: preferences)
        var alerts = 0
        var chimes = 0
        activity.failureSound = { alerts += 1 }
        activity.ingestChime = { chimes += 1 }
        let jobs = (0..<2).map { _ in JobStatus(id: UUID(), workflow: .ingest, phase: .failed) }
        let errors = jobs.map { JobLogEvent(jobID: $0.id, workflow: .ingest, severity: .error,
                                            step: "Write", message: "Disk full", affectedPath: "/Backup/A.jpg") }
        for (status, event) in zip(jobs, errors) {
            activity.show(status, event: event)
            activity.show(status, event: event)
        }
        #expect(alerts == 2)
        let snapshot = JobLogFooterSummary(occurrences: errors, storageError: nil)
        activity.apply(snapshot)
        #expect(activity.issueCount == 2)
        let first = try #require(activity.issues.first)
        activity.acknowledge([first])
        let reopened = ReviewActivityState(defaults: preferences)
        reopened.failureSound = { alerts += 1 }
        reopened.apply(snapshot)
        #expect(reopened.issueCount == 1)
        #expect(reopened.issues.first?.id != first.id)
        #expect(alerts == 2)
        let done = JobStatus(id: UUID(), workflow: .ingest, phase: .done, progress: .init(completed: 440, total: 440))
        let event = JobLogEvent(jobID: done.id, workflow: .ingest, step: "Done", message: "Verified")
        activity.show(done, event: event)
        activity.show(done, event: event)
        #expect(chimes == 1)
    }

    private func makeWorkspace() -> (Workspace, URL) {
        let root = testTemporaryDirectory.appending(path: UUID().uuidString)
        return (testWorkspace(supportDirectory: root), root)
    }
}

extension Workspace {
    var metadataEmbeddingProgress: MetadataEmbeddingProgress? {
        for edit in metadataSaves.acceptedEdits {
            if case let .embed(progress) = edit.operation { return progress }
        }
        return nil
    }
}

// Queue barriers for tests which pause an accepted command without writing a photo.
extension Workspace {
    @discardableResult
    func enqueueMetadata(
        _ operation: PendingMetadataEdit.Operation, captures: [PhotoCapture],
        perform: @escaping @MainActor ([PhotoCapture]) async -> Void
    ) -> Task<Void, Never> {
        let edit = PendingMetadataEdit(operation, captures: captures)
        let jobID = operation.id
        let policy = edit.policy
        return registerMetadataWork(edit) { hooks in
            metadataSaves.worker.enqueue(
                id: jobID,
                captures: captures,
                writesImage: { image, capture in policy.requestsProjection(of: image, in: capture) },
                execute: { (photos, _: Void?, _, _) in
                    await perform(photos)
                    return MetadataBatch.Result(jobID: jobID, outcomes: [])
                },
                failedPreparation: { error, photos in
                    MetadataBatch.Result.rejected(error, jobID: jobID, captures: photos, policy: policy)
                },
                stoppedWhileQueued: { photos in
                    MetadataBatch.Result.rejected(CancellationError(), jobID: jobID, captures: photos, policy: policy)
                },
                hooks: hooks
            )
        }
    }
}
