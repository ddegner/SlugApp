import Dispatch
import Foundation
import FrameReviewCore
import os
import Testing
@testable import FrameReviewApp

@MainActor
struct AutoIngestWorkflowTests {
    @Test func aDifferentVolumeAtTheSameMountPathCreatesNoJobOrOutput() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        _ = try fixture.write("Frame.JPG", contents: "not the registered card")
        let rule = try fixture.rule()
        let probe = Probe()
        let workspace = try fixture.workspace(observedUUID: UUID().uuidString, probe: probe)
        workspace.saveAutoIngestRule(rule)
        await workspace.writeTask?.value
        await readyHistory(in: workspace)

        workspace.queueAutoIngestMount(at: fixture.mount)
        await settle(workspace)

        let operations = try #require(workspace.operations)
        #expect(probe.openedRules.isEmpty)
        #expect(probe.revalidatedRules.isEmpty)
        #expect(try await operations.jobs().isEmpty)
        #expect(await workspace.jobLog.snapshot().entries.isEmpty)
        try fixture.expectNoOutput()
    }

    @Test func anUnavailableDestinationPausesTheRuleUntilItIsExplicitlyReenabled() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let source = try fixture.write("Frame.JPG", contents: "source")
        let rule = try fixture.rule()
        let probe = Probe()
        probe.openError = AutoIngestFolderOpenError(path: fixture.destination.path, reason: "The file doesn’t exist.")
        let workspace = try fixture.workspace(observedUUID: rule.sourceVolumeUUID, probe: probe)
        workspace.saveAutoIngestRule(rule)
        await workspace.writeTask?.value
        await readyHistory(in: workspace)
        let operations = try #require(workspace.operations)

        workspace.queueAutoIngestMount(at: fixture.mount)
        workspace.queueAutoIngestMount(at: fixture.mount)
        await settle(workspace)
        let failure = try #require(workspace.displayedJobStatus)
        #expect(failure.workflow == .autoIngest)
        #expect(failure.phase == .failed)
        #expect(failure.message?.contains("Test Card") == true)
        #expect(failure.message?.contains("Couldn’t open the approved folder “Output”.") == true)
        let destinationPath = fixture.destination.path
        #expect(failure.destination == destinationPath)
        #expect(!failure.canStop)
        #expect(try await operations.jobs().isEmpty)
        try fixture.expectNoOutput()

        workspace.openJobLog(jobID: failure.id)
        #expect(workspace.jobLogRequest.jobID == failure.id)
        let reopenedLog = JobLog(fileURL: fixture.support.appending(path: "Jobs.log"))
        let focused = await reopenedLog.snapshot(matching: .init(jobID: failure.id, errorsOnly: true))
        #expect(focused.entries.map(\.message) == [failure.message])
        #expect(focused.entries.map(\.affectedPath) == [destinationPath])
        #expect(try await workspace.readTransferRecovery(jobID: failure.id) == nil)

        workspace.queueAutoIngestMount(at: fixture.mount)
        await settle(workspace)
        #expect(probe.openedRules == [rule.id])
        #expect(await workspace.jobLog.snapshot().entries.count == 1)

        workspace.removeAutoIngestMount(at: fixture.mount)
        workspace.queueAutoIngestMount(at: fixture.mount)
        await settle(workspace)
        #expect(workspace.saved.autoIngestRules?.first?.pause?.attemptID == failure.id)
        #expect(workspace.displayedJobStatus?.id == failure.id)
        #expect(probe.openedRules == [rule.id])
        #expect(await workspace.jobLog.snapshot().entries.count == 1)

        probe.openError = nil
        await workspace.reenablePausedAutoIngestRule(rule.id)?.value
        #expect(workspace.autoIngestTask == nil)
        workspace.removeAutoIngestMount(at: fixture.mount)
        workspace.queueAutoIngestMount(at: fixture.mount)
        await settle(workspace)
        let accepted = try #require(try await operations.jobs().first)
        #expect(accepted.isComplete)
        #expect(accepted.autoIngestRuleID == rule.id)
        #expect(try Data(contentsOf: fixture.output("Frame.JPG")) == Data(contentsOf: source))
        #expect(workspace.displayedJobStatus?.id == accepted.id)
        #expect(workspace.displayedJobStatus?.phase == .done)
        let acceptedEntries = await workspace.jobLog.snapshot(matching: .init(jobID: accepted.id)).entries
        #expect(acceptedEntries.contains { $0.workflow == .autoIngest && $0.step == "Start" })
        #expect(acceptedEntries.contains { $0.workflow == .autoIngest && $0.step == "Done" })
    }

    @Test func sourceChangedDuringConfirmationReportsAnUnjournaledFailure() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let source = try fixture.write("Frame.JPG", contents: "original")
        let rule = try fixture.rule()
        let probe = Probe()
        probe.afterRevalidation = { try Data("a different source revision".utf8).write(to: source, options: .atomic) }
        let workspace = try fixture.workspace(observedUUID: rule.sourceVolumeUUID, probe: probe)
        workspace.saveAutoIngestRule(rule)
        await workspace.writeTask?.value
        await readyHistory(in: workspace)

        workspace.queueAutoIngestMount(at: fixture.mount)
        await settle(workspace)
        let failure = try #require(workspace.displayedJobStatus)
        #expect(failure.workflow == .autoIngest)
        #expect(failure.phase == .failed)
        #expect(failure.message?.contains("changed") == true)
        #expect(await workspace.jobLog.snapshot(matching: .init(jobID: failure.id, errorsOnly: true)).entries.count == 1)
        let operations = try #require(workspace.operations)
        #expect(try await operations.jobs().isEmpty)
        try fixture.expectNoOutput()
    }

    @Test func failedReenableCheckpointLeavesTheRulePaused() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        var rule = try fixture.rule()
        rule.pause = AutoIngestPause(attemptID: UUID(), reason: "Previous attempt failed.")
        let probe = Probe()
        let workspace = try fixture.workspace(observedUUID: rule.sourceVolumeUUID, probe: probe)
        workspace.saveAutoIngestRule(rule)
        await workspace.writeTask?.value
        await readyHistory(in: workspace)

        let stateFile = WorkspaceStateFile(url: fixture.support.appending(path: "Workspace.json"), name: "workspace state")
        let original = try Data(contentsOf: stateFile.url)
        let held = fixture.support.appending(path: "Held Workspace Backup.json")
        try FileManager.default.moveItem(at: stateFile.backupURL, to: held)
        try FileManager.default.createDirectory(at: stateFile.backupURL, withIntermediateDirectories: false)

        await workspace.reenablePausedAutoIngestRule(rule.id)?.value
        #expect(workspace.saved.autoIngestRules?.first?.pause == rule.pause)
        #expect(workspace.autoIngestStatus?.contains("still paused") == true)
        #expect(try Data(contentsOf: stateFile.url) == original)

        workspace.queueAutoIngestMount(at: fixture.mount)
        await settle(workspace)
        #expect(probe.openedRules.isEmpty)
        try fixture.expectNoOutput()
    }

    @Test func theCardWaitsForManualIngestAndOnlyChecksOnceUntilItRemounts() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let firstSource = try fixture.write("Frame.JPG", contents: "first capture")
        let rule = try fixture.rule()
        let probe = Probe()
        let workspace = try fixture.workspace(observedUUID: rule.sourceVolumeUUID, probe: probe)
        workspace.saveAutoIngestRule(rule)
        await workspace.writeTask?.value
        await readyHistory(in: workspace)

        let manual = TransferDraft(purpose: .ingest, prefix: "")
        workspace.dialog = manual
        workspace.queueAutoIngestMount(at: fixture.mount)
        workspace.queueAutoIngestMount(at: fixture.mount)
        let operations = try #require(workspace.operations)
        #expect(workspace.autoIngestTask == nil)
        #expect(workspace.dialog === manual)
        #expect(probe.openedRules.isEmpty)
        #expect(try await operations.jobs().isEmpty)
        try fixture.expectNoOutput()

        workspace.dialog = nil
        await settle(workspace)
        let firstJob = try #require(try await operations.jobs().first)
        #expect(firstJob.isComplete)
        #expect(firstJob.autoIngestRuleID == rule.id)
        #expect(firstJob.items.count == 1)
        #expect(probe.openedRules == [rule.id])
        let firstOutput = fixture.output("Frame.JPG")
        #expect(try Data(contentsOf: firstOutput) == Data(contentsOf: firstSource))

        workspace.queueAutoIngestMount(at: fixture.mount)
        await settle(workspace)
        #expect(probe.openedRules == [rule.id])
        #expect(try await operations.jobs().map(\.id) == [firstJob.id])

        workspace.removeAutoIngestMount(at: fixture.mount)
        workspace.queueAutoIngestMount(at: fixture.mount)
        await settle(workspace)
        #expect(probe.openedRules == [rule.id, rule.id])
        #expect(workspace.autoIngestStatus?.contains("already have verified copies") == true)
        #expect(try await operations.jobs().map(\.id) == [firstJob.id])
        #expect(await workspace.jobLog.snapshot(matching: .init(errorsOnly: true)).entries.isEmpty)

        let nextSource = try fixture.write("Next.JPG", contents: "new capture")
        workspace.removeAutoIngestMount(at: fixture.mount)
        workspace.queueAutoIngestMount(at: fixture.mount)
        await settle(workspace)
        let jobs = try await operations.jobs()
        let nextJob = try #require(jobs.first { $0.id != firstJob.id })
        #expect(jobs.count == 2)
        #expect(nextJob.isComplete)
        #expect(nextJob.items.map(\.destination.lastPathComponent) == ["Next.JPG"])
        #expect(try Data(contentsOf: fixture.output("Next.JPG")) == Data(contentsOf: nextSource))
        #expect(try Data(contentsOf: firstOutput) == Data(contentsOf: firstSource))
    }

    @Test func quitLeavesLateDiscoveryAndNewMountsQueuedWithoutStartingAutoIngest() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        _ = try fixture.write("Frame.JPG", contents: "registered card")
        let secondMountFolder = fixture.root.appending(path: "Second Mount", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: secondMountFolder, withIntermediateDirectories: false)
        let secondMount = secondMountFolder.standardizedFileURL
        let rule = try fixture.rule()
        let probe = Probe()
        let calls = OSAllocatedUnfairLock(initialState: [URL]())
        let didReturnFromRead = OSAllocatedUnfairLock(initialState: false)
        let releaseRead = DispatchSemaphore(value: 0)
        let workspace = try fixture.workspace(observedUUID: rule.sourceVolumeUUID, probe: probe, readMount: { url in
            calls.withLock { $0.append(url) }
            defer { didReturnFromRead.withLock { $0 = true } }
            guard releaseRead.wait(timeout: .now() + .seconds(15)) == .success else { return nil }
            return AutoIngestMount(url: url, volumeUUID: rule.sourceVolumeUUID)
        })
        defer { releaseRead.signal() }
        workspace.saveAutoIngestRule(rule)
        await workspace.writeTask?.value
        await readyHistory(in: workspace)

        let firstMount = fixture.mount.standardizedFileURL
        workspace.queueAutoIngestMount(at: firstMount)
        let discovery = try #require(workspace.autoIngestTask)
        let discoveryDeadline = ContinuousClock.now + .seconds(5)
        while calls.withLock({ $0.isEmpty }), ContinuousClock.now < discoveryDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(calls.withLock { $0 == [firstMount] })

        let quit = workspace.prepareToQuit {
            Issue.record("Mount discovery alone should not require a transfer stop confirmation.")
            return false
        }
        workspace.queueAutoIngestMount(at: secondMount)
        #expect(await quit.value)
        #expect(!didReturnFromRead.withLock { $0 })
        #expect(workspace.queuedAutoIngestMounts == [secondMount])

        releaseRead.signal()
        await discovery.value

        let operations = try #require(workspace.operations)
        #expect(workspace.isQuitting)
        #expect(workspace.autoIngestTask == nil)
        #expect(workspace.transferCommitTask == nil)
        #expect(workspace.transferTask == nil)
        #expect(workspace.queuedAutoIngestMounts == [firstMount, secondMount])
        #expect(calls.withLock { $0 == [firstMount] })
        #expect(probe.openedRules.isEmpty)
        #expect(try await operations.jobs().isEmpty)
        try fixture.expectNoOutput()
    }

    @Test func remountAfterRelaunchStaysPausedAndAManualIngestUsesAFreshJob() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let firstSource = try fixture.write("First.JPG", contents: "already copied")
        let secondSource = try fixture.write("Second.JPG", contents: "waiting to copy")
        let firstBytes = try Data(contentsOf: firstSource)
        let secondBytes = try Data(contentsOf: secondSource)
        let rule = try fixture.rule()
        let initial = try fixture.workspace(observedUUID: rule.sourceVolumeUUID, probe: Probe(), transferFault: { item, point in
            guard item.source.lastPathComponent == "Second.JPG", case .beforePublish = point else { return }
            throw NSError(domain: "AutoIngestWorkflowTests", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Simulated card removal before publication."
            ])
        })
        initial.saveAutoIngestRule(rule)
        await initial.writeTask?.value
        await readyHistory(in: initial)
        initial.queueAutoIngestMount(at: fixture.mount)
        await settle(initial)

        let operations = try #require(initial.operations)
        let interrupted = try #require(try await operations.jobs().first)
        #expect(!interrupted.isComplete)
        #expect(interrupted.autoIngestRuleID == rule.id)
        #expect(interrupted.completedCount == 1)
        #expect(try Data(contentsOf: fixture.output("First.JPG")) == firstBytes)
        #expect(!FileManager.default.fileExists(atPath: fixture.output("Second.JPG").path))
        #expect(initial.displayedJobStatus?.id == interrupted.id)
        #expect(initial.displayedJobStatus?.workflow == .autoIngest)
        #expect(initial.displayedJobStatus?.phase == .failed)
        #expect(initial.saved.autoIngestRules?.first?.pause?.jobID == interrupted.id)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.output("First.JPG").deletingLastPathComponent().path)
            == ["First.JPG"])

        let thirdSource = try fixture.write("Third.JPG", contents: "added after the failed ingest")
        let thirdBytes = try Data(contentsOf: thirdSource)

        let probe = Probe()
        let reopened = try fixture.workspace(observedUUID: rule.sourceVolumeUUID, probe: probe)
        #expect(reopened.saved.autoIngestRules?.first?.pause?.jobID == interrupted.id)
        await readyHistory(in: reopened)
        reopened.queueAutoIngestMount(at: fixture.mount)
        await settle(reopened)

        let reopenedOperations = try #require(reopened.operations)
        #expect(try await reopenedOperations.jobs().map(\.id) == [interrupted.id])
        #expect(probe.openedRules.isEmpty)
        #expect(probe.revalidatedRules.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: fixture.output("Third.JPG").path))

        reopened.beginIngest()
        let draft = try #require(reopened.dialog)
        draft.primary = FolderLease(fixture.destination)
        draft.ingestOptions = IngestOptions(jobFolderPattern: "Manual Retry")
        reopened.addIngestFolders([FolderLease(fixture.source)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }
        await (try #require(reopened.previewTransfer(draft))).value
        await (try #require(reopened.commitTransfer(draft))).value
        await settle(reopened)

        let jobs = try await reopenedOperations.jobs()
        let previous = try #require(jobs.first { $0.id == interrupted.id })
        let fresh = try #require(jobs.first { $0.id != interrupted.id })
        #expect(jobs.count == 2)
        #expect(previous.items.map(\.status) == interrupted.items.map(\.status))
        #expect(previous.items.map(\.error) == interrupted.items.map(\.error))
        #expect(!previous.isComplete)
        #expect(fresh.isComplete)
        #expect(fresh.autoIngestRuleID == nil)
        #expect(reopened.saved.autoIngestRules?.first?.pause?.jobID == interrupted.id)
        #expect(fresh.items.map { $0.source.resolvingSymlinksInPath().path } == [firstSource, secondSource, thirdSource]
            .map { $0.resolvingSymlinksInPath().path })
        #expect(try Data(contentsOf: fixture.output("First.JPG")) == firstBytes)
        for item in fresh.items {
            #expect(item.destination.deletingLastPathComponent().lastPathComponent == "Manual Retry")
            #expect(try Data(contentsOf: item.destination) == Data(contentsOf: item.source))
        }
        #expect(try Data(contentsOf: firstSource) == firstBytes)
        #expect(try Data(contentsOf: secondSource) == secondBytes)
        #expect(try Data(contentsOf: thirdSource) == thirdBytes)

        let previousResult = try #require(try await reopened.readTransferRecovery(jobID: interrupted.id))
        #expect(!previousResult.canResume)
        #expect(previousResult.reconnectFolders.isEmpty)
        #expect(previousResult.unfinishedFiles.map { $0.source.resolvingSymlinksInPath().path } ==
            [secondSource.resolvingSymlinksInPath().path])
        let failedPath = try #require(previousResult.unfinishedFiles.first?.destination.path)
        let errors = await reopened.jobLog.snapshot(matching: .init(jobID: interrupted.id, errorsOnly: true)).entries
        #expect(errors.contains {
            $0.workflow == .autoIngest && $0.affectedPath == failedPath
                && $0.message.contains("Simulated card removal")
        })
    }

    @Test func aLegacyRuleWithAnIncompleteAttemptPausesBeforeOpeningTheCard() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let source = try fixture.write("Frame.JPG", contents: "original")
        let rule = try fixture.rule()
        let oldWorkspace = try fixture.workspace(observedUUID: rule.sourceVolumeUUID, probe: Probe())
        oldWorkspace.saved.autoIngestRules = [rule]
        oldWorkspace.saveWorkspace()
        await oldWorkspace.writeTask?.value

        let operations = try #require(oldWorkspace.operations)
        let preview = try await operations.previewIngest(
            groups: [IngestGroup(files: [source], relativeDirectory: ["Delivery"], sourceRoot: fixture.source)],
            primary: fixture.destination
        )
        let interrupted = try await operations.confirmIngest(preview, autoIngestRuleID: rule.id)
        let probe = Probe()
        let upgraded = try fixture.workspace(observedUUID: rule.sourceVolumeUUID, probe: probe)
        await readyHistory(in: upgraded)
        upgraded.queueAutoIngestMount(at: fixture.mount)
        await settle(upgraded)

        #expect(upgraded.saved.autoIngestRules?.first?.pause?.jobID == interrupted.id)
        #expect(upgraded.displayedJobStatus?.id == interrupted.id)
        #expect(upgraded.displayedJobStatus?.phase == .failed)
        #expect(probe.openedRules.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: fixture.output("Frame.JPG").path))
        #expect(try await operations.job(id: interrupted.id)?.items.map(\.status) == [.pending])
    }

    @Test(arguments: [false, true])
    func queuedCardWaitsForTheRefreshedTransferHistory(_ previousJobFinished: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let first = try fixture.write("First.JPG", contents: "the prior transfer's source")
        let rule = try fixture.rule()
        let workspace = try fixture.workspace(observedUUID: rule.sourceVolumeUUID, probe: Probe())
        workspace.saveAutoIngestRule(rule)
        await workspace.writeTask?.value
        let operations = try #require(workspace.operations)
        let preview = try await operations.previewIngest(
            groups: [IngestGroup(files: [first], relativeDirectory: ["Delivery"], sourceRoot: fixture.source)],
            primary: fixture.destination
        )
        if !previousJobFinished { await readyHistory(in: workspace) }
        let previous = try await operations.confirmIngest(preview, autoIngestRuleID: rule.id)
        if previousJobFinished {
            await readyHistory(in: workspace)
            #expect(workspace.transferReservations?[previous.id] == nil)
            workspace.currentJob = try await operations.run(jobID: previous.id)
            #expect(workspace.currentJob?.isComplete == true)
            _ = try fixture.write("Next.JPG", contents: "a new photo on the queued card")
        } else {
            #expect(workspace.transferReservations?.isEmpty == true)
            workspace.currentJob = previous
            workspace.transferReservations?[previous.id] = TransferReservation(job: previous)
        }

        // Hold the existing projection in place until the test explicitly starts the real refresh.
        workspace.runningTransfer = true
        workspace.queueAutoIngestMount(at: fixture.mount)
        let staleProjection = Task<Void, Never> { _ = try? await Task.sleep(for: .seconds(30)) }
        defer { staleProjection.cancel() }
        workspace.historyTask = staleProjection
        workspace.runningTransfer = false
        workspace.startQueuedAutoIngest()
        #expect(workspace.autoIngestTask == nil)
        #expect(workspace.queuedAutoIngestMounts == [fixture.mount.standardizedFileURL])
        await workspace.autoIngestTask?.value

        workspace.refreshHistory()
        await workspace.historyTask?.value
        await settle(workspace)

        let jobs = try await operations.jobs()
        let original = try #require(jobs.first { $0.id == previous.id })
        let newJob = try #require(jobs.first { $0.id != previous.id })
        #expect(jobs.count == 2)
        #expect(original.isComplete == previousJobFinished)
        #expect(newJob.isComplete)
        #expect(newJob.items.map(\.source.lastPathComponent) == [previousJobFinished ? "Next.JPG" : "First.JPG"])
        #expect(try Data(contentsOf: fixture.output("First.JPG")) == Data(contentsOf: first))
        if previousJobFinished {
            #expect(try Data(contentsOf: fixture.output("Next.JPG")) == Data("a new photo on the queued card".utf8))
        }
        let log = await workspace.jobLog.snapshot(matching: .init(workflow: .autoIngest, errorsOnly: true))
        #expect(log.entries.isEmpty)
    }

    @Test func autoIngestHoldsItsCheckedReservationsThroughDurableRegistration() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let photo = try fixture.write("Frame.JPG", contents: "auto ingest source")
        let holderSource = fixture.root.appending(path: "Journal Gate.JPG")
        let holderDestination = fixture.root.appending(path: "Journal Gate Output", directoryHint: .isDirectory)
        try Data("independent photo".utf8).write(to: holderSource)
        try FileManager.default.createDirectory(at: holderDestination, withIntermediateDirectories: false)
        let rule = try fixture.rule()
        let probe = Probe()
        let holderEntered = DispatchSemaphore(value: 0)
        let releaseHolder = DispatchSemaphore(value: 0)
        defer { releaseHolder.signal() }
        let workspace = try fixture.workspace(observedUUID: rule.sourceVolumeUUID, probe: probe, transferFault: { item, point in
            guard item.source.lastPathComponent == "Journal Gate.JPG", case .beforePublish = point else { return }
            holderEntered.signal()
            guard releaseHolder.wait(timeout: .now() + .seconds(15)) == .success else {
                throw FileOperationError.journal("The Auto Ingest registration test did not release the journal gate.")
            }
        })
        let operations = try #require(workspace.operations)
        let holder = try await operations.planCopy(groups: [[holderSource]], primary: holderDestination)
        let holding = OSAllocatedUnfairLock(initialState: Task<Bool, Never>?.none)
        probe.afterRevalidation = {
            let task = Task.detached { (try? await operations.run(jobID: holder.id).isComplete) ?? false }
            holding.withLock { $0 = task }
            guard holderEntered.wait(timeout: .now() + .seconds(5)) == .success else {
                throw FileOperationError.journal("The Auto Ingest registration test did not acquire the journal gate.")
            }
        }
        workspace.saveAutoIngestRule(rule)
        await workspace.writeTask?.value
        await readyHistory(in: workspace)

        workspace.queueAutoIngestMount(at: fixture.mount)
        let deadline = ContinuousClock.now + .seconds(8)
        while workspace.transferCommitTask == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(workspace.transferCommitTask != nil)
        #expect(!FileManager.default.fileExists(atPath: fixture.output("Frame.JPG").path))
        workspace.refreshHistory()
        let concurrentRefresh = workspace.historyTask
        #expect(concurrentRefresh == nil)
        if let concurrentRefresh {
            // Model the error response a spawned concurrent refresh could publish after admission.
            concurrentRefresh.cancel()
            workspace.historyTask = nil
            workspace.transferReservations = nil
        }
        releaseHolder.signal()
        let holderTask = try #require(holding.withLock { $0 })
        #expect(await holderTask.value)
        await settle(workspace)

        let autoJobs = try await operations.jobs().filter { $0.autoIngestRuleID == rule.id }
        #expect(autoJobs.count == 1)
        #expect(autoJobs.first?.isComplete == true)
        #expect(try Data(contentsOf: fixture.output("Frame.JPG")) == Data(contentsOf: photo))
        #expect(await workspace.jobLog.snapshot(matching: .init(errorsOnly: true)).entries.isEmpty)
    }

    @Test func anAutomaticRuleRestoresAndAppliesItsFrozenEditorialTemplate() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let source = try fixture.write("Frame.JPG", contents: "card photo")
        let template = CaptionTemplate(iptc: [.jobIdentifier: .set(.text("Night desk"))])
        let prototype = try fixture.rule()
        let first = try fixture.workspace(observedUUID: prototype.sourceVolumeUUID, probe: Probe())
        first.saved.template = CaptionTemplate(caption: "Current template")
        let named = try first.saveNamedCaptionTemplate(template, named: "Night")
        var options = prototype.options
        options.metadata = .saved
        options.captionTemplateID = named.id
        options.incremental = false
        let preset = IngestPreset(name: "Deliver", options: options)
        let frozen = try first.freezeAutoIngestPreset(preset)
        #expect(frozen.options.incremental)
        #expect(frozen.options.metadata == .job)
        #expect(frozen.options.captionTemplateID == nil)
        #expect(frozen.options.jobTemplate == template)
        let rule = try fixture.rule(options: frozen.options)
        first.saveAutoIngestRule(rule)
        try first.deleteNamedCaptionTemplate(named.id)
        #expect(throws: CaptionTemplateLibraryError.missing) { try first.freezeAutoIngestPreset(preset) }
        await first.writeTask?.value

        let restored = try fixture.workspace(observedUUID: rule.sourceVolumeUUID, probe: Probe())
        #expect(restored.saved.autoIngestRules?.first?.options.jobTemplate == template)
        await readyHistory(in: restored)
        restored.queueAutoIngestMount(at: fixture.mount)
        await settle(restored)

        let sidecar = try await XMPStore().read(fixture.output("Frame.xmp"))
        #expect(sidecar.metadata.iptc[.jobIdentifier] == .text("Night desk"))
        #expect(try Data(contentsOf: fixture.output("Frame.JPG")) == Data(contentsOf: source))
        #expect(!FileManager.default.fileExists(atPath: source.deletingPathExtension().appendingPathExtension("xmp").path))
    }

    @Test func anIncompleteJobOutsideTheApprovedDestinationDoesNotBlockANewAutoIngest() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let source = try fixture.write("Frame.JPG", contents: "source")
        let sourceBytes = try Data(contentsOf: source)
        let otherDestination = fixture.root.appending(path: "Other Output", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: otherDestination, withIntermediateDirectories: true)
        let rule = try fixture.rule()
        let workspace = try fixture.workspace(observedUUID: rule.sourceVolumeUUID, probe: Probe())
        workspace.saveAutoIngestRule(rule)
        await workspace.writeTask?.value

        let operations = try #require(workspace.operations)
        let preview = try await operations.previewIngest(
            groups: [IngestGroup(files: [source], sourceRoot: fixture.source)],
            primary: otherDestination
        )
        let pending = try await operations.confirmIngest(preview, autoIngestRuleID: rule.id)
        await readyHistory(in: workspace)
        workspace.queueAutoIngestMount(at: fixture.mount)
        await settle(workspace)

        let jobs = try await operations.jobs()
        let previous = try #require(jobs.first { $0.id == pending.id })
        let fresh = try #require(jobs.first { $0.id != pending.id })
        #expect(jobs.count == 2)
        #expect(previous.items.map(\.status) == pending.items.map(\.status))
        #expect(previous.completedCount == 0)
        #expect(fresh.isComplete)
        #expect(workspace.displayedJobStatus?.id == fresh.id)
        #expect(workspace.displayedJobStatus?.workflow == .autoIngest)
        #expect(workspace.displayedJobStatus?.phase == .done)
        #expect(try await workspace.readTransferRecovery(jobID: pending.id)?.canResume == false)
        #expect(await workspace.jobLog.snapshot(matching: .init(errorsOnly: true)).entries.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: otherDestination.appending(path: "Frame.JPG").path))
        #expect(try Data(contentsOf: fixture.output("Frame.JPG")) == sourceBytes)
        #expect(try Data(contentsOf: source) == sourceBytes)
    }

    private func readyHistory(in workspace: Workspace) async {
        workspace.refreshHistory()
        await workspace.historyTask?.value
    }

    private func settle(_ workspace: Workspace) async {
        await workspace.autoIngestTask?.value
        await workspace.transferTask?.value
        await workspace.historyTask?.value
        await workspace.writeTask?.value
        await workspace.jobLog.flush()
    }

    @MainActor
    private final class Probe {
        var openedRules: [UUID] = []
        var revalidatedRules: [UUID] = []
        var openError: AutoIngestFolderOpenError?
        var afterRevalidation: (() throws -> Void)?
    }

    private struct Fixture {
        let root: URL
        let mount: URL
        let source: URL
        let destination: URL
        let support: URL
        let preferences: String

        init() throws {
            let id = UUID().uuidString
            root = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
                .appending(path: "frame-review-auto-workflow-" + id, directoryHint: .isDirectory)
            mount = root.appending(path: "Registered Card", directoryHint: .isDirectory)
            source = mount.appending(path: "DCIM", directoryHint: .isDirectory)
            destination = root.appending(path: "Output", directoryHint: .isDirectory)
            support = root.appending(path: "Support", directoryHint: .isDirectory)
            preferences = "FrameReviewAutoIngestWorkflowTests." + id
            for directory in [source, destination] {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
        }

        func write(_ name: String, contents: String) throws -> URL {
            let file = source.appending(path: name)
            try Data(contents.utf8).write(to: file)
            return file
        }

        func output(_ name: String) -> URL {
            destination.appending(path: "Delivery", directoryHint: .isDirectory).appending(path: name)
        }

        func expectNoOutput() throws {
            #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
        }

        @MainActor
        func rule(options: IngestOptions? = nil) throws -> AutoIngestRule {
            let sourceGrant = try AutoIngestFolderGrant(lease: FolderLease(source), bookmark: Data([1]))
            let destinationGrant = try AutoIngestFolderGrant(lease: FolderLease(destination), bookmark: Data([2]))
            return AutoIngestRule(
                cardName: "Test Card", presetName: "Deliver",
                options: options ?? IngestOptions(
                    primaryPath: destination.path, jobFolderPattern: "Delivery", incremental: true,
                    completion: .closed
                ),
                source: sourceGrant, primary: destinationGrant, backup: nil, sourceRelativePath: ["DCIM"]
            )
        }

        @MainActor
        func workspace(
            observedUUID: String, probe: Probe, readMount: (@Sendable (URL) -> AutoIngestMount?)? = nil,
            transferFault: @escaping FileOperations.FaultInjection = { _, _ in }
        ) throws -> Workspace {
            let defaults = try #require(UserDefaults(suiteName: preferences))
            let dependencies = AutoIngestDependencies(
                readMount: readMount ?? { url in AutoIngestMount(url: url, volumeUUID: observedUUID) },
                openRule: { rule, _ in
                    probe.openedRules.append(rule.id)
                    if let error = probe.openError { throw error }
                    return AutoIngestLeases(source: FolderLease(source), primary: FolderLease(destination), backup: nil)
                },
                revalidateRule: { _, rule, _ in
                    probe.revalidatedRules.append(rule.id)
                    try probe.afterRevalidation?()
                }
            )
            return Workspace(
                supportDirectory: support, transferFault: transferFault, folderAccess: FolderAccess(defaults: defaults),
                autoIngestDependencies: dependencies
            )
        }

        func remove() {
            UserDefaults(suiteName: preferences)?.removePersistentDomain(forName: preferences)
            try? FileManager.default.removeItem(at: root)
        }
    }
}
