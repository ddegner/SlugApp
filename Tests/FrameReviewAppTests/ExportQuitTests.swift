import Foundation
@testable import FrameReviewCore
import Testing
@testable import FrameReviewApp

@MainActor
struct ExportQuitTests {
    @Test func preparedUpdateWaitsForTheExporterWithoutInterruptingIt() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let id = try await fixture.start(hold: true)
        let workspace = fixture.workspace
        let stayed = await workspace.prepareToQuit(finishExport: true) { prompt in
            #expect(prompt == .finishExport)
            return false
        }.value
        #expect(!stayed && !workspace.isQuitting && fixture.workflow.isWorking)

        var prompts: [Workspace.QuitPrompt] = []
        let quit = workspace.prepareToQuit(finishExport: true) { prompt in
            prompts.append(prompt)
            return true
        }
        try await Self.waitUntil { !prompts.isEmpty }
        #expect(prompts == [.finishExport])
        #expect(workspace.isQuitting && !workspace.isStoppingTransferForQuit)
        #expect(!fixture.hasStopMarker(id))
        let repeated = workspace.prepareToQuit { _ in
            Issue.record("A repeated Quit must share the ongoing preparation.")
            return false
        }
        try fixture.releaseHelper()
        #expect(await quit.value)
        #expect(await repeated.value)
        #expect(!fixture.workflow.isWorking)
        let receipt = try await fixture.reopened.record(id)
        #expect(receipt.runnerReturned && receipt.interruptedOnQuit != true)
        #expect(receipt.accepted == 1 && receipt.pending == 1)
        #expect(!fixture.hasStaging(id))
    }

    @Test(arguments: [false, true])
    func keepWorkingLeavesTheExportAndAnyTransferRunning(_ includesTransfer: Bool) async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let id = try await fixture.start(hold: true)
        let transfer = fixture.startTransfer(if: includesTransfer)
        defer { transfer?.cancel() }

        var warnings: [Workspace.QuitPrompt] = []
        let quit = await fixture.workspace.prepareToQuit { prompt in
            warnings.append(prompt)
            return false
        }.value

        #expect(!quit)
        #expect(warnings == [.interruptExport(includesTransfer: includesTransfer, isRename: false)])
        #expect(!fixture.workspace.isQuitting)
        #expect(fixture.workflow.isWorking)
        if let transfer { #expect(!transfer.isCancelled) }
        let continued = try await fixture.reopened.record(id)
        #expect(continued.interruptedOnQuit != true)
        #expect(!fixture.hasStopMarker(id))

        fixture.workspace.transferWorkflow.task = nil
        transfer?.cancel()
        try fixture.releaseHelper()
        try await Self.waitUntil { !fixture.workflow.isWorking }
        let settled = try await fixture.reopened.record(id)
        #expect(settled.runnerReturned)
        #expect(settled.retry == nil)
        #expect(settled.accepted == 1)
        #expect(settled.pending == 1)
        #expect(!fixture.hasStaging(id))

        let settledQuit = await fixture.workspace.prepareToQuit { _ in
            Issue.record("Quit requested an export warning after its helper returned.")
            return false
        }.value
        #expect(settledQuit)
        #expect(try await fixture.reopened.record(id).outcomes == settled.outcomes)
    }

    @Test(arguments: [false, true])
    func quitAnywayRetainsStagingOnlyWhileTheExporterIsActive(_ includesTransfer: Bool) async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let earlierID = try await fixture.start(hold: false)
        try await Self.waitUntil { !fixture.workflow.isWorking }
        let earlier = try await fixture.reopened.record(earlierID)
        try #require(earlier.runnerReturned && earlier.pending == 1)

        let activeID = try await fixture.start(hold: true)
        let transfer = fixture.startTransfer(if: includesTransfer)
        defer { transfer?.cancel() }
        var warnings: [Workspace.QuitPrompt] = []
        let quit = await fixture.workspace.prepareToQuit { prompt in
            warnings.append(prompt)
            return true
        }.value

        #expect(quit)
        #expect(warnings == [.interruptExport(includesTransfer: includesTransfer, isRename: false)])
        #expect(fixture.workspace.isQuitting)
        #expect(fixture.workflow.isWorking)
        if let transfer { #expect(transfer.isCancelled) }

        let interrupted = try await fixture.reopened.reconcile(activeID)
        #expect(interrupted.interruptedOnQuit == true)
        #expect(!interrupted.runnerReturned)
        #expect(interrupted.retry == nil)
        #expect(interrupted.accepted == 1)
        #expect(interrupted.pending == 1)
        #expect(fixture.hasStopMarker(activeID))
        #expect(fixture.hasStaging(activeID))
        #expect(try await fixture.reopened.record(earlierID).interruptedOnQuit != true)

        try fixture.releaseHelper()
        try await Self.waitUntil { !fixture.workflow.isWorking }
        let returned = try await fixture.reopened.record(activeID)
        #expect(returned.interruptedOnQuit == true)
        #expect(returned.runnerReturned)
        #expect(returned.outcomes == interrupted.outcomes)
        #expect(!fixture.hasStaging(activeID))
        #expect(try await fixture.reopened.record(earlierID).outcomes == earlier.outcomes)
        #expect(!fixture.hasStaging(earlierID))
    }

    private static func waitUntil(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while !predicate(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(predicate())
    }

    @MainActor
    private struct Fixture {
        let root: URL
        let source: URL
        let support: URL
        let workspace: Workspace
        let plugin: InstalledExportPlugin
        let captures: [PhotoCapture]
        private let release: URL

        var workflow: ExportWorkflow { workspace.exports }
        var reopened: ExportJobStore { ExportJobStore(root: support.appending(path: "Export", directoryHint: .isDirectory)) }

        init() async throws {
            let manager = FileManager.default
            let base = testTemporaryDirectory
                .appending(path: "frame-review-export-quit-\(UUID())", directoryHint: .isDirectory)
            root = base
            source = base.appending(path: "Source", directoryHint: .isDirectory)
            support = base.appending(path: "Support", directoryHint: .isDirectory)
            release = base.appending(path: "release")
            let plugins = base.appending(path: "Extensions", directoryHint: .isDirectory)
            let package = plugins.appending(path: "Fixture", directoryHint: .isDirectory)
            var initialized = false
            defer { if !initialized { try? manager.removeItem(at: base) } }
            try manager.createDirectory(at: source, withIntermediateDirectories: true)
            try manager.createDirectory(at: package, withIntermediateDirectories: true)
            for name in ["Accepted.JPG", "Unfinished.JPG"] {
                try Data(name.utf8).write(to: source.appending(path: name))
            }
            let descriptor = ExportPluginDescriptor(identifier: "example.quit-test", displayName: "Quit test",
                                                    destinationLabel: "Destination", acceptedFileKinds: [.raster],
                                                    supportsRetry: true)
            try JSONEncoder().encode(descriptor).write(to: package.appending(path: "extension.json"))
            let script = package.appending(path: "export")
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: script)
            try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
            plugin = try #require(try ExportPluginRunner.discover(in: plugins).plugins.first)
            var found: [PhotoCapture] = []
            for try await scan in PhotoLibrary.scan(source) where scan.isComplete { found = scan.captures }
            try #require(found.count == 2)
            captures = found
            workspace = testWorkspace(supportDirectory: support)
            initialized = true
        }

        func start(hold: Bool) async throws -> UUID {
            let previous = workflow.records.first?.id
            let release = self.release
            let draft = ExportDraft(source: FolderLease(source), captures: captures)
            draft.plugins = [plugin]
            draft.select(plugin.id)
            draft.destinationText = "/chosen/output"
            workflow.draft = draft
            workflow.start(draft, runPlugin: { _, manifestURL, resultURL, verifyStage in
                try verifyStage()
                let manifest = try JSONDecoder().decode(ExportJobManifest.self, from: Data(contentsOf: manifestURL))
                let outcome = ExportCaptureResult(id: manifest.captures[0].id, status: .accepted, outputIdentifier: "out/first")
                let receipt = ExportJobResult(jobID: manifest.jobID, extensionIdentifier: manifest.extensionIdentifier,
                                              captures: [outcome])
                try JSONEncoder().encode(receipt).write(to: resultURL, options: .atomic)
                if hold {
                    let deadline = ContinuousClock.now + .seconds(6)
                    while !FileManager.default.fileExists(atPath: release.path), ContinuousClock.now < deadline {
                        try await Task.sleep(for: .milliseconds(10))
                    }
                    guard FileManager.default.fileExists(atPath: release.path) else { throw CocoaError(.fileReadNoSuchFile) }
                }
            })
            try await ExportQuitTests.waitUntil {
                guard let id = workflow.records.first?.id, id != previous else { return false }
                return FileManager.default.fileExists(atPath: workflow.store.jobDirectory(id).appending(path: "result.json").path)
            }
            return try #require(workflow.records.first?.id)
        }

        func startTransfer(if enabled: Bool) -> Task<Void, Never>? {
            guard enabled else { return nil }
            let task = Task<Void, Never> {
                _ = try? await Task.sleep(for: .seconds(10))
            }
            workspace.transferWorkflow.task = task
            return task
        }

        func hasStopMarker(_ id: UUID) -> Bool {
            FileManager.default.fileExists(atPath: workflow.store.jobDirectory(id).appending(path: "stop").path)
        }

        func hasStaging(_ id: UUID) -> Bool {
            FileManager.default.fileExists(atPath: workflow.store.jobDirectory(id).appending(path: "files").path)
        }

        func releaseHelper() throws { try Data().write(to: release) }

        func remove() {
            try? releaseHelper()
            try? FileManager.default.removeItem(at: root)
        }
    }
}
