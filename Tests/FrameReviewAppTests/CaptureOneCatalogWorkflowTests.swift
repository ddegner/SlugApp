import CoreGraphics
import Foundation
import FrameReviewCore
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewApp

@MainActor
struct CaptureOneCatalogWorkflowTests {
    @Test func catalogPluginReusesANamedCatalogAndSuggestsANewOneWithoutSwitchingClients() async throws {
        let fixture = try Fixture(names: ["Pair.ARW", "Pair.JPG"])
        defer { fixture.remove() }
        let existing = try fixture.createCatalog("Client A")
        _ = try fixture.createCatalog("Shoot Files")
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        let pair = try #require(tab.visible.first)
        tab.selection = [pair.id]
        tab.focus = pair.id
        workspace.beginExport()
        let draft = try #require(workspace.exports.draft)
        var a = NativeExportPlugin.captureOneCatalog.preset(preferences: nil)
        a.name = "Client A Selects"
        a.catalogName = " Client A.cocatalog  "
        a.files = .rawOnly
        try draft.destinations.put(a)
        var b = draft.destinations.duplicate(try #require(draft.destinations.selected))
        #expect(b.catalogName == "Client A")
        b.name = "Client B Selects"
        b.catalogName = "../Client B"
        #expect(throws: HandoffAdmissionError.self) { try draft.destinations.put(b) }
        b.catalogName = "Client B"
        b.files = .jpegOnly
        try draft.destinations.put(b)
        let data = try JSONEncoder().encode(draft.destinations)
        draft.destinations = try JSONDecoder().decode(ExportDestinations.self, from: data)
        for preset in [a, b] {
            draft.chooseDestination(preset.id)
            try await workspace.sendToApplication(draft) { _, _, _ in Issue.record("Expected the catalog chooser") }
            let request = try #require(workspace.captureOneCatalogRequest)
            #expect(request.defaultExistingCatalog == (preset.id == a.id ? existing : nil))
            #expect(request.originals.map(\.url.lastPathComponent) == [preset.id == a.id ? "Pair.ARW" : "Pair.JPG"])
            if preset.id == b.id { #expect(request.name == "Client B") }
            workspace.catalogDelivery.dismissRequest()
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.photos.appending(path: "Client B.cocatalog").path))
        #expect(workspace.captureOneCatalogReceipts.isEmpty)
    }

    @Test func handsOffOnlyTheSelectedPrimaryOriginalsInReviewOrder() async throws {
        let fixture = try Fixture(names: ["01 RAW pair.ARW", "01 RAW pair.JPG", "02 Unselected.JPG", "03 Single.JPG"])
        defer { fixture.remove() }
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        let raw = try #require(tab.visible.first { $0.filename == "01 RAW pair.ARW" })
        let single = try #require(tab.visible.first { $0.filename == "03 Single.JPG" })
        let unselected = try #require(tab.visible.first { $0.filename == "02 Unselected.JPG" })
        try #require(raw.isPair)
        tab.selection = [single.id, raw.id]
        try #require(workspace.canBeginExport)
        try await workspace.openTestCatalog()
        let request = try #require(workspace.captureOneCatalogRequest)
        #expect(request.name == "Shoot Files")
        #expect(request.selectionLabel == "2 selected photos")
        #expect(request.existingCatalogs.isEmpty)
        #expect(request.defaultExistingCatalog == nil)
        request.name = "  Final Selects.cocatalog  "
        // The request retains the selected files even if the review selection changes.
        tab.selection = [unselected.id]

        let catalog = fixture.photos.appending(path: "Final Selects.cocatalog", directoryHint: .isDirectory)
        let handoff = workspace.createCaptureOneCatalog(request) { name, folder, originals in
            #expect(name == "Final Selects")
            #expect(folder.path == fixture.photos.path)
            #expect(originals == [raw.primary.url, single.primary.url])
            return catalog
        }
        let task = try #require(handoff)
        #expect(workspace.captureOneCatalogRequest == nil)
        #expect(workspace.displayedJobStatus?.phase == .running)
        #expect(workspace.handoffAdmissionCaptureIDs == [raw.id, single.id])
        #expect(!workspace.canBeginExport)
        await task.value

        let outcome = try #require(workspace.displayedJobStatus)
        #expect(outcome.workflow == .captureOneCatalog)
        #expect(outcome.phase == .done)
        #expect(outcome.destination == catalog.path)
        #expect(outcome.message == "2 photos added by reference.")
        #expect(workspace.handoffAdmissionCaptureIDs.isEmpty)
        await workspace.jobLog.flush()
        let log = await workspace.jobLog.snapshot(matching: .init(jobID: outcome.id))
        #expect(Set(log.entries.map(\.step)) == ["Started", "Done"])
        #expect(log.entries.allSatisfy { $0.affectedPath == catalog.path })
    }

    @Test func checksAnExistingCatalogAgainstTheSelectedOriginalsAfterRestart() async throws {
        let fixture = try Fixture(names: ["Selected.NEF", "Unselected.JPG"])
        defer { fixture.remove() }
        let matchingName = try fixture.createCatalog("Shoot Files")
        let chosen = try fixture.createCatalog("Chosen")
        let subfolder = fixture.photos.appending(path: "Nested", directoryHint: .isDirectory)
        _ = try fixture.createCatalog("Nested Catalog", in: subfolder)
        let incomplete = fixture.photos.appending(path: "Incomplete.cocatalog", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: incomplete, withIntermediateDirectories: true)
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        let selected = try #require(tab.visible.first { $0.filename == "Selected.NEF" })
        tab.selection = [selected.id]
        try await workspace.openTestCatalog()
        let request = try #require(workspace.captureOneCatalogRequest)
        #expect(request.existingCatalogs == [chosen, matchingName])
        #expect(request.defaultExistingCatalog == matchingName)
        #expect(request.name == "Shoot Files 2")

        let task = try #require(workspace.addToCaptureOneCatalog(request, catalog: chosen) { actualCatalog, originals in
            #expect(actualCatalog == chosen)
            #expect(originals == [selected.primary.url])
            throw CaptureOneVerificationPending(message: "Capture One is still importing.")
        })
        await task.value
        let outcome = try #require(workspace.displayedJobStatus)
        #expect(outcome.phase == .failed)
        #expect(outcome.destination == chosen.path)
        #expect(workspace.captureOneCatalogReceipts[outcome.id]?.allowOtherImages == true)
        #expect(workspace.handoffAdmissionCaptureIDs.isEmpty)

