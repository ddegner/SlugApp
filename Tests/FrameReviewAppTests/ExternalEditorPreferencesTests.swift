import AppKit
import Foundation
import FrameReviewCore
import Testing
@testable import FrameReviewApp

@MainActor
struct ExternalEditorPreferencesTests {
    @Test func fileChoicesSelectOriginalsAndExcludeCompanions() async throws {
        let fixture = try Fixture(["A.ARW", "A.JpEg", "A.XMP", "A.ACR", "A.WAV",
                                   "B.NEF", "B.TIF", "C.DNG", "D.JPG", "E.HEIC", "F.ARW", "F.HIF", "F.xmp"])
        defer { fixture.remove() }
        var captures: [PhotoCapture] = []
        for try await scan in PhotoLibrary.scan(fixture.photos) where scan.isComplete {
            captures = scan.captures
        }
        let jpegPair = try #require(captures.first { $0.filename == "A.ARW" })
        let sameNameRAW = try #require(captures.first { $0.filename == "B.NEF" })
        let tiff = try #require(captures.first { $0.filename == "B.TIF" })
        let rawOnly = try #require(captures.first { $0.filename == "C.DNG" })
        let jpegOnly = try #require(captures.first { $0.filename == "D.JPG" })
        let heicOnly = try #require(captures.first { $0.filename == "E.HEIC" })
        let hifPair = try #require(captures.first { $0.filename == "F.ARW" })
        #expect(jpegPair.files.count == 5)

        #expect(names(.primaryOriginal, jpegPair) == ["A.ARW"])
        #expect(names(.rawOnly, jpegPair) == ["A.ARW"])
        #expect(names(.jpegOnly, jpegPair) == ["A.JpEg"])
        #expect(names(.allImageOriginals, jpegPair) == ["A.ARW", "A.JpEg"])
        #expect(names(.allImageOriginals, sameNameRAW) == ["B.NEF"])
        #expect(names(.jpegOnly, tiff).isEmpty)
        #expect(names(.developedOnly, tiff) == ["B.TIF"])
        #expect(names(.developedOnly, jpegPair) == ["A.JpEg"])
        #expect(names(.developedOnly, heicOnly) == ["E.HEIC"])
        #expect(names(.developedOnly, sameNameRAW).isEmpty)
        #expect(names(.jpegOnly, rawOnly).isEmpty)
        #expect(names(.rawOnly, jpegOnly).isEmpty)
        #expect(names(.jpegOnly, jpegOnly) == ["D.JPG"])
        #expect(names(.primaryOriginal, heicOnly) == ["E.HEIC"])
        #expect(names(.jpegOnly, heicOnly).isEmpty)
        #expect(names(.primaryOriginal, hifPair) == ["F.ARW"])
        #expect(names(.developedOnly, hifPair) == ["F.HIF"])
        #expect(names(.jpegOnly, hifPair).isEmpty)
        #expect(names(.allImageOriginals, hifPair) == ["F.ARW", "F.HIF"])
    }

