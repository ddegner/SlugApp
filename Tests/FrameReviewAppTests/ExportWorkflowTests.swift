import AppKit
import Darwin
import Foundation
import FrameReviewCore
import SwiftUI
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

    @Test func aLegacyRetryRecordStillPreservesAcceptedOutcomes() async throws {
        let (fixture, registration) = try await Fixture.legacyRetry()
        defer { fixture.remove() }
        let jobID = fixture.manifest.jobID
        var legacy = try await fixture.store.register(fixture.manifest, exporterName: "Local Folder")
        legacy.retry = registration
        let accepted = ExportCaptureResult(id: fixture.manifest.captures[0].id, status: .accepted)
        legacy.outcomes = [accepted]
        legacy.runnerReturned = true

        let recordFile = fixture.root.appending(path: "Records/\(jobID.uuidString).json")
        var fields = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(legacy)) as? [String: Any])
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
        #expect(saved.retry?.plugin.hasRetryProof == false)
        let failed = ExportCaptureResult(id: fixture.manifest.captures[1].id, status: .failed, message: "Conflict")
        try fixture.writeResult(fixture.result([failed]))
        let checked = try await reopened.reconcile(jobID)
        #expect(checked.outcomes == [accepted])
        #expect(checked.message?.contains("previously accepted") == true)
        try fixture.writeResult(fixture.result([accepted, failed]))
        #expect(try await reopened.reconcile(jobID).outcomes == [accepted, failed])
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

    @Test func exportKeepsItsOriginalBatchAndClosesSetupAfterAcceptance() async throws {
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

        let record = try #require(workspace.exports.records.first)
        #expect(draft.error == nil)
        #expect(workspace.exports.draft == nil)
        #expect(workspace.exports.pendingWindowDismissalID == record.id)
        #expect(workspace.exports.consumePendingWindowDismissal(record.id))
        #expect(!workspace.exports.consumePendingWindowDismissal(record.id))
        #expect(record.accepted == 1)
        #expect(try Data(contentsOf: source.appending(path: "First.JPG")) == Data("First.JPG".utf8))
        await workspace.writeTask?.value
    }

    @Test func exportWindowViewStaysNonDismissibleWhilePreparingDismissesOnceAfterAcceptanceAndReopensFresh() async throws {
        _ = NSApplication.shared
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, tab, _) = try await openBatch(in: fixture)
        defer { workspace.close(tab) }
        let plugin = try makeSetupPlugin(in: fixture, folderDestination: false)

        workspace.select(tab.captures[0].id, surfaceMode: .grid)
        workspace.beginExport()
        let firstDraft = try #require(workspace.exports.draft)
        firstDraft.plugins = [plugin]
        firstDraft.select(plugin.id)
        firstDraft.destinationText = "/chosen/output"

        var dismissCount = 0
        var closeButtonEnabledAtDismissal: Bool?
        var isPreparingAtDismissal: Bool?
        var hostWindow: NSWindow?

        let host = NSHostingController(rootView: ExportWindowView(workspace: workspace) {
            dismissCount += 1
            isPreparingAtDismissal = workspace.exports.isPreparing
            closeButtonEnabledAtDismissal = hostWindow?.standardWindowButton(.closeButton)?.isEnabled
        })
        host.sceneBridgingOptions = .all
        let window = NSWindow(contentViewController: host)
        hostWindow = window
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 560, height: 380))
        window.setFrameOrigin(NSPoint(x: -2000, y: -2000))
        window.orderBack(nil)
        defer { window.close() }

        for _ in 0..<20 where !workspace.exports.windowVisible {
            try await Task.sleep(for: .milliseconds(15))
        }
        // Let the initial `.task(id: workflow.draft?.id) { loadPlugins() }` settle before installing the synthetic plugin.
        for _ in 0..<30 where workspace.exports.loadingPlugins {
            try await Task.sleep(for: .milliseconds(15))
        }
        try await Task.sleep(for: .milliseconds(30))
        firstDraft.plugins = [plugin]
        firstDraft.select(plugin.id)
        firstDraft.destinationText = "/chosen/output"
        #expect(workspace.exports.windowVisible)
        #expect(firstDraft.canStart)

        // Hold preparation open until SwiftUI evaluates `.windowDismissBehavior(.disabled)`.
        var releasePreparation: CheckedContinuation<Void, Never>?
        workspace.exports.start(
            firstDraft,
            runPlugin: { _, manifestURL, resultURL, verifyStage in
                try verifyStage()
                let manifest = try JSONDecoder().decode(ExportJobManifest.self, from: Data(contentsOf: manifestURL))
                let capture = try #require(manifest.captures.first)
                let receipt = ExportJobResult(jobID: manifest.jobID, extensionIdentifier: manifest.extensionIdentifier,
                                              captures: [.init(id: capture.id, status: .accepted, outputIdentifier: "First.JPG")])
                try JSONEncoder().encode(receipt).write(to: resultURL, options: .atomic)
            },
            prepareMetadata: {
                await withCheckedContinuation { continuation in
                    releasePreparation = continuation
                }
            }
        )

        for _ in 0..<30 where releasePreparation == nil {
            try await Task.sleep(for: .milliseconds(15))
        }
        host.view.layoutSubtreeIfNeeded()
        #expect(workspace.exports.isPreparing)
        #expect(workspace.exports.pendingWindowDismissalID == nil)
        #expect(dismissCount == 0)

        releasePreparation?.resume()
        releasePreparation = nil
        try await waitForExport(workspace)

        for _ in 0..<40 where dismissCount == 0 {
            try await Task.sleep(for: .milliseconds(20))
        }
        try await Task.sleep(for: .milliseconds(60))
        #expect(dismissCount == 1)
        #expect(isPreparingAtDismissal == false)
        #expect(workspace.exports.draft == nil)
        #expect(workspace.exports.pendingWindowDismissalID == nil)
        _ = closeButtonEnabledAtDismissal

        // Simulate scene closing and reopening for a fresh draft.
        workspace.exports.windowClosed()
        workspace.select(tab.captures[1].id, surfaceMode: .grid)
        workspace.beginExport()
        workspace.exports.windowVisible = true
        let secondDraft = try #require(workspace.exports.draft)
        #expect(secondDraft.id != firstDraft.id)
        #expect(secondDraft.captures == [tab.captures[1]])
        #expect(workspace.exports.pendingWindowDismissalID == nil)

        // Wait for the fresh draft's `.task(id: draft.id)` plugin load to settle.
        for _ in 0..<30 where workspace.exports.loadingPlugins {
            try await Task.sleep(for: .milliseconds(15))
        }
        try await Task.sleep(for: .milliseconds(30))

        // Cancel during preparation keeps setup open and does not dismiss.
        secondDraft.plugins = [plugin]
        secondDraft.select(plugin.id)
        secondDraft.destinationText = "/chosen/output"
        workspace.exports.start(
            secondDraft,
            runPlugin: { _, _, _, _ in Issue.record("Canceled preparation should not launch") },
            prepareMetadata: { throw CancellationError() }
        )
        try await waitForExport(workspace)
        try await Task.sleep(for: .milliseconds(60))
        #expect(dismissCount == 1)
        #expect(workspace.exports.draft === secondDraft)
        #expect(secondDraft.error == "Export preparation stopped.")
        #expect(workspace.exports.pendingWindowDismissalID == nil)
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
        try Data("#!/bin/sh\nexit 1\n".utf8).write(to: plugin.executable)
        workspace.startExport(draft, runPlugin: { _, _, _, _ in Issue.record("A changed exporter launched.") })
        try await waitForExport(workspace)
        #expect(workspace.exports.draft === draft)
        #expect(workspace.exports.pendingWindowDismissalID == nil)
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
        #expect(draft.scope.includedFiles == 1)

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
        #expect(draft.scope.includedFiles == (embed ? 1 : 2))
        #expect(draft.scope.omittedFiles == (embed ? 1 : 0))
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

        workspace.startExport(draft, runPlugin: { _, _, _, _ in Issue.record("A rejected export launched its exporter.") })
        guard case .preparing(let jobID, _, _) = workspace.exports.activity else {
            Issue.record("Export was not preparing.")
            return
        }
        if dirty {
            workspace.updateMetadata(capture) { $0.caption = "A new caption draft" }
            try #require(workspace.drafts[capture.id]?.isDirty == true)
        } else {
            workspace.marksStore.beginWrite(capture.id)
        }
        try await waitForExport(workspace)

        #expect(workspace.exports.draft === draft)
        #expect(workspace.exports.pendingWindowDismissalID == nil)
        #expect(draft.error?.contains(dirty ? "Save the metadata draft for First.JPG" : "Wait for the metadata save for First.JPG") == true)
        #expect(try await workspace.exports.store.recent().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: workspace.exports.store.jobDirectory(jobID).path))
        workspace.marksStore.endWrite(capture.id)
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
        #expect(workspace.marksStore.localSnapshot[other.id]?.picked == true)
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
        if replaceDestination {
            try FileManager.default.moveItem(at: destination, to: fixture.root.appending(path: "Old Output"))
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        } else {
            try Data("replacement".utf8).write(to: source.appending(path: "First.JPG"), options: .atomic)
        }

        workspace.startExport(draft, runPlugin: { _, _, _, _ in Issue.record("A rejected setup launched an exporter.") })
        try await waitForExport(workspace)

        #expect(workspace.exports.draft === draft)
        #expect(workspace.exports.pendingWindowDismissalID == nil)
        #expect(draft.error?.contains(replaceDestination ? "destination changed" : "First.JPG") == true)
        #expect(workspace.exports.records.isEmpty)
        await workspace.focusedMetadataTask?.value
    }

    @Test func aRefusedExporterShowsFailureInTheFooter() async throws {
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
        #expect(workspace.displayedJobStatus?.phase == .failed)
        await workspace.jobLog.flush()
        let errors = await workspace.jobLog.snapshot(matching: .init(jobID: record.id, errorsOnly: true))
        #expect(errors.entries.contains { $0.message == "The exporter changed before launch." })
    }

    @Test(arguments: [false, true])
    func startingOverAfterFailureExportsTheWholeSelectionAsANewJob(sameDestination: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, tab, _) = try await openBatch(in: fixture)
        defer { workspace.close(tab) }
        workspace.selectAll()
        let sources = tab.captures.map(\.primary)
        let original = try sources.map { try Data(contentsOf: $0.url) }
        let plugin = try makeSetupPlugin(in: fixture, folderDestination: false, supportsRetry: true)
        workspace.exports.windowVisible = true

        for fails in [true, false] {
            workspace.beginExport()
            let draft = try #require(workspace.exports.draft)
            draft.plugins = [plugin]
            draft.select(plugin.id)
            draft.destinationText = "/chosen/\(fails || sameDestination ? "first" : "second")-output"
            let launch: ExportWorkflow.PluginLauncher = { _, manifestURL, resultURL, verifyStage in
                try verifyStage()
                let manifest = try JSONDecoder().decode(ExportJobManifest.self, from: Data(contentsOf: manifestURL))
                let members = manifest.captures.flatMap(\.files)
                #expect(members.count == original.count)
                let staged = try members.map { try Data(contentsOf: manifestURL.deletingLastPathComponent().appending(path: $0.path)) }
                #expect(staged == original)
                let outcomes = manifest.captures.enumerated().map { index, capture -> ExportCaptureResult in
                    if fails, index == 0 { return .init(id: capture.id, status: .failed, message: "Output folder is full.") }
                    return .init(id: capture.id, status: .accepted)
                }
                let result = ExportJobResult(jobID: manifest.jobID, extensionIdentifier: manifest.extensionIdentifier, captures: outcomes)
                try JSONEncoder().encode(result).write(to: resultURL, options: .atomic)
            }
            if sameDestination, !fails {
                workspace.startExport(draft, runPlugin: { _, _, _, _ in
                    Issue.record("An export was launched before its resend was confirmed.")
                })
                try await waitForExport(workspace)
                let warning = try #require(draft.resendWarning)
                #expect(warning.destination == draft.destination)
                #expect(warning.accepted == 1 && warning.failed == 1)
                #expect(try await workspace.exports.store.recent().map(\.id) == [warning.jobID])
                workspace.startExport(draft, confirmingResend: warning, runPlugin: launch)
            } else {
                workspace.startExport(draft, runPlugin: launch)
            }
            try await waitForExport(workspace)
        }

        let records = try await workspace.exports.store.recent()
        try #require(records.count == 2)
        let first = records[1], second = records[0]
        #expect(first.id != second.id)
        #expect(first.failed == 1 && first.accepted == 1 && first.pending == 0)
        #expect(second.failed == 0 && second.accepted == 2 && second.pending == 0)
        for record in records {
            #expect(record.retry == nil)
            let stage = workspace.exports.store.jobDirectory(record.id)
            #expect(!FileManager.default.fileExists(atPath: stage.appending(path: "files").path))
            #expect(FileManager.default.fileExists(atPath: stage.appending(path: "result.json").path))
        }
        let checked = try await workspace.exports.store.reconcile(first.id)
        #expect(checked.outcomes == first.outcomes)
        await workspace.jobLog.flush()
        let log = await workspace.jobLog.snapshot(matching: .init(jobID: first.id, errorsOnly: true))
        #expect(log.entries.contains { $0.message == "Output folder is full." })
        #expect(try sources.map { try Data(contentsOf: $0.url) } == original)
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
        #expect(workspace.displayedJobStatus?.message?.hasPrefix("Delivery unknown.") == true)
        await workspace.jobLog.flush()

        let relaunched = testWorkspace(supportDirectory: fixture.root.appending(path: "Support", directoryHint: .isDirectory))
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
        let relaunched = testWorkspace(supportDirectory: support)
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
                       admitRegistration: { throw CancellationError() })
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

    @Test func aFailedResultCheckDoesNotAppearOnTheNextExport() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let support = fixture.root.appending(path: "Support", directoryHint: .isDirectory)
        let workspace = testWorkspace(supportDirectory: support)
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
        let workspace = testWorkspace(supportDirectory: support)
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
        let workspace = testWorkspace(supportDirectory: support)
        workspace.transferWorkflow.reservations = [:]
        let tab = ReviewTab(lease: FolderLease(source))
        workspace.folderTabs.append(tab)
        workspace.folderTabs.activate(tab.id)
        tab.isLoading = false
        for try await scan in PhotoLibrary.scan(source) where scan.isComplete {
            tab.replaceCaptures(scan.captures, complete: true, marks: [:], ratings: [:])
        }
        try #require(tab.captures.count == 2)
        return (workspace, tab, source)
    }

    private func makeSetupPlugin(
        in fixture: Fixture, folderDestination: Bool, acceptedFileKinds: [ExportFileKind] = [.raster], supportsRetry: Bool? = nil
    ) throws -> InstalledExportPlugin {
        let directory = fixture.root.appending(path: "Extensions", directoryHint: .isDirectory)
        let package = directory.appending(path: "Fixture", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        let descriptor = ExportPluginDescriptor(identifier: "example.review-fixture", displayName: "Review Fixture",
                                                destinationLabel: "Destination",
                                                destinationKind: folderDestination ? .folder : nil,
                                                acceptedFileKinds: acceptedFileKinds, supportsRetry: supportsRetry)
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

        static func legacyRetry() async throws -> (Self, ExportRetryRegistration) {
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
            for sequence in 1...3 {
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
        let fixture = try Fixture()
        defer { fixture.remove() }
        let original = try await fixture.store.register(fixture.manifest, exporterName: "Local Folder")
        let capture = fixture.manifest.captures[0]
        try fixture.writeResult(fixture.result([.init(id: capture.id, status: .accepted)]))
        let old = try await fixture.store.reconcile(original.id, runnerReturned: true)
        try #require(old.pending > 0)
        let reopened = ExportJobStore(root: fixture.root)
        func registerExport(finished: Bool) async throws -> UUID {
            let id = UUID()
            let manifest = ExportJobManifest(jobID: id, extensionIdentifier: fixture.manifest.extensionIdentifier,
                                              destination: "/other/\(id)", captures: fixture.manifest.captures)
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
        try #require(try await reopened.record(old.id).pending > 0)
        let jobs = try await reopened.jobsForLog()
        let catalog = JobLogCatalog(exports: jobs)
        let ids = catalog.jobs(in: snapshot, currentTransfer: nil, currentExports: []).map(\.id)
        #expect(ids.contains(old.id))
        #expect(ids.contains(oldAwaitingReceipt))
        #expect(!ids.contains(oldCompleted))
        #expect(jobs.count == 22)
    }

    @Test func checkingAnExportResultReservesActionsUntilItSettles() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let jobLog = JobLog(fileURL: fixture.root.appending(path: "log.ndjson"))
        let workflow = ExportWorkflow(root: fixture.root, jobLog: jobLog)
        let id = fixture.manifest.jobID
        _ = try await workflow.store.register(fixture.manifest, exporterName: "Local Folder")
        try fixture.writeResult(fixture.result([.init(id: fixture.manifest.captures[0].id, status: .accepted)]))
        let previous = try await workflow.store.reconcile(id, runnerReturned: true)
        try #require(previous.pending > 0)
        try await workflow.loadRecord(id)

        let otherID = UUID()
        let check = try #require(workflow.checkResult(id))
        #expect(workflow.checkingResultID == id)
        #expect(!workflow.isWorking)
        #expect(workflow.checkResult(id) == nil)
        #expect(workflow.checkResult(otherID) == nil)
        #expect(!workflow.canPerformJobAction)
        #expect(workflow.activity == nil)
        await check.value
        #expect(workflow.checkingResultID == nil)
        #expect(workflow.canPerformJobAction)
        #expect(workflow.record(for: id)?.outcomes == previous.outcomes)
        #expect(workflow.record(for: id)?.revision == previous.revision + 1)
        #expect(workflow.jobError(for: otherID) == nil)
    }
}
