import AppKit
import Darwin
import Foundation
@testable import FrameReviewCore
import SwiftUI
import Testing
@testable import FrameReviewApp

@MainActor
struct ExportWorkflowTests {
    @Test func savedJPEGEmbeddingRequiresOnlyTheMatchingPhotosSidecar() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, tab, source) = try await openBatch(in: fixture, firstJPEG: tinyJPEG())
        defer { workspace.close(tab) }
        try FileManager.default.removeItem(at: source.appending(path: "Second.JPG"))
        try Data("RAW".utf8).write(to: source.appending(path: "Second.ARW"))
        workspace.scan(tab)
        await tab.scanTask?.value
        let raw = try #require(tab.captures.first { $0.primary.kind == .raw })
        let jpeg = try #require(tab.captures.first { $0.primary.kind == .raster })
        workspace.selectAll()
        await workspace.focusedMetadataTask?.value
        workspace.beginExport()
        let draft = try #require(workspace.exports.draft)
        draft.plugins = [try makeSetupPlugin(in: fixture, folderDestination: false, acceptedFileKinds: [.raster, .raw])]
        draft.select(draft.plugins.first?.id)
        draft.destinationText = "Selected"
        draft.embedSavedXMP = true
        workspace.exports.windowVisible = true
        let failed = XMPPatch(rating: .set(4))
        for photo in [raw, jpeg] {
            workspace.marksStore.recordWrite(failed, for: photo.id, files: [(photo.sidecar, .failed)])
        }
        workspace.startExport(draft) { _, _, _, _ in Issue.record("Export ignored the JPEG sidecar failure.") }
        try await waitForExport(workspace)
        #expect(draft.error?.contains(jpeg.filename) == true)
        workspace.marksStore.recordWrite(failed, for: jpeg.id, files: [(jpeg.sidecar, .verified)])
        workspace.startExport(draft) { _, manifestURL, resultURL, verify in
            try verify()
            let job = try JSONDecoder().decode(ExportJobManifest.self, from: Data(contentsOf: manifestURL))
            let receipt = ExportJobResult(protocolVersion: job.protocolVersion, jobID: job.jobID,
                                          extensionIdentifier: job.extensionIdentifier,
                                          captures: job.captures.map { .init(id: $0.id, status: .accepted) })
            try JSONEncoder().encode(receipt).write(to: resultURL)
        }
        try await waitForExport(workspace)
        #expect(workspace.exports.records.first?.accepted == 2)
        #expect(workspace.marksStore.hasFailedWrite(for: raw.id))
    }

    @Test(arguments: [false, true])
    func rawOnlyExportIgnoresUnrelatedJPEGFailure(_ jpegFailure: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, tab, source) = try await openBatch(in: fixture, firstJPEG: tinyJPEG())
        defer { workspace.close(tab) }
        let original = Data("RAW original".utf8)
        try original.write(to: source.appending(path: "First.ARW"))
        workspace.scan(tab)
        await tab.scanTask?.value
        let pair = try #require(tab.captures.first { $0.primary.kind == .raw })
        let jpeg = try #require(pair.raster)
        workspace.select(pair.id, surfaceMode: .grid)
        await workspace.focusedMetadataTask?.value
        workspace.beginExport()
        let draft = try #require(workspace.exports.draft)
        draft.plugins = [try makeSetupPlugin(in: fixture, folderDestination: false, acceptedFileKinds: [.raw],
                                             requestedFields: [.rating])]
        draft.select(draft.plugins.first?.id)
        draft.destinationText = "Selected"
        workspace.exports.windowVisible = true
        try #require(draft.canStart && draft.fileTypes == [.raw] && draft.enabledFields.isEmpty)
        if jpegFailure {
            let patch = XMPPatch(rating: .set(4), creator: .set("Photographer"))
            workspace.marksStore.recordWrite(patch, for: pair.id, files: [(jpeg.url, .failed)])
            for pattern in ["", "{creator}_{original}", "{datesort}_{original}"] {
                draft.enabledFields = pattern.isEmpty ? [.rating] : []
                draft.filenamePattern = pattern
                draft.error = nil
                workspace.startExport(draft) { _, _, _, _ in Issue.record("Export used unverified metadata.") }
                try await waitForExport(workspace)
                #expect(draft.error?.contains("Couldn’t confirm the metadata") == true)
                #expect(workspace.exports.records.isEmpty)
            }
            draft.enabledFields = []
            draft.filenamePattern = ""
        }
        workspace.startExport(draft) { _, manifestURL, resultURL, verify in
            try verify()
            let job = try JSONDecoder().decode(ExportJobManifest.self, from: Data(contentsOf: manifestURL))
            let files = job.captures.flatMap(\.files)
            try #require(files.count == 1 && files[0].kind == .raw)
            let staged = manifestURL.deletingLastPathComponent().appending(path: files[0].path)
            #expect(try Data(contentsOf: staged) == original)
            let receipt = ExportJobResult(protocolVersion: job.protocolVersion, jobID: job.jobID,
                                          extensionIdentifier: job.extensionIdentifier,
                                          captures: job.captures.map { .init(id: $0.id, status: .accepted) })
            try JSONEncoder().encode(receipt).write(to: resultURL)
        }
        try await waitForExport(workspace)
        #expect(workspace.exports.records.first?.accepted == 1, Comment(rawValue: draft.error ?? "No confirmed RAW delivery"))
        #expect(workspace.marksStore.hasFailedWrite(for: pair.id) == jpegFailure)
        await workspace.writeTask?.value
    }

    @Test func removingADestinationCanUndoAndRedoWithoutReplacingOtherRows() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, tab, _) = try await openBatch(in: fixture)
        defer { workspace.close(tab) }
        workspace.selectAll()
        workspace.beginExport()
        let draft = try #require(workspace.exports.draft)
        let original = draft.destinations.items
        let removed = original[1]
        draft.chooseDestination(removed.id)
        let undo = UndoManager()
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        workspace.removeExportDestination(from: draft, undoManager: undo)
        undo.endUndoGrouping()
        #expect(undo.undoActionName == "Remove Destination")
        #expect(draft.destinations.selection == original[2].id)
        #expect(workspace.saved.exportDestinations?.items == original.filter { $0.id != removed.id })
        let new = ExportDestination(name: "New Desk", target: .website("https://example.com"))
        try draft.destinations.put(new)
        undo.undo()
        #expect(workspace.saved.exportDestinations?.items == original + [new])
        #expect(draft.destinations.selected == removed)
        draft.chooseDestination(new.id)
        undo.redo()
        #expect(!draft.destinations.items.contains(removed) && draft.destinations.selected == new)
        #expect(workspace.saved.exportDestinations == draft.destinations)
        let replacement = ExportDestination(name: removed.name, target: .website("https://example.org"))
        try draft.destinations.put(replacement)
        undo.undo()
        #expect(draft.destinations.selected == replacement && !draft.destinations.items.contains(removed))
        #expect(draft.error?.contains("already exists") == true)
        #expect(workspace.exports.records.isEmpty)
        await workspace.writeTask?.value
    }

    @Test func websiteDestinationsOpenOnlyTheirSavedURL() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, tab, _) = try await openBatch(in: fixture)
        defer { workspace.close(tab) }
        workspace.transferWorkflow.task = Task {}
        tab.selection = []
        workspace.beginExport(in: .preview)
        #expect(workspace.exports.draft == nil)
        workspace.selectAll()
        workspace.beginExport()
        let draft = try #require(workspace.exports.draft)
        #expect(draft.captures == tab.captures)
        defer { workspace.transferWorkflow.task = nil }
        #expect(!workspace.canStartExport)

        var opened: [String] = []
        let launch: Workspace.ExportApplicationLauncher = { _, _, _ in
            Issue.record("A website destination passed files to an application.")
        }
        for item in draft.destinations.items where item.nativePlugin == .openWebsite {
            draft.chooseDestination(item.id)
            try await workspace.sendToApplication(draft, launch: launch, openWebsite: { url in
                opened.append(url.absoluteString)
                return true
            })
        }
        #expect(opened == ["https://visura.co/dashboard", "https://get.photoshelter.com/profile/lightboxes"])

        let custom = "https://example.test/submit?assignment=round%201#images"
        try draft.destinations.put(.init(name: "Assignment", target: .website(" " + custom + "\n")))
        try await workspace.sendToApplication(draft, launch: launch, openWebsite: { url in
            opened.append(url.absoluteString)
            return true
        })
        #expect(opened.last == custom)
        #expect(workspace.exports.activity == nil && workspace.exports.records.isEmpty)
        await #expect(throws: HandoffAdmissionError.self) {
            try await workspace.sendToApplication(draft, launch: launch, openWebsite: { _ in false })
        }

        for address in ["file:///tmp/upload", "https://user@example.test/submit", "example.test/submit"] {
            #expect(throws: HandoffAdmissionError.self) {
                try draft.destinations.put(.init(name: "Invalid", target: .website(address)))
            }
        }
        let empty = ExportDraft(source: tab.lease, captures: [])
        try empty.destinations.put(.init(name: "Assignment", target: .website(custom)))
        workspace.exports.draft = empty
        await #expect(throws: HandoffAdmissionError.self) {
            try await workspace.sendToApplication(empty, openWebsite: { _ in
                Issue.record("Opened a website without a photo selection.")
                return true
            })
        }
        await workspace.writeTask?.value
    }

    @Test func legacyDestinationsAddWebsitePresetsOnce() throws {
        struct LegacyDestinations: Encodable {
            let items: [ExportDestination]
            let selection: UUID
        }

        let editor = NativeExportPlugin.openInApplication.preset(preferences: nil)
        var saved = SavedWorkspace()
        let encoded = try JSONEncoder().encode(LegacyDestinations(items: [editor], selection: editor.id))
        saved.exportDestinations = try JSONDecoder().decode(ExportDestinations.self, from: encoded)
        var migrated = ExportDestinations.load(from: saved)
        #expect(migrated.items.map(\.name) == [editor.name, "Visura", "PhotoShelter"])
        #expect(migrated.selection == editor.id)

        migrated.selection = migrated.items.first { $0.name == "Visura" }?.id
        migrated.removeSelected()
        saved.exportDestinations = try JSONDecoder().decode(
            ExportDestinations.self, from: JSONEncoder().encode(migrated)
        )
        #expect(ExportDestinations.load(from: saved) == migrated)
        #expect(migrated.items.map(\.name) == [editor.name, "PhotoShelter"])
    }

    @Test func editingCopiesOfBothNativePresetsLeavesThePickerUnchanged() async throws {
        _ = NSApplication.shared
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, tab, _) = try await openBatch(in: fixture)
        defer { workspace.close(tab) }
        workspace.select(tab.captures[0].id, surfaceMode: .grid)
        workspace.beginExport()
        let draft = try #require(workspace.exports.draft)
        let original = draft.destinations
        var move = try #require(original.items.first { $0.nativePlugin == .openInApplication })
        let folder = FolderLease(fixture.root)
        move.applicationMove = try .init(folder: .init(path: PhotoLibrary.canonicalPath(for: folder.url), bookmark: folder.bookmarkData()),
                                         subfolderPattern: "{folder} Selects")
        for item in original.items.filter({ $0.nativePlugin != .openWebsite && $0.nativePlugin != nil }) + [move] {
            let plugin = try #require(item.nativePlugin)
            var copy = original.duplicate(item)
            copy.name = item.name + " · Client 2"
            copy.files = .jpegOnly
            if plugin == .captureOneCatalog {
                copy.name = "Capture One Selects"
                copy.files = .primaryOriginal
                copy.catalogName = "{folder} Selects"
                copy.catalogBehavior = .addOrCreate
            }
            let panel = ExportDestinationSetup(item: copy, draft: draft, workspace: workspace)
                .environment(\.colorScheme, .dark)
                .background(Color(nsColor: .windowBackgroundColor))
            let host = NSHostingView(rootView: panel)
            let height: CGFloat = copy.movesOriginals ? 461 : (plugin == .openInApplication ? 267 : 303)
            let rect = NSRect(x: 0, y: 0, width: 470, height: height)
            let window = NSWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: .darkAqua)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.close() }
            for _ in 0..<4 {
                host.layoutSubtreeIfNeeded()
                host.displayIfNeeded()
                await Task.yield()
            }
            if ProcessInfo.processInfo.environment["FRAME_REVIEW_EXPORT_QA_DIRECTORY"] != nil {
                try await Task.sleep(for: .milliseconds(180))
                host.layoutSubtreeIfNeeded()
                host.displayIfNeeded()
            }
            #expect(host.fittingSize.width <= rect.width)
            #expect(host.fittingSize.height <= rect.height)
            #expect(draft.destinations == original)
            if let dir = ProcessInfo.processInfo.environment["FRAME_REVIEW_EXPORT_QA_DIRECTORY"] {
                let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let file = URL(filePath: dir, directoryHint: .isDirectory).appending(path: (copy.movesOriginals ? "moveAndOpen" : plugin.rawValue) + ".png")
                try #require(bitmap.representation(using: .png, properties: [:])).write(to: file)
            }
        }
        await workspace.writeTask?.value
    }

    @Test func defaultRowsKeepTheirPositionsAndFileChoices() throws {
        let destinations = ExportDestinations.initial(for: SavedWorkspace())
        let first = try #require(destinations.selected)
        #expect(first.id == destinations.id(at: .primary))
        #expect(destinations.items.prefix(4).map(\.target) == [
            .editor(.captureOne), .editor(.photoshop), .sftp, .editor(.wordPress)
        ])
        #expect(destinations.items.prefix(4).map(\.files) == [.primaryOriginal, .primaryOriginal, nil, .jpegOnly])
        #expect(!destinations.items.contains { $0.movesOriginals })
        #expect(ExportDestination(name: "Choose Application…", target: .editor(.other)).needsApplication)
        let roundTrip = try JSONDecoder().decode(ExportDestinations.self, from: JSONEncoder().encode(destinations))
        #expect(roundTrip == destinations)
    }

    @Test func iconsFollowTheActualTargetWithoutSharingWebsiteDetails() throws {
        var item = ExportDestination(name: "Client", target: .website("https://example.test:8443/private?ticket=123#secret"))
        let expected = try #require(URL(string: "https://example.test:8443/favicon.ico"))
        #expect(item.iconSource == .website(expected))
        item.target = .website("https://user:password@example.test/private")
        #expect(item.iconSource == nil)
        item.target = .website("http://example.test/path")
        #expect(item.iconSource == nil)
        item.target = .application(path: "/Applications/Client.app", bookmark: Data())
        #expect(item.iconSource == .application("/Applications/Client.app"))
        item.target = .sftp
        #expect(item.iconSource == nil)
        item.target = .editor(.captureOne)
        #expect(item.iconSource == .bundle("com.captureone.captureone16"))
        item.target = .editor(.photoshop)
        #expect(item.iconSource == .bundle("com.adobe.Photoshop"))
        item.target = .editor(.wordPress)
        #expect(item.iconSource == .bundle("com.degner.WordpressMediaUploader"))
        #expect(ExportFavicon.thumbnail(Data("<html>Not an icon</html>".utf8)) == nil)
        #expect(ExportFavicon.thumbnail(Data(repeating: 1, count: 512 * 1024 + 1)) == nil)
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 128, pixelsHigh: 128,
                                                  bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                                  isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        let icon = try #require(ExportFavicon.thumbnail(png))
        #expect(icon.width == 40 && icon.height == 40)
    }

    @Test func sftpRowRequiresSetupAndPinsTheChosenPlugin() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let draft = ExportDraft(source: FolderLease(fixture.root), captures: [])
        draft.destinations = .initial(for: .init())
        draft.chooseDestination(draft.destinations.id(at: .third))
        let starter = try #require(draft.destinations.selected)
        #expect(!draft.canEditSelectedDestination && draft.itemForSetup(starter) == nil && !draft.canStart)
        let transmit = try makeSetupPlugin(in: fixture, folderDestination: false, identifier: "org.framereview.transmit-sftp")
        draft.plugins = [transmit]
        #expect(draft.itemForSetup(starter)?.plugin?.descriptor.identifier == transmit.id)
        let direct = try makeSetupPlugin(in: fixture, folderDestination: false, identifier: "org.framereview.sftp")
        draft.plugins.append(direct)
        // A previously selected plugin may override the Settings value for its own exports.
        draft.embedSavedXMP = true
        draft.chooseDestination(starter.id)
        var setup = try #require(draft.itemForSetup(starter))
        #expect(setup.id == starter.id && setup.plugin?.descriptor.identifier == direct.id)
        #expect(setup.plugin?.embedSavedXMP == false)
        #expect(draft.destinations.selected == starter && !draft.canStart && draft.error == nil)
        var settings = try #require(setup.plugin)
        settings.destination = "Client"
        setup.target = .plugin(settings)
        try draft.destinations.put(setup)
        draft.plugins = [transmit]
        draft.chooseDestination(starter.id)
        #expect(draft.destinations.selected == setup && !draft.canEditSelectedDestination)
        #expect(draft.error != nil && !draft.canStart)
    }

    @Test func savedDestinationsRestoreIndependentPresetsAndNeverFallBackToAnotherPlugin() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, tab, source) = try await openBatch(in: fixture)
        defer { workspace.close(tab) }
        let plugin = try makeSetupPlugin(in: fixture, folderDestination: false, options: [
            .init(key: "profile", label: "Account", kind: .text, required: true),
            .init(key: "share", label: "Create link", kind: .boolean, defaultValue: .flag(false))
        ])
        workspace.select(tab.captures[0].id, surfaceMode: .grid)
        workspace.beginExport()
        let draft = try #require(workspace.exports.draft)
        #expect(draft.destinations.items.prefix(2).map(\.nativePlugin) == [.captureOneCatalog, .openInApplication])
        #expect(draft.destinations.items.map(\.name) == ["Capture One", "Adobe Photoshop", "SFTP", "WordPress", "Visura", "PhotoShelter"])
        #expect(draft.destinations.selection == nil && !draft.canStart)
        draft.chooseDestination(draft.destinations.moving(by: 1))
        #expect(draft.destinations.selected?.nativePlugin == .captureOneCatalog)
        #expect(draft.destinations.moving(by: -1) == draft.destinations.selection)
        draft.chooseDestination(draft.destinations.moving(by: 1))
        #expect(draft.destinations.selected?.target == .editor(.photoshop))
        draft.plugins = [plugin]
        draft.select(plugin.id)
        draft.destinationText = "Client 1/Finals"
        draft.filenamePattern = "Client_{sequence}"
        draft.options = ["profile": .text("Studio"), "share": .flag(true)]
        let clientOne = ExportDestination(name: "Client 1", target: .plugin(try draft.pluginSettings()))
        try draft.destinations.put(clientOne)
        var clientTwo = draft.destinations.duplicate(clientOne)
        #expect(clientTwo.id != clientOne.id && clientTwo.plugin == clientOne.plugin)
        #expect(draft.destinations.selected == clientOne)
        #expect(draft.canEditSelectedDestination)
        draft.destinationText = "Client 2/Proofs"
        draft.filenamePattern = ""
        draft.options = ["profile": .text("Press"), "share": .flag(false)]
        clientTwo.name = "Client 2"
        clientTwo.target = .plugin(try draft.pluginSettings())
        try draft.destinations.put(clientTwo)
        var duplicate = clientTwo
        duplicate.id = UUID()
        #expect(throws: HandoffAdmissionError.self) { try draft.destinations.put(duplicate) }
        draft.chooseDestination(clientOne.id)
        workspace.saveDestinations(draft)
        let restored = try JSONDecoder().decode(SavedWorkspace.self, from: JSONEncoder().encode(workspace.saved))
        #expect(restored.exportDestinations == draft.destinations)
        draft.destinations = ExportDestinations.load(from: restored)
        draft.chooseDestination(clientOne.id)
        #expect(draft.options == ["profile": .text("Studio"), "share": .flag(true)])
        #expect(draft.destination == "Client 1/Finals")
        #expect(draft.destinations.selected?.plugin?.folderName == "Finals")
        let groups = try await draft.exportNaming().groups(draft.captures)
        let group = try #require(groups.first)
        let first = try #require(draft.captures.first)
        #expect(group.stems[first.id] == "Client_0001")
        let job = try await ExportJobStager.prepare(captures: group.captures, descriptor: plugin.descriptor,
                                                    destination: group.destination, options: group.options, jobID: UUID(),
                                                    jobsRoot: fixture.store.jobsRoot, filenameStem: group.filenameStem)
        let file = try #require(job.manifest.captures.first?.files.first)
        #expect(file.path.hasSuffix("/Client_0001.JPG"))
        let staged = fixture.store.jobDirectory(job.manifest.jobID).appending(path: file.path)
        #expect(try Data(contentsOf: staged) == Data(contentsOf: source.appending(path: first.filename)))
        try job.revalidate()
        draft.chooseDestination(clientTwo.id)
        #expect(draft.destination == "Client 2/Proofs")
        #expect(draft.options == ["profile": .text("Press"), "share": .flag(false)])
        let second = try await draft.exportNaming().groups(draft.captures)
        #expect(second.first?.stems.isEmpty == true)
        draft.plugins = []
        draft.chooseDestination(clientOne.id)
        #expect(!draft.canStart && draft.pluginID == nil && draft.error != nil)
        #expect(!draft.canEditSelectedDestination)
        draft.destinations.removeSelected()
        #expect(draft.destinations.selected == clientTwo)
        #expect(FileManager.default.fileExists(atPath: plugin.executable.path))
        await workspace.writeTask?.value
    }

    @Test func exportCommandsFollowSavedOrderAndRestoreOnlyTheSelectedPreset() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, tab, _) = try await openBatch(in: fixture)
        defer { workspace.close(tab) }
        workspace.select(tab.captures[0].id, surfaceMode: .grid)
        let plugin = try makeSetupPlugin(in: fixture, folderDestination: false, options: [
            .init(key: "profile", label: "Account", kind: .text, required: true)
        ])
        let editor = NativeExportPlugin.openInApplication.preset(preferences: nil)
        let outlet = ExportDestination(name: "Outlet", target: .plugin(.init(
            descriptor: plugin.descriptor, destination: "Finals", options: ["profile": .text("Desk")],
            filenamePattern: "Final_{sequence}"
        )))
        let third = NativeExportPlugin.captureOneCatalog.preset(preferences: nil)
        let fourth = ExportDestination(name: "Website", target: .website("https://example.com"))
        workspace.saved.exportDestinations = .init(items: [editor, outlet, third, fourth], selection: fourth.id)

        func show(_ command: ShortcutCommand) throws -> ExportDraft {
            let action = workspace.reviewCommandAction(command, surfaceMode: .grid)
            try #require(action.isEnabled)
            action.perform()
            return try #require(workspace.exports.draft)
        }

        let draft = try show(.exportPhotos)
        #expect(draft.destinations.selection == nil && !draft.canStart)
        #expect(workspace.saved.exportDestinations?.selection == fourth.id)
        #expect(draft.captures.map(\.id) == [tab.captures[0].id])
        workspace.select(tab.captures[1].id, surfaceMode: .grid)
        draft.plugins = [plugin]
        #expect(try show(.exportPrimaryDestination).destinations.selected == editor)
        #expect(try show(.exportThirdDestination).destinations.selected == third)
        #expect(try show(.exportFourthDestination).destinations.selected == fourth)
        #expect(try show(.exportSecondaryDestination) === draft)
        #expect(try show(.exportPhotos) === draft)
        #expect(draft.destinations.selected == outlet)
        #expect(draft.destination == "Finals")
        #expect(draft.options == ["profile": .text("Desk")])
        #expect(draft.filenamePattern == "Final_{sequence}")
        #expect(draft.captures.map(\.id) == [tab.captures[0].id])
        #expect(workspace.exports.activity == nil && workspace.exports.records.isEmpty)

        workspace.exports.openingApplication = true
        _ = try show(.exportPrimaryDestination)
        #expect(draft.destinations.selected == outlet)
        workspace.exports.openingApplication = false

        draft.destinations.reorderSelection(by: -1)
        workspace.saveDestinations(draft)
        #expect(workspace.saved.exportDestinations?.items == [outlet, editor, third, fourth])
        workspace.exports.draft = nil
        #expect(try show(.exportPrimaryDestination).destinations.selected == outlet)
        workspace.exports.draft = nil
        #expect(try show(.exportSecondaryDestination).destinations.selected == editor)

        workspace.exports.draft = nil
        workspace.saved.exportDestinations = .init(items: [editor], selection: editor.id)
        for command in [ShortcutCommand.exportSecondaryDestination, .exportThirdDestination, .exportFourthDestination] {
            let missing = try show(command)
            #expect(missing.destinations.selection == nil && !missing.canStart)
            #expect(try show(.exportPrimaryDestination).destinations.selected == editor)
        }
        await workspace.writeTask?.value
    }

    @Test func savedFolderPresetReopensOnlyTheFolderItWasGiven() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, tab, _) = try await openBatch(in: fixture)
        defer { workspace.close(tab) }
        let draft = ExportDraft(source: tab.lease, captures: [tab.captures[0]])
        let plugin = try makeSetupPlugin(in: fixture, folderDestination: true)
        draft.plugins = [plugin]
        draft.select(plugin.id)
        let folder = fixture.root.appending(path: "Finals", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try draft.setDestinationFolder(folder)
        var settings = try draft.pluginSettings()
        #expect(settings.bookmark != nil)
        draft.select(nil)
        draft.restore(settings)
        #expect(draft.canStart && draft.destinationSnapshot == IngestDirectorySnapshot(folder))
        settings.bookmark = Data("invalid".utf8)
        draft.restore(settings)
        #expect(!draft.canStart && draft.destinationFolder == nil && draft.error != nil)
        await workspace.writeTask?.value
    }

    @Test func editorDestinationsKeepTheOriginalPhotosAndSavedPreset() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, tab, _) = try await openBatch(in: fixture)
        defer { workspace.close(tab) }
        let preferred = workspace.saved.exportDestinations
        workspace.select(tab.captures[0].id, surfaceMode: .grid)
        workspace.beginExport()
        let draft = try #require(workspace.exports.draft)
        workspace.select(tab.captures[1].id, surfaceMode: .grid)
        draft.chooseDestination(draft.destinations.items.first(where: { $0.target == .editor(.captureOne) })?.id)
        try await workspace.sendToApplication(draft) { _, _, _ in Issue.record("Capture One requires catalog setup") }
        let request = try #require(workspace.captureOneCatalogRequest)
        #expect(request.captures.map(\.id) == [tab.captures[0].id])
        #expect(workspace.saved.exportDestinations == preferred)
        workspace.catalogDelivery.request = nil
        await workspace.writeTask?.value
    }

    @Test func relaunchInspectsAcceptedReceiptsWithoutAssumingTheExporterExited() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let job = fixture.manifest
        _ = try await fixture.store.register(job, exporterName: "Receiver")
        try fixture.writeResult(fixture.result([.init(id: job.captures[0].id, status: .accepted)]))
        let reopened = ExportJobStore(root: fixture.root)
        #expect(try await reopened.interrupted(before: .distantPast).isEmpty)
        let records = try await reopened.interrupted(before: Date())
        let record = try #require(records.first)
        #expect(record.accepted == 1)
        #expect(record.pending == job.captures.count - 1)
        #expect(!record.runnerReturned && !record.hasConfirmedDelivery)
        #expect(record.finishedLinks.isEmpty)
        #expect(FileManager.default.fileExists(atPath: fixture.workingDirectory.path))
        _ = try await reopened.reconcile(job.jobID, runnerReturned: true)
        #expect(try await reopened.interrupted(before: .distantFuture).isEmpty)
    }

    @Test func batchLinkWaitsForCompleteReceiptAndSurvivesReopeningTheLog() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let job = fixture.manifest
        let url = "https://service.example/s/photos"
        let results = job.captures.map { ExportCaptureResult(id: $0.id, status: .accepted) }
        _ = try await fixture.store.register(job, exporterName: "Client")
        func write(_ captures: [ExportCaptureResult]) throws {
            try fixture.writeResult(.init(jobID: job.jobID, extensionIdentifier: job.extensionIdentifier,
                                          captures: captures, shareURL: url))
        }
        try write([results[0]])
        #expect(try await fixture.store.reconcile(job.jobID).shareURL == nil)
        try fixture.writeResult(.init(jobID: job.jobID, extensionIdentifier: job.extensionIdentifier,
                                      captures: results, shareURL: "file:///local"))
        let delivered = try await fixture.store.reconcile(job.jobID)
        #expect(delivered.accepted == results.count)
        #expect(delivered.shareURL == nil && delivered.message?.contains("invalid sharing link") == true)
        try write(results)
        #expect(try await fixture.store.reconcile(job.jobID, runnerReturned: true).shareURL == url)
        let reopened = ExportJobStore(root: fixture.root)
        #expect(try await reopened.record(job.jobID).shareURL == url)
        try fixture.writeResult(fixture.result([]))
        #expect(try await reopened.reconcile(job.jobID).shareURL == url)
    }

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

    @Test(arguments: [false, true])
    func stopAfterExporterExitKeepsItsConfirmedReceipt(forQuit: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let job = try await fixture.store.register(fixture.manifest, exporterName: "Receiver")
        try fixture.writeResult(fixture.result(job.manifest.captures.map { .init(id: $0.id, status: .accepted) }))
        let done = try await fixture.store.reconcile(job.id, runnerReturned: true)
        try #require(done.hasConfirmedDelivery)
        let receipt = try await fixture.store.requestStop(job.id, interruptingForQuit: forQuit)
        #expect(receipt.revision == done.revision)
        #expect(receipt.hasConfirmedDelivery)
        #expect(try await ExportJobStore(root: fixture.root).record(job.id).hasConfirmedDelivery)
        #expect(!FileManager.default.fileExists(atPath: fixture.workingDirectory.appending(path: "stop").path))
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
        let malformed = try await fixture.store.reconcile(registered.id)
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

    @Test func savedBatchActionsRequireConfirmedDeliveryEvenAfterReopening() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let job = fixture.manifest
        let manifest = ExportJobManifest(protocolVersion: 2, jobID: job.jobID, extensionIdentifier: job.extensionIdentifier,
                                         destination: job.destination, captures: job.captures)
        var record = try await fixture.store.register(manifest, exporterName: "Client")
        let saved = fixture.root.appending(path: "Records/\(job.jobID.uuidString).json")
        let reopened = ExportJobStore(root: fixture.root)
        record.galleryURL = "https://delivery.example/gallery"
        try JSONEncoder().encode(record).write(to: saved, options: .atomic)
        await #expect(throws: CocoaError.self) { try await reopened.record(job.jobID) }
        record.galleryURL = nil
        record.catalogPath = "/tmp/Example.cocatalog"
        record.outcomes = [.init(id: job.captures[0].id, status: .accepted)]
        try JSONEncoder().encode(record).write(to: saved, options: .atomic)
        await #expect(throws: CocoaError.self) { try await reopened.record(job.jobID) }
        record.outcomes = job.captures.map { .init(id: $0.id, status: .accepted) }
        try JSONEncoder().encode(record).write(to: saved, options: .atomic)
        #expect(try await reopened.record(job.jobID).catalogPath == "/tmp/Example.cocatalog")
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
        plugin["packageMembers"] = Data("previous proof".utf8).base64EncodedString()
        retry["plugin"] = plugin
        fields["retry"] = retry
        try JSONSerialization.data(withJSONObject: fields).write(to: recordFile, options: .atomic)

        let reopened = ExportJobStore(root: fixture.root)
        let saved = try await reopened.record(jobID)
        #expect(saved.outcomes == [accepted])
        #expect(saved.retry?.plugin == registration.plugin)
        let failed = ExportCaptureResult(id: fixture.manifest.captures[1].id, status: .failed, message: "Conflict")
        try fixture.writeResult(fixture.result([failed]))
        let checked = try await reopened.reconcile(jobID)
        #expect(checked.outcomes == [accepted])
        #expect(checked.revision == saved.revision)
        try fixture.writeResult(fixture.result([accepted, failed]))
        #expect(try await reopened.reconcile(jobID).outcomes == [accepted])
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

    @Test func xmpOnlyEligibilityFollowsMetadataSavesAndUndoWhileExportIsOpen() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, tab, source) = try await openBatch(in: fixture)
        defer { workspace.close(tab) }
        let draft = ExportDraft(source: tab.lease, captures: tab.captures)
        draft.plugins = [try makeSetupPlugin(in: fixture, folderDestination: false, acceptedFileKinds: [.raster, .xmp])]
        draft.select(draft.plugins.first?.id)
        draft.fileTypes = [.xmp]
        draft.destinationText = "Selected"
        #expect(draft.eligibleCount == 0 && !draft.canStart)
        let first = tab.captures[0]
        try Data("Sidecar".utf8).write(to: first.sidecar)
        for try await scan in PhotoLibrary.scan(source) where scan.isComplete {
            let saved = try #require(scan.captures.first { $0.id == first.id })
            draft.advanceMetadataCapture(first.id) { _ in saved }
        }
        #expect(draft.eligibleCount == 1 && draft.canStart)
        #expect(draft.excludedIDs == [tab.captures[1].id])
        draft.advanceMetadataCapture(first.id) { _ in first }
        #expect(draft.eligibleCount == 0 && !draft.canStart)
    }

    @Test func exportOnlyFiltersTheExplicitlyReviewedFilesBeforeSubmission() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, tab, source) = try await openBatch(in: fixture)
        defer { workspace.close(tab) }
        try Data("Original".utf8).write(to: source.appending(path: "First.ARW"))
        workspace.scan(tab)
        await tab.scanTask?.value
        workspace.selectAll()
        workspace.beginExport()
        let draft = try #require(workspace.exports.draft)
        draft.plugins = [try makeSetupPlugin(in: fixture, folderDestination: false, acceptedFileKinds: [.raw])]
        draft.select(draft.plugins.first?.id)
        draft.destinationText = "Selected"
        try #require(draft.captures.count == 2 && draft.eligibleCount == 1)
        #expect(draft.excludedIDs == Set(tab.captures.filter { $0.filename == "Second.JPG" }.map(\.id)))
        workspace.startExport(draft) { _, _, _, _ in Issue.record("No subset was approved.") }
        #expect(!workspace.exports.isWorking)
        workspace.startExport(draft, excluding: draft.excludedIDs) { _, manifestURL, resultURL, verify in
            try verify()
            let job = try JSONDecoder().decode(ExportJobManifest.self, from: Data(contentsOf: manifestURL))
            #expect(job.captures.count == 1)
            #expect(job.captures.first?.files.first?.path.hasSuffix("/First.ARW") == true)
            let receipt = ExportJobResult(jobID: job.jobID, extensionIdentifier: job.extensionIdentifier,
                                          captures: job.captures.map { .init(id: $0.id, status: .accepted) })
            try JSONEncoder().encode(receipt).write(to: resultURL)
        }
        try await waitForExport(workspace)
        #expect(workspace.exports.records.first?.accepted == 1)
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

        let host = NSHostingController(rootView: ExportWindowView(workspace: workspace))
        host.sceneBridgingOptions = .all
        let window = NSWindow(contentViewController: host)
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
            prepareMetadata: { _, _, _ in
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
        #expect(workspace.exports.pickerWindow === window)
        #expect(window.isVisible)

        releasePreparation?.resume()
        releasePreparation = nil
        try await waitForExport(workspace)

        #expect(!window.isVisible)
        #expect(!workspace.exports.windowVisible)
        #expect(workspace.exports.draft == nil)
        #expect(workspace.exports.records.first?.accepted == 1)

        // SwiftUI can reuse the same host the next time E opens Export.
        workspace.select(tab.captures[1].id, surfaceMode: .grid)
        workspace.beginExport()
        window.orderBack(nil)
        #expect(window.isVisible)
        let secondDraft = try #require(workspace.exports.draft)
        #expect(secondDraft.id != firstDraft.id)
        #expect(secondDraft.captures == [tab.captures[1]])

        // Wait for the fresh draft's `.task(id: draft.id)` plugin load to settle.
        for _ in 0..<30 where workspace.exports.loadingPlugins {
            try await Task.sleep(for: .milliseconds(15))
        }
        try await Task.sleep(for: .milliseconds(30))
        #expect(secondDraft.destinations.selection == nil && !secondDraft.canStart)

        // Cancel during preparation keeps setup open and does not dismiss.
        secondDraft.plugins = [plugin]
        secondDraft.select(plugin.id)
        secondDraft.destinationText = "/chosen/output"
        workspace.exports.start(
            secondDraft,
            runPlugin: { _, _, _, _ in Issue.record("Canceled preparation should not launch") },
            prepareMetadata: { _, _, _ in throw CancellationError() }
        )
        try await waitForExport(workspace)
        try await Task.sleep(for: .milliseconds(60))
        #expect(window.isVisible)
        #expect(workspace.exports.draft === secondDraft)
        #expect(secondDraft.error == "Export preparation stopped.")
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
        #expect(draft.error?.contains("changed") == true)
        #expect(workspace.exports.records.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: workspace.exports.store.jobsRoot.path))
    }

    @Test(arguments: [false, true])
    func exportFlushesTheLatestCaptionForItsFrozenSelection(_ embed: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let jpeg = try tinyJPEG()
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
        #expect(draft.eligibleCount == 1)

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
        #expect(draft.eligibleCount == 1)
        #expect(draft.captures.first?.files.count == 2)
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

    @Test(arguments: ["same photo", "other photo", "rename failure", "overlapping output"])
    func exportFollowsAnEarlierRenameOnlyForItsAcceptedSource(_ route: String) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let gate = EmbeddingGate(pauses: 1, failingCalls: route == "rename failure" ? [1] : [])
        defer { gate.resumeAll() }
        let (workspace, tab, source) = try await openBatch(in: fixture, transferFault: { _, checkpoint in
            if case .beforePublish = checkpoint { try gate.pause() }
        })
        defer { workspace.close(tab) }
        let first = tab.captures[0], second = tab.captures[1]
        workspace.select(first.id, surfaceMode: .grid)
        try await #require(workspace.renamePhotoInline(first, stem: "Edited", in: tab)).value
        try await gate.wait(for: 1)
        let overlapping = route == "same photo" || route == "rename failure"
        let outputConflict = route == "overlapping output"
        if !overlapping { workspace.select(second.id, surfaceMode: .grid) }
        workspace.beginExport()
        let draft = try #require(workspace.exports.draft)
        draft.plugins = [try makeSetupPlugin(in: fixture, folderDestination: outputConflict)]
        draft.select(draft.plugins.first?.id)
        if outputConflict { try draft.setDestinationFolder(source) }
        else { draft.destinationText = "Delivery" }
        workspace.exports.windowVisible = true
        let expected = overlapping ? "Edited.JPG" : "Second.JPG"
        workspace.startExport(draft) { _, manifestURL, resultURL, verify in
            try verify()
            let manifest = try JSONDecoder().decode(ExportJobManifest.self, from: Data(contentsOf: manifestURL))
            let photo = try #require(manifest.captures.first)
            #expect(manifest.captures.count == 1)
            let file = try #require(photo.files.first)
            #expect(file.path.hasSuffix("/" + expected))
            let staged = manifestURL.deletingLastPathComponent().appending(path: file.path)
            #expect(try Data(contentsOf: staged) == Data((overlapping ? "First.JPG" : "Second.JPG").utf8))
            let result = ExportJobResult(jobID: manifest.jobID, extensionIdentifier: manifest.extensionIdentifier,
                                         captures: [.init(id: photo.id, status: .accepted)])
            try JSONEncoder().encode(result).write(to: resultURL)
        }
        try #require(workspace.exports.isPreparing)
        workspace.select(overlapping ? second.id : first.id, surfaceMode: .grid)
        if !overlapping {
            try await waitForExport(workspace)
            #expect(workspace.transferTask != nil)
        }
        gate.resume()
        await workspace.transferTask?.value
        try await waitForExport(workspace)
        if route == "rename failure" || outputConflict {
            #expect(workspace.exports.records.isEmpty)
            #expect(draft.error != nil)
            #expect(try await workspace.exports.store.recent().isEmpty)
        } else {
            #expect(workspace.exports.records.first?.accepted == 1)
            #expect(draft.captures.map(\.filename) == [expected])
        }
        #expect(workspace.metadataSaves.fileCommands.isEmpty)
        while let scan = tab.scanTask { await scan.value }
    }

    @Test(arguments: [false, true])
    func exportStagesOnlyEarlierEditsAndReleasesTheSourceBeforeDelivery(embed: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let save = EmbeddingGate(pauses: 1)
        defer { save.resumeAll() }
        let (delivery, finishDelivery) = AsyncStream<Void>.makeStream()
        defer { finishDelivery.finish() }
        let (workspace, tab, _) = try await openBatch(in: fixture, firstJPEG: tinyJPEG(),
                                                      writer: XMPStore(beforePublish: save.pause))
        defer { workspace.close(tab) }
        workspace.preferences.metadataWriteMode = .sidecar
        let first = tab.captures[0]
        workspace.select(first.id, surfaceMode: .grid)
        await workspace.focusedMetadataTask?.value
        workspace.beginExport()
        let draft = try #require(workspace.exports.draft)
        draft.plugins = [try makeSetupPlugin(in: fixture, folderDestination: false,
                                             acceptedFileKinds: embed ? [.raster] : [.raster, .xmp])]
        draft.select(draft.plugins.first?.id)
        draft.destinationText = "Delivery"
        draft.embedSavedXMP = embed
        workspace.updateInspectorMetadata(first, in: tab, surfaceMode: .grid) { $0.caption = "Approved" }
        workspace.startExport(draft) { _, manifestURL, resultURL, verify in
            for await _ in delivery {}
            try verify()
            let manifest = try JSONDecoder().decode(ExportJobManifest.self, from: Data(contentsOf: manifestURL))
            let photo = try #require(manifest.captures.first)
            let member = try #require(photo.files.first { $0.kind == (embed ? .raster : .xmp) })
            let file = manifestURL.deletingLastPathComponent().appending(path: member.path)
            let reader = XMPStore()
            let caption = if embed { try await reader.readEmbedded(file).caption }
                else { try await reader.read(file).metadata.caption }
            #expect(caption == "Approved")
            let result = ExportJobResult(jobID: manifest.jobID, extensionIdentifier: manifest.extensionIdentifier,
                                         captures: [.init(id: photo.id, status: .accepted)])
            try JSONEncoder().encode(result).write(to: resultURL)
        }
        // No actor yield between the two instructions. The earlier draft must
        // already have been submitted when Export returns to the photographer.
        workspace.updateInspectorMetadata(first, in: tab, surfaceMode: .grid) { $0.caption = "Next edition" }
        workspace.finishMetadataAutosave(for: first.id)
        try #require(workspace.metadataSaves.acceptedEdits.count == 2)
        #expect(workspace.drafts[first.id]?.value.caption == "Next edition")
        try await save.wait(for: 1)
        #expect(workspace.exports.isPreparing)
        #expect(workspace.exports.records.isEmpty)
        save.resume()
        let deadline = ContinuousClock.now + .seconds(5)
        while workspace.marksStore.isWriting(first.id), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(!workspace.marksStore.isWriting(first.id))
        #expect(workspace.exports.isWorking)
        #expect(try await workspace.metadata.read(first.sidecar).metadata.caption == "Next edition")
        finishDelivery.finish()
        try await waitForExport(workspace)
        #expect(workspace.exports.records.first?.accepted == 1)
        #expect(workspace.metadataSaves.fileCommands.isEmpty)
        _ = await workspace.flushPendingSaves()?.value
    }

    @Test(arguments: [true, false])
    func exportRefusesUnsubmittedEditsAndUnknownWritersAtAcceptance(_ dirty: Bool) async throws {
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

        if dirty {
            workspace.updateMetadata(capture) { $0.caption = "A new caption draft" }
            try #require(workspace.drafts[capture.id]?.isDirty == true)
        } else {
            workspace.marksStore.beginWrite(capture.id)
        }
        workspace.startExport(draft, runPlugin: { _, _, _, _ in Issue.record("A rejected export launched its exporter.") })
        guard case .preparing(let jobID, _, _) = workspace.exports.activity else {
            Issue.record("Export was not preparing.")
            return
        }
        try await waitForExport(workspace)

        #expect(workspace.metadataSaves.fileCommands.isEmpty)
        #expect(workspace.exports.draft === draft)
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
        workspace.toggleReviewTag(surfaceMode: .grid)
        #expect(workspace.drafts[frozen.id]?.isDirty == false)
        #expect(workspace.drafts[other.id]?.isDirty == true)
        #expect(workspace.marksStore.entry(for: other.id).displayedTag)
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

    private func tinyJPEG() throws -> Data {
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8, samplesPerPixel: 3,
            hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        return try #require(bitmap.representation(using: .jpeg, properties: [:]))
    }

    @Test func ingestRunsDuringAnIndependentExportAndRespectsItsReservations() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (workspace, tab, source) = try await openBatch(in: fixture)
        defer { workspace.tabs.forEach(workspace.close) }
        let card = fixture.root.appending(path: "Card", directoryHint: .isDirectory)
        let incoming = fixture.root.appending(path: "Incoming", directoryHint: .isDirectory)
        let output = fixture.root.appending(path: "Export", directoryHint: .isDirectory)
        for folder in [card, incoming, output] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let jpeg = try tinyJPEG()
        try jpeg.write(to: card.appending(path: "New.JPG"))
        let plugin = try makeSetupPlugin(in: fixture, folderDestination: true)
        workspace.selectAll()
        workspace.beginExport()
        let export = try #require(workspace.exports.draft)
        export.plugins = [plugin]
        export.select(plugin.id)
        try export.setDestinationFolder(output)
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        workspace.startExport(export) { _, manifestURL, resultURL, verify in
            try verify()
            let job = try JSONDecoder().decode(ExportJobManifest.self, from: Data(contentsOf: manifestURL))
            for await _ in gate {}
            let results = job.captures.map { ExportCaptureResult(id: $0.id, status: .accepted) }
            let result = ExportJobResult(jobID: job.jobID, extensionIdentifier: job.extensionIdentifier, captures: results)
            try JSONEncoder().encode(result).write(to: resultURL)
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while workspace.exports.draft != nil && workspace.exports.isWorking && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(workspace.exports.isWorking && workspace.exports.draft == nil)
        #expect(workspace.canWriteMetadata(for: tab.captures[0], in: tab))
        let companion = source.appending(path: "first.xmp")
        let nestedOutput = output.appending(path: "Set/New.JPG")
        #expect(workspace.newTransferPlanBlock(for: [companion]) == nil)
        #expect(workspace.newTransferPlanBlock(for: [nestedOutput])?.contains("Export") == true)
        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        draft.primary = FolderLease(incoming)
        draft.ingestOptions = IngestOptions(folderPattern: "Desk", filenamePattern: "{original}")
        workspace.addIngestFolders([FolderLease(card)], to: draft)
        for scan in draft.ingestScans.values { await scan.value }
        let start = try #require(workspace.startIngest(draft))
        await start.value
        await workspace.transferTask?.value
        #expect(workspace.currentJob?.isComplete == true)
        #expect(try Data(contentsOf: incoming.appending(path: "Desk/New.JPG")) == jpeg)
        #expect(workspace.exports.isWorking)
        release.finish()
        try await waitForExport(workspace)
        #expect(workspace.exports.records.first?.accepted == tab.captures.count)
        #expect(workspace.newTransferPlanBlock(for: [companion, nestedOutput]) == nil)
        #expect(workspace.canWriteMetadata(for: tab.captures[0], in: tab))
    }

    @Test(arguments: [false, true])
    func eachExplicitExportRunsOnceWithANewManifest(sameDestination: Bool) async throws {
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
            workspace.startExport(draft, runPlugin: launch)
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

    @Test func missingReceiptFailsOnceWithNoRelaunchOrReplay() async throws {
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

        var sounds = 0
        workspace.reviewActivity.failureSound = { sounds += 1 }
        workspace.startExport(draft, runPlugin: { _, _, _, verifyStage in try verifyStage() })
        try await waitForExport(workspace)
        let record = try #require(workspace.exports.records.first)
        #expect(record.runnerReturned)
        #expect(record.accepted == 0)
        #expect(sounds == 1)
        #expect(workspace.reviewActivity.issueCount == 1)
        #expect(workspace.displayedJobStatus?.id == record.id)
        #expect(workspace.displayedJobStatus?.phase == .failed)
        #expect(workspace.displayedJobStatus?.message?.hasPrefix("The exporter did not confirm the complete job.") == true)
        await workspace.jobLog.flush()

        let relaunched = testWorkspace(supportDirectory: fixture.root.appending(path: "Support", directoryHint: .isDirectory))
        let before = await relaunched.jobLog.snapshot(matching: .init(jobID: record.id))
        #expect(Set(before.entries.map(\.step)) == ["Start", "Failed"])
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
        #expect(relaunched.exports.records.map(\.id) == [record.id])
        #expect(relaunched.exports.activity == nil)
        let after = await relaunched.jobLog.snapshot(matching: .init(jobID: record.id))
        #expect(after.entries.map(\.id) == before.entries.map(\.id))
    }

    @Test func aCooperativelyStoppedReceiptStaysStoppedAfterRelaunch() async throws {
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
                                         captures: [.init(id: manifest.captures[0].id, status: .accepted, outputIdentifier: "one.JPG"),
                                                    .init(id: manifest.captures[1].id, status: .pending,
                                                          message: "Stopped during two.JPG.")])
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
        try await workspace.exports.loadRecord(id)
        #expect(workspace.exports.record(for: id)?.revision == initial.revision)
        await workspace.jobLog.flush()
        let support = fixture.root.appending(path: "Support", directoryHint: .isDirectory)
        let relaunched = testWorkspace(supportDirectory: support)
        try await relaunched.exports.loadRecord(id)
        let saved = try #require(relaunched.exports.record(for: id))
        #expect(saved.revision == initial.revision)
        #expect(JobStatus.exportOutcome(saved).phase == .stopped)
        await relaunched.jobLog.flush()
        let log = await relaunched.jobLog.snapshot(matching: .init(jobID: id))
        #expect(log.entries.count { $0.step == "Stop requested" } == 1)
        #expect(log.entries.contains { $0.step == "Photo delivery" && $0.severity == .warning && $0.message == "Stopped during two.JPG." })
        #expect(!log.entries.contains { $0.step == "Check Result" })
        #expect(!log.entries.contains { $0.step == "Awaiting export result" })
    }

    @Test func cancellingBeforeRegistrationReportsOneStopWithoutSending() async throws {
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
        workspace.startExport(draft, runPlugin: { _, _, _, _ in Issue.record("An unregistered job launched.") })
        let status = try #require(workspace.displayedJobStatus)
        #expect(status.phase == .preparing)
        workspace.stopJob(status)
        workspace.stopJob(status)
        try await waitForExport(workspace)
        #expect(draft.error == "Export preparation stopped.")
        #expect(try await workflow.store.recent().isEmpty)
        await workspace.jobLog.flush()
        let log = await workspace.jobLog.snapshot(matching: .init(jobID: status.id))
        #expect(log.entries.map(\.step) == ["Stopped"])
        #expect(workspace.displayedJobStatus?.phase == .stopped)
    }

    @Test func missingHistoricalReceiptsHaveNoEffectOnTheNextExport() async throws {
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

        workflow.activity = .sending(successorID, stopRequested: false)
        await #expect(throws: (any Error).self) { try await workflow.loadRecord(previousID) }
        #expect(workspace.displayedJobStatus?.id == successorID)
        #expect(workspace.displayedJobStatus?.message == nil)
        #expect(workflow.jobError(for: successorID) == nil)
        #expect(workflow.record(for: previousID)?.revision == previous.revision)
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

    private func openBatch(in fixture: Fixture, firstJPEG: Data? = nil, writer: XMPStore = XMPStore(),
                           transferFault: @escaping FileOperations.FaultInjection = { _, _ in }) async throws -> (Workspace, ReviewTab, URL) {
        let source = fixture.root.appending(path: "Sources", directoryHint: .isDirectory)
        let support = fixture.root.appending(path: "Support", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try (firstJPEG ?? Data("First.JPG".utf8)).write(to: source.appending(path: "First.JPG"))
        try Data("Second.JPG".utf8).write(to: source.appending(path: "Second.JPG"))
        let workspace = testWorkspace(supportDirectory: support, transferFault: transferFault, metadataWriter: writer)
        workspace.transferWorkflow.reservations = [:]
        let tab = ReviewTab(lease: FolderLease(source))
        workspace.folderTabs.append(tab)
        workspace.folderTabs.activate(tab.id)
        tab.isLoading = false
        for try await scan in PhotoLibrary.scan(source) where scan.isComplete {
            tab.scanRootIdentity = scan.rootIdentity
            tab.replaceCaptures(scan.captures, complete: true, marks: [:], ratings: [:])
        }
        try #require(tab.captures.count == 2)
        return (workspace, tab, source)
    }

    private func makeSetupPlugin(
        in fixture: Fixture, folderDestination: Bool, acceptedFileKinds: [ExportFileKind] = [.raster],
        options: [ExportOptionDefinition] = [], supportsRetry: Bool? = nil, identifier: String = "example.review-fixture",
        requestedFields: [ExportMetadataField]? = nil
    ) throws -> InstalledExportPlugin {
        let directory = fixture.root.appending(path: "Extensions", directoryHint: .isDirectory)
        let package = directory.appending(path: "Fixture", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        let descriptor = ExportPluginDescriptor(protocolVersion: requestedFields == nil ? ExportProtocol.version : 2,
                                                identifier: identifier, displayName: "Review Fixture",
                                                destinationLabel: "Destination",
                                                destinationKind: folderDestination ? .folder : nil,
                                                acceptedFileKinds: acceptedFileKinds, options: options,
                                                supportsRetry: supportsRetry, requestedFields: requestedFields)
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
            // Old registrations are read-only. Build the legacy payload independently of current staging.
            let proof = try JSONSerialization.data(withJSONObject: [
                "jobID": staged.manifest.jobID.uuidString, "rootIdentity": "root", "jobIdentity": staged.directoryIdentity,
                "filesIdentity": staged.preparedCopies.filesDirectory, "captures": [],
                "manifestProof": ["device": 1, "inode": 1, "byteCount": 1, "digest": "AA=="]
            ] as [String: Any])
            let registration = ExportRetryRegistration(staging: try JSONDecoder().decode(ExportStagingRetryProof.self, from: proof),
                                                       plugin: plugin.identity, destination: nil)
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
        #expect(jobs.jobs.count == 22)
        #expect(catalog.exportReceiptID(for: oldCompleted, entry: nil, current: []) == oldCompleted)

        // The window stays open while new receipts arrive. Its original disk
        // index still supplies older jobs and the live records supply new ones.
        let next = try await registerExport(finished: true)
        let current = try await reopened.record(next)
        let updated = catalog.jobs(in: snapshot, currentTransfer: nil, currentExports: [current])
        #expect(Set(updated.map(\.id)) == Set(ids).union([next]))
        #expect(catalog.exportReceiptID(for: next, entry: nil, current: [current]) == next)
    }

    @Test func readingTheLogIsReadOnlyAndNeverResumesTheExport() async throws {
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

        try await workflow.loadRecord(id)
        #expect(workflow.canPerformJobAction)
        #expect(workflow.activity == nil)
        #expect(workflow.record(for: id)?.outcomes == previous.outcomes)
        #expect(workflow.record(for: id)?.revision == previous.revision)
    }
}
