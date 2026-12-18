import AppKit
import Foundation
import FrameReviewCore
import Testing
@testable import FrameReviewApp

@MainActor
struct ExternalEditorPreferencesTests {
    @Test func fileChoicesSelectOriginalsAndExcludeCompanions() async throws {
        let fixture = try Fixture(["A.ARW", "A.JpEg", "A.XMP", "A.ACR", "A.WAV",
                                   "B.NEF", "B.TIF", "C.DNG", "D.JPG", "E.HEIC"])
        defer { fixture.remove() }
        var captures: [PhotoCapture] = []
        for try await scan in PhotoLibrary.scan(fixture.photos) where scan.isComplete {
            captures = scan.captures
        }
        let jpegPair = try #require(captures.first { $0.filename == "A.ARW" })
        let tiffPair = try #require(captures.first { $0.filename == "B.NEF" })
        let rawOnly = try #require(captures.first { $0.filename == "C.DNG" })
        let jpegOnly = try #require(captures.first { $0.filename == "D.JPG" })
        let heicOnly = try #require(captures.first { $0.filename == "E.HEIC" })
        #expect(jpegPair.files.count == 5)

        #expect(names(.primaryOriginal, jpegPair) == ["A.ARW"])
        #expect(names(.rawOnly, jpegPair) == ["A.ARW"])
        #expect(names(.jpegOnly, jpegPair) == ["A.JpEg"])
        #expect(names(.allImageOriginals, jpegPair) == ["A.ARW", "A.JpEg"])
        #expect(names(.allImageOriginals, tiffPair) == ["B.NEF", "B.TIF"])
        #expect(names(.jpegOnly, tiffPair).isEmpty)
        #expect(names(.jpegOnly, rawOnly).isEmpty)
        #expect(names(.rawOnly, jpegOnly).isEmpty)
        #expect(names(.jpegOnly, jpegOnly) == ["D.JPG"])
        #expect(names(.primaryOriginal, heicOnly) == ["E.HEIC"])
        #expect(names(.jpegOnly, heicOnly).isEmpty)
    }

    @Test func olderCustomEditorAndPerAppSettingsSurviveReload() async throws {
        let fixture = try Fixture([])
        defer { fixture.remove() }
        let editor = try fixture.makeEditor()
        try FileManager.default.createDirectory(at: fixture.support, withIntermediateDirectories: true)
        let stateURL = fixture.support.appending(path: "Workspace.json")
        let legacy = try JSONEncoder().encode(SavedWorkspace(externalEditorPath: editor.path))
        let wire = try #require(JSONSerialization.jsonObject(with: legacy) as? [String: Any])
        #expect(wire["externalEditorPreferences"] == nil)
        try legacy.write(to: stateURL)

        let workspace = try fixture.workspace()
        #expect(workspace.externalEditorTarget == .other)
        #expect(workspace.externalEditorFiles == .primaryOriginal)
        #expect(workspace.externalEditor?.availableURL == editor)
        workspace.externalEditorFiles = .jpegOnly

        workspace.externalEditorTarget = .photoshop
        #expect(workspace.externalEditorFiles == .primaryOriginal)
        workspace.externalEditorFiles = .allImageOriginals

        workspace.externalEditorTarget = .captureOne
        workspace.externalEditorFiles = .rawOnly
        let save = try #require(workspace.flushPendingSaves())
        #expect(await save.value)

        let reopened = try fixture.workspace()
        #expect(reopened.externalEditorTarget == .captureOne)
        #expect(reopened.externalEditorFiles == .rawOnly)
        reopened.externalEditorTarget = .photoshop
        #expect(reopened.externalEditorFiles == .allImageOriginals)
        reopened.externalEditorTarget = .other
        #expect(reopened.externalEditorFiles == .jpegOnly)
        #expect(reopened.externalEditor?.availableURL == editor)
        await reopened.writeTask?.value
    }

    @Test func differentCustomApplicationsKeepSeparateFileChoices() {
        var preferences = ExternalEditorPreferences()
        let matchingName = "/Applications/Retoucher.app"
        let otherLocation = "/Applications/Tools/Retoucher.app"
        preferences.setFiles(.rawOnly, for: .other, customPath: matchingName)
        preferences.setFiles(.jpegOnly, for: .other, customPath: otherLocation)

        #expect(preferences.files(for: .other, customPath: matchingName) == .rawOnly)
        #expect(preferences.files(for: .other, customPath: otherLocation) == .jpegOnly)
    }

