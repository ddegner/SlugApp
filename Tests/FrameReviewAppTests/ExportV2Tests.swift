import AppKit
@testable import FrameReviewCore
import ImageIO
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewApp

@MainActor
struct ExportV2Tests {
    @Test func auditStopMarkerFailureNeverSendsLaterGroups() async throws {
        let shoot = try await Shoot()
        defer { shoot.remove() }
        let workspace = shoot.workspace
        let draft = try shoot.configure(copyLink: true)
        draft.resolution.separate = true
        workspace.exports.clipboardChangeCount = { 0 }
        var copied: [String] = []
        workspace.exports.copyLinks = { copied.append($0); return true }
        let groups = try await draft.exportNaming().groups(draft.captures)
        try #require(groups.count == 2)
        let first = groups[0].destination
        workspace.startExport(draft) { _, manifestURL, resultURL, verify in
            try verify()
            let input = try JSONDecoder().decode(ExportJobManifest.self, from: Data(contentsOf: manifestURL))
            let isFirst = input.destination == first
            if isFirst {
                // Block only the cooperative stop marker, keeping result and record writes available.
                let marker = manifestURL.deletingLastPathComponent().appending(path: "stop", directoryHint: .isDirectory)
                try FileManager.default.createDirectory(at: marker, withIntermediateDirectories: false)
                let parent = try #require(input.batchID)
                await workspace.exports.stop(jobID: parent)
            }
            let receipt = ExportJobResult(protocolVersion: 2, jobID: input.jobID, extensionIdentifier: input.extensionIdentifier,
                                          captures: input.captures.map { .init(id: $0.id, status: .accepted) },
                                          shareURL: "https://example.org/s/" + (isFirst ? "first" : "second"))
            try JSONEncoder().encode(receipt).write(to: resultURL)
        }
        try await wait(workspace)
        let sent = workspace.exports.records.map { $0.manifest.destination }
        #expect(sent == [first])
        #expect(copied.isEmpty)
        let parent = try #require(workspace.exports.records.first?.batchID)
        let result = try #require(workspace.jobOutcomes.first { $0.id == parent })
        #expect(result.phase == .failed)
        #expect(result.message?.contains("1 accepted · 0 failed · 0 unconfirmed · 1 unsent") == true)
        #expect(workspace.exports.records.first?.accepted == 1)
        #expect(try await workspace.exports.store.interruptedCommands(before: .distantFuture).isEmpty)
        await workspace.jobLog.flush()
        let log = await workspace.jobLog.snapshot(matching: .init(jobID: parent))
        #expect(log.entries.contains { $0.step == "Stop Export" && $0.severity == .error })
    }

    @Test(arguments: [false, true])
    func auditExportExitFailureKeepsCauseAfterFullReceipt(_ grouped: Bool) async throws {
        let shoot = try await Shoot()
        defer { shoot.remove() }
        let workspace = shoot.workspace
        let draft = try shoot.configure(grouped ? "{client}/{jobid}" : "{folder}")
        draft.resolution.separate = true
        let cause = "Exporter stopped while finalizing its delivery"
        workspace.startExport(draft) { _, manifestURL, resultURL, verify in
            try verify()
            let input = try JSONDecoder().decode(ExportJobManifest.self, from: Data(contentsOf: manifestURL))
            let receipt = ExportJobResult(protocolVersion: 2, jobID: input.jobID, extensionIdentifier: input.extensionIdentifier,
                                          captures: input.captures.map { .init(id: $0.id, status: .accepted) })
            try JSONEncoder().encode(receipt).write(to: resultURL)
            throw NSError(domain: "TestExporter", code: 42, userInfo: [NSLocalizedDescriptionKey: cause])
        }
        try await wait(workspace)
        let record = try #require(workspace.exports.records.first)
        try #require(record.runnerIssue == cause && record.pending == 0 && record.failed == 0)
        #expect(workspace.exports.records.count == 1)
        let id = record.batchID ?? record.id
        let summary = try #require(workspace.jobOutcomes.first { $0.id == id })
        #expect(summary.phase == .failed)
        #expect(summary.message?.contains(cause) == true, Comment(rawValue: summary.message ?? "No error detail"))
        #expect(summary.message?.contains(grouped ? "1 unconfirmed · 1 unsent" : "2 exported · 0 failed") == true)
        #expect(try await workspace.exports.store.record(record.id).failureReason == cause)
        #expect(try await workspace.exports.store.interruptedCommands(before: .distantFuture).isEmpty)
        await workspace.jobLog.flush()
        let log = await workspace.jobLog.snapshot(matching: .init(jobID: id))
        #expect(log.entries.contains { $0.message.contains(cause) })
    }

    @Test func groupedReportSurvivesASaturatedLogMailbox() async throws {
        let shoot = try await Shoot(jobs: ["Alpha", "Beta", "Gamma"])
        defer { shoot.remove() }
        let draft = try shoot.configure()
        draft.resolution.separate = true
        let groups = try await draft.exportNaming().groups(draft.captures)
        try #require(groups.count == 3)
        let path = shoot.root.appending(path: "Pressure.log")
        let log = JobLog(fileURL: path, limits: .init(pending: 2, coalescingMilliseconds: 10_000))
        let workflow = ExportWorkflow(root: shoot.root.appending(path: "Pressure"), jobLog: log)
        workflow.draft = draft
        workflow.windowVisible = true
        workflow.start(draft, runPlugin: { _, _, _, verify in
            try verify()
            throw ExportPluginRunner.BeforeLaunch(reason: "Refused.")
        }, onStatus: { status in
            // Ordinary progress can use the whole mailbox while a handoff finishes.
            for _ in 0..<2 {
                log.record(.init(jobID: nil, workflow: .ingest, step: "Progress", message: "Copying."))
            }
            return status.outcomeEvent()
        })
        try await wait(workflow)
        let id = try #require(workflow.records.first?.commandID)
        let entries = await JobLog(fileURL: path).snapshot(matching: .init(jobID: id)).entries
        #expect(entries.count { $0.id == id && $0.step == "Failed" && $0.severity == .error } == 1)
        let details = entries.filter { $0.id != id }
        #expect(details.count == 3)
        #expect(Set(details.compactMap(\.affectedPath)) == Set(groups.map(\.destination)))
        #expect(details.count { $0.step == "Failed" && $0.severity == .info } == 1)
        #expect(details.count { $0.step == "Unsent" } == 2)
        #expect(try await workflow.store.pendingReports(before: .distantFuture).isEmpty)
    }

    @Test(arguments: ["done", "stopped", "refused", "signalFailed", "runnerFailed"], [false, true])
    func groupedExportRecoversOneTerminalReport(_ ending: String, terminalLogged: Bool) async throws {
        try await checkTerminalReport(ending, terminalLogged: terminalLogged, grouped: true)
    }

    @Test(arguments: ["done", "stopped", "refused", "signalFailed", "runnerFailed"], [false, true])
    func singleExportRecoversOneTerminalReport(_ ending: String, terminalLogged: Bool) async throws {
        try await checkTerminalReport(ending, terminalLogged: terminalLogged, grouped: false)
    }

    @Test(arguments: ["stopThenExitFailure", "quitThenPhotoFailure", "stopPending", "quitPending"], [false, true])
    func exportStopKeepsTheSameSeverityAcrossDestinationsAndReopens(_ ending: String, grouped: Bool) async throws {
        try await checkTerminalReport(ending, terminalLogged: false, grouped: grouped)
    }