        let (reopened, reopenedTab) = try await fixture.open()
        defer { reopened.close(reopenedTab) }
        let reopenedOriginal = try #require(reopenedTab.visible.first { $0.filename == "Selected.NEF" })
        reopenedTab.selection = [reopenedOriginal.id]
        try await reopened.openTestCatalog()
        let repeated = try #require(reopened.captureOneCatalogRequest)
        #expect(reopened.addToCaptureOneCatalog(repeated, catalog: chosen) { _, _ in
            Issue.record("An existing catalog with an unconfirmed import received a second submission.")
            return chosen
        } == nil)
        reopened.notice = nil

        let recheck = try #require(reopened.checkCaptureOneResult(outcome.id) { actualCatalog, originals, allowOtherImages in
            #expect(actualCatalog == chosen)
            #expect(originals == [selected.primary.url])
            #expect(allowOtherImages)
            return actualCatalog
        })
        await recheck.value
        #expect(reopened.captureOneCatalogReceipts[outcome.id]?.phase == .verified)
        #expect(reopened.displayedJobStatus?.phase == .done)
    }

    @Test func freshCatalogSubmissionPreservesTheEarlierPathCheckFailure() async throws {
        let fixture = try Fixture(names: ["Selected.NEF", "Unselected.JPG"])
        defer { fixture.remove() }
        let catalog = try fixture.createCatalog("Shoot Files Selects")
        let id = UUID()
        let original = fixture.photos.appending(path: "Selected.NEF")
        let legacy = CaptureOneCatalogReceipt(
            id: id, catalog: catalog, originals: [original], folderBookmark: nil, startedAt: .now,
            phase: .needsAttention, detail: "Configuration stopped before submission.", importNotSubmitted: true
        )
        let store = CaptureOneCatalogReceiptStore(url: fixture.support.appending(path: "CaptureOneCatalogs.json"))
        try store.save([id: legacy])
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        let selected = try #require(tab.visible.first { $0.filename == "Selected.NEF" })
        let unselected = try #require(tab.visible.first { $0.filename == "Unselected.JPG" })
        tab.selection = [unselected.id]
        try await workspace.openTestCatalog()
        let changed = try #require(workspace.captureOneCatalogRequest)
        let newSelection = try #require(workspace.addToCaptureOneCatalog(changed, catalog: catalog) { destination, originals in
            #expect(originals == [unselected.primary.url])
            return destination
        })
        await newSelection.value
        #expect(workspace.displayedJobStatus?.id != id)
        #expect(workspace.displayedJobStatus?.phase == .done)
        #expect(workspace.captureOneCatalogReceipts[id] == legacy)
        workspace.notice = nil

        let check = try #require(workspace.checkCaptureOneResult(id) { actualCatalog, originals, allowOtherImages in
            #expect(actualCatalog == catalog)
            #expect(originals.map(CaptureOneCatalog.canonicalPath) == [CaptureOneCatalog.canonicalPath(original)])
            #expect(!allowOtherImages)
            throw CaptureOneVerificationPending(message: "Capture One lists 0 of 1 requested originals so far.")
        })
        await check.value
        #expect(workspace.captureOneCatalogReceipts[id]?.canRetryImport == true)

        tab.selection = [selected.id]
        try await workspace.openTestCatalog()
        let request = try #require(workspace.captureOneCatalogRequest)
        let task = try #require(workspace.addToCaptureOneCatalog(request, catalog: catalog) { actualCatalog, originals in
            #expect(actualCatalog == catalog)
            #expect(originals == [selected.primary.url])
            #expect(workspace.captureOneCatalogReceipts[id]?.canRetryImport == true)
            #expect(workspace.captureOneCatalogReceipts.values.contains { $0.id != id && $0.phase == .awaitingVerification })
            return actualCatalog
        })
        await task.value
        let newID = try #require(workspace.displayedJobStatus?.id)
        #expect(newID != id)
        #expect(workspace.displayedJobStatus?.phase == .done)
        #expect(workspace.captureOneCatalogReceipts.count == 3)
        #expect(workspace.captureOneCatalogReceipts[newID]?.phase == .verified)
        #expect(workspace.captureOneCatalogReceipts[newID]?.allowOtherImages == true)
    }

    @Test func alreadyReferencedNestedOriginalIsProtectedAfterVerification() async throws {
        let fixture = try Fixture(names: [])
        defer { fixture.remove() }
        let catalog = try fixture.createCatalog("Production")
        let nested = fixture.photos.appending(path: "Selects", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let photo = nested.appending(path: "Nested.NEF")
        try Data([24]).write(to: photo)
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.setFolderIncludesSubfolders(true, at: fixture.photos)
        await tab.scanTask?.value
        let selected = try #require(tab.visible.first { $0.filename == "Nested.NEF" })
        tab.selection = [selected.id]
        try await workspace.openTestCatalog()
        let request = try #require(workspace.captureOneCatalogRequest)
        let handoffRequest = workspace.addToCaptureOneCatalog(request, catalog: catalog, usingStaged: { catalog, _, _ in
            return catalog
        })
        let handoff = try #require(handoffRequest)
        await handoff.value
        #expect(workspace.displayedJobStatus?.phase == .done)
        let id = try #require(workspace.displayedJobStatus?.id)
        #expect(workspace.captureOneCatalogReceipts[id]?.phase == .verified)
        let (restored, restoredTab) = try await fixture.open()
        defer { restored.close(restoredTab) }
        for owner in [workspace, restored] {
            let operations = try #require(owner.operations)
            do {
                _ = try await operations.previewRename(captures: [selected], recipe: .init(prefix: "Renamed"))
                Issue.record("Renaming the referenced original should be blocked.")
            } catch FileOperationError.captureOneReferencedOriginal(let original) {
                #expect(original.lastPathComponent == "Nested.NEF")
            }
        }
    }

    @Test func submittingARetryClearsPermissionToImportAgainAcrossRelaunch() async throws {
        let fixture = try Fixture(names: ["Frame.NEF"])
        defer { fixture.remove() }
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.selectAll()
        try await workspace.openTestCatalog()
        let initial = try #require(workspace.captureOneCatalogRequest)
        let attemptRequest = workspace.createCaptureOneCatalog(initial, usingStaged: { name, folder, _, stage in
            try await stage(.creatingCatalog)
            _ = try fixture.createCatalog(name, in: folder)
            throw CaptureOneImportNotSubmitted(detail: "Configuration stopped before import")
        })
        let attempt = try #require(attemptRequest)
        await attempt.value
        let firstID = try #require(workspace.displayedJobStatus?.id)
        #expect(workspace.captureOneCatalogReceipts[firstID]?.canRetryImport == true)
        try await workspace.openTestCatalog()
        let retry = try #require(workspace.captureOneCatalogRequest)
        let catalog = try #require(retry.defaultExistingCatalog)
        let secondRequest = workspace.addToCaptureOneCatalog(retry, catalog: catalog, usingStaged: { _, _, stage in
            try await stage(.importSubmitted)
            throw CaptureOneVerificationPending(message: "Waiting for Capture One")
        })
        let second = try #require(secondRequest)
        await second.value
        let submitted = try #require(workspace.displayedJobStatus?.id)
        #expect(submitted != firstID)
        let receipt = try #require(workspace.captureOneCatalogReceipts[submitted])
        #expect(receipt.phase == .awaitingVerification)
        #expect(!receipt.canRetryImport)
        let (reopened, reopenedTab) = try await fixture.open()
        defer { reopened.close(reopenedTab) }
        reopened.selectAll()
        try await reopened.openTestCatalog()
        let repeated = try #require(reopened.captureOneCatalogRequest)
        var dispatchedAgain = false
        let thirdRequest = reopened.addToCaptureOneCatalog(repeated, catalog: catalog, usingStaged: { catalog, _, stage in
            try await stage(.importSubmitted)
            dispatchedAgain = true
            return catalog
        })
        #expect(thirdRequest == nil)
        #expect(!dispatchedAgain)
    }

    @Test func retriesAnExistingCatalogAfterAConfirmedFailureBeforeImport() async throws {
        let fixture = try Fixture(names: ["Selected.NEF"])
        defer { fixture.remove() }
        let catalog = try fixture.createCatalog("Catalog")
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.selectAll()
        try await workspace.openTestCatalog()
        let request = try #require(workspace.captureOneCatalogRequest)
        #expect(request.defaultExistingCatalog == catalog)
        let detail = "Capture One did not respond to the Automation check."
        let first = try #require(workspace.addToCaptureOneCatalog(request, catalog: catalog) { _, _ in
            throw CaptureOneImportNotSubmitted(detail: detail)
        })
        await first.value
        let failure = try #require(workspace.displayedJobStatus)
        #expect(failure.phase == .failed)
        #expect(failure.message?.contains(detail) == true)

        let (reopened, reopenedTab) = try await fixture.open()
        defer { reopened.close(reopenedTab) }
        reopened.selectAll()
        try await reopened.openTestCatalog()
        let retry = try #require(reopened.captureOneCatalogRequest)
        let second = try #require(reopened.addToCaptureOneCatalog(retry, catalog: catalog) { actualCatalog, originals in
            #expect(actualCatalog == catalog)
            #expect(originals.map(\.lastPathComponent) == ["Selected.NEF"])
            return actualCatalog
        })
        await second.value
        let newID = try #require(reopened.displayedJobStatus?.id)
        #expect(newID != failure.id)
        #expect(reopened.displayedJobStatus?.phase == .done)
        #expect(reopened.captureOneCatalogReceipts[newID]?.phase == .verified)
        #expect(reopened.captureOneCatalogReceipts[failure.id]?.phase != .verified)
    }

    @Test func reportsAnUnverifiedImportAndReleasesTheSelection() async throws {
        let fixture = try Fixture(names: ["Selected.JPG"])
        defer { fixture.remove() }
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.selectAll()
        try await workspace.openTestCatalog()
        let request = try #require(workspace.captureOneCatalogRequest)

        let handoff = workspace.createCaptureOneCatalog(request) { _, _, _ in
            throw VerificationFailure()
        }
        let task = try #require(handoff)
        await task.value

        let outcome = try #require(workspace.displayedJobStatus)
        #expect(outcome.workflow == .captureOneCatalog)
        #expect(outcome.phase == .failed)
        #expect(outcome.message == VerificationFailure.message)
        #expect(workspace.captureOneCatalogStatus == nil)
        #expect(workspace.handoffAdmissionCaptureIDs.isEmpty)
        #expect(workspace.canBeginExport)
        await workspace.jobLog.flush()
        let log = await workspace.jobLog.snapshot(matching: .init(jobID: outcome.id, errorsOnly: true))
        #expect(log.entries.map(\.message) == [VerificationFailure.message])

        // The import was submitted but the catalog path is unreachable. Keep the originals protected across launch.
        let original = try #require(tab.visible.first?.primary.url)
        #expect(workspace.catalogDelivery.protectedSources == [original])
        let (reopened, reopenedTab) = try await fixture.open()
        defer { reopened.close(reopenedTab) }
        let receipt = try #require(reopened.captureOneCatalogReceipts[outcome.id])
        #expect(receipt.phase == .needsAttention && !receipt.canRetryImport)
        #expect(reopened.catalogDelivery.protectedSources == [original])
    }

    @Test func rechecksUnappliedMetadataBeforeStartingCaptureOne() async throws {
        let fixture = try Fixture(names: ["Selected.JPG"])
        defer { fixture.remove() }
        let bitmap = try #require(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        bitmap.setFillColor(red: 0.2, green: 0.4, blue: 0.7, alpha: 1)
        bitmap.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        let jpeg = fixture.photos.appending(path: "Selected.JPG")
        let encoder = try #require(CGImageDestinationCreateWithURL(jpeg as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(encoder, try #require(bitmap.makeImage()), nil)
        try #require(CGImageDestinationFinalize(encoder))
        let (workspace, tab) = try await fixture.open()
        defer {
            workspace.editorialPastes.removeAll()
            workspace.close(tab)
        }
        workspace.selectAll()
        let capture = try #require(tab.visible.first)
        try await workspace.openTestCatalog()
        let request = try #require(workspace.captureOneCatalogRequest)
        let snapshot = try await workspace.metadata.readEditorialMetadataSnapshot(for: capture)
        let version = try await workspace.metadata.read(capture.sidecar).version
        workspace.editorialPastes[capture.id] = SingleEditorialPaste(
            tabID: tab.id, capture: capture, expectedSidecarVersion: version,
            clipboard: EditorialClipboard(sourceName: capture.filename, snapshot: snapshot), fields: [.metadata(.caption)]
        )

        #expect(!workspace.canBeginExport)
        let task = workspace.createCaptureOneCatalog(request) { _, folder, _ in
            Issue.record("Capture One started while the metadata paste was still staged.")
            return folder
        }
        #expect(task == nil)
        #expect(workspace.notice?.contains("Save the metadata paste for Selected.JPG first.") == true)
        #expect(workspace.editorialPastes[capture.id] != nil)
        #expect(workspace.handoffAdmissionCaptureIDs.isEmpty)
    }

    @Test func rawOnlyCatalogChecksTheFilesNeededForItsName() async throws {
        let fixture = try Fixture(names: ["Pair.ARW", "Pair.JPG"])
        defer { fixture.remove() }
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        let pair = try #require(tab.visible.first)
        let jpeg = try #require(pair.raster?.url)
        workspace.selectAll()
        workspace.marksStore.setError("JPEG save failed", for: pair.id)
        workspace.marksStore.recordWrite(XMPPatch(rating: .set(4)), for: pair.id, files: [(jpeg, .failed)])
        workspace.beginExport()
        let draft = try #require(workspace.exports.draft)
        var item = NativeExportPlugin.captureOneCatalog.preset(preferences: nil)
        item.files = .rawOnly
        item.catalogBehavior = .ask
        item.catalogName = "{jobid}"
        draft.destinations = .init(items: [item], selection: item.id)
        await #expect(throws: HandoffAdmissionError.self) { try await workspace.sendToApplication(draft) }
        item.catalogName = "{folder}"
        draft.destinations = .init(items: [item], selection: item.id)
        try await workspace.sendToApplication(draft)
        let request = try #require(workspace.captureOneCatalogRequest)
        let sent = try #require(workspace.createCaptureOneCatalog(request) { name, folder, originals in
            #expect(originals == [pair.primary.url])
            return folder.appending(path: name + ".cocatalog")
        })
        await sent.value
        #expect(workspace.captureOneCatalogReceipts[request.receiptID]?.phase == .verified)
        #expect(workspace.marksStore.hasFailedWrite(for: pair.id))
    }

    @Test func refusesCatalogSetupIfAnyCaptureLacksARequiredRawOriginal() async throws {
        let fixture = try Fixture(names: ["Selected.NEF", "Skipped.JPG"])
        defer { fixture.remove() }
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.selectAll()
        await #expect(throws: HandoffAdmissionError.self) { try await workspace.openTestCatalog(files: .rawOnly) }
        #expect(workspace.captureOneCatalogRequest == nil)
        #expect(workspace.captureOneCatalogReceipts.isEmpty)
    }

    @Test func restoresPendingVerificationAndRechecksItsOriginalPaths() async throws {
        let fixture = try Fixture(names: ["Selected.NEF"])
        defer { fixture.remove() }
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.selectAll()
        try await workspace.openTestCatalog()
        let request = try #require(workspace.captureOneCatalogRequest)
        let catalog = fixture.photos.appending(path: "Shoot Files.cocatalog", directoryHint: .isDirectory)
        let task = try #require(workspace.createCaptureOneCatalog(request) { _, _, _ in
            throw CaptureOneVerificationPending(message: "Capture One has not yet confirmed the selection.")
        })
        await task.value
        let pending = try #require(workspace.displayedJobStatus)
        #expect(pending.phase == .failed)
        #expect(workspace.handoffAdmissionCaptureIDs.isEmpty)

        let (reopened, reopenedTab) = try await fixture.open()
        defer { reopened.close(reopenedTab) }
        #expect(reopened.displayedJobStatus?.id == pending.id)
        #expect(reopened.displayedJobStatus?.phase == .failed)
        let operations = try #require(reopened.operations)
        let original = try #require(reopenedTab.visible.first?.primary.url)
        do {
            _ = try await operations.previewRename(groups: [[original]], recipe: RenameRecipe(prefix: "Renamed-"))
            Issue.record("A recorded original was eligible for rename after restarting Frame Review.")
        } catch FileOperationError.captureOneReferencedOriginal(let protectedURL) {
            #expect(protectedURL.resolvingSymlinksInPath() == original.resolvingSymlinksInPath())
        }
        reopened.selectAll()
        try await reopened.openTestCatalog()
        let repeated = try #require(reopened.captureOneCatalogRequest)
        #expect(reopened.createCaptureOneCatalog(repeated) { _, folder, _ in
            Issue.record("A pending catalog must not be created again.")
            return folder
        } == nil)
        reopened.notice = nil

        let recheck = try #require(reopened.checkCaptureOneResult(pending.id) { actualCatalog, originals, allowOtherImages in
            #expect(actualCatalog == catalog)
            #expect(originals.map(\.lastPathComponent) == ["Selected.NEF"])
            #expect(!allowOtherImages)
            return actualCatalog
        })
        await recheck.value
        #expect(reopened.captureOneCatalogReceipts[pending.id]?.phase == .verified)
        #expect(reopened.displayedJobStatus?.phase == .done)
        #expect(reopened.checkCaptureOneResult(pending.id) == nil)
    }

    @Test func quitLeavesARecoverableRecordWithoutWaitingForTheNativeImport() async throws {
        let fixture = try Fixture(names: ["Selected.NEF"])
        defer { fixture.remove() }
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.selectAll()
        try await workspace.openTestCatalog()
        let request = try #require(workspace.captureOneCatalogRequest)
        let gate = NativeGate()
        let task = try #require(workspace.createCaptureOneCatalog(request) { _, folder, _ in
            await gate.wait()
            return folder
        })
        defer { gate.release() }
        for _ in 0..<200 where !gate.entered { try await Task.sleep(for: .milliseconds(5)) }
        try #require(gate.entered)
        let active = try #require(workspace.displayedJobStatus)

        let keepWorking = await workspace.prepareToQuit(confirmCaptureOne: { false }, confirmStop: { true }).value
        #expect(!keepWorking)
        #expect(workspace.captureOneCatalogTask != nil)

        let watchdog = Task {
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { gate.release() }
        }
        defer { watchdog.cancel() }
        let quit = await workspace.prepareToQuit(confirmCaptureOne: { true }, confirmStop: { true }).value
        #expect(quit)
        #expect(!gate.released)
        #expect(workspace.captureOneCatalogTask == nil)
        #expect(workspace.captureOneCatalogReceipts[active.id]?.phase == .awaitingVerification)
        #expect(workspace.displayedJobStatus?.message?.contains("may continue importing") == true)
        #expect(workspace.handoffAdmissionCaptureIDs.isEmpty)
        gate.release()
        await task.value
        #expect(workspace.displayedJobStatus?.phase == .failed)
    }

    @Test func duplicateCatalogCreateFailsPreflightWithoutStrandingOriginalsAndAllowsReopenAdd() async throws {
        let fixture = try Fixture(names: ["Selected.NEF"])
        defer { fixture.remove() }
        let existingCatalog = try fixture.createCatalog("Shoot Files")
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.selectAll()
        try await workspace.openTestCatalog()
        let request = try #require(workspace.captureOneCatalogRequest)
        request.name = "Shoot Files"

        let task = try #require(workspace.createCaptureOneCatalog(request))
        await task.value
        let failure = try #require(workspace.displayedJobStatus)
        #expect(failure.phase == .failed)
        #expect(failure.message?.contains("already exists") == true)
        #expect(workspace.captureOneCatalogReceipts.isEmpty)
        #expect(workspace.catalogDelivery.protectedSources == [])
        #expect(workspace.handoffAdmissionCaptureIDs.isEmpty)

        let (reopened, reopenedTab) = try await fixture.open()
        defer { reopened.close(reopenedTab) }
        #expect(reopened.captureOneCatalogReceipts.isEmpty)
        #expect(reopened.catalogDelivery.protectedSources == [])
        reopened.selectAll()
        try await reopened.openTestCatalog()
        let retry = try #require(reopened.captureOneCatalogRequest)
        let addTask = try #require(reopened.addToCaptureOneCatalog(retry, catalog: existingCatalog) { actualCatalog, originals in
            #expect(actualCatalog == existingCatalog)
            #expect(originals.map(\.lastPathComponent) == ["Selected.NEF"])
            return actualCatalog
        })
        await addTask.value
        #expect(reopened.displayedJobStatus?.phase == .done)
        #expect(reopened.captureOneCatalogReceipts.count == 1)
    }

    @Test func catalogCreatedBeforeImportPrepFailureKeepsProtectionAndRetriesAdd() async throws {
        let fixture = try Fixture(names: ["Selected.NEF"])
        defer { fixture.remove() }
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.selectAll()
        try await workspace.openTestCatalog()
        let request = try #require(workspace.captureOneCatalogRequest)
        let detail = "Capture One created the catalog before import preparation failed."

        let handoff = workspace.createCaptureOneCatalog(request, usingStaged: { _, folder, _, beforeStage in
            try await beforeStage(.creatingCatalog)
            _ = try fixture.createCatalog("Shoot Files", in: folder)
            throw CaptureOneImportNotSubmitted(detail: detail)
        })
        let task = try #require(handoff)
        await task.value
        let outcome = try #require(workspace.displayedJobStatus)
        #expect(outcome.phase == .failed)
        #expect(outcome.message?.contains(detail) == true)
        let receipt = try #require(workspace.captureOneCatalogReceipts[outcome.id])
        #expect(receipt.canRetryImport)
        let original = try #require(tab.visible.first?.primary.url)
        #expect(workspace.catalogDelivery.protectedSources == [original])

        let (reopened, reopenedTab) = try await fixture.open()
        defer { reopened.close(reopenedTab) }
        #expect(reopened.catalogDelivery.protectedSources == [original])
        reopened.selectAll()
        try await reopened.openTestCatalog()
        let retry = try #require(reopened.captureOneCatalogRequest)
        let catalog = try #require(retry.defaultExistingCatalog)
        let addTask = try #require(reopened.addToCaptureOneCatalog(retry, catalog: catalog) { actualCatalog, originals in
            #expect(actualCatalog == catalog)
            #expect(originals.map(\.lastPathComponent) == ["Selected.NEF"])
            return actualCatalog
        })
        await addTask.value
        let newID = try #require(reopened.displayedJobStatus?.id)
        #expect(newID != outcome.id)
        #expect(reopened.displayedJobStatus?.phase == .done)
        #expect(reopened.captureOneCatalogReceipts[newID]?.phase == .verified)
        #expect(reopened.captureOneCatalogReceipts[outcome.id]?.phase != .verified)
    }

    @Test(arguments: [
        CaptureOneSubmissionStage.preflight,
        CaptureOneSubmissionStage.creatingCatalog,
        CaptureOneSubmissionStage.importSubmitted,
    ])
    func gatedQuitDistinguishesPreflightCreationAndImportDispatchBoundaries(stage: CaptureOneSubmissionStage) async throws {
        let fixture = try Fixture(names: ["Selected.NEF"])
        defer { fixture.remove() }
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.selectAll()
        try await workspace.openTestCatalog()
        let request = try #require(workspace.captureOneCatalogRequest)
        let gate = NativeGate()

        let handoff = workspace.createCaptureOneCatalog(request, usingStaged: { _, folder, _, beforeStage in
            switch stage {
            case .preflight:
                await gate.wait()
            case .creatingCatalog:
                try await beforeStage(.creatingCatalog)
                await gate.wait()
            case .importSubmitted:
                try await beforeStage(.creatingCatalog)
                try await beforeStage(.importSubmitted)
                await gate.wait()
            }
            return folder.appending(path: "Shoot Files.cocatalog", directoryHint: .isDirectory)
        })
        let task = try #require(handoff)
        defer { gate.release() }
        for _ in 0..<200 where !gate.entered { try await Task.sleep(for: .milliseconds(5)) }
        try #require(gate.entered)

        let active = try #require(workspace.displayedJobStatus)
        let quit = await workspace.prepareToQuit(confirmCaptureOne: { true }, confirmStop: { true }).value
        #expect(quit)
        #expect(workspace.handoffAdmissionCaptureIDs.isEmpty)

        let operations = try #require(workspace.operations)
        let original = try #require(tab.visible.first?.primary.url)

        switch stage {
        case .preflight:
            #expect(workspace.displayedJobStatus?.phase == .stopped)
            #expect(workspace.displayedJobStatus?.message?.contains("before the app contacted Capture One") == true)
            #expect(workspace.displayedJobStatus?.message?.contains("awaiting confirmation") != true)
            #expect(workspace.captureOneCatalogReceipts.isEmpty)
            _ = try await operations.previewRename(groups: [[original]], recipe: RenameRecipe(prefix: "Renamed-"))
        case .creatingCatalog:
            #expect(workspace.displayedJobStatus?.phase == .failed)
            #expect(workspace.displayedJobStatus?.message?.contains("may have been creating") == true)
            #expect(workspace.displayedJobStatus?.message?.contains("may continue importing") != true)
            #expect(workspace.captureOneCatalogReceipts[active.id]?.phase == .awaitingVerification)
            do {
                _ = try await operations.previewRename(groups: [[original]], recipe: RenameRecipe(prefix: "Renamed-"))
                Issue.record("Quit after creation dispatch must keep originals protected.")
            } catch FileOperationError.captureOneReferencedOriginal {}
        case .importSubmitted:
            #expect(workspace.displayedJobStatus?.phase == .failed)
            #expect(workspace.displayedJobStatus?.message?.contains("may continue importing") == true)
            #expect(workspace.captureOneCatalogReceipts[active.id]?.phase == .awaitingVerification)
            do {
                _ = try await operations.previewRename(groups: [[original]], recipe: RenameRecipe(prefix: "Renamed-"))
                Issue.record("Quit after import dispatch must keep originals protected.")
            } catch FileOperationError.captureOneReferencedOriginal {}
        }

        gate.release()
        await task.value
    }

    @Test(arguments: ["registering", "verified", "alreadyPresent"])
    func quitDuringCatalogReceiptPublication(_ boundary: String) async throws {
        let fixture = try Fixture(names: ["Selected.NEF"])
        defer { fixture.remove() }
        let catalog = try fixture.createCatalog("Shoot Files")
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.selectAll()
        try await workspace.openTestCatalog()
        let request = try #require(workspace.captureOneCatalogRequest)
        let operations = try #require(workspace.operations)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        var dispatched = false
        let handoff = workspace.addToCaptureOneCatalog(request, catalog: catalog, usingStaged: { actual, _, beforeStage in
            if boundary == "verified" {
                try await beforeStage(.importSubmitted)
                dispatched = true
            }
            await withCheckedContinuation { entered in
                Task { await operations.holdCatalogProtectionUpdate(entered, until: release) }
            }
            if boundary == "registering" {
                try await beforeStage(.importSubmitted)
                dispatched = true
            }
            return actual
        })
        let task = try #require(handoff)
        let expected: CaptureOneCatalogReceipt.Phase = boundary == "registering" ? .awaitingVerification : .verified
        for _ in 0..<200 where workspace.captureOneCatalogReceipts[request.receiptID]?.phase != expected {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(workspace.captureOneCatalogReceipts[request.receiptID]?.phase == expected)
        let quit = workspace.prepareToQuit(confirmCaptureOne: { true }, confirmStop: { true })
        for _ in 0..<200 where workspace.captureOneCatalogTask != nil { try await Task.sleep(for: .milliseconds(5)) }
        release.signal()
        #expect(await quit.value)
        await task.value
        #expect(dispatched == (boundary == "verified"))
        let (reopened, reopenedTab) = try await fixture.open()
        defer { reopened.close(reopenedTab) }
        if boundary == "registering" {
            #expect(workspace.displayedJobStatus?.phase == .stopped)
            #expect(reopened.captureOneCatalogReceipts.isEmpty)
            reopened.selectAll()
            try await reopened.openTestCatalog()
            let retry = try #require(reopened.captureOneCatalogRequest)
            let sent = try #require(reopened.addToCaptureOneCatalog(retry, catalog: catalog) { actual, _, _ in actual })
            await sent.value
            #expect(reopened.captureOneCatalogReceipts[retry.receiptID]?.phase == .verified)
        } else {
            #expect(workspace.displayedJobStatus?.phase == .done)
            #expect(reopened.captureOneCatalogReceipts[request.receiptID]?.phase == .verified)
            #expect(reopened.catalogDelivery.unverifiedOutcomes.isEmpty)
        }
    }

    @MainActor private final class NativeGate {
        private var continuation: CheckedContinuation<Void, Never>?
        var entered: Bool { continuation != nil }
        private(set) var released = false

        func wait() async {
            if released { return }
            await withCheckedContinuation { continuation = $0 }
        }

        func release() {
            released = true
            continuation?.resume()
            continuation = nil
        }
    }

    private struct Fixture {
        let root: URL
        let photos: URL
        let defaultsSuite: String

        var support: URL { root.appending(path: "Support", directoryHint: .isDirectory) }

        init(names: [String]) throws {
            root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
                .appending(path: UUID().uuidString, directoryHint: .isDirectory)
            photos = root.appending(path: "Shoot Files", directoryHint: .isDirectory)
            defaultsSuite = "FrameReviewCaptureOneTests." + root.lastPathComponent
            try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
            for name in names {
                try Data(name.utf8).write(to: photos.appending(path: name))
            }
        }

        func createCatalog(_ name: String, in folder: URL? = nil) throws -> URL {
            let package = (folder ?? photos).appending(path: "\(name).cocatalog", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
            try Data().write(to: package.appending(path: "\(name).cocatalogdb"))
            return package
        }

        @MainActor func open() async throws -> (Workspace, ReviewTab) {
            let defaults = try #require(UserDefaults(suiteName: defaultsSuite))
            let workspace = testWorkspace(
                supportDirectory: support,
                folderAccess: FolderAccess(defaults: defaults)
            )
            let tab = ReviewTab(lease: FolderLease(photos))
            workspace.folderTabs.append(tab)
            workspace.folderTabs.activate(tab.id)
            workspace.refreshHistory()
            await workspace.historyTask?.value
            workspace.scan(tab)
            await tab.scanTask?.value
            try #require(tab.completedOnce)
            return (workspace, tab)
        }

        func remove() {
            UserDefaults(suiteName: defaultsSuite)?.removePersistentDomain(forName: defaultsSuite)
            try? FileManager.default.removeItem(at: root)
        }
    }

    private struct VerificationFailure: LocalizedError {
        static let message = "Capture One could not verify all selected originals."

        var errorDescription: String? { Self.message }
    }
}

private extension FileOperations {
    func holdCatalogProtectionUpdate(_ entered: CheckedContinuation<Void, Never>, until release: DispatchSemaphore) {
        entered.resume()
        _ = release.wait(timeout: .now() + 5)
    }
}

private extension Workspace {
    func openTestCatalog(files: ExternalEditorFiles = .primaryOriginal) async throws {
        beginExport()
        let draft = try #require(exports.draft)
        defer { exports.draft = nil }
        var item = NativeExportPlugin.captureOneCatalog.preset(preferences: nil)
        item.files = files
        draft.destinations = .init(items: [item], selection: item.id)
        try await sendToApplication(draft)
    }
}