    @Test func customEditorReceivesTheChosenFilesInReviewOrder() async throws {
        let fixture = try Fixture(["A.ARW", "A.JPG", "B.NEF", "C.JPG", "D.JPG"])
        defer { fixture.remove() }
        let editor = try fixture.makeEditor()
        let (workspace, tab) = try await fixture.open()
        let pair = try #require(tab.visible.first { $0.filename == "A.ARW" })
        let raw = try #require(tab.visible.first { $0.filename == "B.NEF" })
        let jpeg = try #require(tab.visible.first { $0.filename == "C.JPG" })
        tab.selection = [jpeg.id, raw.id, pair.id]
        tab.focus = pair.id
        workspace.saved.externalEditorPath = editor.path
        workspace.externalEditorTarget = .other
        workspace.externalEditorFiles = .allImageOriginals

        var launches: [[String]] = []
        let launch: @MainActor ([URL], URL, FolderLease) -> Void = { files, app, lease in
            #expect(app == editor)
            #expect(lease === tab.lease)
            launches.append(files.map(\.lastPathComponent))
        }
        workspace.openInEditor(launch: launch)
        await workspace.transferWorkflow.editorHandoff?.task?.value
        workspace.externalEditorFiles = .jpegOnly
        workspace.openInEditor(launch: launch)
        await workspace.transferWorkflow.editorHandoff?.task?.value
        #expect(launches == [["A.ARW", "A.JPG", "B.NEF", "C.JPG"], ["A.JPG", "C.JPG"]])
        #expect(workspace.currentJob == nil)
        #expect(workspace.dialog == nil)

        tab.selection = [raw.id]
        tab.focus = raw.id
        workspace.openInEditor(launch: launch)
        await workspace.transferWorkflow.editorHandoff?.task?.value
        #expect(launches.count == 2)
        #expect(workspace.notice?.contains("no files matching") == true)
        workspace.close(tab)
        await workspace.writeTask?.value
    }

    @Test func twoClientPresetsForOneApplicationKeepIndependentFileChoicesAfterReload() async throws {
        let fixture = try Fixture(["A.ARW", "A.JPG", "B.NEF", "C.JPG"])
        defer { fixture.remove() }
        try await fixture.saveCaption()
        let app = try fixture.makeEditor()
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        tab.selection = Set(tab.visible.map(\.id))
        tab.focus = tab.visible.first?.id
        workspace.beginExport()
        let draft = try #require(workspace.exports.draft)
        #expect(draft.destinations.items.prefix(2).map(\.nativePlugin) == [.openInApplication, .captureOneCatalog])
        var client = try ExportDestination.application(app)
        #expect(client.nativePlugin == .openInApplication)
        client.name = "Client A"
        client.files = .rawOnly
        try draft.destinations.put(client)
        var copy = draft.destinations.duplicate(client)
        #expect(copy.id != client.id && copy.files == .rawOnly && copy.target == client.target)
        #expect(draft.destinations.selected == client)
        copy.name = "Client B"
        copy.files = .jpegOnly
        try draft.destinations.put(copy)
        workspace.saveDestinations(draft)
        let json = try JSONEncoder().encode(workspace.saved)
        var saved = try JSONDecoder().decode(SavedWorkspace.self, from: json)
        var preferences = ExternalEditorPreferences()
        preferences.setFiles(.allImageOriginals, for: .other, customPath: app.path)
        saved.externalEditorPreferences = preferences
        draft.destinations = .load(from: saved)
        #expect(draft.destinations.selected == copy)
        var sends = [[String]]()
        for id in [client.id, copy.id] {
            draft.chooseDestination(id)
            try await workspace.sendToApplication(draft) { urls, chosen, _ in
                #expect(chosen.path == app.path)
                sends.append(urls.map(\.lastPathComponent))
            }
        }
        #expect(sends == [["A.ARW", "B.NEF"], ["A.JPG", "C.JPG"]])
        draft.destinations.removeSelected()
        #expect(draft.destinations.items.contains(client))
        #expect(workspace.exports.records.isEmpty)
        await workspace.writeTask?.value
    }

    @Test func choosingAnInstalledEditorReplacesTheFirstSlotInPlace() throws {
        let fixture = try Fixture([])
        defer { fixture.remove() }
        let editor = try fixture.makeEditor()
        var saved = SavedWorkspace()
        var destinations = ExportDestinations.initial(for: saved, photoshopInstalled: false)
        let original = try #require(destinations.selected)
        var choice = original
        try choice.changeApplication(to: editor)
        try destinations.put(choice)
        saved.exportDestinations = destinations
        let reopened = ExportDestinations.load(from: saved)
        let first = try #require(reopened.items.first)
        #expect(first.id == original.id)
        #expect(first.name == ExternalEditorSelection(url: editor).displayName)
        #expect(!first.needsApplication && !first.movesOriginals && first.files == .primaryOriginal)
        #expect(try first.applicationURL().path == editor.path)
    }

