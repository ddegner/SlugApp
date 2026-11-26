import Foundation
import FrameReviewCore
import Testing
@testable import FrameReviewApp

@MainActor
struct ExportQuitTests {
    @Test(arguments: [true, false])
    func normalQuitWaitsForCooperationButDoesNotInferAnExporterExit(_ cooperates: Bool) async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: "frame-review-export-quit-\(UUID())", directoryHint: .isDirectory)
        let source = root.appending(path: "Source", directoryHint: .isDirectory)
        let support = root.appending(path: "Support", directoryHint: .isDirectory)
        let plugins = root.appending(path: "Extensions", directoryHint: .isDirectory)
        let package = plugins.appending(path: "Fixture", directoryHint: .isDirectory)
        let release = root.appending(path: "release")
        defer { try? manager.removeItem(at: root) }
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
        let plugin = try #require(try ExportPluginRunner.discover(in: plugins).plugins.first)
        var captures: [PhotoCapture] = []
        for try await scan in PhotoLibrary.scan(source) where scan.isComplete { captures = scan.captures }
        try #require(captures.count == 2)
        let workspace = Workspace(supportDirectory: support)
        let workflow = workspace.exports
        let draft = ExportDraft(tabID: UUID(), source: FolderLease(source), captures: captures)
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
            let signal = cooperates ? manifestURL.deletingLastPathComponent().appending(path: "stop") : release
            let deadline = ContinuousClock.now + .seconds(6)
            while !FileManager.default.fileExists(atPath: signal.path), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            guard FileManager.default.fileExists(atPath: signal.path) else { throw CocoaError(.fileReadNoSuchFile) }
            // Keep the callback after the Stop request, where Quit previously lost the proof.
            if cooperates { try await Task.sleep(for: .milliseconds(150)) }
        }) {}

        try await waitUntil {
            guard let id = workflow.selectedRecordID else { return false }
            return manager.fileExists(atPath: workflow.store.jobDirectory(id).appending(path: "result.json").path)
        }
        let jobID = try #require(workflow.selectedRecordID)
        let directory = workflow.store.jobDirectory(jobID)
        let started = ContinuousClock.now
        let quit = await workspace.prepareToQuit {
            Issue.record("Export Quit unexpectedly requested confirmation for an ingest or copy.")
            return false
        }.value
        #expect(quit)
        #expect(ContinuousClock.now - started < .seconds(4))
        #expect(manager.fileExists(atPath: directory.appending(path: "stop").path))

        let reopened = ExportJobStore(root: support.appending(path: "Export", directoryHint: .isDirectory))
        let saved = try await reopened.record(jobID)
        #expect(saved.runnerReturned == cooperates)
        #expect(saved.canRetry == cooperates)
        #expect(workflow.isWorking != cooperates)
        let checked = try await reopened.reconcile(jobID)
        #expect(checked.runnerReturned == cooperates)
        #expect(checked.canRetry == cooperates)
        let accepted = ExportCaptureResult(id: saved.manifest.captures[0].id, status: .accepted, outputIdentifier: "out/first")
        #expect(checked.outcomes == [accepted])
        #expect(manager.fileExists(atPath: directory.appending(path: "files").path))

        if !cooperates {
            try Data().write(to: release)
            try await waitUntil { !workflow.isWorking }
        }
    }

    private func waitUntil(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while !predicate(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(predicate())
    }
}
