import Foundation
import FrameReviewCore
import Testing
@testable import FrameReviewApp

extension ServerSessionTests {
    private func exportFolder(_ root: URL) throws -> URL {
        let folder = root.deletingLastPathComponent().appendingPathComponent("Copies", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return try #require(IngestDirectorySnapshot(folder)?.url)
    }

    private func editorDraft(_ workspace: Workspace, _ server: ServerReview) throws -> ExportDraft {
        server.tab.selection = Set(server.tab.visible.map(\.id))
        workspace.beginExport(in: .grid)
        let draft = try #require(workspace.exports.draft)
        let editor = try ExportDestination.application(URL(filePath: "/System/Applications/Preview.app"))
        try draft.destinations.put(editor)
        draft.chooseDestination(editor.id)
        return draft
    }

    @Test(arguments: [ReviewMode.grid, .preview, .compare, .survey])
    func remoteExportFreezesSelectedPhotosAndKeepsCopiesForEditors(mode: ReviewMode) async throws {
        try await fixture(count: 3, seed: .init(caption: .set("Agency"))) { root, workspace, session, server in
            let folder = try exportFolder(root)
            let tab = server.tab
            let photos = tab.visible
            if mode == .survey {
                try await eventually { server.fields.count == 3 }
                server.policy = .jpeg
                await workspace.registerReviewMark(.tag(true), for: photos, in: tab, mode: .grid)?.value
                workspace.surveyHasFocus = true
            }
            server.writable = false
            tab.mode = mode
            if mode == .survey {
                workspace.refreshSurvey(in: tab)
                tab.survey.focus = photos[2].id
                tab.survey.isInspecting = true
            } else {
                tab.inspect(photos[2].id, in: mode)
                if mode == .compare { tab.reference = photos[0].id }
            }
            tab.selection = [photos[0].id, photos[1].id]
            let action = workspace.reviewCommandAction(.exportPhotos, surfaceMode: mode)
            try #require(action.isEnabled)
            action.perform()
            let draft = try #require(workspace.exports.draft)
            try #require(draft.remote != nil)
            #expect(draft.captures.map(\.filename) == ["A0.jpg", "A1.jpg"])
            #expect(await session.downloads.isEmpty)
            tab.selection = [photos[2].id]
            let editor = try ExportDestination.application(URL(filePath: "/System/Applications/Preview.app"))
            try draft.destinations.put(editor)
            draft.chooseDestination(editor.id)
            workspace.exports.chooseServerFolder = { _, count in
                #expect(count == 2)
                return folder
            }
            var opened = [URL]()
            try await workspace.sendToApplication(draft) { urls, _, lease in
                #expect(IngestDirectorySnapshot(lease.url) == IngestDirectorySnapshot(folder))
                opened = urls
            }
            #expect(opened.map(\.lastPathComponent) == ["A0.jpg", "A1.jpg"])
            for url in opened {
                #expect(try Data(contentsOf: url) == Data(contentsOf: root.appending(path: url.lastPathComponent)))
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == ["A0.jpg", "A0.jpg.xmp", "A1.jpg"])
            #expect(workspace.exports.reservation == nil)
            #expect(workspace.exports.serverHandoff == nil)
            #expect(!server.transferring)
        }
    }

    @Test func remoteExportKeepsCatalogInputsInTheChosenFolder() async throws {
        try await fixture { root, workspace, _, server in
            let folder = try exportFolder(root)
            let draft = try editorDraft(workspace, server)
            workspace.refreshHistory()
            await workspace.historyTask?.value
            var catalog = NativeExportPlugin.captureOneCatalog.preset(preferences: nil)
            catalog.name = "Delivery"
            catalog.catalogName = "{folder} Selects"
            catalog.catalogBehavior = .ask
            try draft.destinations.put(catalog)
            draft.chooseDestination(catalog.id)
            workspace.exports.chooseServerFolder = { _, _ in folder }
            try await workspace.sendToApplication(draft) { _, _, _ in Issue.record("Expected a catalog request") }
            let request = try #require(workspace.captureOneCatalogRequest)
            #expect(request.originals.map(\.url.path) == [folder.appending(path: "A0.jpg").path])
            let handoff = try #require(workspace.createCaptureOneCatalog(request) { name, source, originals in
                #expect(name == "Photos Selects")
                #expect(originals == [folder.appending(path: "A0.jpg")])
                return source.appending(path: name + ".cocatalog")
            })
            await handoff.value
            #expect(workspace.captureOneCatalogReceipts[request.receiptID]?.phase == .verified)
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["A0.jpg"])
        }
    }

    @Test(arguments: [false, true])
    func remoteExportChecksCompanionsAgainAndStopsBeforeHandoff(stop: Bool) async throws {
        try await fixture { root, workspace, session, server in
            let folder = try exportFolder(root)
            let draft = try editorDraft(workspace, server)
            workspace.exports.chooseServerFolder = { _, _ in folder }
            await session.holdDownloads(true)
            let task = Task { @MainActor in
                try await workspace.sendToApplication(draft) { _, _, _ in Issue.record("No files should open") }
            }
            let end = ContinuousClock.now + .seconds(5)
            while await session.downloads.isEmpty, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(5)) }
            try #require(await session.downloads.count == 1)
            let status = try #require(workspace.exports.serverHandoff)
            #expect(status.canStop)
            if stop {
                workspace.stopJob(status)
                #expect(workspace.exports.serverHandoff?.canStop == false)
            } else {
                try Data("arrived".utf8).write(to: root.appending(path: "A0.jpg.xmp"))
            }
            await session.holdDownloads(false)
            do {
                try await task.value
                Issue.record("Should have stopped before opening")
            } catch { #expect((error is CancellationError) == stop) }
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
            #expect(workspace.exports.applicationOpenTask == nil)
            #expect(server.reads.isEmpty)
            #expect(!server.transferring)
        }
    }

    @Test(arguments: ["A1.jpg", "A1.xmp"])
    func remoteExportPreflightsAllDestinationsBeforeSaving(existing: String) async throws {
        try await fixture(count: 2) { root, workspace, _, server in
            let folder = try exportFolder(root)
            let draft = try editorDraft(workspace, server)
            let file = folder.appending(path: existing)
            try Data("keep".utf8).write(to: file)
            workspace.exports.chooseServerFolder = { _, _ in folder }
            await #expect(throws: (any Error).self) {
                try await workspace.sendToApplication(draft) { _, _, _ in Issue.record("Unexpected launch") }
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == [existing])
            #expect(try Data(contentsOf: file) == Data("keep".utf8))
        }
    }

    @Test(arguments: [false, true])
    func remoteExportAndDownloadKeepSeparatePhotosWhenFlattening(conflict: Bool) async throws {
        try await fixture(seed: conflict ? nil : .init(caption: .set("JPEG"))) { root, workspace, session, server in
            let fm = FileManager.default
            let child = root.appending(path: "Day")
            try fm.createDirectory(at: child, withIntermediateDirectories: false)
            try Data("RAW".utf8).write(to: child.appending(path: "A0.NEF"))
            try Data("""
                <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmp:Rating="4"/>
                </rdf:RDF>
                """.utf8).write(to: child.appending(path: "A0.xmp"))
            server.subfolderAction(for: []).perform()
            try await eventually { !server.loading && server.tab.visible.count == 2 }
            let download = root.deletingLastPathComponent().appending(path: "Download")
            try fm.createDirectory(at: download, withIntermediateDirectories: false)
            server.tab.selection = Set(server.tab.visible.map(\.id))
            server.downloadAction { picker in
                picker.subfolders.state = .off
                picker.sidecars.state = .on
                picker.files.selectItem(at: 0)
                return download
            }.perform()
            try await eventually { !server.busy }
            let requested = await session.downloadedFiles
            let folder = try exportFolder(root)
            let draft = try editorDraft(workspace, server)
            workspace.exports.chooseServerFolder = { _, _ in folder }
            if conflict {
                // A RAW and a JPEG from different folders must not become a pair.
                #expect(requested.isEmpty)
                await #expect(throws: (any Error).self) {
                    try await workspace.sendToApplication(draft) { _, _, _ in Issue.record("Unexpected launch") }
                }
                for url in [folder, download] {
                    #expect(try fm.contentsOfDirectory(atPath: url.path).isEmpty)
                }
            } else {
                var opened = [URL]()
                try await workspace.sendToApplication(draft) { urls, _, _ in opened = urls }
                // A dedicated JPEG sidecar keeps the developed photo independent.
                #expect(Set(opened.map(\.lastPathComponent)) == ["A0.jpg", "A0.NEF"])
                #expect(await session.downloadedFiles == requested + requested)
                let originals = ["A0.jpg", "A0.jpg.xmp", "Day/A0.NEF", "Day/A0.xmp"].map { root.appending(path: $0) }
                let names = Set(originals.map(\.lastPathComponent))
                #expect(Set(requested.flatMap { $0.map(\.name) }) == names)
                for url in [folder, download] {
                    #expect(try Set(fm.contentsOfDirectory(atPath: url.path)) == names)
                    for source in originals {
                        #expect(try Data(contentsOf: url.appending(path: source.lastPathComponent)) == Data(contentsOf: source))
                    }
                }
            }
        }
    }

    @Test func remoteExportFilingPresetCopiesTheGroupAndLeavesTheServerIntact() async throws {
        try await fixture(seed: .init(caption: .set("Desk"))) { root, workspace, session, server in
            let folder = try exportFolder(root)
            let draft = try editorDraft(workspace, server)
            var item = try #require(draft.destinations.selected)
            item.applicationMove = .init()
            try draft.setDestinationFolder(folder)
            draft.subfolderPattern = "{folder}"
            item.applicationMove = try draft.applicationMoveSettings(for: item)
            try draft.destinations.put(item)
            draft.chooseDestination(item.id)
            workspace.exports.chooseServerFolder = { _, _ in Issue.record("Use the preset folder"); return nil }
            var opened = [URL]()
            try await workspace.sendToApplication(draft) { paths, _, _ in opened = paths }
            let output = folder.appending(path: "Photos")
            #expect(opened.map(\.path) == [output.appending(path: "A0.jpg").path])
            for name in ["A0.jpg", "A0.jpg.xmp"] {
                #expect(try Data(contentsOf: output.appending(path: name)) == Data(contentsOf: root.appending(path: name)))
            }
            #expect(await session.downloads.count == 1)
        }
    }

    @Test func remoteExportRequiresTheOriginalConnectionEvenAcrossCompatiblePatches() async throws {
        try await fixture { root, workspace, session, server in
            let folder = try exportFolder(root)
            let draft = try editorDraft(workspace, server)
            workspace.exports.chooseServerFolder = { _, _ in folder }
            server.stop()
            await session.changeAppPatch()
            let updated = try await attach(workspace, session)
            updated.tab.selection = Set(updated.tab.visible.map(\.id))
            await #expect(throws: (any Error).self) {
                try await workspace.sendToApplication(draft) { _, _, _ in Issue.record("Unexpected launch") }
            }
            workspace.exports.draft = nil
            #expect(workspace.exportAction(in: .grid).isEnabled)
            #expect(await session.downloads.isEmpty)
        }
    }


    private func prepareExtension(_ root: URL, _ workspace: Workspace, _ server: ServerReview,
                                  fields: [ExportMetadataField]? = nil) throws -> ExportDraft {
        let directory = root.deletingLastPathComponent().appending(path: "Extensions")
        let package = directory.appending(path: "Delivery")
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        let descriptor = ExportPluginDescriptor(protocolVersion: fields == nil ? ExportProtocol.version : 2,
                                                identifier: "example.remote", displayName: "Delivery",
                                                destinationLabel: "Destination", acceptedFileKinds: [.raster],
                                                options: [], requestedFields: fields)
        try JSONEncoder().encode(descriptor).write(to: package.appending(path: "extension.json"))
        let program = package.appending(path: "export")
        try Data("#!/bin/sh\nexit 1\n".utf8).write(to: program)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: program.path)
        let plugin = try #require(try ExportPluginRunner.discover(in: directory).plugins.first)
        server.tab.selection = Set(server.tab.visible.map(\.id))
        workspace.exports.windowVisible = true
        workspace.beginExport(in: .grid)
        let draft = try #require(workspace.exports.draft)
        draft.plugins = [plugin]
        draft.select(plugin.id)
        draft.fileTypes = [.jpeg]
        draft.destinationText = "/delivery"
        draft.embedSavedXMP = false
        try #require(draft.canStart)
        return draft
    }

    @Test(arguments: [false, true])
    func remoteExportOnlySendsSelectedFilesAndAllowedFields(metadata: Bool) async throws {
        try await fixture { root, workspace, session, server in
            try Data("companion".utf8).write(to: root.appending(path: "A0.wav"))
            if !metadata { try Data("raw".utf8).write(to: root.appending(path: "A0.CR2")) }
            server.open([])
            try await eventually { !server.loading && server.connected }
            let fields: [ExportMetadataField]? = metadata ? [.rating, .originalPaths, .folder, .folderPath, .gps] : nil
            let draft = try prepareExtension(root, workspace, server, fields: fields)
            if metadata {
                draft.enabledFields = [.rating, .originalPaths, .folder, .folderPath]
                draft.filenamePattern = "{folder}-{original}"
            }
            let original = try Data(contentsOf: root.appending(path: "A0.jpg"))
            await session.holdSaves(true)
            let mark = metadata ? workspace.registerReviewMark(.rating(4), for: draft.captures, in: server.tab, mode: .grid) : nil
            workspace.startExport(draft) { _, manifestURL, resultURL, verify in
                try verify()
                let manifest = try JSONDecoder().decode(ExportJobManifest.self, from: Data(contentsOf: manifestURL))
                let capture = try #require(manifest.captures.first)
                #expect(manifest.captures.count == 1)
                #expect(capture.files.count == 1)
                let file = try #require(capture.files.first)
                #expect(file.path.hasSuffix(metadata ? "/Photos-A0.jpg" : "/A0.jpg"))
                #expect(try Data(contentsOf: manifestURL.deletingLastPathComponent().appending(path: file.path)) == original)
                if metadata {
                    #expect(manifest.context == ["folder": "Photos", "folderPath": "/"])
                    #expect(capture.metadata == ["rating": ["4"], "originalPaths": ["/A0.jpg"]])
                } else {
                    #expect(manifest.context == nil)
                    #expect(capture.metadata == nil)
                }
                let result = ExportJobResult(protocolVersion: manifest.protocolVersion, jobID: manifest.jobID,
                                             extensionIdentifier: manifest.extensionIdentifier, captures: [.init(id: capture.id, status: .accepted)])
                try JSONEncoder().encode(result).write(to: resultURL, options: .atomic)
            }
            if metadata {
                try await eventually { !server.reads.isEmpty || !workspace.exports.isWorking }
                #expect(await session.downloads.isEmpty)
            }
            await session.holdSaves(false)
            await mark?.value
            try await eventually { !workspace.exports.isWorking }
            let records = try await workspace.exports.store.recent()
            try #require(records.count == 1, "\(draft.error ?? "Missing delivery")")
            #expect(records.first?.accepted == 1)
            let downloaded = await session.downloadedFiles.flatMap { $0.map(\.name) }.sorted()
            #expect(downloaded == (metadata ? ["A0.jpg", "A0.jpg.xmp"] : ["A0.jpg"]))
            for folder in await session.downloadFolders {
                #expect(!FileManager.default.fileExists(atPath: folder.deletingLastPathComponent().path))
            }
        }
    }

    @Test func remoteExportIncludesOnlyTheApprovedNestedSourcePaths() async throws {
        try await fixture { root, workspace, _, server in
            let day = root.appending(path: "Day #1")
            try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: root.appending(path: "A0.jpg"), to: day.appending(path: "A0.jpg"))
            server.subfolderAction(for: []).perform()
            try await eventually { !server.loading && server.tab.visible.count == 2 }
            let draft = try prepareExtension(root, workspace, server, fields: [.originalPaths, .folderPath])
            draft.enabledFields = [.originalPaths, .folderPath]
            draft.filenamePattern = "{sequence}-{original}"
            workspace.startExport(draft) { _, manifestURL, resultURL, verify in
                try verify()
                let manifest = try JSONDecoder().decode(ExportJobManifest.self, from: Data(contentsOf: manifestURL))
                #expect(manifest.context == ["folderPath": "/"])
                #expect(Set(manifest.captures.flatMap { $0.metadata?["originalPaths"] ?? [] }) == ["/A0.jpg", "/Day #1/A0.jpg"])
                let result = ExportJobResult(protocolVersion: manifest.protocolVersion, jobID: manifest.jobID,
                    extensionIdentifier: manifest.extensionIdentifier, captures: manifest.captures.map { .init(id: $0.id, status: .accepted) })
                try JSONEncoder().encode(result).write(to: resultURL, options: .atomic)
            }
            try await eventually { !workspace.exports.isWorking }
            #expect(workspace.exports.records.first?.accepted == 2)
        }
    }

    @Test func remoteExportRefusesAFailedEarlierEdit() async throws {
        try await fixture { root, workspace, session, server in
            let draft = try prepareExtension(root, workspace, server)
            await session.refuseNextSave()
            let mark = workspace.registerReviewMark(.rating(4), for: draft.captures, in: server.tab, mode: .grid)
            workspace.startExport(draft) { _, _, _, _ in Issue.record("A failed edit reached the extension") }
            await mark?.value
            try await eventually { !workspace.exports.isWorking }
            #expect(draft.error != nil)
            #expect(await session.downloads.isEmpty)
        }
    }


    @Test func remoteExportEmbedsTheFinalCaptionInTheDeliveryOnly() async throws {
        try await fixture { root, workspace, session, server in
            let draft = try prepareExtension(root, workspace, server)
            draft.embedSavedXMP = true
            let original = root.appending(path: "A0.jpg")
            let bytes = try Data(contentsOf: original)
            let key = try #require(draft.captures.first?.id)
            try await eventually { server.fields[key] != nil }
            server.changeCaption("Late caption", keys: [key])
            workspace.startExport(draft) { _, manifestURL, resultURL, verify in
                try verify()
                let manifest = try JSONDecoder().decode(ExportJobManifest.self, from: Data(contentsOf: manifestURL))
                let capture = try #require(manifest.captures.first)
                try #require(capture.files.count == 1)
                let file = manifestURL.deletingLastPathComponent().appending(path: capture.files[0].path)
                let caption = try await XMPStore().readEmbedded(file).caption
                #expect(caption == "Late caption")
                for folder in await session.downloadFolders {
                    #expect(!FileManager.default.fileExists(atPath: folder.path))
                }
                let result = ExportJobResult(protocolVersion: manifest.protocolVersion, jobID: manifest.jobID,
                                             extensionIdentifier: manifest.extensionIdentifier, captures: [.init(id: capture.id, status: .accepted)])
                try JSONEncoder().encode(result).write(to: resultURL, options: .atomic)
            }
            try await eventually { !workspace.exports.isWorking }
            let records = try await workspace.exports.store.recent()
            #expect(records.first?.accepted == 1, "\(draft.error ?? "Missing delivery")")
            #expect(try Data(contentsOf: original) == bytes)
            #expect(await session.saveCount == 1)
        }
    }

    @Test func remoteExportOnlyOpensMatchingImagesAndTheirMetadata() async throws {
        try await fixture { root, workspace, session, server in
            for name in ["A0.CR2", "A0.acr", "A0.wav", "B.CR2"] {
                try Data(name.utf8).write(to: root.appending(path: name))
            }
            server.open([])
            try await eventually { !server.loading && server.connected }
            let folder = try exportFolder(root)
            let draft = try editorDraft(workspace, server)
            var preset = try #require(draft.destinations.selected)
            preset.files = .jpegOnly
            try draft.destinations.put(preset)
            draft.chooseDestination(preset.id)
            try #require(draft.eligibleCount == 1 && draft.excludedIDs.count == 1)
            workspace.exports.chooseServerFolder = { _, _ in folder }
            var opened = [URL]()
            try await workspace.sendToApplication(draft, excluding: draft.excludedIDs) { urls, _, _ in opened = urls }
            #expect(opened.map(\.lastPathComponent) == ["A0.jpg"])
            #expect(await session.downloadedFiles.flatMap { $0.map(\.name) } == ["A0.jpg"])
        }
    }


    @Test func remoteExportWebsiteAndCancelledChooserReadNoOriginals() async throws {
        try await fixture { _, workspace, session, server in
            let draft = try editorDraft(workspace, server)
            workspace.exports.chooseServerFolder = { _, _ in nil }
            await #expect(throws: CancellationError.self) {
                try await workspace.sendToApplication(draft) { _, _, _ in Issue.record("Cancelled editor launch") }
            }
            let link = "https://example.test/submit"
            let site = ExportDestination(name: "Website", target: .website(link))
            try draft.destinations.put(site)
            draft.chooseDestination(site.id)
            var opened: URL?
            try await workspace.sendToApplication(draft, openWebsite: { url in opened = url; return true })
            #expect(opened?.absoluteString == link)
            #expect(await session.downloads.isEmpty)
        }
    }

    @Test func remoteExportStopDuringExtensionDownloadCleansPrivateCopies() async throws {
        try await fixture(count: 2) { root, workspace, session, server in
            let draft = try prepareExtension(root, workspace, server)
            await session.holdDownloads(true, after: 1)
            workspace.startExport(draft) { _, _, _, _ in Issue.record("Cancelled delivery") }
            let end = ContinuousClock.now + .seconds(5)
            while await session.downloads.count < 2, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(5)) }
            try #require(await session.downloads.count == 2)
            await workspace.exports.stop()
            await session.holdDownloads(false)
            #expect(workspace.exports.reservation == nil)
            #expect(!server.transferring)
            #expect(workspace.exports.records.isEmpty)
            for folder in await session.downloadFolders {
                #expect(!FileManager.default.fileExists(atPath: folder.deletingLastPathComponent().path))
            }
        }
    }
}