    @Test func legacyEditorFileChoiceIsFrozenOnSaveAndApplicationCanBeChanged() throws {
        let fixture = try Fixture([])
        defer { fixture.remove() }
        let app = try fixture.makeEditor(identifier: "com.degner.WordpressMediaUploader")
        var preferences = ExternalEditorPreferences()
        preferences.setFiles(.rawOnly, for: .photoshop, customPath: nil)
        var saved = SavedWorkspace()
        saved.externalEditorPreferences = preferences
        let old = ExportDestination(name: "Client", target: .editor(.photoshop))
        saved.exportDestinations = .init(items: [old], selection: old.id)
        var restored = ExportDestinations.load(from: saved)
        var item = try #require(restored.selected)
        #expect(item.files == .rawOnly && item.nativePlugin == .openInApplication)
        try item.changeApplication(to: app)
        #expect(item.name == old.name && item.id == old.id && item.files == .jpegOnly)
        #expect(try item.applicationURL().path == app.path)
        try restored.put(item)
        #expect(restored.items.count == 1)
        #expect(try restored.duplicate(item).applicationURL().path == app.path)
        #expect(throws: HandoffAdmissionError.self) { try item.changeApplication(to: fixture.photos) }
        #expect(item == restored.selected)
    }

    @Test(arguments: [false, true])
    func editorHandoffsWaitForPendingEmbeddedCaption(direct: Bool) async throws {
        let fixture = try Fixture(["Lead.JPG"])
        defer { fixture.remove() }
        let image = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 12, pixelsHigh: 8,
                                                  bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false,
                                                  isPlanar: false, colorSpaceName: .deviceRGB,
                                                  bytesPerRow: 0, bitsPerPixel: 0))
        let original = fixture.photos.appending(path: "Lead.JPG")
        try #require(image.representation(using: .jpeg, properties: [:])).write(to: original)
        let app = try fixture.makeEditor(identifier: "com.degner.WordpressMediaUploader")
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.preferences.metadataWriteMode = .sidecarAndJPEG
        let capture = try #require(tab.visible.first)
        workspace.select(capture.id, surfaceMode: .grid)
        await workspace.focusedMetadataTask?.value
        try #require(workspace.inspectorDraft(for: capture) != nil)
        workspace.saved.externalEditorPath = app.path
        let caption = "Saved before opening the application"
        workspace.updateInspectorMetadata(capture, in: tab, surfaceMode: .grid) { $0.caption = caption }
        #expect(workspace.hasScheduledMetadataAutosave(for: capture))
        let snapshot = fixture.root.appending(path: "AtLaunch.JPG")
        let recordLaunch: @MainActor ([URL], URL, FolderLease) -> Void = { files, _, _ in
            #expect(files.map(\.path) == [original.path])
            do { try FileManager.default.copyItem(at: original, to: snapshot) }
            catch { Issue.record(error) }
        }
        if direct {
            workspace.openInEditor(launch: recordLaunch)
            let handoff = try #require(workspace.transferWorkflow.editorHandoff?.task)
            workspace.openInEditor(launch: recordLaunch)
            await handoff.value
        } else {
            workspace.beginExport()
            let draft = try #require(workspace.exports.draft)
            let preset = try ExportDestination.application(app)
            try draft.destinations.put(preset)
            draft.chooseDestination(preset.id)
            try await workspace.sendToApplication(draft, launch: recordLaunch)
        }
        try #require(FileManager.default.fileExists(atPath: snapshot.path))
        let embedded = try await XMPStore().readEmbedded(snapshot)
        #expect(embedded.caption == caption)
        await workspace.writeTask?.value
    }

    @Test func wordpressDestinationHandsOffOnlyExistingJPEGOriginals() async throws {
        let fixture = try Fixture(["A.ARW", "A.JPG", "B.NEF", "C.JPG", "D.JPG"])
        defer { fixture.remove() }
        try await fixture.saveCaption()
        let app = try fixture.makeEditor(identifier: "com.degner.WordpressMediaUploader")
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        let batch = tab.visible.filter { ["A.ARW", "B.NEF", "C.JPG"].contains($0.filename) }
        try #require(batch.count == 3)
        tab.selection = Set(batch.map(\.id))
        tab.focus = batch.first?.id
        workspace.beginExport()
        let draft = try #require(workspace.exports.draft)
        let destination = try ExportDestination.application(app)
        #expect(destination.files == .jpegOnly)
        try draft.destinations.put(destination)
        draft.chooseDestination(destination.id)
        workspace.select(try #require(tab.visible.last).id, surfaceMode: .grid)
        var handedOff: [URL] = []
        try await workspace.sendToApplication(draft) { files, application, source in
            #expect(application.path == app.path)
            #expect(source === tab.lease)
            handedOff = files
        }
        #expect(handedOff.map(\.path) == ["A.JPG", "C.JPG"].map { fixture.photos.appending(path: $0).path })
        #expect(workspace.exports.records.isEmpty)
        await workspace.writeTask?.value
    }

    @Test func applicationRejectionFailsTheWholeHandoffWithoutSendingAgain() async throws {
        let fixture = try Fixture(["First.JPG", "Second.JPG"])
        defer { fixture.remove() }
        let app = try fixture.makeEditor()
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.selectAll()
        workspace.beginExport()
        let draft = try #require(workspace.exports.draft)
        let destination = try ExportDestination.application(app)
        try draft.destinations.put(destination)
        draft.chooseDestination(destination.id)
        var calls = 0
        do {
            try await workspace.sendToApplication(draft) { files, _, _ in
                calls += 1
                #expect(files.map(\.lastPathComponent) == ["First.JPG", "Second.JPG"])
                await Task.yield()
                throw CocoaError(.fileReadNoPermission)
            }
            Issue.record("The receiver rejected this handoff.")
        } catch let reason as CocoaError {
            #expect(reason.code == .fileReadNoPermission)
        }
        #expect(calls == 1)
        #expect(tab.captures.allSatisfy { $0.primary.isCurrent() })
    }

    @Test func captureOneCommandUsesItsOwnFileChoice() async throws {
        let fixture = try Fixture(["A.ARW", "A.JPG", "B.NEF", "C.JPG", "D.JPG"])
        defer { fixture.remove() }
        let (workspace, tab) = try await fixture.open()
        let pair = try #require(tab.visible.first { $0.filename == "A.ARW" })
        let raw = try #require(tab.visible.first { $0.filename == "B.NEF" })
        let jpeg = try #require(tab.visible.first { $0.filename == "C.JPG" })
        tab.selection = [jpeg.id, raw.id, pair.id]
        tab.focus = pair.id

        workspace.externalEditorTarget = .captureOne
        workspace.externalEditorFiles = .jpegOnly
        workspace.openInEditor { _, _, _ in Issue.record("Capture One must use its catalog workflow.") }
        let request = try #require(workspace.captureOneCatalogRequest)
        #expect(request.source === tab.lease)
        #expect(request.originals.map(\.url.lastPathComponent) == ["A.JPG", "C.JPG"])
        #expect(request.unmatchedCount == 1)
        workspace.catalogDelivery.dismissRequest()

        workspace.externalEditorTarget = .photoshop
        workspace.externalEditorFiles = .rawOnly
        workspace.beginCaptureOneCatalog()
        let catalogRequest = try #require(workspace.captureOneCatalogRequest)
        #expect(catalogRequest.originals.map(\.url.lastPathComponent) == ["A.JPG", "C.JPG"])
        workspace.catalogDelivery.dismissRequest()
        workspace.close(tab)
        await workspace.writeTask?.value
    }

    private func names(_ choice: ExternalEditorFiles, _ capture: PhotoCapture) -> [String] {
        choice.files(for: capture).map(\.url.lastPathComponent)
    }

    @Test func missingPickerWindowReleasesBothSettingsAndReview() async throws {
        let fixture = try Fixture(["A.JPG"])
        defer { fixture.remove() }
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        let capture = try #require(tab.visible.first)
        tab.choose(capture.id, extending: false, toggling: false)
        try #require(workspace.contactSheetWindow == nil && workspace.externalEditor == nil)
        workspace.openInEditor(in: .grid)
        #expect(workspace.externalEditorPicker == nil)
        #expect(workspace.transferWorkflow.editorHandoff == nil)
        #expect(workspace.canOpenInEditor(in: .grid))
        workspace.chooseExternalEditor(in: nil)
        #expect(workspace.canChooseExternalEditor)
        #expect(!workspace.hasReviewModal)
    }

    @Test func cancelledEditorChoiceAllowsRetryAndRejectsLateResults() async throws {
        let fixture = try Fixture(["A.JPG"])
        defer { fixture.remove() }
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        let capture = try #require(tab.visible.first)
        tab.choose(capture.id, extending: false, toggling: false)
        let editor = try fixture.makeEditor()
        var launches = 0
        let record: Workspace.ExportApplicationLauncher = { _, _, _ in launches += 1 }
        let first = try #require(workspace.openInEditor(in: .grid, launch: record))
        workspace.cancelExternalEditorPicker(first)
        #expect(workspace.transferWorkflow.editorHandoff == nil && workspace.externalEditorPicker == nil)
        let retry = try #require(workspace.openInEditor(in: .grid, launch: record))
        workspace.finishExternalEditorPicker(first, result: .success([editor]))
        #expect(workspace.externalEditorPicker?.id == retry.id && launches == 0)
        workspace.finishExternalEditorPicker(retry, result: .success([editor]))
        await workspace.transferWorkflow.editorHandoff?.task?.value
        #expect(launches == 1 && workspace.transferWorkflow.editorHandoff == nil)
        await workspace.writeTask?.value
    }

    @Test func editorUnavailableAfterAcceptanceDoesNotLaunch() async throws {
        let fixture = try Fixture(["A.JPG"])
        defer { fixture.remove() }
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        let editor = try fixture.makeEditor()
        workspace.saved.externalEditorPath = editor.path
        let capture = try #require(tab.visible.first)
        tab.choose(capture.id, extending: false, toggling: false)
        workspace.openInEditor { _, _, _ in Issue.record("A missing editor received a handoff.") }
        let task = try #require(workspace.transferWorkflow.editorHandoff?.task)
        try FileManager.default.moveItem(at: editor, to: fixture.root.appending(path: "Moved.app"))
        await task.value
        #expect(workspace.transferWorkflow.editorHandoff == nil)
        #expect(workspace.notice?.contains("unavailable") == true)
    }

    @Test func failedSaveBlocksEditorBeforeFirstPicker() async throws {
        let fixture = try Fixture(["A.JPG"])
        defer { fixture.remove() }
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        let capture = try #require(tab.visible.first)
        tab.selection = [capture.id]
        tab.focus = capture.id
        workspace.marksStore.setError("Unverified metadata", for: capture.id)
        let request = workspace.openInEditor { _, _, _ in Issue.record("Launched despite a failed save") }
        #expect(request == nil)
        #expect(workspace.notice?.contains("Unverified metadata") == true)
        #expect(workspace.transferWorkflow.editorHandoff == nil)
        if let request { workspace.cancelExternalEditorPicker(request) }
    }

    @Test(arguments: [false, true])
    func refreshedSaveErrorDuringEditorChoiceStillBlocksTheAffectedPhoto(repeated: Bool) async throws {
        let fixture = try Fixture(["A.JPG", "B.JPG"])
        defer { fixture.remove() }
        let editor = try fixture.makeEditor()
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        let capture = try #require(tab.visible.first)
        tab.selection = [capture.id]
        tab.focus = capture.id
        var launches = 0
        let launch: Workspace.ExportApplicationLauncher = { _, _, _ in launches += 1 }
        if repeated {
            workspace.marksStore.setError("Unverified metadata", for: capture.id)
            workspace.marksStore.beginWrite(capture.id)
        }
        let request = try #require(workspace.openInEditor(launch: launch))
        workspace.marksStore.setError("Unverified metadata", for: capture.id)
        if repeated { workspace.marksStore.endWrite(capture.id) }
        workspace.marksStore.removeError(for: capture.id)
        workspace.finishExternalEditorPicker(request, result: .success([editor]))
        await workspace.transferWorkflow.editorHandoff?.task?.value
        #expect(launches == 0 && workspace.transferWorkflow.editorHandoff == nil)
        #expect(workspace.notice?.contains(capture.filename) == true)

        workspace.openInEditor(launch: launch)
        let other = try #require(tab.visible.last)
        workspace.marksStore.setError("Other photo", for: other.id)
        await workspace.transferWorkflow.editorHandoff?.task?.value
        #expect(launches == 1 && workspace.transferWorkflow.editorHandoff == nil)
    }

    @Test func unsuccessfulMetadataSaveBlocksEditorAndAllowsRetry() async throws {
        let fixture = try Fixture(["A.JPG", "B.JPG"])
        defer { fixture.remove() }
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.saved.externalEditorPath = try fixture.makeEditor().path
        let capture = try #require(tab.visible.first)
        tab.selection = Set(tab.visible.map(\.id))
        tab.focus = capture.id
        workspace.marksStore.setError("Unverified metadata", for: capture.id)
        var launches = 0
        let launch: Workspace.ExportApplicationLauncher = { urls, _, _ in
            #expect(urls.count == 2)
            launches += 1
        }
        workspace.openInEditor(launch: launch)
        await workspace.transferWorkflow.editorHandoff?.task?.value
        #expect(workspace.notice?.contains("Unverified metadata") == true)
        #expect(launches == 0 && workspace.transferWorkflow.editorHandoff == nil)
        workspace.marksStore.removeError(for: capture.id)
        workspace.openInEditor(launch: launch)
        await workspace.transferWorkflow.editorHandoff?.task?.value
        #expect(launches == 1 && workspace.transferWorkflow.editorHandoff == nil)
    }

    @Test func editorPickerCancelsWithoutChangesAndIgnoresAnObsoleteResult() async throws {
        let fixture = try Fixture([])
        defer { fixture.remove() }
        let editor = try fixture.makeEditor()
        let workspace = try fixture.workspace()
        let canceled = try #require(workspace.requestExternalEditor(owner: .settings))
        #expect(canceled.owner == .settings && canceled.prompt == "Choose Editor")
        #expect(workspace.hasReviewModal && !workspace.canChooseExternalEditor)
        #expect(workspace.saved.externalEditorPath == nil)
        var canceledFolderPicker = false
        workspace.pickFolders("Folder", prompt: "Choose", onCancel: { canceledFolderPicker = true }) { _ in
            Issue.record("An editor picker must exclude other file pickers.")
        }
        #expect(canceledFolderPicker && workspace.folderPicker == nil)

        workspace.cancelExternalEditorPicker(canceled)
        #expect(!workspace.hasReviewModal && workspace.canChooseExternalEditor)
        #expect(workspace.saved.externalEditorPath == nil)
        let accepted = try #require(workspace.requestExternalEditor(owner: .settings))
        workspace.finishExternalEditorPicker(canceled, result: .success([editor]))
        #expect(workspace.externalEditorPicker?.id == accepted.id)
        #expect(workspace.saved.externalEditorPath == nil)
        workspace.finishExternalEditorPicker(accepted, result: .success([editor]))
        #expect(workspace.externalEditorPicker == nil && !workspace.hasReviewModal)
        #expect(workspace.saved.externalEditorPath == editor.path)
        await workspace.writeTask?.value
        let reopened = try fixture.workspace()
        #expect(reopened.externalEditor?.availableURL == editor)
    }

    @Test(arguments: [false, true])
    func editorPickerKeepsTheOriginalSelectionAndRechecksItsFiles(sourceChanged: Bool) async throws {
        let fixture = try Fixture(["A.ARW", "A.JPG", "B.JPG"])
        defer { fixture.remove() }
        let editor = try fixture.makeEditor()
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        let pair = try #require(tab.visible.first { $0.filename == "A.ARW" })
        let other = try #require(tab.visible.first { $0.filename == "B.JPG" })
        tab.selection = [pair.id]
        tab.focus = pair.id
        workspace.externalEditorFiles = .allImageOriginals
        var launches: [[String]] = []
        workspace.openInEditor { files, app, lease in
            #expect(app == editor && lease === tab.lease)
            launches.append(files.map(\.lastPathComponent))
        }
        let request = try #require(workspace.externalEditorPicker)
        #expect(request.owner == .review(.contactSheet) && request.prompt == "Open Photos")
        #expect(launches.isEmpty)
        tab.selection = [other.id]
        workspace.externalEditorFiles = .jpegOnly
        if sourceChanged { try Data("Replacement".utf8).write(to: pair.primary.url) }
        workspace.finishExternalEditorPicker(request, result: .success([editor]))
        await workspace.transferWorkflow.editorHandoff?.task?.value
        #expect(launches == (sourceChanged ? [] : [["A.ARW", "A.JPG"]]))
        #expect(workspace.externalEditorFiles == .jpegOnly)
        if sourceChanged { #expect(workspace.notice?.contains("source photo changed") == true) }
        await workspace.writeTask?.value
    }

    @Test func editorPickerRejectsNonApplicationsAndTreatsCancellationAsSilent() throws {
        let fixture = try Fixture([])
        defer { fixture.remove() }
        let workspace = try fixture.workspace()
        let canceled = try #require(workspace.requestExternalEditor(owner: .settings))
        workspace.finishExternalEditorPicker(canceled, result: .failure(CancellationError()))
        #expect(workspace.notice == nil && workspace.saved.externalEditorPath == nil)
        let invalid = try #require(workspace.requestExternalEditor(owner: .settings))
        workspace.finishExternalEditorPicker(invalid, result: .success([fixture.photos]))
        #expect(workspace.externalEditorPicker == nil && workspace.saved.externalEditorPath == nil)
        #expect(workspace.notice == "Choose another installed application.")
    }

    @Test func applicationPackageOpensInPlaceOrMovesCompanionsAndSupportsUndo() async throws {
        let stem = "FrameReviewMove-\(UUID())"
        let names = ["ARW", "JPG", "WAV", "ACR"].map { stem + "." + $0 }
        let fixture = try Fixture(names + ["Unmatched.NEF"])
        defer { fixture.remove() }
        let manager = FileManager.default
        let xmp = fixture.photos.appending(path: stem + ".xmp")
        let writer = XMPStore()
        let version = try await writer.read(xmp).version
        _ = try await writer.apply(XMPPatch(caption: .set("Studio")), to: xmp, expected: version)
        let leaves = names + [xmp.lastPathComponent]
        let expected = try leaves.map { try Data(contentsOf: fixture.photos.appending(path: $0)) }
        defer { fixture.cleanTrash(stem: stem) }
        let app = try fixture.makeEditor()
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.selectAll()
        workspace.beginExport()
        let draft = try #require(workspace.exports.draft)
        let package = try ExportNativePackage.bundled("OpenInApplication")
        draft.nativePackages = [package]
        let place = try #require(package.presets.first { $0.mode == .openInPlace })
        var original = try package.destination(place, application: app)
        original.files = .jpegOnly
        try draft.destinations.put(original)
        draft.chooseDestination(original.id)
        var calls = [[URL]]()
        let launch: Workspace.ExportApplicationLauncher = { urls, application, lease in
            #expect(application.path == app.path)
            #expect(PhotoLibrary.canonicalPath(for: lease.url) == (calls.isEmpty ? fixture.photos.path : fixture.root.path))
            calls.append(urls)
        }
        try await workspace.sendToApplication(draft, launch: launch)
        let jpeg = stem + ".JPG"
        #expect(calls == [[fixture.photos.appending(path: jpeg)]])
        #expect(try leaves.map { try Data(contentsOf: fixture.photos.appending(path: $0)) } == expected)

        let move = try #require(package.presets.first { $0.mode == .moveAndOpen })
        var item = try package.destination(move, application: app)
        item.files = .jpegOnly
        #expect(throws: HandoffAdmissionError.self) { try draft.destinations.put(item) }
        try draft.setDestinationFolder(fixture.root)
        draft.subfolderPattern = "{folder} Selects"
        item.applicationMove = try draft.applicationMoveSettings(for: item)
        try draft.destinations.put(item)
        draft.destinations = try JSONDecoder().decode(ExportDestinations.self, from: JSONEncoder().encode(draft.destinations))
        draft.chooseDestination(item.id)
        #expect(item.previewTarget(in: draft) == "Photos Selects")
        #expect(draft.destinations.items.contains(original))
        #expect(draft.destinations.duplicate(item).applicationMove == item.applicationMove)
        try await workspace.sendToApplication(draft, launch: launch)
        await tab.scanTask?.value
        let output = fixture.root.appending(path: "Photos Selects")
        #expect(calls.count == 2 && calls.last?.map(PhotoLibrary.canonicalPath(for:)) == [output.appending(path: jpeg).path])
        #expect(try leaves.map { try Data(contentsOf: output.appending(path: $0)) } == expected)
        #expect(leaves.allSatisfy { !manager.fileExists(atPath: fixture.photos.appending(path: $0).path) })
        #expect(tab.captures.map(\.filename) == ["Unmatched.NEF"])
        #expect(workspace.handoffAdmissionCaptureIDs.isEmpty && !workspace.runningTransfer && workspace.dropJobStatus == nil)
        workspace.runReviewHistory(.undo)
        await workspace.reviewUndoTask?.value
        await tab.scanTask?.value
        #expect(try leaves.map { try Data(contentsOf: fixture.photos.appending(path: $0)) } == expected)
        #expect(leaves.allSatisfy { !manager.fileExists(atPath: output.appending(path: $0).path) })
        await workspace.writeTask?.value
    }

    @Test func moveUndoRefusesAChangedImageEvenIfSizeAndDateAreRestored() async throws {
        let stem = "FrameReviewChanged-\(UUID())"
        let name = stem + ".JPG"
        let fixture = try Fixture([name])
        defer { fixture.cleanTrash(stem: stem); fixture.remove() }
        let manager = FileManager.default
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.selectAll()
        workspace.beginExport()
        let draft = try #require(workspace.exports.draft)
        var item = try ExportDestination.application(fixture.makeEditor())
        item.applicationMove = .init()
        try draft.setDestinationFolder(fixture.root)
        item.applicationMove = try draft.applicationMoveSettings(for: item)
        try draft.destinations.put(item)
        draft.chooseDestination(item.id)
        try await workspace.sendToApplication(draft) { _, _, _ in }
        await tab.scanTask?.value
        let output = fixture.root.appending(path: name)
        let modified = try #require(try output.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        var data = try Data(contentsOf: output)
        data[0] ^= 0xff
        let file = try FileHandle(forWritingTo: output)
        try file.write(contentsOf: data)
        try file.close()
        try manager.setAttributes([.modificationDate: modified], ofItemAtPath: output.path)
        workspace.runReviewHistory(.undo)
        await workspace.reviewUndoTask?.value
        await tab.scanTask?.value
        #expect(workspace.jobOutcomes.contains { $0.phase == .failed })
        #expect(!manager.fileExists(atPath: fixture.photos.appending(path: name).path))
        #expect(try Data(contentsOf: output) == data)
        await workspace.writeTask?.value
    }

    @Test(arguments: ["conflict", "companion", "missingFolder", "changedFolder", "staleSource", "protected", "selection", "writeFailure", "appGone"])
    func movePreflightsTheWholeSelectionAndNeverLaunchesOnFailure(_ problem: String) async throws {
        let stem = "FrameReviewBlocked-\(UUID())"
        let names = [stem + "A.JPG", stem + "B.JPG"]
        let fixture = try Fixture(names)
        defer { fixture.remove() }
        let manager = FileManager.default
        let app = try fixture.makeEditor()
        let (workspace, tab) = try await fixture.open { item, checkpoint in
            if problem == "writeFailure", checkpoint == .beforePublish, item.source.lastPathComponent == names.last {
                throw CocoaError(.fileWriteOutOfSpace)
            }
        }
        defer { workspace.close(tab) }
        workspace.selectAll()
        workspace.beginExport()
        let draft = try #require(workspace.exports.draft)
        let output = fixture.root.appending(path: "Output", directoryHint: .isDirectory)
        try manager.createDirectory(at: output, withIntermediateDirectories: true)
        var item = try ExportDestination.application(app)
        item.applicationMove = .init()
        try draft.setDestinationFolder(output)
        item.applicationMove = try draft.applicationMoveSettings(for: item)
        try draft.destinations.put(item)
        draft.chooseDestination(item.id)
        let collision = output.appending(path: problem == "companion" ? stem + "B.xmp" : names[1])
        let second = fixture.photos.appending(path: names[1])
        switch problem {
        case "conflict", "companion": try Data("Existing".utf8).write(to: collision)
        case "missingFolder": draft.clearDestinationFolder()
        case "changedFolder":
            try manager.moveItem(at: output, to: fixture.root.appending(path: "Previous"))
            try manager.createDirectory(at: output, withIntermediateDirectories: true)
        case "staleSource": try Data("Different".utf8).write(to: second)
        case "protected": await workspace.operations?.setCaptureOneProtectedSources([second])
        case "selection": tab.selection.removeAll()
        case "appGone": try manager.removeItem(at: app)
        default: break
        }
        let before = try names.map { try Data(contentsOf: fixture.photos.appending(path: $0)) }
        var sent = false
        do {
            try await workspace.sendToApplication(draft) { _, _, _ in sent = true }
            Issue.record("A blocked move was accepted.")
        } catch {
            if problem == "writeFailure" { #expect(error.localizedDescription.contains("Originals stayed in place")) }
            #expect(!sent)
        }
        await tab.scanTask?.value
        #expect(try names.map { try Data(contentsOf: fixture.photos.appending(path: $0)) } == before)
        if problem == "conflict" || problem == "companion" {
            #expect(try Data(contentsOf: collision) == Data("Existing".utf8))
        }
        #expect(!manager.fileExists(atPath: output.appending(path: names[0]).path))
        #expect(workspace.handoffAdmissionCaptureIDs.isEmpty && !workspace.runningTransfer && workspace.dropJobStatus == nil)
        await workspace.writeTask?.value
    }

    private struct Fixture {
        let root: URL
        let photos: URL
        let support: URL
        private let defaultsSuite: String

        init(_ filenames: [String]) throws {
            root = URL(filePath: "/private/tmp/FrameReviewEditorTests-" + UUID().uuidString, directoryHint: .isDirectory)
            photos = root.appending(path: "Photos", directoryHint: .isDirectory)
            support = root.appending(path: "Support", directoryHint: .isDirectory)
            defaultsSuite = root.lastPathComponent
            try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
            for filename in filenames {
                try Data(filename.utf8).write(to: photos.appending(path: filename))
            }
        }

        @MainActor func workspace(fault: @escaping FileOperations.FaultInjection = { _, _ in }) throws -> Workspace {
            let defaults = try #require(UserDefaults(suiteName: defaultsSuite))
            return testWorkspace(supportDirectory: support, transferFault: fault, folderAccess: FolderAccess(defaults: defaults))
        }

        @MainActor func open(fault: @escaping FileOperations.FaultInjection = { _, _ in }) async throws -> (Workspace, ReviewTab) {
            let workspace = try workspace(fault: fault)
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

        func saveCaption() async throws {
            let writer = XMPStore()
            let url = photos.appending(path: "A.XMP")
            let version = try await writer.read(url).version
            _ = try await writer.apply(XMPPatch(caption: .set("Test caption")), to: url, expected: version)
        }

        func makeEditor(identifier: String = "org.framereview.test.retoucher") throws -> URL {
            let app = root.appending(path: "Retoucher.app", directoryHint: .isDirectory)
            let executable = app.appending(path: "Contents/MacOS/Retoucher")
            try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
            let info = ["CFBundleIdentifier": identifier, "CFBundlePackageType": "APPL",
                        "CFBundleName": "Retoucher", "CFBundleExecutable": "Retoucher"]
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: app.appending(path: "Contents/Info.plist"))
            return app
        }

        func cleanTrash(stem: String) {
            let manager = FileManager.default
            guard let trash = try? manager.url(for: .trashDirectory, in: .userDomainMask, appropriateFor: photos, create: false),
                  let files = try? manager.contentsOfDirectory(at: trash, includingPropertiesForKeys: nil) else { return }
            for file in files where file.lastPathComponent.hasPrefix(stem) { try? manager.removeItem(at: file) }
        }

        func remove() {
            UserDefaults(suiteName: defaultsSuite)?.removePersistentDomain(forName: defaultsSuite)
            try? FileManager.default.removeItem(at: root)
        }
    }
}
