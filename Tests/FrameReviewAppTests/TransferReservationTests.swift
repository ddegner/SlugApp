import Foundation
import FrameReviewCore
import Testing
@testable import FrameReviewApp

@MainActor
struct TransferReservationTests {
    @Test func renameKeepsReviewIdentityAcrossTemporaryFolderAlias() async throws {
        let manager = FileManager.default
        let root = URL(filePath: "/tmp", directoryHint: .isDirectory)
            .appendingPathComponent("FrameReviewRenameAlias-\(UUID().uuidString)", isDirectory: true)
        let source = root.appendingPathComponent("Source", isDirectory: true)
        try manager.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let image = source.appendingPathComponent("Original.JPG")
        try Data([1]).write(to: image)

        let workspace = testWorkspace(supportDirectory: root.appendingPathComponent("Support"))
        let tab = ReviewTab(lease: FolderLease(source))
        workspace.folderTabs.append(tab)
        workspace.folderTabs.activate(tab.id)
        defer { workspace.close(tab) }
        workspace.refreshHistory()
        await workspace.historyTask?.value
        workspace.refresh()
        await tab.scanTask?.value
        let original = try #require(tab.captures.first)
        tab.choose(original.id, extending: false, toggling: false)
        tab.reference = original.id
        workspace.marksStore.setLocalMark(LocalMark(picked: true, label: .amber, usesStemID: true), for: original.id)
        workspace.saveWorkspace()

        workspace.beginRename()
        let draft = try #require(workspace.renameDraft)
        draft.prefix = "Renamed_"
        await workspace.previewTransfer(draft)?.value
        try #require(draft.plan != nil)
        let confirmation = try #require(workspace.commitTransfer(draft))
        await confirmation.value
        await workspace.transferTask?.value
        await tab.scanTask?.value
        let renamed = try #require(tab.captures.first)
        #expect(renamed.filename == "Renamed_0001.JPG")
        #expect(tab.selection == [renamed.id])
        #expect(tab.focused == renamed)
        #expect(tab.pinned == renamed)
        #expect(workspace.marksStore.localSnapshot[original.id] == nil)
        #expect(workspace.marksStore.localSnapshot[renamed.id]?.picked == true)
        #expect(workspace.marksStore.localSnapshot[renamed.id]?.label == .amber)
        await workspace.writeTask?.value
        await workspace.historyTask?.value
    }

    enum RenameInterruption: CaseIterable { case cancel, journalFailure, quit }