    private func checkTerminalReport(_ ending: String, terminalLogged: Bool, grouped: Bool) async throws {
        let shoot = try await Shoot(jobs: grouped ? ["Alpha", "Beta", "Gamma"] : ["Alpha"])
        defer { shoot.remove() }
        let workspace = shoot.workspace
        let workflow = workspace.exports
        let draft = try shoot.configure(copyLink: true)
        draft.resolution.separate = true
        let groups = try await draft.exportNaming().groups(draft.captures)
        try #require(groups.count == (grouped ? 3 : 1))
        let destinations = groups.map(\.destination)
        let target = destinations[grouped ? 1 : 0]
        let runnerFailure = NSError(domain: "TestExporter", code: 42,
                                    userInfo: [NSLocalizedDescriptionKey: "Exporter failed while finalizing delivery"])
        var observed: JobStatus?
        var launches: [UUID] = []
        workflow.clipboardChangeCount = { 0 }
        workflow.copyLinks = { _ in Issue.record("Overwrote a newer clipboard item."); return false }
        workflow.start(draft, runPlugin: { _, manifestURL, resultURL, verify in
            try verify()
            let input = try JSONDecoder().decode(ExportJobManifest.self, from: Data(contentsOf: manifestURL))
            if input.destination == target {
                switch ending {
                case "stopThenExitFailure", "stopPending":
                    await workflow.stop(jobID: input.batchID)
                    if ending == "stopPending" { return }
                    throw runnerFailure
                case "quitThenPhotoFailure", "quitPending":
                    await workflow.stopForQuit()
                    if ending == "quitPending" { return }
                    let receipt = ExportJobResult(protocolVersion: 2, jobID: input.jobID, extensionIdentifier: input.extensionIdentifier,
                                                  captures: input.captures.map { .init(id: $0.id, status: .failed, message: "Rejected.") })
                    try JSONEncoder().encode(receipt).write(to: resultURL)
                    return
                case "stopped", "signalFailed":
                    if ending == "signalFailed" {
                        let marker = manifestURL.deletingLastPathComponent().appending(path: "stop", directoryHint: .isDirectory)
                        try FileManager.default.createDirectory(at: marker, withIntermediateDirectories: false)
                    }
                    await workflow.stop(jobID: input.batchID)
                case "refused": throw ExportPluginRunner.BeforeLaunch(reason: "Destination refused the handoff.")
                default: break
                }
            }
            let receipt = ExportJobResult(protocolVersion: 2, jobID: input.jobID, extensionIdentifier: input.extensionIdentifier,
                                          captures: input.captures.map { .init(id: $0.id, status: .accepted) },
                                          shareURL: "https://example.org/s/" + input.jobID.uuidString)
            try JSONEncoder().encode(receipt).write(to: resultURL)
            if ending == "runnerFailed", input.destination == target {
                throw runnerFailure
            }
        }, onAccepted: { record in
            launches.append(record.id)
            workspace.recordJobLog(jobID: record.commandID, workflow: .export, step: "Start", message: "Prepared.")
        }, onStatus: { status in
            observed = status
            workflow.clipboardChangeCount = { 1 }
            // Leave the durable plan at either boundary of the real terminal write.
            if terminalLogged { _ = workspace.showJobOutcome(status) }
            return nil
        })
        try await wait(workspace)
        await workspace.jobLog.flush()
        let live = try #require(observed)
        let id = live.id
        let stopped = ["stopped", "stopPending", "quitPending"].contains(ending)
        let expectedStep = ending == "done" ? "Done" : stopped ? "Stopped" : "Failed"
        let counts = switch ending {
        case "done": "3 accepted · 0 failed · 0 unconfirmed · 0 unsent"
        case "refused", "quitThenPhotoFailure": "1 accepted · 1 failed · 0 unconfirmed · 1 unsent"
        case "runnerFailed", "stopThenExitFailure", "stopPending", "quitPending": "1 accepted · 0 failed · 1 unconfirmed · 1 unsent"
        default: "2 accepted · 0 failed · 0 unconfirmed · 1 unsent"
        }
        let single = switch ending {
        case "refused": "Destination refused the handoff."
        case "stopThenExitFailure", "stopPending", "quitPending": "0 exported · 0 failed · 1 uncertain"
        case "quitThenPhotoFailure": "0 exported · 1 failed · 0 uncertain"
        default: "1 exported · 0 failed"
        }
        try #require(live.message?.contains(grouped ? counts : single) == true)
        try #require(live.phase.title == expectedStep)
        if ending == "runnerFailed" || ending == "stopThenExitFailure" {
            #expect(live.message?.contains(runnerFailure.localizedDescription) == true)
            if grouped { #expect(live.message == runnerFailure.localizedDescription + "\n" + counts) }
        }
        if ending == "signalFailed" { #expect(live.message?.contains("Could not signal") == true) }
        try #require(launches.count == (grouped && ending != "done" ? 2 : groups.count))
        let reports = try await workflow.store.pendingReports(before: .distantFuture)
        try #require(reports.map(\.id) == [id])
        let groupIDs = Set(reports.flatMap { $0.targets.map(\.id) })
        let before = await workspace.jobLog.snapshot(matching: .init(jobID: id)).entries
        #expect(before.count { $0.id == id } == (terminalLogged ? 1 : 0))

        let support = shoot.root.appending(path: "Support", directoryHint: .isDirectory)
        var previousIDs: [UUID]?
        for _ in 0..<2 {
            let reopened = testWorkspace(supportDirectory: support)
            reopened.exports.copyLinks = { _ in Issue.record("Recovery copied a link."); return false }
            await reopened.exports.inspectInterruptedExports().value
            let entries = await reopened.jobLog.snapshot(matching: .init(jobID: id)).entries
            let terminal = try #require(entries.first { $0.id == id })
            #expect(terminal.step == expectedStep)
            #expect(terminal.severity == (expectedStep == "Failed" ? .error : expectedStep == "Stopped" ? .warning : .info))
            #expect(terminal.message == live.message)
            #expect(terminal.affectedPath == live.destination)
            #expect(entries.count { $0.id == id } == 1)
            #expect(!entries.contains { $0.step == "Interrupted Export" })
            let details = entries.filter { groupIDs.contains($0.id) && $0.id != id }
            #expect(details.count == (grouped ? 3 : 0))
            if grouped { #expect(Set(details.compactMap(\.affectedPath)) == Set(destinations)) }
            let issues = await reopened.jobLog.footerSummary(since: .distantPast).errors
            #expect(issues.compactMap(\.jobID) == (expectedStep == "Failed" ? [id] : []))
            if let previousIDs { #expect(entries.map(\.id) == previousIDs) }
            previousIDs = entries.map(\.id)
            #expect(try await reopened.exports.store.pendingReports(before: .distantFuture).isEmpty)
            let receipts = try await reopened.exports.store.recent()
            #expect(Set(receipts.map(\.id)) == Set(launches))
            #expect(reopened.exports.activity == nil)
        }
    }

    private static let acceptGroup: ExportBatch.Launcher = { _, manifestURL, resultURL, verify in
        try verify()
        let input = try JSONDecoder().decode(ExportJobManifest.self, from: Data(contentsOf: manifestURL))
        let receipt = ExportJobResult(protocolVersion: 2, jobID: input.jobID, extensionIdentifier: input.extensionIdentifier,
                                      captures: input.captures.map { .init(id: $0.id, status: .accepted) })
        try JSONEncoder().encode(receipt).write(to: resultURL)
    }

    @Test(arguments: ["unreadableFirst", "unreadableFirstWithoutManifest", "missingFirst", "missingMiddle", "missingLast"])
    func missingGroupReceiptDoesNotBlockIndependentExportRecovery(_ damage: String) async throws {
        let shoot = try await Shoot(jobs: ["Alpha", "Beta", "Gamma"])
        defer { shoot.remove() }
        let draft = try shoot.configure()
        draft.resolution.separate = true
        let plugin = try #require(draft.plugin)
        let groups = try await draft.exportNaming().groups(draft.captures)
        try #require(groups.count == 3)
        let store = shoot.workspace.exports.store
        let root = store.jobsRoot.deletingLastPathComponent()
        func runBatch() async -> ExportBatch.Result {
            let batch = ExportBatch(id: UUID(), groups: groups, plugin: plugin, name: "Studio", destination: nil,
                                    embedSavedJPEG: false, fields: draft.enabledFields, fileTypes: draft.fileTypes,
                                    expectsShareURL: false)
            return await batch.run(store: store, launch: Self.acceptGroup)
        }
        let damaged = await runBatch()
        let healthy = await runBatch()
        try #require(damaged.isSuccessful && healthy.isSuccessful)
        let index = damage == "missingMiddle" ? 1 : damage == "missingLast" ? 2 : 0
        let member = damaged.records[index].id
        let file = root.appending(path: "Records/\(member.uuidString).json")
        let original = try Data(contentsOf: file)
        let receipt = store.jobDirectory(member).appending(path: "result.json")
        let evidence = try Data(contentsOf: receipt)
        let manifest = store.jobDirectory(member).appending(path: "manifest.json")
        let savedManifest = damage == "unreadableFirstWithoutManifest" ? try Data(contentsOf: manifest) : nil
        if savedManifest != nil { try FileManager.default.removeItem(at: manifest) }
        if damage == "unreadableFirst" || savedManifest != nil {
            // Only the first record holds the plan. Leave it present but unreadable.
            try Data("{".utf8).write(to: file)
        } else {
            try FileManager.default.removeItem(at: file)
        }

        let log = shoot.workspace.jobLog
        let recovery = ExportWorkflow(root: root, jobLog: log)
        await recovery.inspectInterruptedExports().value
        let errors = await log.snapshot(matching: .init(jobID: damaged.id)).entries
        #expect(errors.count { $0.step == "Inspect interrupted exports" && $0.severity == .error } == 1)
        #expect(!errors.contains { $0.id == damaged.id })
        #expect(!errors.contains { $0.step == "Unsent" })
        #expect(try Data(contentsOf: receipt) == evidence)
        let completed = await log.snapshot(matching: .init(jobID: healthy.id)).entries
        #expect(completed.count { $0.id == healthy.id && $0.step == "Done" } == 1)

        try savedManifest?.write(to: manifest)
        try original.write(to: file)
        #expect(try await store.pendingReports(before: .distantFuture).map(\.id) == [damaged.id])
        await recovery.inspectInterruptedExports().value
        let reopened = ExportWorkflow(root: root, jobLog: log)
        await reopened.inspectInterruptedExports().value
        let repaired = await log.snapshot(matching: .init(jobID: damaged.id)).entries
        #expect(repaired.count { $0.id == damaged.id && $0.step == "Done" } == 1)
        #expect(repaired.count { $0.step == "Accepted" } == 3)
        #expect(try await store.pendingReports(before: .distantFuture).isEmpty)
    }

    @Test func acknowledgingDamagedReceiptKeepsOtherReceiptsAndTheFinalFailureVisible() async throws {
        let shoot = try await Shoot()
        defer { shoot.remove() }
        let draft = try shoot.configure()
        draft.resolution.separate = true
        let groups = try await draft.exportNaming().groups(draft.captures)
        try #require(groups.count == 2)
        let plugin = try #require(draft.plugin)
        let id = UUID()
        let store = shoot.workspace.exports.store
        let batch = ExportBatch(id: id, groups: groups, plugin: plugin, name: "Studio", destination: nil,
                                embedSavedJPEG: false, fields: draft.enabledFields, fileTypes: draft.fileTypes,
                                expectsShareURL: false)
        let accept = Self.acceptGroup
        let result = await batch.run(store: store, launch: { plugin, manifest, output, verify in
            let job = try JSONDecoder().decode(ExportJobManifest.self, from: Data(contentsOf: manifest))
            if job.destination == groups[1].destination {
                throw ExportPluginRunner.BeforeLaunch(reason: "Second group refused.")
            }
            try await accept(plugin, manifest, output, verify)
        })
        try #require(result.records.count == 2 && result.records.last?.refusedBeforeLaunch == true)

        func reopen() async -> Workspace {
            let workspace = testWorkspace(supportDirectory: shoot.root.appending(path: "Support", directoryHint: .isDirectory))
            await workspace.exports.inspectInterruptedExports().value
            await workspace.jobLog.flush()
            workspace.reviewActivity.apply(await workspace.jobLog.footerSummary(since: .distantPast))
            return workspace
        }
        // The same decoder error on a different receipt is a new issue.
        for receipt in result.records {
            let file = store.jobsRoot.deletingLastPathComponent().appending(path: "Records/\(receipt.id.uuidString).json")
            let bytes = try Data(contentsOf: file)
            try Data("{".utf8).write(to: file)
            let first = await reopen()
            let issue = try #require(first.reviewActivity.issues.first)
            #expect(issue.event.jobID == id && issue.event.step == "Inspect interrupted exports")
            first.reviewActivity.acknowledge([issue])
            let again = await reopen()
            #expect(again.reviewActivity.issues.isEmpty)
            try bytes.write(to: file)
        }
        let repaired = await reopen()
        #expect(repaired.reviewActivity.issues.map(\.id) == [id])
        let rows = await repaired.jobLog.snapshot(matching: .init(jobID: id)).entries
        #expect(rows.count { $0.step == "Inspect interrupted exports" } == 2)
        #expect(rows.count { $0.id == id && $0.step == "Failed" && $0.message.contains("Second group refused.") } == 1)
        #expect(rows.count { $0.step == "Accepted" } == 1)
        #expect(rows.count { $0.step == "Failed" && $0.severity == .info } == 1)
        #expect(try await store.pendingReports(before: .distantFuture).isEmpty)
    }

    @Test(arguments: ["first", "duringSecond", "afterSecond"])
    func interruptedExportBetweenGroupsRemainsVisible(_ when: String) async throws {
        let shoot = try await Shoot(jobs: ["Alpha", "Beta", "Gamma"])
        defer { shoot.remove() }
        let draft = try shoot.configure()
        draft.resolution.separate = true
        let plugin = try #require(draft.plugin)
        let groups = try await draft.exportNaming().groups(draft.captures)
        try #require(groups.count == 3)
        let store = shoot.workspace.exports.store
        let root = store.jobsRoot.deletingLastPathComponent()
        let destinations = groups.map(\.destination)
        let completed = when == "afterSecond" ? 2 : 1
        let sending = when == "duringSecond"
        let inspected = when == "first" ? 0 : 1
        let id = UUID()
        let log = JobLog(fileURL: shoot.root.appending(path: "Relaunch.jsonl"))
        let recovery = ExportWorkflow(root: root, jobLog: log)
        let batch = ExportBatch(id: id, groups: groups, plugin: plugin, name: "Studio", destination: nil,
                                embedSavedJPEG: false, fields: draft.enabledFields, fileTypes: draft.fileTypes,
                                expectsShareURL: false)
        let result = await batch.run(store: store, launch: Self.acceptGroup, observe: { @MainActor event in
            let record: ExportJobRecord
            switch event {
            case .sending(let child) where sending: record = child
            case .finished(let child) where !sending: record = child
            default: return
            }
            guard record.manifest.destination == destinations[inspected] else { return }
            // Reopen before another group can launch. A second inspection must not repeat the warning.
            await recovery.inspectInterruptedExports().value
            await log.flush()
            await recovery.inspectInterruptedExports().value
        })
        #expect(result.isSuccessful)
        #expect(result.records.count == destinations.count)
        #expect(try await store.interrupted(before: .distantFuture).isEmpty)
        #expect(recovery.records.count == inspected + 1)
        #expect(recovery.records.filter(\.hasConfirmedDelivery).count == completed)
        await log.flush()
        let entries = await log.snapshot(matching: .init(jobID: id)).entries
        let warnings = entries.filter { $0.step == "Interrupted Export" }
        #expect(warnings.count == 1)
        let warning = try #require(warnings.first)
        let uncertain = sending ? 1 : 0
        #expect(warning.message == "\(completed) accepted · 0 failed · \(uncertain) unconfirmed · \(2 - inspected) unsent")
        #expect(warning.affectedPath == destinations[completed])
        #expect(warning.attention == .untilAcknowledged)
        #expect(Set(entries.filter { $0.step == "Unsent" }.compactMap(\.affectedPath)) == Set(destinations.dropFirst(inspected + 1)))
    }

    private struct Shoot {
        let root: URL
        let photos: URL
        let workspace: Workspace
        let tab: ReviewTab

        @MainActor init(parent: URL = testTemporaryDirectory, uniqueName: Bool = false, jobs: [String?] = ["Alpha", "Beta"],
                        filePrefix: String = "Photo") async throws {
            root = parent.resolvingSymlinksInPath().appending(path: "FrameReview-QA-\(UUID().uuidString)", directoryHint: .isDirectory)
            let name = uniqueName ? "Shoot-" + root.lastPathComponent.suffix(6) : "Shoot"
            photos = root.appending(path: String(name), directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
            let writer = XMPStore()
            for (index, job) in jobs.enumerated() {
                let image = photos.appending(path: "\(filePrefix)\(index).jpg")
                let bitmap = try #require(CGContext(data: nil, width: 1200, height: 900, bitsPerComponent: 8, bytesPerRow: 0,
                                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
                bitmap.setFillColor(red: 0.2, green: index == 0 ? 0.4 : 0.8, blue: 0.7, alpha: 1)
                bitmap.fill(CGRect(x: 0, y: 0, width: 1200, height: 900))
                let encoder = try #require(CGImageDestinationCreateWithURL(image as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
                CGImageDestinationAddImage(encoder, try #require(bitmap.makeImage()), nil)
                try #require(CGImageDestinationFinalize(encoder))
                if let job {
                    let sidecar = image.deletingPathExtension().appendingPathExtension("xmp")
                    let patch = XMPPatch(caption: .set("Caption \(index)"), creator: .set("Studio"),
                                         iptc: [.jobIdentifier: .set(.text(job)), .city: .set(.text("Boston"))])
                    let version = try await writer.read(sidecar).version
                    _ = try await writer.apply(patch, to: sidecar, expected: version)
                }
            }
            workspace = testWorkspace(supportDirectory: root.appending(path: "Support", directoryHint: .isDirectory))
            tab = ReviewTab(lease: FolderLease(photos))
            workspace.folderTabs.append(tab)
            workspace.folderTabs.activate(tab.id)
            workspace.refreshHistory()
            await workspace.historyTask?.value
            workspace.scan(tab)
            await tab.scanTask?.value
            try #require(tab.captures.count == jobs.count)
            tab.selection = Set(tab.captures.map(\.id))
            tab.focus = tab.captures.first?.id
            try #require(workspace.canBeginExport, "Selection: \(workspace.currentSelection.count) transfer: \(workspace.transferBlock(for: tab.captures[0]) ?? "OK")")
            workspace.beginExport()
            workspace.exports.windowVisible = true
        }

        @MainActor func remove() {
            workspace.close(tab)
            try? FileManager.default.removeItem(at: root)
        }

        @MainActor func configure(_ pattern: String = "{client}/{jobid}", copyLink: Bool? = nil) throws -> ExportDraft {
            let draft = try #require(workspace.exports.draft)
            let plugins = root.appending(path: "Plugins")
            let package = plugins.appending(path: "JobTest")
            try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
            let info = ExportPluginDescriptor(protocolVersion: 2, identifier: "org.example.job-test", displayName: "Job test",
                                              destinationLabel: "Folder", acceptedFileKinds: [.raster],
                                              options: [.init(key: "album", label: "Album", kind: .text, allowsVariables: true)],
                                              requestedFields: [.folder, .caption, .originalPaths, .gps, .jobid],
                                              providesShareURL: copyLink == nil ? nil : true)
            try JSONEncoder().encode(info).write(to: package.appending(path: "extension.json"))
            let script = package.appending(path: "export")
            try Data("#!/bin/sh\nexit 3\n".utf8).write(to: script)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
            draft.plugins = try ExportPluginRunner.discover(in: plugins).plugins
            draft.select(info.identifier)
            draft.destinationText = pattern
            draft.options["album"] = .text("{folder} Album")
            draft.embedSavedXMP = false
            draft.filenamePattern = "{creator}_{original}_{sequence}"
            draft.enabledFields = [.folder, .caption]
            let preset = ExportDestination(name: "Studio", target: .plugin(try draft.pluginSettings()), client: "Editorial",
                                           copyLinkAutomatically: copyLink)
            try draft.destinations.put(preset)
            draft.chooseDestination(preset.id)
            return draft
        }
    }

    /// tools/qualification/test-application-export.sh builds the local receiver in a unique directory.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["FRAME_REVIEW_QA_RECEIVER"] != nil))
    func localApplicationKeyHandoff() async throws {
        _ = NSApplication.shared
        let receiver = URL(filePath: try #require(ProcessInfo.processInfo.environment["FRAME_REVIEW_QA_RECEIVER"]))
        try #require(Bundle(url: receiver)?.bundleIdentifier == "org.framereview.qa.receiver")
        let marker = receiver.deletingLastPathComponent().appending(path: "received.json")
        try #require(!FileManager.default.fileExists(atPath: marker.path))
        let prefix = "FR-App-QA-\(UUID())-"
        let shoot = try await Shoot(jobs: ["Alpha","Beta","Alpha"], filePrefix: prefix)
        defer {
            if let trash = try? FileManager.default.url(for: .trashDirectory, in: .userDomainMask, appropriateFor: shoot.photos, create: false),
               let files = try? FileManager.default.contentsOfDirectory(at: trash, includingPropertiesForKeys: nil) {
                for file in files where file.lastPathComponent.hasPrefix(prefix) { try? FileManager.default.removeItem(at: file) }
            }
            shoot.remove()
        }
        let workspace = shoot.workspace
        // Shoot builds its tab directly. Install the same folder observer as
        // Workspace.open so late Launch Services attribute changes are visible.
        workspace.watchFolder(in: shoot.tab)
        let workflow = workspace.exports
        let draft = try #require(workflow.draft)
        let open = try ExportDestination.application(receiver)
        try draft.destinations.put(open)
        var move = draft.destinations.duplicate(open)
        move.applicationMove = .init()
        move.mixedValues = .separate
        move.files = .jpegOnly
        let target = shoot.root.appending(path: "Delivered")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try draft.setDestinationFolder(target)
        draft.subfolderPattern = "{jobid}"
        move.applicationMove = try draft.applicationMoveSettings(for: move)
        try draft.destinations.put(move)
        let inputs = draft.captures.map { $0.primary.url }
        let images = try inputs.map { try Data(contentsOf: $0) }
        let suffix = ["Alpha", "Beta", "Alpha"]
        let outputs = inputs.enumerated().map { target.appending(path: suffix[$0.offset] + "/" + $0.element.lastPathComponent) }
        for moving in [false, true] {
            let current = try #require(workflow.draft)
            current.chooseDestination(moving ? open.id : move.id)
            let host = NSHostingController(rootView: ExportWindowView(workspace: workspace))
            host.sceneBridgingOptions = .all
            let window = NSWindow(contentViewController: host)
            window.isReleasedWhenClosed = false
            window.setFrameOrigin(NSPoint(x: -2000, y: -2000))
            workflow.windowVisible = false
            window.makeKeyAndOrderFront(nil)
            defer { window.close() }
            for _ in 0..<200 where !workflow.windowVisible || workflow.loadingPlugins {
                try await Task.sleep(for: .milliseconds(15))
            }
            try await Task.sleep(for: .milliseconds(140))
            try #require(workflow.pickerWindow === window && window.isVisible && !workflow.loadingPlugins)
            func key(_ characters: String, code: UInt16, flags: NSEvent.ModifierFlags = []) throws {
                let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
                if !window.performKeyEquivalent(with: event) { window.sendEvent(event) }
            }
            try key(moving ? "\u{F701}" : "\u{F700}", code: moving ? 125 : 126, flags: [.function, .numericPad])
            try await Task.sleep(for: .milliseconds(120))
            try #require(current.destinations.selection == (moving ? move.id : open.id), "Wrong keyboard selection")
            let start = ContinuousClock.now
            try key("\r", code: 36)
            for _ in 0..<350 where window.isVisible && current.error == nil { try await Task.sleep(for: .milliseconds(15)) }
            try #require(!window.isVisible && workflow.draft == nil, "Picker stayed open. \(current.error ?? "No error")")
            print("Picker closed after \(start.duration(to: .now)) moving=\(moving)")
            for _ in 0..<500 where !FileManager.default.fileExists(atPath: marker.path) && workspace.notice == nil {
                try await Task.sleep(for: .milliseconds(15))
            }
            try #require(FileManager.default.fileExists(atPath: marker.path), "\(workspace.notice ?? "Receiver did not report")")
            let paths = try JSONDecoder().decode([String].self, from: Data(contentsOf: marker))
            let expected = moving ? outputs : inputs
            #expect(paths.map { PhotoLibrary.canonicalPath(for: URL(filePath: $0)) } == expected.map(PhotoLibrary.canonicalPath(for:)))
            #expect(try expected.map { try Data(contentsOf: $0) } == images)
            #expect(inputs.allSatisfy { FileManager.default.fileExists(atPath: $0.path) != moving })
            for image in expected {
                #expect(FileManager.default.fileExists(atPath: image.deletingPathExtension().appendingPathExtension("xmp").path))
            }
            print("Received and decoded all \(paths.count) JPEGs. Verified paths and XMP. moving=\(moving)")
            try FileManager.default.removeItem(at: marker)
            try await Task.sleep(for: .milliseconds(400))
            if !moving {
                // Wait for the actual change notification before taking another
                // snapshot. Never substitute a newer file into an accepted job.
                for _ in 0..<200 where shoot.tab.captures.contains(where: { !$0.primary.isCurrent() }) {
                    try await Task.sleep(for: .milliseconds(15))
                }
                await shoot.tab.scanTask?.value
                try #require(shoot.tab.captures.map { $0.primary.url } == inputs)
                try #require(shoot.tab.captures.allSatisfy { $0.primary.isCurrent() })
                workspace.beginExport()
            }
        }
        await shoot.tab.scanTask?.value
        workspace.runReviewHistory(.undo)
        await workspace.reviewUndoTask?.value
        await shoot.tab.scanTask?.value
        #expect(inputs.allSatisfy { FileManager.default.fileExists(atPath: $0.path) },
                "Undo failed. \(workspace.jobOutcomes.first?.message ?? "No error")")
        #expect(outputs.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        await workspace.writeTask?.value
    }

    private func wait(_ workspace: Workspace) async throws {
        try await wait(workspace.exports)
    }

    private func wait(_ workflow: ExportWorkflow) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while workflow.isWorking && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(!workflow.isWorking)
    }

    /// Opt-in only. Keep the temporary catalog open until Capture One is done with its files.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["FRAME_REVIEW_LIVE_CAPTURE_ONE"] != nil))
    func liveCaptureOneAddsOnlyMissingOriginals() async throws {
        _ = NSApplication.shared
        let path = try #require(ProcessInfo.processInfo.environment["FRAME_REVIEW_LIVE_CAPTURE_ONE"])
        let shoot = try await Shoot(parent: URL(filePath: path), uniqueName: true, jobs: [nil, nil])
        let workspace = shoot.workspace
        defer { workspace.close(shoot.tab) }
        let package = try ExportNativePackage.bundled("CaptureOne")
        let originals = try shoot.tab.captures.map { try Data(contentsOf: $0.primary.url) }
        print("Disposable Capture One test in \(shoot.photos.path)")
        let first = try #require(shoot.tab.captures.first)
        for (index, count) in [(0, 1), (0, 2), (0, 2), (1, 2)] {
            let item = try package.destination(package.presets[index])
            workspace.exports.draft = nil
            if count == 1 { workspace.select(first.id, surfaceMode: .grid) } else { workspace.selectAll() }
            workspace.beginExport()
            let draft = try #require(workspace.exports.draft)
            draft.nativePackages = [package]
            draft.destinations = .init(items: [item], selection: item.id)
            try #require(draft.captures.count == count)
            try await workspace.sendToApplication(draft)
            let task = try #require(workspace.captureOneCatalogTask)
            let id = try #require(workspace.captureOneCatalogStatus?.id)
            await task.value
            let receipt = try #require(workspace.captureOneCatalogReceipts[id],
                                       "Capture One stopped before submission. \(workspace.jobOutcomes.first?.message ?? workspace.notice ?? "")")
            try #require(receipt.phase == .verified, "Unverified. \(receipt.detail ?? "")")
            let suffix = index == 0 ? ".cocatalog" : " Selects.cocatalog"
            #expect(receipt.catalog.lastPathComponent == shoot.photos.lastPathComponent + suffix)
            #expect(receipt.originals.count == count)
            print("Verified \(count) referenced originals in \(receipt.catalog.path)")
        }
        // A same-named document in a different folder can be reported with the old ID.
        let duplicateName = shoot.photos.lastPathComponent + " Selects"
        await #expect(throws: CaptureOneHandoffNotStarted.self) {
            try await CaptureOneCatalog.create(name: duplicateName, in: shoot.root, originals: [first.primary.url])
        }
        #expect(!FileManager.default.fileExists(atPath: shoot.root.appending(path: duplicateName + ".cocatalog").path))
        #expect(try shoot.tab.captures.map { try Data(contentsOf: $0.primary.url) } == originals)
    }

    @Test func automationTimeoutDoesNotWaitForALateResponse() async {
        await #expect(throws: CaptureOneVerificationPending.self) {
            let _: Int = try await CaptureOneCatalog.waitForAutomation(timeout: .milliseconds(15), expire: {}) { finish in
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(50)) { finish(.success(1)) }
            }
        }
        try? await Task.sleep(for: .milliseconds(70))
    }

    @Test func pickerShowsTheResolvedCatalogNamesWithoutFilenames() async throws {
        _ = NSApplication.shared
        let shoot = try await Shoot()
        defer { shoot.remove() }
        var saved = SavedWorkspace()
        saved.externalEditorPreferences = ExternalEditorPreferences()
        saved.externalEditorPreferences?.target = .captureOne
        let draft = try #require(shoot.workspace.exports.draft)
        draft.destinations = .initial(for: saved)
        draft.chooseDestination(draft.destinations.selection)
        var catalogs: [String] = []
        for item in draft.destinations.items where item.nativePlugin == .captureOneCatalog {
            let groups = try await draft.exportNaming(for: item).groups(draft.captures)
            catalogs += groups.map(\.destination)
        }
        #expect(catalogs == ["Shoot", "Shoot Selects"])
        #expect(draft.filenamePattern.isEmpty)
        guard let directory = ProcessInfo.processInfo.environment["FRAME_REVIEW_EXPORT_QA_DIRECTORY"] else { return }
        let panel = ExportWindowView(workspace: shoot.workspace)
            .environment(\.colorScheme, .dark)
            .background(Color(nsColor: .windowBackgroundColor))
        let host = NSHostingView(rootView: panel)
        let rect = NSRect(x: 0, y: 0, width: 420, height: 332)
        let window = NSWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(240))
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let file = URL(filePath: directory, directoryHint: .isDirectory).appending(path: "Destinations.png")
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: file)
    }

    @Test func nativePackagesAndFirstUsePreserveBothCatalogRecipes() async throws {
        let shoot = try await Shoot()
        defer { shoot.remove() }
        let source = try #require(ExportProtocol.pluginGuideURL).deletingLastPathComponent().appending(path: "ExportPlugins")
        let folder = shoot.root.appending(path: "Installed")
        try FileManager.default.copyItem(at: source, to: folder)
        let discovery = try ExportPluginRunner.discover(in: folder)
        #expect(discovery.issues.isEmpty && discovery.plugins.isEmpty && discovery.native.count == 3)
        let catalog = try #require(discovery.native.first { $0.action == .captureOneCatalog })
        var saved = SavedWorkspace()
        saved.externalEditorPreferences = ExternalEditorPreferences()
        saved.externalEditorPreferences?.target = .captureOne
        let initial = ExportDestinations.load(from: saved)
        #expect(initial.items.compactMap(\.catalogName) == ["{folder}", "{folder} Selects"])
        #expect(initial.selected?.catalogBehavior == .addOrCreate)
        let existing = shoot.photos.appending(path: "Shoot.cocatalog", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: false)
        try Data().write(to: existing.appending(path: "Shoot.cocatalogdb"))
        let draft = try #require(shoot.workspace.exports.draft)
        let root = try #require(shoot.tab.scanRootIdentity)
        for (offset, recipe) in catalog.presets.enumerated() {
            let item = try catalog.destination(recipe)
            let groups = try await draft.exportNaming(for: item).groups(draft.captures)
            let plan = try await shoot.workspace.catalogPlan(groups, source: shoot.tab.lease, root: root,
                                                             window: .contactSheet, files: .primaryOriginal, behavior: .addOrCreate, jobID: UUID())
            let step = try #require(plan.first)
            #expect(step.request.preferredName == (offset == 0 ? "Shoot" : "Shoot Selects"))
            if offset != 0 { #expect(step.request.catalogName == "Shoot Selects") }
            #expect(step.existing == (offset == 0 ? existing : nil))
            #expect(step.request.originals.count == 2)
            #expect(item.files == .primaryOriginal)
        }
        try Data().write(to: shoot.photos.appending(path: "Shoot Selects.cocatalog"))
        let blocked = try await draft.exportNaming(for: catalog.destination(catalog.presets[1])).groups(draft.captures)
        await #expect(throws: HandoffAdmissionError.self) {
            try await shoot.workspace.catalogPlan(blocked, source: shoot.tab.lease, root: root,
                                                   window: .contactSheet, files: .primaryOriginal, behavior: .addOrCreate, jobID: UUID())
        }
        try Data().write(to: folder.appending(path: "CaptureOne/export"))
        let conflict = try ExportPluginRunner.discover(in: folder)
        #expect(conflict.native.count == 2 && conflict.issues.count == 1)
        #expect(throws: (any Error).self) { try ExportNaming.validateCatalog("{folder}/../x") }
        #expect(throws: (any Error).self) { try ExportNaming.validateCatalog("{original}") }
    }

    @Test(arguments: ["pending", "cancel", "refused", "success", "failed", "interrupted"])
    func groupedCatalogRequestsAdvanceOnlyAfterVerification(_ result: String) async throws {
        let shoot = try await Shoot()
        defer { shoot.remove() }
        let workspace = shoot.workspace
        let draft = try #require(workspace.exports.draft)
        let package = try ExportNativePackage.bundled("CaptureOne")
        var item = try package.destination(package.presets[0])
        item.catalogName = "{jobid} Selects"
        item.catalogBehavior = .ask
        draft.nativePackages = [package]
        draft.destinations = .init(items: [item], selection: item.id)
        await #expect(throws: ExportValuePrompt.self) { try await workspace.sendToApplication(draft) }
        #expect(workspace.captureOneCatalogRequest == nil)
        #expect(workspace.captureOneCatalogReceipts.isEmpty)
        draft.resolution.separate = true
        try await workspace.sendToApplication(draft)
        let first = try #require(workspace.captureOneCatalogRequest)
        let batch = try #require(first.batchID)
        #expect(first.originals.count == 1)
        let other = ReviewTab(lease: FolderLease(shoot.root))
        workspace.folderTabs.append(other)
        defer { workspace.close(other) }
        let task = try #require(workspace.createCaptureOneCatalog(first) { name, folder, originals in
            #expect(originals == first.originals.map(\.url))
            #expect(workspace.captureOneCatalogStatus?.id == batch)
            workspace.folderTabs.activate(other.id)
            if result == "pending" { throw CaptureOneVerificationPending(message: "Check this import.") }
            return folder.appending(path: name + ".cocatalog")
        })
        await task.value
        #expect(workspace.captureOneCatalogReceipts.count == 1)
        #expect(workspace.captureOneCatalogReceipts.values.first?.batchID == batch)
        if result == "pending" {
            #expect(workspace.captureOneCatalogRequest == nil)
            let record = try #require(workspace.captureOneCatalogReceipts.values.first)
            #expect(record.phase == .awaitingVerification)
            #expect(!record.canRetryImport)
            #expect(record.unverifiedStatus?.id == batch)
            let issue = try #require(workspace.jobOutcomes.first { $0.id == batch })
            #expect(issue.message?.contains("0 accepted · 0 failed · 1 unconfirmed · 1 unsent") == true)
            #expect(workspace.catalogDelivery.unverifiedOutcomes.first?.message == issue.message)
            #expect(workspace.catalogDelivery.receipt(for: batch)?.id == record.id)
            let check = try #require(workspace.checkCaptureOneResult(batch) { catalog, urls, _ in
                #expect(urls == first.originals.map(\.url))
                return catalog
            })
            await check.value
            #expect(workspace.captureOneCatalogReceipts[record.id]?.phase == .verified)
            #expect(workspace.captureOneCatalogRequest == nil)
            #expect(workspace.captureOneCatalogReceipts.count == 1)
            let checked = try #require(workspace.jobOutcomes.first { $0.id == batch })
            #expect(checked.phase == .failed)
            #expect(checked.message?.contains("1 accepted · 0 failed · 0 unconfirmed · 1 unsent") == true)
        } else {
            #expect(!workspace.jobOutcomes.contains { $0.workflow == .captureOneCatalog })
            let second = try #require(workspace.captureOneCatalogRequest)
            #expect(second.batchID == batch)
            #expect(workspace.activeTab === other && second.source === shoot.tab.lease)
            #expect(Set([first.name, second.name]) == ["Alpha Selects", "Beta Selects"])
            #expect(second.originals.count == 1 && second.originals.first?.url != first.originals.first?.url)
            #expect(workspace.createCaptureOneCatalog(first) { _, _, _ in
                Issue.record("An old chooser submitted the same handoff twice.")
                return shoot.photos
            } == nil)
            if result == "interrupted" {
                await workspace.jobLog.flush()
                let support = shoot.root.appending(path: "Support", directoryHint: .isDirectory)
                let receipt = try #require(workspace.captureOneCatalogReceipts[first.receiptID])
                #expect(receipt.openBatch?.targets.map(\.id) == [first.receiptID, second.receiptID])
                var previous: [UUID]?
                for _ in 0..<2 {
                    let reopened = testWorkspace(supportDirectory: support)
                    await reopened.inspectInterruptedCatalogs().value
                    let entries = await reopened.jobLog.snapshot(matching: .init(jobID: batch)).entries
                    let parent = try #require(entries.first { $0.id == batch })
                    #expect(entries.count { $0.id == batch } == 1)
                    #expect(parent.message.contains("1 accepted · 0 failed · 0 unconfirmed · 1 unsent"))
                    #expect(parent.affectedPath == second.preferredName)
                    #expect(entries.count { $0.id == first.receiptID && $0.step == "Accepted" } == 1)
                    #expect(entries.count { $0.id == second.receiptID && $0.step == "Unsent" } == 1)
                    let summary = await reopened.jobLog.footerSummary(since: .distantPast)
                    reopened.reviewActivity.apply(summary)
                    #expect(reopened.reviewActivity.issues.map(\.id) == [batch])
                    #expect(reopened.captureOneCatalogReceipts.count == 1)
                    #expect(reopened.captureOneCatalogReceipts[first.receiptID]?.phase == .verified)
                    #expect(reopened.captureOneCatalogReceipts[first.receiptID]?.openBatch == nil)
                    #expect(reopened.captureOneCatalogRequest == nil && reopened.captureOneCatalogTask == nil)
                    #expect(reopened.catalogDelivery.queue == nil)
                    if let previous { #expect(entries.map(\.id) == previous) }
                    previous = entries.map(\.id)
                }
                return
            }
            if result == "cancel" {
                workspace.catalogDelivery.dismissRequest()
            } else if result == "refused" {
                second.name = "/"
                #expect(workspace.createCaptureOneCatalog(second) { _, _, _ in
                    Issue.record("An invalid destination was submitted.")
                    return shoot.photos
                } == nil)
            } else {
                let task = try #require(workspace.createCaptureOneCatalog(second) { name, folder, originals in
                    #expect(workspace.captureOneCatalogStatus?.id == batch)
                    #expect(originals == second.originals.map(\.url))
                    if result == "failed" { throw CaptureOneHandoffNotStarted(detail: "Unavailable.") }
                    return folder.appending(path: name + ".cocatalog")
                })
                await task.value
            }
            let status = try #require(workspace.jobOutcomes.first { $0.id == batch })
            #expect(status.phase == (result == "success" ? .done : result == "cancel" ? .stopped : .failed))
            #expect(status.message?.contains(result == "success" ? "2 accepted" : "1 accepted") == true)
            #expect(status.message?.contains(result == "failed" ? "1 failed" : "0 failed") == true)
            #expect(status.message?.contains(result == "cancel" || result == "refused" ? "1 unsent" : "0 unsent") == true)
            #expect(workspace.captureOneCatalogReceipts.count == (result == "success" ? 2 : 1))
            #expect(workspace.captureOneCatalogReceipts.values.allSatisfy { $0.batchID == batch })
            let entries = await workspace.jobLog.snapshot(matching: .init(jobID: batch)).entries
            #expect(entries.count { $0.id == batch && $0.step == status.phase.title } == 1)
            #expect(entries.count { $0.id == first.receiptID && $0.step == "Accepted" } == 1)
            #expect(entries.count { $0.id == second.receiptID } == 1)
        }
        #expect(workspace.jobOutcomes.count { $0.workflow == .captureOneCatalog } == 1)
        #expect(workspace.catalogDelivery.queue == nil)
        #expect(workspace.handoffAdmissionCaptureIDs.isEmpty)
    }

    @Test func moveAndOpenResolvesMixedJobsBeforeCopyingAnyFiles() async throws {
        let shoot = try await Shoot()
        defer { shoot.remove() }
        let workspace = shoot.workspace
        let draft = try #require(workspace.exports.draft)
        let output = shoot.root.appending(path: "Selects")
        let conflicting = output.appending(path: "Beta/Photo1.jpg")
        try FileManager.default.createDirectory(at: conflicting.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("Keep".utf8).write(to: conflicting)
        var item = try ExportDestination.application(URL(filePath: "/System/Applications/Preview.app"))
        item.applicationMove = .init()
        try draft.setDestinationFolder(output)
        draft.subfolderPattern = "../{jobid}"
        #expect(throws: TransferNamingError.self) { try draft.applicationMoveSettings(for: item) }
        draft.subfolderPattern = "{jobid}"
        item.applicationMove = try draft.applicationMoveSettings(for: item)
        try draft.destinations.put(item)
        draft.chooseDestination(item.id)
        var calls = 0
        let launch: Workspace.ExportApplicationLauncher = { _, _, _ in calls += 1 }
        await #expect(throws: ExportValuePrompt.self) { try await workspace.sendToApplication(draft, launch: launch) }
        #expect(!FileManager.default.fileExists(atPath: output.appending(path: "Alpha").path))
        draft.resolution.separate = true
        await #expect(throws: FileOperationError.self) { try await workspace.sendToApplication(draft, launch: launch) }
        #expect(calls == 0)
        #expect(try Data(contentsOf: conflicting) == Data("Keep".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: output.appending(path: "Alpha").path).isEmpty)
        #expect(draft.captures.flatMap(\.files).allSatisfy { $0.isCurrent() })
    }

    @Test(arguments: ["raw", "tiff", "dedicated", "otherPlugin"])
    func localFolderChecksCompanionOwnershipBeforeSendingAnyGroup(_ scenario: String) async throws {
        let shoot = try await Shoot()
        defer { shoot.remove() }
        let manager = FileManager.default
        let repo = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let plugins = shoot.root.appending(path: "Plugins")
        let package = plugins.appending(path: "LocalFolder")
        let output = shoot.root.appending(path: "Output", directoryHint: .isDirectory)
        let target = output.appending(path: "Final", directoryHint: .isDirectory)
        for url in [plugins, target] { try manager.createDirectory(at: url, withIntermediateDirectories: true) }
        try manager.copyItem(at: repo.appending(path: "Examples/ExportExtensions/LocalFolder"), to: package)
        if scenario == "otherPlugin" {
            let descriptor = ExportPluginDescriptor(protocolVersion: 2, identifier: "org.example.folders", displayName: "Folders",
                destinationLabel: "Folder", destinationKind: .folder, acceptedFileKinds: [.raw, .raster])
            try JSONEncoder().encode(descriptor).write(to: package.appending(path: "extension.json"))
        }
        let plugin = try #require(try ExportPluginRunner.discover(in: plugins).plugins.first)
        let source = shoot.photos.appending(path: scenario == "raw" ? "Frame.NEF" : "Incoming.tif")
        let image = target.appending(path: "Frame.jpg")
        let sidecar = target.appending(path: scenario == "dedicated" ? "Frame.jpg.xmp" : "Frame.xmp")
        try Data([1]).write(to: source)
        try Data([2]).write(to: image)
        try Data([3]).write(to: sidecar)
        let incoming = try #require(try PhotoLibrary.currentCapture(containing: source))
        let root = try #require(IngestDirectorySnapshot(output))
        var first = ExportGroup(destination: root.url.path, options: [:], fieldsRead: [], context: [:])
        first.captures = [try #require(shoot.tab.captures.first)]
        var last = ExportGroup(destination: root.url.appending(path: target.lastPathComponent).path, options: [:], fieldsRead: [], context: [:])
        last.captures = [incoming]
        if scenario != "raw" { last.stems[incoming.id] = "Frame" }
        let batch = ExportBatch(id: UUID(), groups: [first, last], plugin: plugin, name: "Folder", destination: root,
                                embedSavedJPEG: false, fields: [], fileTypes: [.raw, .jpeg, .otherRaster], expectsShareURL: false)
        let store = shoot.workspace.exports.store
        let result = await batch.run(store: store, launch: Self.acceptGroup)
        if scenario == "dedicated" || scenario == "otherPlugin" {
            #expect(result.isSuccessful)
        } else {
            #expect(result.problem?.contains("Frame") == true)
            #expect(result.records.isEmpty)
            #expect(try await store.recent().isEmpty)
            #expect(try manager.contentsOfDirectory(atPath: store.jobsRoot.path).isEmpty)
        }
        #expect(try Data(contentsOf: sidecar) == Data([3]))
        #expect(try PhotoLibrary.currentCapture(containing: image)?.sidecar == sidecar)
    }

    @Test func localFolderHandoffClosesPickerAndPublishesOnlyTheSelectedCopies() async throws {
        _ = NSApplication.shared
        let shoot = try await Shoot()
        defer { shoot.remove() }
        let workspace = shoot.workspace
        let workflow = workspace.exports
        let draft = try #require(workflow.draft)
        let host = NSHostingController(rootView: ExportWindowView(workspace: workspace))
        host.sceneBridgingOptions = .all
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        window.setFrameOrigin(NSPoint(x: -2000, y: -2000))
        workflow.windowVisible = false
        window.orderBack(nil)
        defer { window.close() }
        for _ in 0..<100 where !workflow.windowVisible || workflow.loadingPlugins {
            try await Task.sleep(for: .milliseconds(15))
        }
        try #require(workflow.pickerWindow === window && window.isVisible && !workflow.loadingPlugins)

        let repo = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let plugins = shoot.root.appending(path: "Plugins")
        let output = shoot.root.appending(path: "Output", directoryHint: .isDirectory)
        for url in [plugins, output] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        try FileManager.default.copyItem(at: repo.appending(path: "Examples/ExportExtensions/LocalFolder"),
                                         to: plugins.appending(path: "LocalFolder"))
        draft.plugins = try ExportPluginRunner.discover(in: plugins).plugins
        draft.select("org.framereview.local-folder")
        try draft.setDestinationFolder(output)
        draft.subfolderPattern = "{folder} Finals"
        draft.filenamePattern = "Proof_{sequence}"
        draft.fileTypes = [.jpeg, .xmp]
        try #require(draft.canStart)
        var accepted = 0
        workflow.start(draft, onAccepted: { _ in
            accepted += 1
            #expect(!window.isVisible)
        })
        try await wait(workspace)
        #expect(accepted == 1)
        #expect(!window.isVisible && workflow.draft == nil)
        let record = try #require(workflow.records.first)
        try #require(record.runnerReturned && record.accepted == 2, "\(record.message ?? record.runnerIssue ?? "No receipt")")
        let folder = output.appending(path: "Shoot Finals")
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        #expect(names == ["Proof_0001.jpg", "Proof_0001.xmp", "Proof_0002.jpg", "Proof_0002.xmp"])
        for (index, capture) in shoot.tab.captures.enumerated() {
            for file in capture.files {
                let url = folder.appending(path: "Proof_000\(index + 1)." + file.url.pathExtension)
                #expect(try Data(contentsOf: url) == Data(contentsOf: file.url))
            }
        }
        workspace.beginExport()
        window.orderBack(nil)
        try await Task.sleep(for: .milliseconds(70))
        #expect(window.isVisible && workflow.draft != nil && workflow.draft !== draft)
    }

    @Test func subfoldersRejectSymlinkEscapes() async throws {
        let shoot = try await Shoot()
        defer { shoot.remove() }
        let root = try #require(IngestDirectorySnapshot(shoot.root))
        let outside = root.url.appending(path: "outside")
        try FileManager.default.createSymbolicLink(at: outside, withDestinationURL: shoot.photos)
        let restricted = root.url.appending(path: "Private")
        await #expect(throws: ExportProtocolError.self) {
            try await ExportSubfolder.prepare(outside.appending(path: "test").path, in: root, excluding: restricted)
        }
        #expect(!FileManager.default.fileExists(atPath: shoot.photos.appending(path: "test").path))
        let requested = root.url.appending(path: "Client/Finals")
        let snapshot = try await ExportSubfolder.prepare(requested.path, in: root, excluding: restricted)
        #expect(snapshot.url.path == requested.path)
    }

    @Test func missingFieldsAndPerPhotoNamesNeverPickTheFirstAssignment() async throws {
        let shoot = try await Shoot(jobs: ["Alpha", nil])
        defer { shoot.remove() }
        let draft = try shoot.configure()
        draft.filenamePattern = "{original}_{sequence}"
        let workspace = shoot.workspace
        let selected = draft.captures
        let destination = draft.destinations.selected
        let sidecar = shoot.photos.appending(path: "Photo0.xmp")
        let image = shoot.photos.appending(path: "Photo1.jpg")
        let bytes = try [sidecar, image].map { try Data(contentsOf: $0) }
        workspace.startExport(draft) { _, _, _, _ in Issue.record("Missing input sent to the exporter.") }
        try await wait(workspace)
        let prompt = try #require(draft.valuePrompt)
        #expect(prompt.missingFiles == ["jobid": ["Photo1.jpg"]])
        #expect(prompt.purposes["jobid"] == "name the destination folder")
        #expect(prompt.mixed == ["jobid"])
        #expect(draft.captures == selected && draft.destinations.selected == destination)
        #expect(workspace.exports.records.isEmpty)
        draft.valuePrompt = nil
        draft.resolution = .init(replacements: ["jobid": "Other"], separate: true)
        let split = try await draft.exportNaming().groups(draft.captures)
        #expect(Set(split.map(\.destination)) == ["Editorial/Alpha", "Editorial/Other"])
        draft.resolution = .init(replacements: ["jobid": "../wrong"])
        await #expect(throws: TransferNamingError.self) { try await draft.exportNaming().groups(draft.captures) }
        draft.resolution = .init(replacements: ["jobid": "Both"])
        workspace.startExport(draft) { _, manifest, output, verify in
            try verify()
            let job = try JSONDecoder().decode(ExportJobManifest.self, from: Data(contentsOf: manifest))
            #expect(job.destination == "Editorial/Both")
            #expect(job.captures.count == selected.count)
            #expect(job.options["album"] == .text("Shoot Album"))
            let result = ExportJobResult(protocolVersion: 2, jobID: job.jobID, extensionIdentifier: job.extensionIdentifier,
                                         captures: job.captures.map { .init(id: $0.id, status: .accepted) })
            try JSONEncoder().encode(result).write(to: output)
        }
        try await wait(workspace)
        #expect(workspace.exports.records.first?.hasConfirmedDelivery == true)
        #expect(try [sidecar, image].map { try Data(contentsOf: $0) } == bytes)
        #expect(!FileManager.default.fileExists(atPath: shoot.photos.appending(path: "Photo1.xmp").path))
    }

    /// Opt in to reading an installed preset. Only the test launcher sees prepared files.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["FRAME_REVIEW_NEXTCLOUD_PRESET"] != nil))
    func nextcloudPresetStagesJPEGsOffline() async throws {
        let filepath = try #require(ProcessInfo.processInfo.environment["FRAME_REVIEW_NEXTCLOUD_PRESET"])
        let saved = try JSONDecoder().decode(SavedWorkspace.self, from: Data(contentsOf: URL(filePath: filepath)))
        let shoot = try await Shoot()
        defer { shoot.remove() }
        let workflow = shoot.workspace.exports
        let draft = try #require(workflow.draft)
        draft.destinations = try #require(saved.exportDestinations)
        let item = try #require(draft.destinations.items.first { $0.plugin?.descriptor.identifier == "org.framereview.nextcloud" })
        let directory = URL(filePath: try #require(ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_PACKAGES"]))
        draft.plugins = try ExportPluginRunner.discover(in: directory).plugins
        let transmit = draft.destinations.items.filter { $0.plugin?.descriptor.identifier == "org.framereview.transmit-sftp" }
        for favorite in transmit {
            draft.chooseDestination(favorite.id)
            try #require(draft.canStart && draft.fileTypes == [.jpeg] && draft.filenamePattern.isEmpty)
            #expect(draft.options == favorite.plugin?.options)
            #expect(draft.destination == favorite.plugin?.destination)
            draft.options["subfolder"] = .text("{folder} Finals")
            draft.fileTypes = [.jpeg, .xmp]
            draft.filenamePattern = "{folder}_{sequence}"
            let custom = try draft.pluginSettings()
            let groups = try await draft.exportNaming().groups(draft.captures)
            #expect(groups.count == 1)
            #expect(groups.first?.options["subfolder"] == .text("Shoot Finals"))
            #expect(groups.first?.stems.values.contains("Shoot_0001") == true)
            draft.options["subfolder"] = .text("../other")
            #expect(throws: (any Error).self) { try draft.pluginSettings() }
            draft.chooseDestination(favorite.id)
            #expect(draft.options["subfolder"] == nil && draft.fileTypes == [.jpeg])
            draft.restore(custom)
            #expect(draft.options["subfolder"] == .text("{folder} Finals") && draft.fileTypes == [.jpeg, .xmp])
        }
        draft.select("org.framereview.nextcloud")
        #expect(!draft.expectsShareURL)
        #expect(draft.destination == "{folder}")
        draft.destinationText = "/Outgoing"
        #expect(!draft.expectsShareURL)
        draft.options["access"] = .text("Anyone with link, no expiry")
        #expect(draft.expectsShareURL)
        draft.chooseDestination(item.id)
        try #require(draft.fileTypes == [.jpeg] && draft.filenamePattern.isEmpty && draft.expectsShareURL)
        try #require(draft.canStart && draft.embedSavedXMP && item.copyLinkAutomatically == true)
        let expected = Set(draft.captures.compactMap { $0.raster?.url.lastPathComponent })
        var clipboard: [String] = []
        workflow.clipboardChangeCount = { 0 }
        workflow.copyLinks = { clipboard.append($0); return true }
        shoot.workspace.startExport(draft) { _, manifest, output, verify in
            try verify()
            let job = try JSONDecoder().decode(ExportJobManifest.self, from: Data(contentsOf: manifest))
            #expect(job.extensionIdentifier == "org.framereview.nextcloud")
            #expect(job.destination == "Shoot")
            #expect(job.options["access"] == .text("Anyone with link, no expiry"))
            #expect(job.context == nil && job.captures.allSatisfy { $0.metadata == nil })
            #expect(job.captures.allSatisfy { $0.files.count == 1 && $0.files.first?.kind == .raster })
            #expect(Set(job.captures.flatMap(\.files).map { ($0.path as NSString).lastPathComponent }) == expected)
            let receipt = ExportJobResult(protocolVersion: 2, jobID: job.jobID, extensionIdentifier: job.extensionIdentifier,
                                          captures: job.captures.map { .init(id: $0.id, status: .accepted) },
                                          shareURL: "https://example.org/s/test")
            try JSONEncoder().encode(receipt).write(to: output)
        }
        try await wait(shoot.workspace)
        #expect(clipboard == ["https://example.org/s/test"])
        #expect(shoot.workspace.reviewStatusMessage.text == "Link copied")
    }

    @Test(arguments: ["success", "manual", "newerCopy", "missing", "invalid", "unverified", "stopped", "failed", "interrupted"])
    func copyVerifiedLinksOnce(_ mode: String) async throws {
        let shoot = try await Shoot()
        defer { shoot.remove() }
        let workspace = shoot.workspace
        let draft = try shoot.configure(copyLink: mode != "manual")
        draft.resolution.separate = true
        var copies: [String] = []
        workspace.exports.copyLinks = { copies.append($0); return true }
        workspace.exports.clipboardChangeCount = { 0 }
        let original = try #require(draft.destinations.selected)
        var duplicate = draft.destinations.duplicate(original)
        duplicate.copyLinkAutomatically = false
        let restored = try JSONDecoder().decode(ExportDestination.self, from: JSONEncoder().encode(original))
        #expect(restored.copyLinkAutomatically == (mode != "manual"))
        #expect(duplicate.copyLinkAutomatically == false)
        workspace.startExport(draft) { _, path, result, verify in
            try verify()
            let job = try JSONDecoder().decode(ExportJobManifest.self, from: Data(contentsOf: path))
            let first = job.destination.hasSuffix("Alpha")
            var url: String? = "https://example.org/s/" + (first ? "A" : "B")
            if mode == "missing" { url = nil }
            if mode == "invalid" { url = "file:///private" }
            if mode == "stopped" { await workspace.exports.stop() }
            let status: ExportCaptureStatus = mode == "failed" ? .failed : .accepted
            let receipt = ExportJobResult(protocolVersion: 2, jobID: job.jobID, extensionIdentifier: job.extensionIdentifier,
                                          captures: job.captures.map { .init(id: $0.id, status: status) },
                                          shareURL: url, values: ["folder": "Outgoing/Shoot 2"],
                                          outputIssue: mode == "unverified" ? "Link unconfirmed" : nil)
            try JSONEncoder().encode(receipt).write(to: result)
            if mode == "interrupted" { throw CocoaError(.fileReadCorruptFile) }
        }
        if mode == "newerCopy" { workspace.exports.clipboardChangeCount = { 1 } }
        try await wait(workspace)
        let records = workspace.exports.records.reversed()
        let record = try #require(records.first)
        if mode == "success" || mode == "stopped" {
            let parent = try #require(record.batchID)
            let support = shoot.root.appending(path: "Support", directoryHint: .isDirectory)
            await workspace.jobLog.flush()
            for owner in [workspace, testWorkspace(supportDirectory: support)] {
                let rows = await owner.jobLog.snapshot(matching: .init(jobID: parent)).entries
                let catalog = JobLogCatalog(exports: try await owner.exports.store.jobsForLog())
                func receipt(_ row: JobLogEvent?) -> UUID? {
                    catalog.exportReceiptID(for: parent, entry: row, current: owner.exports.records)
                }
                #expect(receipt(nil) == nil)
                let summary = try #require(rows.first { $0.id == parent })
                #expect(receipt(summary) == nil)
                let unsent = rows.filter { $0.step == "Unsent" }
                #expect(unsent.count == (mode == "stopped" ? 1 : 0))
                for row in unsent { #expect(receipt(row) == nil) }
                for child in records {
                    let row = try #require(rows.first { $0.id == child.id })
                    let id = try #require(receipt(row))
                    #expect(id == child.id)
                    try await owner.exports.loadRecord(id)
                    let loaded = try #require(owner.exports.record(for: id))
                    #expect(loaded.manifest.captures == child.manifest.captures)
                    #expect(loaded.finishedLinks == child.finishedLinks)
                }
            }
        }
        if mode == "success" || mode == "manual" || mode == "newerCopy" {
            #expect(records.count == 2)
            let links = records.compactMap(\.finishedLink)
            #expect(links.count == 2)
            #expect(copies == (mode == "success" ? [links.joined(separator: "\n")] : []))
            #expect(record.deliveryFolder == "Outgoing/Shoot 2")
            let link = try #require(record.finishedLink)
            let store = workspace.exports.store
            _ = try await store.updateDraft(record.id, link: link, status: .requested)
            await #expect(throws: ExportProtocolError.self) {
                try await store.updateDraft(record.id, link: link, status: .requested)
            }
            _ = try await store.updateDraft(record.id, link: link, status: .saved)
            try await workspace.exports.loadRecord(record.id)
            #expect(workspace.exports.record(for: record.id)?.draftStatus == .saved)
            #expect(copies.count == (mode == "success" ? 1 : 0))
        } else {
            #expect(copies.isEmpty)
            #expect(record.finishedLink == nil)
            if ["unverified", "invalid", "missing"].contains(mode) {
                #expect(record.accepted == 1)
                #expect(JobStatus.exportOutcome(record).phase == .failed)
                #expect(record.message != nil)
            }
        }
    }

    @Test(arguments: ["ok", "newerCopy", "short", "duplicate", "unsafe", "both"])
    func directLinksMustBeCompleteBeforeCopying(_ mode: String) async throws {
        let shoot = try await Shoot()
        defer { shoot.remove() }
        let draft = try shoot.configure("Outgoing", copyLink: true)
        let workflow = shoot.workspace.exports
        var copies: [String] = []
        workflow.clipboardChangeCount = { 0 }
        workflow.copyLinks = { copies.append($0); return true }
        let links = ["https://example.org/s/A", "https://example.org/s/B"]
        shoot.workspace.startExport(draft) { _, manifest, result, verify in
            try verify()
            let job = try JSONDecoder().decode(ExportJobManifest.self, from: Data(contentsOf: manifest))
            var output = links
            if mode == "short" { output.removeLast() }
            if mode == "duplicate" { output[1] = links[0] }
            if mode == "unsafe" { output[0] = "file:///private" }
            let receipt = ExportJobResult(protocolVersion: 2, jobID: job.jobID, extensionIdentifier: job.extensionIdentifier,
                captures: job.captures.map { .init(id: $0.id, status: .accepted) },
                shareURL: mode == "both" ? links[0] : nil, shareURLs: output)
            try JSONEncoder().encode(receipt).write(to: result)
        }
        if mode == "newerCopy" { workflow.clipboardChangeCount = { 1 } }
        try await wait(shoot.workspace)
        let id = try #require(workflow.records.first?.id)
        let record = try await workflow.store.record(id)
        let valid = mode == "ok" || mode == "newerCopy"
        #expect(record.accepted == 2)
        #expect(record.finishedLink == nil)
        #expect(record.finishedLinks == (valid ? links : []))
        #expect(copies == (mode == "ok" ? [links.joined(separator: "\n")] : []))
        #expect((record.message == nil) == valid)
    }

    @Test func draftRequiresRecipientAndExactLinkAndBindsContentToRequest() throws {
        let id = UUID()
        let link = "https://example.org/s/123"
        func make(_ address: String, body: String) -> ExportEmailRequest? {
            .init(jobID: id, recipient: address, subject: "Photos", body: body, link: link)
        }
        let address = "client@example.org"
        #expect(make("", body: link) == nil)
        #expect(make("a@example.org\nBcc: b@example.org", body: link) == nil)
        #expect(make(address, body: link + "extra") == nil)
        let request = try #require(make(address, body: link))
        #expect(request.requestID == make(address, body: link)?.requestID)
        #expect(request.requestID != make(address, body: "Hi\n" + link)?.requestID)
    }

    @Test(arguments: ["success", "pending", "failed", "stop", "stopPending"])
    func separateDestinationsStopAtTheFirstUnconfirmedHandoff(_ mode: String) async throws {
        let shoot = try await Shoot()
        defer { shoot.remove() }
        let workspace = shoot.workspace
        let draft = try shoot.configure()
        let originalURLs = draft.captures.map(\.primary.url)
        let initial = try originalURLs.map { try Data(contentsOf: $0) }
        workspace.startExport(draft) { _, _, _, _ in Issue.record("The chooser was bypassed") }
        try await wait(workspace)
        let prompt = try #require(draft.valuePrompt)
        #expect(prompt.mixed == ["jobid"])
        #expect(workspace.exports.records.isEmpty)
        draft.valuePrompt = nil
        draft.resolution.separate = true
        let first = try #require(draft.captures.first)
        let firstName = first.storageStem == "Photo0" ? "Alpha" : "Beta"
        workspace.startExport(draft) { _, manifestURL, resultURL, verify in
            try verify()
            let bytes = try Data(contentsOf: manifestURL)
            let input = try JSONDecoder().decode(ExportJobManifest.self, from: bytes)
            #expect(input.protocolVersion == 2 && input.batchID != nil)
            #expect(input.captures.count == 1)
            #expect(input.context == ["folder": "Shoot"])
            #expect(input.options["album"] == .text("Shoot Album"))
            let capture = try #require(input.captures.first)
            let path = try #require(capture.files.first?.path)
            let index = path.contains("Studio_Photo0_") ? 0 : 1
            #expect(capture.metadata == ["caption": ["Caption \(index)"]])
            #expect(!String(decoding: bytes, as: UTF8.self).contains("originalPaths"))
            #expect(input.destination == (index == 0 ? "Editorial/Alpha" : "Editorial/Beta"))
            let isFirst = input.destination.hasSuffix(firstName)
            let statuses = await workspace.displayedJobStatuses
            let active = try #require(statuses.first { $0.workflow == .export })
            #expect(active.id == input.batchID)
            let current = await workspace.exports.records
            #expect(JobLogCatalog().exportReceiptID(for: active.id, entry: nil, current: current, sending: input.jobID) == input.jobID)
            if isFirst, mode == "stop" || mode == "stopPending" { await workspace.exports.stop(jobID: active.id) }
            if isFirst, mode == "pending" || mode == "stopPending" { return }
            let status: ExportCaptureStatus = isFirst && mode == "failed" ? .failed : .accepted
            let output = ExportJobResult(protocolVersion: 2, jobID: input.jobID, extensionIdentifier: input.extensionIdentifier,
                                         captures: [.init(id: capture.id, status: status, outputIdentifier: "remote-\(index)")],
                                         shareURL: "https://example.org/share/\(index)", galleryURL: "https://example.org/g/\(index)",
                                         values: ["id": "gallery-\(index)"])
            try JSONEncoder().encode(output).write(to: resultURL)
        }
        try await wait(workspace)
        let records = try await workspace.exports.store.recent()
        #expect(records.count == (mode == "success" ? 2 : 1))
        #expect(Set(records.compactMap(\.batchID)).count == 1)
        let parent = try #require(records.first?.batchID)
        await workspace.jobLog.flush()
        let log = await workspace.jobLog.snapshot(matching: .init(jobID: parent))
        #expect(log.entries.count { $0.step == "Start" } == records.count)
        #expect(log.entries.count { $0.step == "Stop requested" } == (mode.hasPrefix("stop") ? 1 : 0))
        let result = try #require(workspace.jobOutcomes.first { $0.id == parent })
        #expect(result.phase == (mode == "success" ? .done : (mode.hasPrefix("stop") ? .stopped : .failed)))
        if mode == "stopPending" { #expect(result.message?.contains("1 unconfirmed · 1 unsent") == true) }
        #expect(result.message?.contains(mode == "success" ? "2 accepted" : "1 unsent") == true)
        #expect(workspace.jobOutcomes.allSatisfy { status in !records.contains { $0.id == status.id } })
        #expect(records.filter { $0.failed == 1 }.count == (mode == "failed" ? 1 : 0))
        for record in records {
            #expect(record.logJob.destination == "Studio · " + (record.manifest.destination.hasSuffix("Alpha") ? "Alpha" : "Beta"))
        }
        for record in records where record.accepted == 1 {
            #expect(record.galleryURL != nil && record.shareURL != nil && record.values?["id"] != nil)
        }
        #expect(try originalURLs.map { try Data(contentsOf: $0) } == initial)
    }
}
