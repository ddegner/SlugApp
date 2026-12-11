import CoreGraphics
import Foundation
import FrameReviewCore
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewApp

@MainActor
struct CaptureOneCatalogWorkflowTests {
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
        try #require(workspace.canBeginCaptureOneCatalog)
        workspace.beginCaptureOneCatalog()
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
        #expect(!workspace.canBeginCaptureOneCatalog)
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
        workspace.beginCaptureOneCatalog()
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
        #expect(outcome.phase == .awaitingVerification)
        #expect(outcome.destination == chosen.path)
        #expect(workspace.captureOneCatalogReceipts[outcome.id]?.allowOtherImages == true)
        #expect(workspace.handoffAdmissionCaptureIDs.isEmpty)

        let (reopened, reopenedTab) = try await fixture.open()
        defer { reopened.close(reopenedTab) }
        let reopenedOriginal = try #require(reopenedTab.visible.first { $0.filename == "Selected.NEF" })
        reopenedTab.selection = [reopenedOriginal.id]
        reopened.beginCaptureOneCatalog()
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

    @Test func retriesTheLegacyPathCheckFailureForTheSameSelectionInTheExistingCatalog() async throws {
        let fixture = try Fixture(names: ["Selected.NEF", "Unselected.JPG"])
        defer { fixture.remove() }
        let catalog = try fixture.createCatalog("Shoot Files Selects")
        let id = UUID()
        let original = fixture.photos.appending(path: "Selected.NEF")
        let legacy = CaptureOneCatalogReceipt(
            id: id, catalog: catalog, originals: [original], folderBookmark: nil, startedAt: .now,
            phase: .needsAttention,
            detail: "Capture One created the catalog at a different location. Capture One created \(catalog.path)."
        )
        let store = CaptureOneCatalogReceiptStore(url: fixture.support.appending(path: "CaptureOneCatalogs.json"))
        try store.save([id: legacy])
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        let selected = try #require(tab.visible.first { $0.filename == "Selected.NEF" })
        let unselected = try #require(tab.visible.first { $0.filename == "Unselected.JPG" })
        tab.selection = [unselected.id]
        workspace.beginCaptureOneCatalog()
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
        workspace.beginCaptureOneCatalog()
        let request = try #require(workspace.captureOneCatalogRequest)
        let task = try #require(workspace.addToCaptureOneCatalog(request, catalog: catalog) { actualCatalog, originals in
            #expect(actualCatalog == catalog)
            #expect(originals == [selected.primary.url])
            #expect(workspace.captureOneCatalogReceipts[id]?.phase == .awaitingVerification)
            return actualCatalog
        })
        await task.value
        #expect(workspace.displayedJobStatus?.id == id)
        #expect(workspace.displayedJobStatus?.phase == .done)
        #expect(workspace.captureOneCatalogReceipts.count == 2)
        #expect(workspace.captureOneCatalogReceipts[id]?.phase == .verified)
        #expect(workspace.captureOneCatalogReceipts[id]?.allowOtherImages == true)
    }

    @Test func retriesAnExistingCatalogAfterAConfirmedFailureBeforeImport() async throws {
        let fixture = try Fixture(names: ["Selected.NEF"])
        defer { fixture.remove() }
        let catalog = try fixture.createCatalog("Catalog")
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.selectAll()
        workspace.beginCaptureOneCatalog()
        let request = try #require(workspace.captureOneCatalogRequest)
        #expect(request.defaultExistingCatalog == catalog)
        let detail = "Capture One did not respond to the Automation check."
        let first = try #require(workspace.addToCaptureOneCatalog(request, catalog: catalog) { _, _ in
            throw CaptureOneImportNotSubmitted(detail: detail)
        })
        await first.value
        let failure = try #require(workspace.displayedJobStatus)
        #expect(failure.phase == .needsAttention)
        #expect(failure.message?.contains(detail) == true)

        let (reopened, reopenedTab) = try await fixture.open()
        defer { reopened.close(reopenedTab) }
        reopened.selectAll()
        reopened.beginCaptureOneCatalog()
        let retry = try #require(reopened.captureOneCatalogRequest)
        let second = try #require(reopened.addToCaptureOneCatalog(retry, catalog: catalog) { actualCatalog, originals in
            #expect(actualCatalog == catalog)
            #expect(originals.map(\.lastPathComponent) == ["Selected.NEF"])
            return actualCatalog
        })
        await second.value
        #expect(reopened.displayedJobStatus?.id == failure.id)
        #expect(reopened.displayedJobStatus?.phase == .done)
        #expect(reopened.captureOneCatalogReceipts[failure.id]?.phase == .verified)
    }

    @Test func reportsAnUnverifiedImportAndReleasesTheSelection() async throws {
        let fixture = try Fixture(names: ["Selected.JPG"])
        defer { fixture.remove() }
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.selectAll()
        workspace.beginCaptureOneCatalog()
        let request = try #require(workspace.captureOneCatalogRequest)

        let handoff = workspace.createCaptureOneCatalog(request) { _, _, _ in
            throw VerificationFailure()
        }
        let task = try #require(handoff)
        await task.value

        let outcome = try #require(workspace.displayedJobStatus)
        #expect(outcome.workflow == .captureOneCatalog)
        #expect(outcome.phase == .needsAttention)
        #expect(outcome.message == VerificationFailure.message)
        #expect(workspace.captureOneCatalogStatus == nil)
        #expect(workspace.handoffAdmissionCaptureIDs.isEmpty)
        #expect(workspace.canBeginCaptureOneCatalog)
        await workspace.jobLog.flush()
        let log = await workspace.jobLog.snapshot(matching: .init(jobID: outcome.id, errorsOnly: true))
        #expect(log.entries.map(\.message) == [VerificationFailure.message])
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
        await workspace.metadataRecoveryTasks[tab.id]?.value
        workspace.selectAll()
        let capture = try #require(tab.visible.first)
        workspace.beginCaptureOneCatalog()
        let request = try #require(workspace.captureOneCatalogRequest)
        let snapshot = try await workspace.metadata.readEditorialMetadataSnapshot(for: capture)
        let version = try await workspace.metadata.read(capture.sidecar).version
        workspace.editorialPastes[capture.id] = SingleEditorialPaste(
            tabID: tab.id, capture: capture, expectedSidecarVersion: version,
            clipboard: EditorialClipboard(sourceName: capture.filename, snapshot: snapshot)
        )

        #expect(!workspace.canBeginCaptureOneCatalog)
        let task = workspace.createCaptureOneCatalog(request) { _, folder, _ in
            Issue.record("Capture One started while the metadata paste was still staged.")
            return folder
        }
        #expect(task == nil)
        #expect(workspace.notice?.contains("Save the metadata paste for Selected.JPG first.") == true)
        #expect(workspace.editorialPastes[capture.id] != nil)
        #expect(workspace.handoffAdmissionCaptureIDs.isEmpty)
    }

    @Test func refusesAnImportWhenASkippedCaptureGainsARawOriginal() async throws {
        let fixture = try Fixture(names: ["Selected.NEF", "Skipped.JPG"])
        defer { fixture.remove() }
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.externalEditorTarget = .captureOne
        workspace.externalEditorFiles = .rawOnly
        workspace.selectAll()
        workspace.beginCaptureOneCatalog()
        let request = try #require(workspace.captureOneCatalogRequest)
        #expect(request.unmatchedCount == 1)
        try Data([1]).write(to: fixture.photos.appending(path: "Skipped.NEF"))

        let task = try #require(workspace.createCaptureOneCatalog(request) { _, folder, _ in
            Issue.record("The catalog backend received a request with a stale capture group.")
            return folder
        })
        await task.value
        #expect(workspace.displayedJobStatus?.phase == .needsAttention)
        #expect(workspace.displayedJobStatus?.message?.contains("Skipped.JPG") == true)
        #expect(workspace.captureOneCatalogReceipts.isEmpty)
    }

    @Test func restoresPendingVerificationAndRechecksItsOriginalPaths() async throws {
        let fixture = try Fixture(names: ["Selected.NEF"])
        defer { fixture.remove() }
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.selectAll()
        workspace.beginCaptureOneCatalog()
        let request = try #require(workspace.captureOneCatalogRequest)
        let catalog = fixture.photos.appending(path: "Shoot Files.cocatalog", directoryHint: .isDirectory)
        let task = try #require(workspace.createCaptureOneCatalog(request) { _, _, _ in
            throw CaptureOneVerificationPending(message: "Capture One has not yet confirmed the selection.")
        })
        await task.value
        let pending = try #require(workspace.displayedJobStatus)
        #expect(pending.phase == .awaitingVerification)
        #expect(workspace.handoffAdmissionCaptureIDs.isEmpty)

        let (reopened, reopenedTab) = try await fixture.open()
        defer { reopened.close(reopenedTab) }
        #expect(reopened.displayedJobStatus?.id == pending.id)
        #expect(reopened.displayedJobStatus?.phase == .awaitingVerification)
        let operations = try #require(reopened.operations)
        let original = try #require(reopenedTab.visible.first?.primary.url)
        do {
            _ = try await operations.previewRename(groups: [[original]], recipe: RenameRecipe(prefix: "Renamed-"))
            Issue.record("A recorded original was eligible for rename after restarting Frame Review.")
        } catch FileOperationError.captureOneReferencedOriginal(let protectedURL) {
            #expect(protectedURL.resolvingSymlinksInPath() == original.resolvingSymlinksInPath())
        }
        reopened.selectAll()
        reopened.beginCaptureOneCatalog()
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
        workspace.beginCaptureOneCatalog()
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
        #expect(workspace.displayedJobStatus?.phase == .awaitingVerification)
    }

    @Test func duplicateCatalogCreateFailsPreflightWithoutStrandingOriginalsAndAllowsReopenAdd() async throws {
        let fixture = try Fixture(names: ["Selected.NEF"])
        defer { fixture.remove() }
        let existingCatalog = try fixture.createCatalog("Shoot Files")
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.selectAll()
        workspace.beginCaptureOneCatalog()
        let request = try #require(workspace.captureOneCatalogRequest)
        request.name = "Shoot Files"

        let task = try #require(workspace.createCaptureOneCatalog(request))
        await task.value
        let failure = try #require(workspace.displayedJobStatus)
        #expect(failure.phase == .needsAttention)
        #expect(failure.message?.contains("already exists") == true)
        #expect(workspace.captureOneCatalogReceipts.isEmpty)
        #expect(workspace.catalogDelivery.protectedSources == [])
        #expect(workspace.handoffAdmissionCaptureIDs.isEmpty)

        let (reopened, reopenedTab) = try await fixture.open()
        defer { reopened.close(reopenedTab) }
        #expect(reopened.captureOneCatalogReceipts.isEmpty)
        #expect(reopened.catalogDelivery.protectedSources == [])
        reopened.selectAll()
        reopened.beginCaptureOneCatalog()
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
        workspace.beginCaptureOneCatalog()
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
        #expect(outcome.phase == .needsAttention)
        #expect(outcome.message?.contains(detail) == true)
        let receipt = try #require(workspace.captureOneCatalogReceipts[outcome.id])
        #expect(receipt.canRetryImport)
        let original = try #require(tab.visible.first?.primary.url)
        #expect(workspace.catalogDelivery.protectedSources == [original])

        let (reopened, reopenedTab) = try await fixture.open()
        defer { reopened.close(reopenedTab) }
        #expect(reopened.catalogDelivery.protectedSources == [original])
        reopened.selectAll()
        reopened.beginCaptureOneCatalog()
        let retry = try #require(reopened.captureOneCatalogRequest)
        let catalog = try #require(retry.defaultExistingCatalog)
        let addTask = try #require(reopened.addToCaptureOneCatalog(retry, catalog: catalog) { actualCatalog, originals in
            #expect(actualCatalog == catalog)
            #expect(originals.map(\.lastPathComponent) == ["Selected.NEF"])
            return actualCatalog
        })
        await addTask.value
        #expect(reopened.displayedJobStatus?.id == outcome.id)
        #expect(reopened.displayedJobStatus?.phase == .done)
        #expect(reopened.captureOneCatalogReceipts[outcome.id]?.phase == .verified)
    }

    @Test func addAlreadyReferencedOriginalsRecordsVerifiedProtectionAcrossRestart() async throws {
        let fixture = try Fixture(names: ["Selected.NEF"])
        defer { fixture.remove() }
        let catalog = try fixture.createCatalog("Selects")
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        let original = try #require(tab.visible.first?.primary.url)
        workspace.selectAll()
        workspace.beginCaptureOneCatalog()
        let request = try #require(workspace.captureOneCatalogRequest)

        let handoff = workspace.addToCaptureOneCatalog(request, catalog: catalog, usingStaged: { catalog, originals, _ in
            #expect(originals == [original])
            let paths = originals.map(CaptureOneCatalog.canonicalPath)
            try CaptureOneCatalog.verifyCatalog(catalog, sourcePaths: paths, observed: paths, allowOtherImages: true)
            return catalog
        })
        let task = try #require(handoff)
        await task.value
        let outcome = try #require(workspace.displayedJobStatus)
        #expect(outcome.phase == .done)
        #expect(workspace.captureOneCatalogReceipts[outcome.id]?.phase == .verified)

        let (reopened, reopenedTab) = try await fixture.open()
        defer { reopened.close(reopenedTab) }
        #expect(reopened.captureOneCatalogReceipts[outcome.id]?.originals == [original])
        #expect(reopened.catalogDelivery.protectedSources == [original])
        // Test receipt-based protection independently of the folder-level catalog guard.
        try FileManager.default.moveItem(at: catalog, to: fixture.root.appending(path: catalog.lastPathComponent))
        let operations = try #require(reopened.operations)
        do {
            _ = try await operations.previewRename(groups: [[original]], recipe: RenameRecipe(prefix: "Renamed-"))
            Issue.record("The verified original must remain protected against rename after restart.")
        } catch FileOperationError.captureOneReferencedOriginal(let blocked) {
            #expect(CaptureOneCatalog.canonicalPath(blocked) == CaptureOneCatalog.canonicalPath(original))
        }
    }

    @Test(arguments: [true, false])
    func dispatchedRetryRequiresVerificationAfterQuitOrUnknownResult(quits: Bool) async throws {
        let fixture = try Fixture(names: ["Selected.NEF"])
        defer { fixture.remove() }
        let catalog = try fixture.createCatalog("Selects")
        let original = fixture.photos.appending(path: "Selected.NEF")
        let previous = CaptureOneCatalogReceipt(
            id: UUID(), catalog: catalog, originals: [original], folderBookmark: nil, startedAt: .now,
            phase: .needsAttention, detail: "Import was not submitted.", allowOtherImages: true, importNotSubmitted: true
        )
        let store = CaptureOneCatalogReceiptStore(url: fixture.support.appending(path: "CaptureOneCatalogs.json"))
        try store.save([previous.id: previous])
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.selectAll()
        workspace.beginCaptureOneCatalog()
        let request = try #require(workspace.captureOneCatalogRequest)
        let gate = NativeGate()
        defer { gate.release() }
        let handoff = workspace.addToCaptureOneCatalog(request, catalog: catalog, usingStaged: { _, _, beforeStage in
            try await beforeStage(.importSubmitted)
            await gate.wait()
            throw CaptureOneVerificationPending(message: "Capture One may still be importing.")
        })
        let task = try #require(handoff)
        for _ in 0..<200 where !gate.entered { try await Task.sleep(for: .milliseconds(5)) }
        try #require(gate.entered)

        let dispatched = try #require(try store.load()[previous.id])
        #expect(dispatched.phase == .awaitingVerification)
        #expect(!dispatched.canRetryImport)
        if quits {
            let quit = await workspace.prepareToQuit(confirmCaptureOne: { true }, confirmStop: { true }).value
            #expect(quit)
        }
        gate.release()
        await task.value

        let (reopened, reopenedTab) = try await fixture.open()
        defer { reopened.close(reopenedTab) }
        #expect(reopened.captureOneCatalogReceipts[previous.id]?.phase == .awaitingVerification)
        #expect(reopened.captureOneCatalogReceipts[previous.id]?.canRetryImport == false)
        reopened.selectAll()
        reopened.beginCaptureOneCatalog()
        let repeated = try #require(reopened.captureOneCatalogRequest)
        let retry = reopened.addToCaptureOneCatalog(repeated, catalog: catalog) { destination, _ in
            Issue.record("Add started again before the dispatched retry was verified.")
            return destination
        }
        #expect(retry == nil)
        await retry?.value
    }

    @Test func addPreflightWithoutAReceiptReportsFailureInsteadOfPendingVerification() async throws {
        let fixture = try Fixture(names: ["Selected.NEF"])
        defer { fixture.remove() }
        let catalog = try fixture.createCatalog("Selects")
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.selectAll()
        workspace.beginCaptureOneCatalog()
        let request = try #require(workspace.captureOneCatalogRequest)
        let detail = "Capture One returned an unreadable original path."
        let handoff = workspace.addToCaptureOneCatalog(request, catalog: catalog, usingStaged: { _, _, _ in
            throw CaptureOneVerificationPending(message: detail)
        })
        let task = try #require(handoff)
        await task.value
        #expect(workspace.displayedJobStatus?.phase == .needsAttention)
        #expect(workspace.displayedJobStatus?.message == detail)
        #expect(workspace.captureOneCatalogReceipts.isEmpty)
        #expect(workspace.handoffAdmissionCaptureIDs.isEmpty)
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
        workspace.beginCaptureOneCatalog()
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
            #expect(workspace.displayedJobStatus?.message?.contains("before Frame Review contacted Capture One") == true)
            #expect(workspace.displayedJobStatus?.message?.contains("awaiting verification") != true)
            #expect(workspace.captureOneCatalogReceipts.isEmpty)
            _ = try await operations.previewRename(groups: [[original]], recipe: RenameRecipe(prefix: "Renamed-"))
        case .creatingCatalog:
            #expect(workspace.displayedJobStatus?.phase == .awaitingVerification)
            #expect(workspace.displayedJobStatus?.message?.contains("may have been creating") == true)
            #expect(workspace.displayedJobStatus?.message?.contains("may continue importing") != true)
            #expect(workspace.captureOneCatalogReceipts[active.id]?.phase == .awaitingVerification)
            do {
                _ = try await operations.previewRename(groups: [[original]], recipe: RenameRecipe(prefix: "Renamed-"))
                Issue.record("Quit after creation dispatch must keep originals protected.")
            } catch FileOperationError.captureOneReferencedOriginal {}
        case .importSubmitted:
            #expect(workspace.displayedJobStatus?.phase == .awaitingVerification)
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