    @Test(arguments: RenameInterruption.allCases)
    func interruptedRenamePreservesPublishedPairsAndTheirSelectionAndPin(interruption: RenameInterruption) async throws {
        let manager = FileManager.default
        let root = testTemporaryDirectory
            .appendingPathComponent("FrameReviewStoppedRename-\(UUID().uuidString)", isDirectory: true)
        let source = root.appendingPathComponent("Source", isDirectory: true)
        let support = root.appendingPathComponent("Support", isDirectory: true)
        try manager.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let raw = source.appendingPathComponent("Frame_01.ARW")
        let jpeg = source.appendingPathComponent("Frame_01.JPG")
        let secondJPEG = source.appendingPathComponent("Frame_02.JPG")
        let rawBytes = Data([1, 2])
        let jpegBytes = Data([3, 4])
        let secondBytes = Data([5, 6])
        try rawBytes.write(to: raw)
        try jpegBytes.write(to: jpeg)
        try secondBytes.write(to: secondJPEG)

        let (paused, pauseEvents) = AsyncStream<Void>.makeStream()
        let resume = DispatchSemaphore(value: 0)
        let workspace = testWorkspace(supportDirectory: support, transferFault: { item, checkpoint in
            guard item.group == 1, case .beforePublish = checkpoint else { return }
            switch interruption {
            case .cancel:
                withUnsafeCurrentTask { $0?.cancel() }
                try Task.checkCancellation()
            case .journalFailure:
                throw FileOperationError.journal("Injected journal error")
            case .quit:
                pauseEvents.yield(())
                guard resume.wait(timeout: .now() + .seconds(10)) == .success else {
                    throw FileOperationError.journal("The quit test did not release the rename.")
                }
                try Task.checkCancellation()
            }
        })
        let tab = ReviewTab(lease: FolderLease(source))
        workspace.folderTabs.append(tab)
        workspace.folderTabs.activate(tab.id)
        defer { workspace.close(tab) }
        workspace.refreshHistory()
        await workspace.historyTask?.value
        workspace.refresh()
        await tab.scanTask?.value
        let first = try #require(tab.captures.first { $0.filename == raw.lastPathComponent })
        let second = try #require(tab.captures.first { $0.filename == secondJPEG.lastPathComponent })
        tab.choose(first.id, extending: false, toggling: false)
        tab.reference = first.id
        workspace.marksStore.setLocalMark(LocalMark(picked: true, label: .amber, usesStemID: true), for: first.id)
        tab.choose(second.id, extending: true, toggling: false)
        workspace.marksStore.setLocalMark(LocalMark(label: .blue, usesStemID: true), for: second.id)
        workspace.saveWorkspace()
        tab.focus = first.id

        workspace.beginRename()
        let draft = try #require(workspace.renameDraft)
        draft.prefix = "Select_"
        await workspace.previewTransfer(draft)?.value
        let plan = try #require(draft.plan)
        let confirmation = try #require(workspace.commitTransfer(draft))
        await confirmation.value
        let transfer = workspace.transferTask
        let target = source.appendingPathComponent("Select_0001.ARW")
        let directory = workspace.reviewDirectory(for: source)
        let newID = PhotoLibrary.captureID(for: directory.appendingPathComponent(target.lastPathComponent),
                                           caseSensitive: PhotoLibrary.caseSensitiveNames(at: directory))
        if interruption == .quit {
            let transfer = try #require(transfer)
            defer { resume.signal() }
            let observeTransfer = Task {
                await transfer.value
                pauseEvents.finish()
            }
            var events = paused.makeAsyncIterator()
            try #require(await events.next() != nil)
            let keepWorking = workspace.prepareToQuit()
            #expect(!(await keepWorking.value))
            #expect(!workspace.isQuitting)
            #expect(!transfer.isCancelled)
            #expect(workspace.runningTransfer)

            let quit = workspace.prepareToQuit { $0 == .stopTransfer(isRename: true) }
            #expect(workspace.isQuitting)
            let stopDeadline = ContinuousClock.now + .seconds(5)
            while !transfer.isCancelled, ContinuousClock.now < stopDeadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(transfer.isCancelled)
            #expect(workspace.runningTransfer)
            resume.signal()
            #expect(await quit.value)
            #expect(workspace.transferTask == nil)
            #expect(workspace.writeTask == nil)
            let sessionsURL = support.appendingPathComponent("ReviewSessions.json")
            let sessions = try JSONDecoder().decode([SavedReviewSession].self, from: Data(contentsOf: sessionsURL))
            #expect(sessions.first?.position?.captureID == newID)
            await observeTransfer.value
        }
        await transfer?.value
        await tab.scanTask?.value
        await workspace.historyTask?.value
        await workspace.writeTask?.value

        let savedJob = try #require(try await workspace.operations?.job(id: plan.id))
        if let transfer { #expect(transfer.isCancelled == (interruption != .journalFailure)) }
        let message = interruption == .journalFailure ? "Injected journal error" : "Stopped."
        #expect(workspace.operationMessage?.contains(message) == true)
        #expect(!savedJob.wasReversed)
        #expect(savedJob.completedCount == 2)
        #expect(!manager.fileExists(atPath: raw.path))
        #expect(!manager.fileExists(atPath: jpeg.path))
        #expect(try Data(contentsOf: target) == rawBytes)
        #expect(try Data(contentsOf: source.appendingPathComponent("Select_0001.JPG")) == jpegBytes)
        #expect(try Data(contentsOf: secondJPEG) == secondBytes)
        #expect(!manager.fileExists(atPath: source.appendingPathComponent("Select_0002.JPG").path))

        #expect(tab.selection == [newID, second.id])
        let refreshed = try #require(tab.byID[newID])
        #expect(refreshed.isPair)
        #expect(tab.focused == refreshed)
        #expect(tab.pinned == refreshed)
        let state = try JSONDecoder().decode(SavedWorkspace.self, from: Data(contentsOf: support.appendingPathComponent("Workspace.json")))
        #expect(state.marks[newID]?.picked == true)
        #expect(state.marks[newID]?.label == .amber)
        #expect(state.marks[second.id]?.label == .blue)
        if interruption == .quit {
            let reopened = testWorkspace(supportDirectory: support)
            let journal = try #require(reopened.operations)
            let reopenedJob = try #require(try await journal.job(id: plan.id))
            #expect(reopenedJob.items.map(\.status) == savedJob.items.map(\.status))
            #expect(reopened.marksStore.localSnapshot == state.marks)
        }
    }

    @Test(arguments: ["Workspace.json", "ReviewSessions.json"], [false, true])
    func quitRetriesLocalStateAfterAWriteFailure(filename: String, quitAnyway: Bool) async throws {
        let manager = FileManager.default
        let root = testTemporaryDirectory.appendingPathComponent("FrameReviewQuitSave-\(UUID().uuidString)")
        let workspace = testWorkspace(supportDirectory: root)
        defer { try? manager.removeItem(at: root) }
        let blocked = root.appendingPathComponent(filename, isDirectory: true)
        try manager.createDirectory(at: blocked, withIntermediateDirectories: false)
        try Data([1]).write(to: blocked.appendingPathComponent("Keep"))
        workspace.saved.renamePrefix = "Retry_"
        workspace.saveWorkspace()
        let tab = ReviewTab(lease: FolderLease(root))
        tab.enabledRatings = Set(3...5)
        workspace.folderTabs.append(tab)
        let rejected = workspace.prepareToQuit()
        #expect(!(await rejected.value))
        #expect(!workspace.isQuitting)
        #expect(try Data(contentsOf: blocked.appendingPathComponent("Keep")) == Data([1]))

        var warnings: [String] = []
        let keepWorking = workspace.prepareToQuit { prompt in
            guard case .unsavedReviewState(let reason) = prompt else { return false }
            warnings.append(reason)
            return false
        }
        #expect(!(await keepWorking.value))
        #expect(!workspace.isQuitting && warnings.count == 1)
        #expect(warnings.first?.isEmpty == false)
        if quitAnyway {
            let quit = workspace.prepareToQuit { prompt in
                guard case .unsavedReviewState(let reason) = prompt else { return false }
                warnings.append(reason)
                return true
            }
            #expect(await quit.value)
            #expect(warnings.count == 2)
            #expect(try Data(contentsOf: blocked.appendingPathComponent("Keep")) == Data([1]))
            return
        }

        try manager.removeItem(at: blocked)
        let retry = workspace.prepareToQuit()
        #expect(await retry.value)
        let state = try JSONDecoder().decode(
            SavedWorkspace.self, from: Data(contentsOf: root.appendingPathComponent("Workspace.json"))
        )
        let sessions = try JSONDecoder().decode(
            [SavedReviewSession].self, from: Data(contentsOf: root.appendingPathComponent("ReviewSessions.json"))
        )
        #expect(state.renamePrefix == "Retry_")
        #expect(sessions.first?.enabledRatings == Set(3...5))
    }

    @Test func interruptedRenameNeverAdvancesToTheNextCaptureOnReopen() async throws {
        let manager = FileManager.default
        let root = testTemporaryDirectory
            .appendingPathComponent("FrameReviewRename-\(UUID().uuidString)", isDirectory: true)
        let source = root.appendingPathComponent("Source", isDirectory: true)
        let destination = root.appendingPathComponent("Destination", isDirectory: true)
        let support = root.appendingPathComponent("Support", isDirectory: true)
        try manager.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        try manager.createDirectory(at: destination, withIntermediateDirectories: true)
        let raw = source.appendingPathComponent("Cafe\u{301}.ARW")
        let jpeg = source.appendingPathComponent("CAFÉ.JPG")
        let sidecar = source.appendingPathComponent("Café.xmp")
        let neighbor = source.appendingPathComponent("Neighbor.JPG")
        let originalSidecar = Data("existing sidecar contents".utf8)
        try Data([1]).write(to: raw)
        try Data([2]).write(to: jpeg)
        try originalSidecar.write(to: sidecar)
        try Data([3]).write(to: neighbor)

        let journal = support.appendingPathComponent("Transfers.sqlite")
        let interrupted = try FileOperations(journalURL: journal) { item, checkpoint in
            if item.role == .primary, item.source.pathExtension == "ARW", case .afterStageSync = checkpoint {
                throw CancellationError()
            }
            if item.role == .rename, item.destination.pathExtension == "ARW", case .afterPublish = checkpoint {
                throw Interrupted.afterRename
            }
        }
        let olderCopy = try await interrupted.planCopy(groups: [[raw, jpeg, sidecar]], primary: destination)
        await #expect(throws: CancellationError.self) {
            _ = try await interrupted.run(jobID: olderCopy.id)
        }
        let plan = try await interrupted.planRename(
            groups: [[raw, jpeg, sidecar], [neighbor]], recipe: RenameRecipe(prefix: "Select_")
        )
        let partial = try await interrupted.run(jobID: plan.id)
        #expect(partial.items.map(\.status) == [.failed, .pending, .pending, .pending])

        let workspace = testWorkspace(supportDirectory: support)
        #expect(workspace.operationMessage == nil)
        workspace.refreshHistory()
        #expect(workspace.transferTask == nil)
        let historyRefresh = try #require(workspace.historyTask)
        await historyRefresh.value
        let service = try #require(workspace.operations)
        let persisted = try #require(try await service.job(id: plan.id))
        let interruptedCopy = try #require(try await service.job(id: olderCopy.id))

        #expect(workspace.transferTask == nil)
        #expect(workspace.transferReservations?[interruptedCopy.id] == nil)
        #expect(olderCopy.items.allSatisfy { !manager.fileExists(atPath: $0.destination.path) })

        let tab = ReviewTab(lease: FolderLease(source))
        defer { workspace.close(tab) }
        workspace.folderTabs.append(tab)
        workspace.folderTabs.activate(tab.id)
        tab.isLoading = false
        for try await batch in PhotoLibrary.scan(source) where batch.isComplete {
            tab.replaceCaptures(batch.captures, complete: true, marks: [:], ratings: [:])
        }
        let oldJPEG = try #require(tab.captures.first { $0.primary.url.lastPathComponent == jpeg.lastPathComponent })
        let movedRAW = try #require(tab.captures.first { $0.filename == "Select_0001.ARW" })
        #expect(!movedRAW.isPair && !oldJPEG.isPair)
        #expect(try Data(contentsOf: sidecar) == originalSidecar)
        #expect(!manager.fileExists(atPath: movedRAW.sidecar.path))
        #expect(manager.fileExists(atPath: neighbor.path))
        tab.choose(oldJPEG.id, extending: false, toggling: false)
        tab.reference = oldJPEG.id
        #expect(try await workspace.readTransferRecovery(jobID: persisted.id)?.job.id == persisted.id)
        #expect(workspace.transferTask == nil)
        #expect(tab.focused == oldJPEG && tab.pinned == oldJPEG)
        #expect(try await service.job(id: plan.id)?.items.map(\.status) == partial.items.map(\.status))
        #expect(try Data(contentsOf: sidecar) == originalSidecar)
        #expect(manager.fileExists(atPath: neighbor.path))
        await workspace.writeTask?.value
    }
}

private enum Interrupted: Error { case afterRename }
