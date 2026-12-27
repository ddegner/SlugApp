import Foundation
import os
import Testing
@testable import FrameReviewCore
@testable import FrameReviewApp

/// Opt in with the disposable assignment paths in tools/qualification/README.md.
@MainActor
struct SimulatedAssignmentTests {
    private let env = ProcessInfo.processInfo.environment

    private var interruptAt: Int { Int(env["SLUG_ASSIGNMENT_INTERRUPT_AT"] ?? "31") ?? 0 }

    private func name(_ number: Int) -> String { String(format: "Frame_%06d.jpg", number) }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["SLUG_ASSIGNMENT_OUTPUT"] != nil))
    func twoCardsToDelivery() async throws {
        let fault = interruptAt
        try #require((2...60).contains(fault), "Choose a photo from 2 through 60 for SLUG_ASSIGNMENT_INTERRUPT_AT.")
        let root = URL(filePath: try #require(env["SLUG_ASSIGNMENT_OUTPUT"]), directoryHint: .isDirectory)
        let fixtures = URL(filePath: try #require(env["SLUG_ASSIGNMENT_FIXTURES"]), directoryHint: .isDirectory)
        let volume = URL(filePath: try #require(env["FRAME_REVIEW_TEST_BACKUP_VOLUME"]), directoryHint: .isDirectory)
        let fm = FileManager.default
        func folder(_ url: URL) throws -> URL {
            try fm.createDirectory(at: url, withIntermediateDirectories: false)
            return url
        }
        _ = try folder(root)
        let backup = try folder(volume.appending(path: "Assignment-\(UUID())", directoryHint: .isDirectory))
        try backup.path.write(to: root.appending(path: "backup.txt"), atomically: true, encoding: .utf8)
        let work = try folder(root.appending(path: "Primary", directoryHint: .isDirectory))
        let cards = try ["A", "B"].map { try folder(root.appending(path: "Card \($0)", directoryHint: .isDirectory)) }
        for n in 1...1500 {
            try fm.copyItem(at: fixtures.appending(path: name(n)), to: cards[(n - 1) / 750].appending(path: name(n)))
        }
        let support = root.appending(path: "Support", directoryHint: .isDirectory)
        let interrupt = env["SLUG_ASSIGNMENT_INTERRUPT"] == "1"
        let delay = Double(env["SLUG_ASSIGNMENT_CARD_MS"] ?? "") ?? 0
        let writes = OSAllocatedUnfairLock(initialState: 0)
        let writer = interrupt ? XMPStore(beforePublish: {
            let number = writes.withLock { count in
                count += 1
                return count
            }
            if number == fault { throw CocoaError(.fileWriteOutOfSpace) }
        }) : XMPStore()
        let app = testWorkspace(supportDirectory: support, transferFault: { item, stage in
            guard case .beforePublish = stage else { return }
            if interrupt, item.role == .backup, item.source.lastPathComponent == "Frame_000751.jpg" {
                throw CocoaError(.fileWriteOutOfSpace)
            }
            if delay > 0, item.role == .primary { Thread.sleep(forTimeInterval: delay / 1000) }
        }, metadataWriter: writer)
        defer { app.tabs.forEach(app.close) }
        app.preferences.autoAdvance = false
        app.preferences.metadataWriteMode = .sidecar
        app.saved.ingestOptions = IngestOptions()
        app.refreshHistory()
        await app.historyTask?.value
        let start = DispatchTime.now().uptimeNanoseconds
        func event(_ step: String) {
            let now = DispatchTime.now().uptimeNanoseconds
            print("ASSIGNMENT \(step) \(now) \(Double(now - start) / 1e9)s")
        }
        event("start")
        app.beginIngest()
        let ingest = try #require(app.ingestDraft)
        ingest.ingestOptions = IngestOptions(folderPattern: "Desk")
        let primary = FolderLease(work), archive = FolderLease(backup)
        app.addIngestDestination(archive, name: "Backup", to: ingest)
        app.addIngestDestination(primary, name: "Working", to: ingest)
        app.moveIngestDestinations([primary.url.path], before: archive.url.path, in: ingest)
        try #require(ingest.primary === primary && ingest.backup === archive)
        app.addIngestFolders(cards.map { FolderLease($0) }, to: ingest)
        for scan in ingest.ingestScans.values { await scan.value }
        try await #require(app.previewTransfer(ingest)).value
        try #require(ingest.ingestPreview?.items.count == 3000, Comment(rawValue: ingest.error ?? "Review the two cards"))
        try await #require(app.commitTransfer(ingest)).value
        let task = try #require(app.transferTask)
        defer { task.cancel() }
        let completion = Task { @MainActor in
            await task.value
            event("ingest-complete")
        }
        try await wait { app.activeTab?.visible.isEmpty == false || !app.runningTransfer }
        let tab = try #require(app.activeTab)
        try #require(tab.lease.url.path == primary.url.appending(path: "Desk").path)
        event("first-visible-in-model")
        let names = stride(from: 1, through: 1500, by: 25).map(name)
        if !interrupt { try await cull(names, in: tab, app: app, event: event) }
        await completion.value
        await app.metadataSaves.drainWrites()
        await app.historyTask?.value
        let job = try #require(app.currentJob)
        if interrupt {
            let batchID = try await interruptCaptions(app, tab: tab, job: job)
            let reopened = try await reopen(app, support: support, unsaved: name(fault) + ".xmp")
            let log = await reopened.jobLog.snapshot(matching: .init(jobID: job.id))
            try #require(log.transferResults[job.id]?.backup?.completed == 750)
            try #require(log.entries.count { $0.step == "Failed" && $0.context?.role == .backup && $0.severity == .error } == 1)
            let edits = await reopened.jobLog.snapshot(matching: .init(jobID: batchID))
            try #require(edits.entries.count { $0.step == "Failed" && $0.severity == .error } == 1)
            event("interruption-reopened")
            return
        }
        try #require(job.isComplete && job.completedCount == 3000)
        try await wait { tab.visible.count == 1500 && !tab.isLoading }
        let renamed = try await rename(Set(names), in: tab, app: app, event: event)
        let ids = try await deliver(renamed, in: tab, app: app, root: root, event: event)
        let reopened = try await reopen(app, support: support, exportIDs: ids)
        let operations = try #require(reopened.operations)
        try #require(try await operations.job(id: job.id)?.completedCount == 3000)
        for (index, id) in ids.enumerated() {
            let receipt = try await reopened.exports.store.record(id)
            try #require(receipt.accepted == (index == 0 ? 60 : fault - 1))
            try #require(receipt.pending == (index == 0 ? 0 : 61 - fault))
        }
        let log = await reopened.jobLog.snapshot(matching: .init(jobID: job.id))
        try #require(log.transferResults[job.id]?.backup?.completed == 1500)
        try #require(log.entries.count { $0.step == "Done" && $0.severity == .info } == 1)
        event("reopened")
    }

    private func cull(_ names: [String], in tab: ReviewTab, app: Workspace, event: (String) -> Void) async throws {
        var remaining = names[...]
        var ratings = 0, captions = 0
        // Start immediately, then submit short bursts of ratings without waiting for each save.
        while !remaining.isEmpty {
            let targets = Set(remaining.prefix(remaining.count == names.count ? 1 : 5))
            try await wait { targets.isSubset(of: tab.visible.map(\.filename)) }
            let batch = tab.visible.filter { targets.contains($0.filename) }
            for photo in batch {
                try await wait { app.canWriteMetadata(for: photo, in: tab) }
                app.select(photo.id, surfaceMode: .grid)
                _ = try #require(app.rate(5, surfaceMode: .grid))
                try #require(app.marksStore.entry(for: photo.id).displayedRating == 5)
                if app.runningTransfer { ratings += 1 }
            }
            if remaining.count == names.count { event("first-rating") }
            await app.metadataSaves.drainWrites()
            for target in batch {
                app.select(target.id, surfaceMode: .grid)
                try await wait { tab.byID[target.id].flatMap(app.inspectorDraft(for:)) != nil }
                let photo = try #require(tab.byID[target.id])
                try #require(tab.focus == photo.id)
                app.updateInspectorMetadata(photo, in: tab, surfaceMode: .grid) {
                    $0.caption = "Harbor regatta — Montréal, \(photo.filename)"
                    $0.credit = "Assignment Desk"
                }
                app.saveMetadata(photo, surfaceMode: .grid)
                if app.runningTransfer { captions += 1 }
            }
            remaining = remaining.dropFirst(batch.count)
        }
        print("ASSIGNMENT during-ingest ratings=\(ratings) captions=\(captions)")
        try #require(ratings > 0 && captions > 0)
    }

    private func rename(_ selects: Set<String>, in tab: ReviewTab, app: Workspace, event: (String) -> Void) async throws -> Set<String> {
        let photos = tab.visible.filter { selects.contains($0.filename) }
        try #require(photos.count == 60)
        for photo in photos {
            let metadata = try await app.metadata.read(photo.sidecar).metadata
            try #require(metadata.rating == 5 && metadata.caption == "Harbor regatta — Montréal, \(photo.filename)")
        }
        event("captions-saved")
        let first = try #require(tab.visible.first { $0.filename == name(1) })
        app.select(first.id, surfaceMode: .grid)
        try await wait { app.inspectorDraft(for: first) != nil }
        app.updateInspectorMetadata(first, in: tab, surfaceMode: .grid) { $0.caption = "Corrected finish — Montréal, \(first.filename)" }
        try #require(app.hasScheduledMetadataAutosave(for: first))
        tab.selection = Set(photos.map(\.id))
        app.beginRename()
        let rename = try #require(app.renameDraft)
        rename.renamePattern = "Regatta_{original}"
        try await #require(app.submitPhotoTransfer(rename)).value
        await app.transferTask?.value
        await app.historyTask?.value
        try #require(app.currentJob?.id == rename.id && app.currentJob?.isComplete == true, Comment(rawValue: rename.error ?? "Rename incomplete"))
        event("renamed")
        let renamed = Set(selects.map { "Regatta_" + $0 })
        for direction in [ReviewHistoryDirection.undo, .redo] {
            try await wait { !tab.isLoading }
            tab.selection = []
            app.runReviewHistory(direction)
            await app.reviewUndoTask?.value
            await app.historyTask?.value
            let expected = direction == .undo ? selects : renamed
            let current = try await scanTestCaptures(in: tab.lease.url)
            try #require(current.count == 1500 && current.filter { expected.contains($0.filename) && $0.files.count == 2 }.count == 60)
        }
        event("undo-redo")
        try await wait { !tab.isLoading && tab.visible.filter { renamed.contains($0.filename) }.count == 60 }
        return renamed
    }

    private func deliver(_ renamed: Set<String>, in tab: ReviewTab, app: Workspace, root: URL,
                         event: (String) -> Void) async throws -> [UUID] {
        let plugin = try receiver(in: root)
        var ids: [UUID] = []
        for interrupted in [false, true] {
            let selected = tab.visible.filter { renamed.contains($0.filename) }
            let last = try #require(selected.first { $0.filename == "Regatta_" + name(1476) })
            app.select(last.id, surfaceMode: .grid)
            try await wait { app.inspectorDraft(for: last) != nil }
            tab.selection = Set(selected.map(\.id))
            app.beginExport(in: .grid)
            let draft = try #require(app.exports.draft)
            draft.plugins = [plugin]
            draft.select(plugin.id)
            draft.destinationText = interrupted ? "Interrupted" : "Delivery"
            draft.embedSavedXMP = true
            app.exports.windowVisible = true
            if !interrupted {
                app.updateInspectorMetadata(last, in: tab, surfaceMode: .grid) { $0.caption = "Final finish — Montréal, \(name(1476))" }
                try #require(app.hasScheduledMetadataAutosave(for: last))
            }
            app.startExport(draft)
            tab.selection = []
            try await wait { !app.exports.isWorking }
            let record = try #require(app.exports.records.first, Comment(rawValue: draft.error ?? "Missing receipt"))
            try #require(record.manifest.destination == draft.destinationText && record.manifest.captures.count == 60)
            try #require(record.accepted == (interrupted ? interruptAt - 1 : 60) && record.deliveryUnknown == interrupted)
            try #require(record.hasConfirmedDelivery == !interrupted)
            ids.append(record.id)
            event(draft.destinationText)
        }
        return ids
    }

    private func interruptCaptions(_ app: Workspace, tab: ReviewTab, job: FileJob) async throws -> UUID {
        try #require(job.failedCount == 1 && job.copyDestinations.backup.completed == 750)
        try #require(job.copyDestinations.primary.completed == 751)
        try await wait { tab.visible.count == 751 && !tab.isLoading }
        let photos = Array(tab.visible.prefix(60))
        tab.selection = Set(photos.map(\.id))
        let batch = try app.startBatchTemplate(CaptionTemplate(caption: "Interrupted caption"))
        await batch.waitForCompletion()
        let result = try #require(batch.result)
        let states = result.outcomes.map(\.status)
        let saved = interruptAt - 1
        try #require(states == Array(repeating: .saved, count: saved) + [.failed] + Array(repeating: .unwritten, count: 60 - interruptAt))
        for (index, photo) in photos.enumerated() {
            let text = try await app.metadata.read(photo.sidecar).metadata.caption
            try #require(text == (index < saved ? "Interrupted caption" : nil))
        }
        tab.selection = [try #require(photos.last).id]
        app.runReviewHistory(.undo)
        await app.reviewUndoTask?.value
        try #require(photos.allSatisfy { !FileManager.default.fileExists(atPath: $0.sidecar.path) })
        return batch.jobID
    }

    private func reopen(_ app: Workspace, support: URL, unsaved: String? = nil, exportIDs: [UUID] = []) async throws -> Workspace {
        if let unsaved {
            for discard in [false, true] {
                var warning = ""
                let quit = await app.prepareToQuit { prompt in
                    guard case .unsavedMetadata(let message) = prompt else { return false }
                    warning = message
                    return discard
                }.value
                try #require(warning.contains(unsaved))
                try #require(quit == discard)
            }
        } else {
            try #require(await app.prepareToQuit().value)
        }
        let before = await app.jobLog.snapshot()
        try #require(before.storageError == nil)
        let reported = Set(before.entries.map(\.id))
        let reopened = testWorkspace(supportDirectory: support)
        // Run the assignment recovery work from startReviewMonitoring without starting desktop monitors.
        let inspection = reopened.exports.inspectInterruptedExports()
        reopened.refreshHistory(recoveringBatches: true)
        await reopened.historyTask?.value
        await inspection.value
        try #require(reopened.operationMessage == nil)
        try #require(reopened.reviewUndoHistory.next(.undo) == nil && !reopened.runningTransfer)
        try #require(!reopened.exports.isWorking)
        let receipts = try await reopened.exports.store.receiptIndex(includingActionable: true)
        try #require(receipts.ids == Set(exportIDs))
        try #require(try await reopened.exports.store.pendingReports(before: .distantFuture).isEmpty)
        let after = await reopened.jobLog.snapshot()
        try #require(after.storageError == nil)
        try #require(after.entries.count == before.entries.count && Set(after.entries.map(\.id)) == reported)
        return reopened
    }

    private func wait(at location: SourceLocation = #_sourceLocation, _ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(45)
        while !ready() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(ready(), sourceLocation: location)
    }

    /// The second invocation loses the acknowledgement after copying the chosen photo.
    private func receiver(in root: URL) throws -> InstalledExportPlugin {
        let directory = root.appending(path: "Extensions", directoryHint: .isDirectory)
        let package = directory.appending(path: "Desk", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        let descriptor = ExportPluginDescriptor(identifier: "example.assignment.desk", displayName: "Local Desk",
                                                destinationLabel: "Tray", acceptedFileKinds: [.raster])
        try JSONEncoder().encode(descriptor).write(to: package.appending(path: "extension.json"))
        let program = package.appending(path: "export")
        let source = #"""
        #!/usr/bin/python3
        import json, pathlib, shutil, sys
        manifest, result = map(pathlib.Path, sys.argv[1:])
        job = json.loads(manifest.read_text())
        tray = job["destination"]
        assert tray in ("Delivery", "Interrupted")
        output = pathlib.Path(__file__).resolve().parents[2] / tray
        try:
            output.mkdir()
        except FileExistsError:
            # A repeated launch must be detectable even if the original receipt stays sealed.
            (output / "unexpected-replay").touch()
            raise
        reply = {k: job[k] for k in ("protocolVersion", "jobID", "extensionIdentifier")}
        reply["captures"] = []
        for photo in job["captures"]:
            file, = photo["files"]
            source = manifest.parent / file["path"]
            shutil.copyfile(source, output / source.name)
            if tray == "Interrupted" and len(reply["captures"]) == \#(interruptAt - 1):
                break
            reply["captures"].append({"id":photo["id"], "status":"accepted", "outputIdentifier":source.name})
        result.write_text(json.dumps(reply))
        """#
        try source.write(to: program, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: program.path)
        return try #require(try ExportPluginRunner.discover(in: directory).plugins.first)
    }
}