    @Test func legacyEditorBecomesAnExportPresetWithoutReorderingExistingDestinations() throws {
        let fixture = try Fixture([])
        defer { fixture.remove() }
        let editor = try fixture.makeEditor()
        var saved = SavedWorkspace(externalEditorPath: editor.path)
        var legacy = ExternalEditorPreferences()
        legacy.setFiles(.jpegOnly, for: .other, customPath: editor.path)
        saved.externalEditorPreferences = legacy
        let decoded = try JSONDecoder().decode(SavedWorkspace.self, from: JSONEncoder().encode(saved))
        let migrated = ExportDestinations.load(from: decoded)
        let app = try #require(migrated.items.first(where: { if case .application = $0.target { true } else { false } }))
        #expect(app.files == .jpegOnly && migrated.selected?.target == .editor(.captureOne))
        #expect(try app.applicationURL().path == editor.path)

        var existing = migrated
        existing.selection = app.id
        existing.reorderSelection(by: -3)
        saved.exportDestinations = existing
        legacy.target = .captureOne
        saved.externalEditorPreferences = legacy
        let reopened = ExportDestinations.load(from: saved)
        #expect(reopened == existing)
        #expect(reopened.id(at: .secondary) == app.id)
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
        var item = try ExportDestination.application(editor)
        item.files = .allImageOriginals
        workspace.saved.exportDestinations = .init(items: [item], selection: item.id)
        workspace.beginExport(selecting: .primary)
        let draft = try #require(workspace.exports.draft)
        var launches = [[String]]()
        let launch: Workspace.ExportApplicationLauncher = { files, app, lease in
            #expect(app == editor && lease === tab.lease)
            launches.append(files.map(\.lastPathComponent))
        }
        try await workspace.sendToApplication(draft, launch: launch)
        item.files = .jpegOnly
        try draft.destinations.put(item)
        await #expect(throws: HandoffAdmissionError.self) { try await workspace.sendToApplication(draft, launch: launch) }
        #expect(launches == [["A.ARW", "A.JPG", "B.NEF", "C.JPG"]])
        draft.chooseDestination(item.id)
        #expect(draft.eligibleCount == 2)
        #expect(draft.excludedIDs == [raw.id])
        try await workspace.sendToApplication(draft, excluding: draft.excludedIDs, launch: launch)
        #expect(launches.last == ["A.JPG", "C.JPG"])
        #expect(workspace.currentJob == nil && workspace.dialog == nil)

        workspace.exports.draft = nil
        tab.selection = [raw.id]
        tab.focus = raw.id
        workspace.beginExport()
        let noMatch = try #require(workspace.exports.draft)
        try noMatch.destinations.put(item)
        noMatch.chooseDestination(item.id)
        #expect(noMatch.eligibleCount == 0)
        await #expect(throws: HandoffAdmissionError.self) {
            try await workspace.sendToApplication(noMatch, excluding: noMatch.excludedIDs, launch: launch)
        }
        #expect(launches.count == 2)
        workspace.close(tab)
        await workspace.writeTask?.value
    }

    @Test func twoClientPresetsForOneApplicationKeepIndependentFileChoicesAfterReload() async throws {
        let fixture = try Fixture(["A.ARW", "A.JPG", "B.NEF", "B.JPG"])
        defer { fixture.remove() }
        try await fixture.saveCaption()
        let app = try fixture.makeEditor()
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        tab.selection = Set(tab.visible.map(\.id))
        tab.focus = tab.visible.first?.id
        workspace.beginExport()
        let draft = try #require(workspace.exports.draft)
        #expect(draft.destinations.items.prefix(2).map(\.nativePlugin) == [.captureOneCatalog, .openInApplication])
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
        #expect(sends == [["A.ARW", "B.NEF"], ["A.JPG", "B.JPG"]])
        draft.destinations.removeSelected()
        #expect(draft.destinations.items.contains(client))
        #expect(workspace.exports.records.isEmpty)
        await workspace.writeTask?.value
    }

    @Test func choosingAnInstalledEditorReplacesThePhotoshopSlotInPlace() throws {
        let fixture = try Fixture([])
        defer { fixture.remove() }
        let editor = try fixture.makeEditor()
        var saved = SavedWorkspace()
        var destinations = ExportDestinations.initial(for: saved)
        destinations.selection = destinations.id(at: .secondary)
        let original = try #require(destinations.selected)
        var choice = original
        try choice.changeApplication(to: editor)
        try destinations.put(choice)
        saved.exportDestinations = destinations
        let reopened = ExportDestinations.load(from: saved)
        let first = try #require(reopened.selected)
        #expect(first.id == reopened.id(at: .secondary))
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

    private func writeJPEG(to url: URL) throws {
        let image = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 12, pixelsHigh: 8,
                                                  bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false,
                                                  isPlanar: false, colorSpaceName: .deviceRGB,
                                                  bytesPerRow: 0, bitsPerPixel: 0))
        try #require(image.representation(using: .jpeg, properties: [:])).write(to: url)
    }

    @Test func editorHandoffsWaitForPendingEmbeddedCaption() async throws {
        let fixture = try Fixture(["Lead.JPG"])
        defer { fixture.remove() }
        let original = fixture.photos.appending(path: "Lead.JPG")
        try writeJPEG(to: original)
        let app = try fixture.makeEditor(identifier: "com.degner.WordpressMediaUploader")
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.preferences.metadataWriteMode = .sidecarAndJPEG
        let capture = try #require(tab.visible.first)
        workspace.select(capture.id, surfaceMode: .grid)
        await workspace.focusedMetadataTask?.value
        try #require(workspace.inspectorDraft(for: capture) != nil)
        let caption = "Saved before opening the application"
        workspace.updateInspectorMetadata(capture, in: tab, surfaceMode: .grid) { $0.caption = caption }
        #expect(workspace.hasScheduledMetadataAutosave(for: capture))
        let snapshot = fixture.root.appending(path: "AtLaunch.JPG")
        let recordLaunch: @MainActor ([URL], URL, FolderLease) -> Void = { files, _, _ in
            #expect(files.map(\.path) == [original.path])
            do { try FileManager.default.copyItem(at: original, to: snapshot) }
            catch { Issue.record(error) }
        }
        workspace.beginExport()
        let draft = try #require(workspace.exports.draft)
        let preset = try ExportDestination.application(app)
        try draft.destinations.put(preset)
        draft.chooseDestination(preset.id)
        try await workspace.sendToApplication(draft, launch: recordLaunch)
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
        let batch = tab.visible.filter { ["A.ARW", "C.JPG"].contains($0.filename) }
        try #require(batch.count == 2)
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

    @Test func acceptedOpenReservesJustItsInputsThroughApplicationAcknowledgment() async throws {
        let fixture = try Fixture(["A.JPG", "B.JPG"])
        defer { fixture.remove() }
        for name in ["A.JPG", "B.JPG"] { try writeJPEG(to: fixture.photos.appending(path: name)) }
        let editor = try fixture.makeEditor()
        let (workspace, tab) = try await fixture.open()
        workspace.preferences.metadataWriteMode = .sidecar
        let first = try #require(tab.visible.first)
        let last = try #require(tab.visible.last)
        workspace.select(first.id, surfaceMode: .grid)
        let preset = try ExportDestination.application(editor)
        workspace.saved.exportDestinations = .init(items: [preset], selection: preset.id)
        workspace.beginExport(selecting: .primary)
        let draft = try #require(workspace.exports.draft)
        var launches = 0
        try await workspace.sendToApplication(draft) { urls, _, lease in
            launches += 1
            #expect(workspace.canWriteMetadata(for: first, in: tab))
            #expect(workspace.canWriteMetadata(for: last, in: tab))
            #expect(!workspace.exports.canPerformJobAction)
            _ = try #require(workspace.rate(4, surfaceMode: .grid))
            #expect(workspace.marksStore.entry(for: first.id).displayedRating == 4)
            workspace.select(last.id, surfaceMode: .grid)
            _ = try #require(workspace.rate(3, surfaceMode: .grid))
            // Only A is being opened. B can finish during the delayed acknowledgement.
            let deadline = ContinuousClock.now + .seconds(3)
            while workspace.marksStore.isWriting(last.id), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(workspace.marksStore.isWriting(first.id))
            #expect(!FileManager.default.fileExists(atPath: first.sidecar.path))
            #expect(try await workspace.metadata.read(last.sidecar).metadata.rating == 3)
            workspace.close(tab)
            #expect(lease === tab.lease)
            #expect(workspace.exports.reservation?.conflicts(with: first.primary.url) == true)
            #expect(urls == [first.primary.url])
        }
        #expect(launches == 1)
        #expect(workspace.exports.reservation == nil)
        #expect(workspace.exports.canPerformJobAction)
        await workspace.metadataSaves.drainWrites()
        #expect(try await workspace.metadata.read(first.sidecar).metadata.rating == 4)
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
        let failures = workspace.jobOutcomes.filter { $0.workflow == .application && $0.phase == .failed }
        #expect(failures.count == 1)
        #expect(failures.first?.destination == destination.name)
        #expect(tab.captures.allSatisfy { $0.primary.isCurrent() })
    }

    @Test func captureOneDestinationUsesItsOwnFileChoice() async throws {
        let fixture = try Fixture(["A.ARW", "A.JPG", "B.NEF", "C.JPG"])
        defer { fixture.remove() }
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.selectAll()
        var catalog = NativeExportPlugin.captureOneCatalog.preset(preferences: nil)
        catalog.files = .jpegOnly
        workspace.saved.exportDestinations = .init(items: [catalog], selection: catalog.id)
        workspace.beginExport(selecting: .primary)
        let draft = try #require(workspace.exports.draft)
        #expect(draft.eligibleCount == 2 && draft.excludedIDs.count == 1)
        try await workspace.sendToApplication(draft, excluding: draft.excludedIDs) { _, _, _ in
            Issue.record("Expected catalog setup.")
        }
        let request = try #require(workspace.captureOneCatalogRequest)
        #expect(request.source === tab.lease)
        #expect(request.originals.map(\.url.lastPathComponent) == ["A.JPG", "C.JPG"])
        #expect(request.captures.map(\.filename) == ["A.ARW", "C.JPG"])
        workspace.catalogDelivery.dismissRequest()
    }

    private func names(_ choice: ExternalEditorFiles, _ capture: PhotoCapture) -> [String] {
        choice.files(for: capture).map(\.url.lastPathComponent)
    }

    @Test func cancelledExportCannotLaunchAfterReopeningOrIfEditorDisappears() async throws {
        let fixture = try Fixture(["A.JPG"])
        defer { fixture.remove() }
        let editor = try fixture.makeEditor()
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        workspace.selectAll()
        let preset = try ExportDestination.application(editor)
        workspace.saved.exportDestinations = .init(items: [preset], selection: preset.id)
        workspace.beginExport(selecting: .primary)
        let cancelled = try #require(workspace.exports.draft)
        workspace.exports.draft = nil
        workspace.beginExport(selecting: .primary)
        let current = try #require(workspace.exports.draft)
        let launch: Workspace.ExportApplicationLauncher = { _, _, _ in Issue.record("Invalid launch") }
        await #expect(throws: HandoffAdmissionError.self) { try await workspace.sendToApplication(cancelled, launch: launch) }
        try FileManager.default.removeItem(at: editor)
        await #expect(throws: HandoffAdmissionError.self) { try await workspace.sendToApplication(current, launch: launch) }
        #expect(workspace.exports.draft === current)
    }

    @Test(arguments: [false, true])
    func refreshedSaveErrorDuringExportStillBlocksTheAffectedPhoto(repeated: Bool) async throws {
        let fixture = try Fixture(["A.JPG", "B.JPG"])
        defer { fixture.remove() }
        for name in ["A.JPG", "B.JPG"] { try writeJPEG(to: fixture.photos.appending(path: name)) }
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        let capture = try #require(tab.visible.first)
        tab.selection = [capture.id]
        tab.focus = capture.id
        let preset = try ExportDestination.application(fixture.makeEditor())
        workspace.saved.exportDestinations = .init(items: [preset], selection: preset.id)
        var launches = 0
        let launch: Workspace.ExportApplicationLauncher = { _, _, _ in launches += 1 }
        if repeated {
            workspace.marksStore.setError("Unverified metadata", for: capture.id)
            workspace.marksStore.recordWrite(XMPPatch(rating: .set(4)), for: capture.id, files: [(capture.primary.url, .failed)])
            workspace.marksStore.beginWrite(capture.id)
        }
        workspace.beginExport(selecting: .primary)
        let draft = try #require(workspace.exports.draft)
        workspace.marksStore.setError("Unverified metadata", for: capture.id)
        workspace.marksStore.recordWrite(XMPPatch(rating: .set(4)), for: capture.id, files: [(capture.primary.url, .failed)])
        if repeated { workspace.marksStore.endWrite(capture.id) }
        workspace.marksStore.removeError(for: capture.id)
        await #expect(throws: HandoffAdmissionError.self) { try await workspace.sendToApplication(draft, launch: launch) }
        #expect(launches == 0)
        workspace.marksStore.recordWrite(XMPPatch(caption: .set("Caption")), for: capture.id, files: [(capture.primary.url, .verified)])
        await #expect(throws: HandoffAdmissionError.self) { try await workspace.sendToApplication(draft, launch: launch) }
        let other = try #require(tab.visible.last)
        workspace.marksStore.setError("Other photo", for: other.id)
        try await #require(workspace.rate(3, surfaceMode: .grid)).value
        #expect(try await workspace.metadata.readEmbedded(capture.primary.url).rating == 3)
        try await workspace.sendToApplication(draft, launch: launch)
        #expect(launches == 1)
    }

    @Test func verifiedCorrectionAfterOpeningExportNeedsNoAcknowledgment() async throws {
        let fixture = try Fixture(["A.JPG", "B.JPG"])
        defer { fixture.remove() }
        for name in ["A.JPG", "B.JPG"] { try writeJPEG(to: fixture.photos.appending(path: name)) }
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        let capture = try #require(tab.visible.first)
        workspace.selectAll()
        let preset = try ExportDestination.application(fixture.makeEditor())
        workspace.saved.exportDestinations = .init(items: [preset], selection: preset.id)
        workspace.marksStore.setError("Unverified metadata", for: capture.id)
        workspace.marksStore.recordWrite(XMPPatch(rating: .set(4)), for: capture.id, files: [(capture.primary.url, .failed)])
        workspace.beginExport(selecting: .primary)
        let draft = try #require(workspace.exports.draft)
        var launches = 0
        let launch: Workspace.ExportApplicationLauncher = { urls, _, _ in
            #expect(urls.count == 2)
            launches += 1
        }
        try await #require(workspace.rate(4, surfaceMode: .grid)).value
        #expect(try await workspace.metadata.readEmbedded(capture.primary.url).rating == 4)
        try await workspace.sendToApplication(draft, launch: launch)
        #expect(launches == 1)
    }

    @Test func applicationHandoffChecksOnlyTheOriginalsItOpens() async throws {
        let fixture = try Fixture(["A.ARW", "A.JPG", "B.JPG"])
        defer { fixture.remove() }
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        let pair = try #require(tab.visible.first { $0.filename == "A.ARW" })
        let jpeg = try #require(pair.raster?.url)
        workspace.selectAll()
        workspace.beginExport()
        let draft = try #require(workspace.exports.draft)
        var item = try ExportDestination.application(fixture.makeEditor())
        workspace.marksStore.setError("JPEG save failed", for: pair.id)
        workspace.marksStore.recordWrite(XMPPatch(rating: .set(4)), for: pair.id, files: [(jpeg, .failed)])
        var opened: [[String]] = []
        let launch: Workspace.ExportApplicationLauncher = { urls, _, _ in
            opened.append(urls.map(\.lastPathComponent))
        }
        for choice in [ExternalEditorFiles.rawOnly, .primaryOriginal, .jpegOnly, .allImageOriginals] {
            item.files = choice
            draft.destinations = .init(items: [item], selection: item.id)
            draft.chooseDestination(item.id)
            if choice == .rawOnly || choice == .primaryOriginal {
                try await workspace.sendToApplication(draft, excluding: draft.excludedIDs, launch: launch)
            } else {
                await #expect(throws: HandoffAdmissionError.self) {
                    try await workspace.sendToApplication(draft, launch: launch)
                }
            }
        }
        #expect(opened == [["A.ARW"], ["A.ARW", "B.JPG"]])
        #expect(workspace.marksStore.entry(for: pair.id).failedWrites[jpeg]?.message == "JPEG save failed")
    }

    @Test(arguments: [false, true])
    func exportKeepsTheOriginalSelectionAndRechecksItsFiles(sourceChanged: Bool) async throws {
        let fixture = try Fixture(["A.ARW", "A.JPG", "B.JPG"])
        defer { fixture.remove() }
        let editor = try fixture.makeEditor()
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        let pair = try #require(tab.visible.first { $0.filename == "A.ARW" })
        let other = try #require(tab.visible.first { $0.filename == "B.JPG" })
        tab.selection = [pair.id]
        tab.focus = pair.id
        var preset = try ExportDestination.application(editor)
        preset.files = .allImageOriginals
        workspace.saved.exportDestinations = .init(items: [preset], selection: preset.id)
        workspace.beginExport(selecting: .primary)
        let draft = try #require(workspace.exports.draft)
        var launches = [[String]]()
        let launch: Workspace.ExportApplicationLauncher = { files, app, lease in
            #expect(app == editor && lease === tab.lease)
            launches.append(files.map(\.lastPathComponent))
        }
        tab.selection = [other.id]
        workspace.saved.exportDestinations?.items[0].files = .jpegOnly
        if sourceChanged {
            try Data("Replacement".utf8).write(to: pair.primary.url)
            await #expect(throws: HandoffAdmissionError.self) { try await workspace.sendToApplication(draft, launch: launch) }
            #expect(launches.isEmpty)
        } else {
            try await workspace.sendToApplication(draft, launch: launch)
            #expect(launches == [["A.ARW", "A.JPG"]])
        }
    }

    @Test(arguments: ["keep", "finish", "reject", "diskFull"])
    func quitDuringMoveAndOpenWaitsForOneAcknowledgedHandoff(_ choice: String) async throws {
        let stem = "QuitMove-\(UUID())"
        let name = stem + ".JPG"
        let fixture = try Fixture([name])
        defer { fixture.cleanTrash(stem: stem); fixture.remove() }
        let editor = try fixture.makeEditor()
        let (workspace, tab) = try await fixture.open { _, checkpoint in
            if choice == "diskFull", case .beforePublish = checkpoint { throw CocoaError(.fileWriteOutOfSpace) }
        }
        defer { workspace.close(tab) }
        tab.choose(try #require(tab.visible.first).id, extending: false, toggling: false)
        workspace.beginExport()
        let draft = try #require(workspace.exports.draft)
        let package = try ExportNativePackage.bundled("OpenInApplication")
        draft.nativePackages = [package]
        let move = try #require(package.presets.first { $0.mode == .moveAndOpen })
        var item = try package.destination(move, application: editor)
        item.files = .jpegOnly
        try draft.setDestinationFolder(fixture.root)
        draft.subfolderPattern = "Selects"
        item.applicationMove = try draft.applicationMoveSettings(for: item)
        try draft.destinations.put(item)
        draft.chooseDestination(item.id)
        var calls = 0
        var prompts = 0
        var accepted = false
        var quit: Task<Bool, Never>?
        let send = Task {
            try await workspace.sendToApplication(draft) { urls, _, _ in
                calls += 1
                #expect(urls.map(\.lastPathComponent) == [name])
                #expect(urls.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
                #expect(!FileManager.default.fileExists(atPath: fixture.photos.appending(path: name).path))
                if choice == "reject" {
                    quit = workspace.prepareToQuit { prompt in
                        prompts += 1
                        return prompt == .finishMove
                    }
                    await Task.yield()
                    throw CocoaError(.fileReadUnknown)
                }
                accepted = true
            }
        }
        if choice != "reject" {
            for _ in 0..<100 where workspace.exports.applicationMoveTask == nil { await Task.yield() }
            try #require(workspace.exports.applicationMoveTask != nil)
            quit = workspace.prepareToQuit { prompt in
                prompts += 1
                return prompt == .finishMove && choice != "keep"
            }
            _ = workspace.prepareToQuit { _ in Issue.record("Duplicate quit prompt"); return false }
            #expect(await quit?.value == (choice == "finish"))
            if choice == "diskFull" {
                await #expect(throws: HandoffAdmissionError.self) { try await send.value }
                #expect(FileManager.default.fileExists(atPath: fixture.photos.appending(path: name).path))
            } else {
                if choice == "finish" { #expect(accepted) }
                try await send.value
            }
        } else {
            await #expect(throws: CocoaError.self) { try await send.value }
            #expect(await quit?.value == false)
            let failure = try #require(workspace.jobOutcomes.first { $0.workflow == .application && $0.phase == .failed })
            let move = try #require(workspace.reviewUndoHistory.next(.undo))
            #expect(failure.id == move.id)
            #expect(move.settled)
        }
        #expect(workspace.isQuitting == (choice == "finish"))
        #expect(calls == (choice == "diskFull" ? 0 : 1))
        #expect(prompts == 1)
        #expect(workspace.exports.applicationMoveTask == nil)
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
        var expected = try leaves.map { try Data(contentsOf: fixture.photos.appending(path: $0)) }
        defer { fixture.cleanTrash(stem: stem) }
        let app = try fixture.makeEditor()
        let (workspace, tab) = try await fixture.open()
        defer { workspace.close(tab) }
        let included = try #require(tab.visible.first { $0.filename != "Unmatched.NEF" })
        tab.choose(included.id, extending: false, toggling: false)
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
        let groups = try await draft.exportNaming(for: item).groups(draft.captures)
        #expect(groups.first?.destination == fixture.root.appending(path: "Photos Selects").path)
        #expect(draft.destinations.items.contains(original))
        #expect(draft.destinations.duplicate(item).applicationMove == item.applicationMove)
        tab.selection.removeAll() // Export owns the original selection even after focus changes.
        let revision = try await writer.read(xmp).version
        _ = try await writer.apply(XMPPatch(caption: .set("Changed outside Slug:")), to: xmp, expected: revision)
        expected = try leaves.map { try Data(contentsOf: fixture.photos.appending(path: $0)) }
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

    @Test(arguments: ["conflict", "companion", "missingFolder", "changedFolder", "staleSource", "protected", "writeFailure", "appGone"])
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
        case "appGone": try manager.removeItem(at: app)
        default: break
        }
        let before = try names.map { try Data(contentsOf: fixture.photos.appending(path: $0)) }
        var sent = false
        do {
            try await workspace.sendToApplication(draft) { _, _, _ in sent = true }
            Issue.record("A blocked move was accepted.")
        } catch {
            if problem == "writeFailure" { #expect(error.localizedDescription.contains("Originals stayed in place"), "\(error)") }
            #expect(!sent)
        }
        await tab.scanTask?.value
        #expect(try names.map { try Data(contentsOf: fixture.photos.appending(path: $0)) } == before)
        if problem == "conflict" || problem == "companion" {
            #expect(try Data(contentsOf: collision) == Data("Existing".utf8))
        }
        if problem == "writeFailure" {
            #expect(try Data(contentsOf: output.appending(path: names[0])) == before[0])
            #expect(!manager.fileExists(atPath: output.appending(path: names[1]).path))
        } else {
            #expect(!manager.fileExists(atPath: output.appending(path: names[0]).path))
        }
        #expect(workspace.handoffAdmissionCaptureIDs.isEmpty && !workspace.runningTransfer && workspace.dropJobStatus == nil)
        await workspace.writeTask?.value
    }

    private struct Fixture {
        let root: URL
        let photos: URL
        let support: URL
        private let defaultsSuite: String

        init(_ filenames: [String]) throws {
            root = testPrivateDirectory.appending(path: "FrameReviewEditorTests-" + UUID().uuidString, directoryHint: .isDirectory)
            photos = root.appending(path: "Photos", directoryHint: .isDirectory)
            support = root.appending(path: "Support", directoryHint: .isDirectory)
            defaultsSuite = testDefaultsDomain(root.lastPathComponent)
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
