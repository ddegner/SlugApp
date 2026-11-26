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

        try await fixture.store.requestStop(registered.id)
        try await fixture.store.requestStop(registered.id)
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

    @Test func changingTheVisibleSelectionBeforeStartRequiresAReviewOfTheNewScope() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let source = fixture.root.appending(path: "Sources", directoryHint: .isDirectory)
        let support = fixture.root.appending(path: "Support", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        for name in ["First.JPG", "Second.JPG"] {
            try Data(name.utf8).write(to: source.appending(path: name))
        }
        let workspace = Workspace(supportDirectory: support)
        workspace.transferReservations = [:]
        let tab = ReviewTab(lease: FolderLease(source))
        workspace.tabs = [tab]
        workspace.activeID = tab.id
        tab.isLoading = false
        defer { workspace.close(tab) }
        for try await scan in PhotoLibrary.scan(source) where scan.isComplete {
            tab.replaceCaptures(scan.captures, complete: true, marks: [:], ratings: [:])
        }
        try #require(tab.captures.count == 2)
        let first = tab.captures[0]
        let second = tab.captures[1]
        workspace.select(first.id, surfaceMode: .grid)
        workspace.beginExport()
        let draft = try #require(workspace.exports.draft)
        #expect(draft.captures == [first])
        workspace.select(second.id, surfaceMode: .grid)
        #expect(workspace.currentSelection == [second])
        workspace.startExport(draft)

        #expect(draft.error?.contains("selection") == true)
        #expect(!workspace.exports.isWorking)
        #expect(workspace.exports.records.isEmpty)
        await workspace.writeTask?.value
        await workspace.focusedMetadataTask?.value
    }

    private struct Fixture {
        let root: URL
        let store: ExportJobStore
        let manifest: ExportJobManifest
        let workingDirectory: URL
        let preparedDirectory: URL
        let manifestFile: URL
        let resultFile: URL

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

        func result(_ captures: [ExportCaptureResult]) -> ExportJobResult {
            ExportJobResult(jobID: manifest.jobID, extensionIdentifier: manifest.extensionIdentifier, captures: captures)
        }

        func writeResult(_ result: ExportJobResult) throws {
            try JSONEncoder().encode(result).write(to: resultFile, options: .atomic)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }
}
