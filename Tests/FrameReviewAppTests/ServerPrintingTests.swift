import AppKit
import FrameReviewCore
import PDFKit
import Testing
@testable import FrameReviewApp

extension ServerSessionTests {
    private func openPrintLayout(_ workspace: Workspace, mode: ReviewMode = .grid) async throws -> PrintSelection {
        workspace.presentPrintLayout = {}
        let command = workspace.reviewCommandAction(.printPhotos, surfaceMode: mode)
        try #require(command.isEnabled)
        command.perform()
        let layout = workspace.printLayout
        let selection = try #require(layout.selection)
        await layout.prepare(selection, in: workspace)
        return selection
    }

    private func printPDF(_ selection: PrintSelection, in workspace: Workspace) async throws -> URL {
        let layout = workspace.printLayout
        try #require(layout.canPrint, "\(layout.errorMessage ?? "No printable layout")")
        return try await workspace.withPrintSources(selection) { photos in
            try await PrintPhotoPDF.render(plan: layout.plan, photos: photos, sources: layout.sources, media: layout.media)
        }
    }

    @Test(arguments: [ReviewMode.grid, .preview, .compare, .survey])
    func remotePrintUsesTheInvokingViewAndKeepsItsTargets(mode: ReviewMode) async throws {
        try await fixture(count: 3) { _, workspace, session, server in
            let tab = server.tab
            let frames = tab.visible
            try await eventually { server.fields.count == 3 }
            if mode == .survey {
                await workspace.registerReviewMark(.tag(true), for: frames, in: tab, mode: .grid)?.value
                workspace.surveyHasFocus = true
            }
            tab.mode = mode
            if mode == .survey {
                workspace.refreshSurvey(in: tab)
                tab.survey.focus = frames[2].id
                tab.survey.isInspecting = true
            } else {
                if mode == .compare { tab.reference = frames[0].id }
                tab.inspect(frames[2].id, in: mode)
            }
            server.writable = false
            tab.selection = [frames[1].id, frames[0].id]
            var shown = 0
            workspace.presentPrintLayout = { shown += 1 }
            let command = workspace.reviewCommandAction(.printPhotos, surfaceMode: mode)
            try #require(command.isEnabled)
            let expected = mode == .grid ? ["A0.jpg", "A1.jpg"] : ["A2.jpg"]
            tab.selection = [frames[2].id]
            tab.inspect(frames[1].id, in: mode)
            command.perform()
            let layout = workspace.printLayout
            defer { layout.close() }
            let selection = try #require(layout.selection)
            #expect(selection.photos.map(\.filename) == expected)
            workspace.printPhotosAction(in: mode).perform()
            #expect(shown == 2 && layout.selection?.id == selection.id)
            await layout.prepare(selection, in: workspace)
            #expect(layout.sources.map(\.filename) == expected)
            #expect(await session.downloads.isEmpty)
            #expect(tab.selection == [frames[2].id])
            let url = try await printPDF(selection, in: workspace)
            defer { try? FileManager.default.removeItem(at: url) }
            #expect(PDFDocument(url: url)?.pageCount == expected.count)
            #expect(await session.downloadedFiles.flatMap { $0.map(\.name) } == expected)
            #expect(!server.renderingPrint && server.connected)
            for folder in await session.downloadFolders { #expect(!FileManager.default.fileExists(atPath: folder.path)) }
        }
    }

    @Test func remotePrintMeasuresJPEGsInBatchesAndDeliversOnlyTheChosenPage() async throws {
        try await fixture(count: 14) { root, workspace, session, server in
            try portrait(at: root.appending(path: "A0.jpg"))
            server.open([])
            try await eventually { server.connected && !server.loading }
            server.writable = false
            let tab = server.tab
            workspace.presentPrintLayout = {}
            #expect(!workspace.printPhotosAction(in: .grid).isEnabled)
            let expected = tab.visible.map(\.filename)
            tab.selection = Set(tab.visible.map(\.id))
            let layout = workspace.printLayout
            defer { layout.close() }
            let selection = try await openPrintLayout(workspace)
            layout.selectType(.contactSheet)
            layout.change { $0.layout.columns = 3; $0.layout.rows = 4; $0.layout.showsFilenames = true }
            try #require(layout.sources.count == 14)
            #expect(layout.sources[0].pixels == CGSize(width: 1440, height: 3200))
            #expect(layout.sources[1].pixels == CGSize(width: 32, height: 24))
            #expect(await session.cameraBatches.map(\.count) == [12, 2])
            #expect(await session.downloads.isEmpty)
            #expect(layout.plan.pages.count == 2)
            tab.selection = []
            let target = root.deletingLastPathComponent().appending(path: "Proof.pdf")
            let window = NSWindow()
            layout.window = window
            let request = try #require(layout.beginPrinting())
            #expect(request.selection.id == selection.id)
            var receipts = [URL]()
            try await layout.printPhotos(request, in: workspace, chooseSettings: { info, _, _ in
                info.jobDisposition = .save
                info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = target
                info.dictionary()[NSPrintInfo.AttributeKey.allPages] = false
                info.dictionary()[NSPrintInfo.AttributeKey.firstPage] = 2
                info.dictionary()[NSPrintInfo.AttributeKey.lastPage] = 2
                return true
            }) { _, _, saved in
                if let saved { receipts.append(saved) }
            }
            #expect(receipts == [target])
            let proof = try #require(PDFDocument(url: target))
            #expect(proof.pageCount == 1)
            let labels = try #require(proof.page(at: 0)?.string)
            for name in expected.suffix(2) { #expect(labels.contains(name)) }
            #expect(!labels.contains(expected[0]))
            #expect(await session.downloadedFiles.flatMap { $0.map(\.name) } == Array(expected.suffix(2)))
            #expect(layout.plan.pages.count == 2 && layout.activity == nil)
            #expect(await session.saveCount == 0)
            #expect(tab.selection.isEmpty && server.undo.isEmpty)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_SONY_ARW"] != nil),
          arguments: [true, false])
    func remotePrintFollowsTheApprovedMemberOfAPair(paired: Bool) async throws {
        try await fixture { root, workspace, session, server in
            let path = try #require(ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_SONY_ARW"])
            try FileManager.default.copyItem(at: URL(filePath: path), to: root.appending(path: "A0.ARW"))
            try Data("voice".utf8).write(to: root.appending(path: "A0.wav"))
            server.open([])
            try await eventually { !server.loading && server.connected }
            let tab = server.tab
            let photo = try #require(tab.visible.first)
            try #require(photo.primary.kind == .raw && photo.raster != nil)
            tab.selection = [photo.id]
            workspace.preferences.preferPairedJPEG = paired
            let layout = workspace.printLayout
            defer { layout.close() }
            let selection = try await openPrintLayout(workspace)
            workspace.preferences.preferPairedJPEG = !paired
            layout.selectType(.strip)
            layout.choosePrinter(nil)
            let size = try #require(layout.sources.first?.pixels)
            let proxy = layout.serverPreviews?.images[0]
            if paired {
                #expect(size == CGSize(width: 32, height: 24) && proxy == nil)
                #expect(await session.downloads.isEmpty)
            } else {
                #expect(size.width >= 5_900 && size.height >= 3_900)
                let preview = try #require(proxy)
                #expect(preview.file.isCurrent() && preview.file.bytes < photo.primary.bytes)
                #expect(await session.downloadedFiles.flatMap { $0.map(\.name) } == ["A0.ARW"])
            }
            for folder in await session.downloadFolders { #expect(!FileManager.default.fileExists(atPath: folder.path)) }
            let url = try await printPDF(selection, in: workspace)
            defer { try? FileManager.default.removeItem(at: url) }
            #expect(PDFDocument(url: url)?.pageCount == 1)
            let names = await session.downloadedFiles.flatMap { $0.map(\.name) }
            #expect(names == (paired ? ["A0.jpg"] : ["A0.ARW", "A0.ARW"]))
            layout.close()
            if let proxy { #expect(!FileManager.default.fileExists(atPath: proxy.file.url.deletingLastPathComponent().path)) }
        }
    }

    @Test func remotePrintFollowsTwoVerifiedJPEGEditsBeforeReadingTheFile() async throws {
        try await fixture { _, workspace, session, server in
            let tab = server.tab
            try await eventually { server.fields.count == 1 }
            let photo = try #require(tab.visible.first)
            tab.selection = [photo.id]
            server.policy = .jpeg
            let layout = workspace.printLayout
            defer { layout.close() }
            await session.holdSaves(true)
            let rating = try #require(workspace.registerReviewMark(.rating(3), for: [photo], in: tab, mode: .grid))
            workspace.presentPrintLayout = {}
            let command = workspace.reviewCommandAction(.printPhotos, surfaceMode: .grid)
            try #require(command.isEnabled)
            command.perform()
            let selection = try #require(layout.selection)
            let opening = Task { await layout.prepare(selection, in: workspace) }
            try await eventually { server.pending != nil }
            #expect(await session.cameraBatches.isEmpty)
            #expect(await session.downloads.isEmpty)
            await session.holdSaves(false)
            await rating.value
            await opening.value
            let first = try #require(tab.byID[photo.id])
            #expect(first.primary != photo.primary && selection.photo(at: 0).file == first.primary)
            server.changeCaption("Ready for print", keys: [photo.id])
            let url = try await printPDF(selection, in: workspace)
            defer { try? FileManager.default.removeItem(at: url) }
            let latest = try #require(server.rows[photo.id])
            let saved = try await session.value(latest.id)
            #expect(saved.values.caption == "Ready for print" && saved.values.rating == 3)
            let member = try #require(latest.files.first)
            #expect(await session.downloadedFiles == [[member]])
            #expect(member.revision != first.primary.revision && server.undo.count == 2)
        }
    }

    @Test(arguments: [false, true])
    func remotePrintRefusesAnUnrelatedReplacementAndAnOldFolder(disconnect: Bool) async throws {
        try await fixture { root, workspace, session, server in
            let photo = try #require(server.tab.visible.first)
            server.tab.selection = [photo.id]
            let selection = try await openPrintLayout(workspace)
            defer { workspace.printLayout.close() }
            if disconnect { #expect(workspace.leaveSlugServer()) }
            else {
                let path = root.appending(path: "A0.jpg")
                try Data(contentsOf: path).write(to: path, options: .atomic)
                await server.checkFolder()
            }
            if disconnect {
                await #expect(throws: RemoteError.self) { try await printPDF(selection, in: workspace) }
            } else {
                await #expect(throws: PrintPhotoFailure.self) { try await printPDF(selection, in: workspace) }
            }
            #expect(await session.downloads.isEmpty)
            #expect(!server.renderingPrint && workspace.printLayout.selection?.id == selection.id)
        }
    }

    @Test func remotePrintRebasesNativePagesWithoutMovingTheOriginalPlacements() async throws {
        try await fixture(count: 4) { _, workspace, session, server in
            server.tab.selection = Set(server.tab.visible.map(\.id))
            _ = try await openPrintLayout(workspace)
            let layout = workspace.printLayout
            defer { layout.close() }
            let plan = layout.plan
            try #require(plan.pages.count == 4)
            let info = NSPrintInfo(dictionary: [:])
            PrintNative.configure(info, pageCount: 4)
            info.dictionary()[NSPrintInfo.AttributeKey.allPages] = false
            info.dictionary()[NSPrintInfo.AttributeKey.firstPage] = 2
            info.dictionary()[NSPrintInfo.AttributeKey.lastPage] = 3
            let pages = PrintNative.requestedArtwork(plan, info: info)
            #expect(pages.pages == Array(plan.pages[1...2]))
            #expect(info.dictionary()[NSPrintInfo.AttributeKey.allPages] as? Bool == true)
            #expect(info.dictionary()[NSPrintInfo.AttributeKey.firstPage] as? Int == 1)
            #expect(info.dictionary()[NSPrintInfo.AttributeKey.lastPage] as? Int == 2)
            #expect(PrintNative.requestedArtwork(pages, info: info) == pages)
            #expect(layout.plan == plan)
            #expect(await session.downloads.isEmpty)
        }
    }

    @Test func remotePrintClosingWhileReadingARAWCancelsOnlyThatLayout() async throws {
        try await fixture { root, workspace, session, server in
            try Data("Paused before decoding".utf8).write(to: root.appending(path: "A0.ARW"))
            server.open([])
            try await eventually { !server.loading && server.connected }
            workspace.preferences.preferPairedJPEG = false
            workspace.presentPrintLayout = {}
            server.tab.selection = Set(server.tab.visible.map(\.id))
            let layout = workspace.printLayout
            defer { layout.close() }
            workspace.printPhotosAction(in: .grid).perform()
            let first = try #require(layout.selection)
            await session.holdDownloads(true)
            let opening = Task { await layout.prepare(first, in: workspace) }
            try await waitForTransfer(session)
            let folder = try #require(await session.downloadFolders.first)
            layout.close()
            try await eventually { !FileManager.default.fileExists(atPath: folder.path) }
            await session.holdDownloads(false)
            workspace.preferences.preferPairedJPEG = true
            let second = try await openPrintLayout(workspace)
            await opening.value
            #expect(!FileManager.default.fileExists(atPath: folder.path))
            #expect(first.id != second.id && layout.selection?.id == second.id)
            #expect(layout.canPrint && layout.errorMessage == nil)
            #expect(await session.downloadedFiles.flatMap { $0.map(\.name) } == ["A0.ARW"])
        }
    }

    @Test func remotePrintRejectsUnappliedBatchAndFailedSingleEdit() async throws {
        try await fixture(count: 2) { _, workspace, session, server in
            let tab = server.tab
            workspace.presentPrintLayout = {}
            try await eventually { server.fields.count == 2 }
            let photos = tab.visible
            tab.selection = Set(photos.map(\.id))
            server.changeCaption("Still a draft", keys: photos.map(\.id))
            #expect(!workspace.reviewCommandAction(.printPhotos, surfaceMode: .grid).isEnabled)
            #expect(server.dirty && server.caption == "Still a draft")
            server.discardDraft()
            tab.selection = [photos[0].id]
            let selection = try await openPrintLayout(workspace)
            defer { workspace.printLayout.close() }
            server.changeCaption("Preserve this text", keys: [photos[0].id])
            await session.refuseNextSave()
            await #expect(throws: RemoteError.self) { try await printPDF(selection, in: workspace) }
            #expect(server.dirty && server.caption == "Preserve this text")
            #expect(await session.downloads.isEmpty)
        }
    }

    @Test func remotePrintStopRemovesPrivateFilesAndKeepsTheLayoutForRetry() async throws {
        try await fixture(count: 2) { _, workspace, session, server in
            server.tab.selection = Set(server.tab.visible.map(\.id))
            let selection = try await openPrintLayout(workspace)
            let layout = workspace.printLayout
            defer { layout.close() }
            await session.holdDownloads(true)
            let output = Task { try await self.printPDF(selection, in: workspace) }
            try await waitForTransfer(session)
            let folder = try #require(await session.downloadFolders.first)
            #expect(server.renderingPrint && !server.canNavigate && !server.canEdit)
            output.cancel()
            await #expect(throws: CancellationError.self) { try await output.value }
            #expect(!FileManager.default.fileExists(atPath: folder.path))
            #expect(!server.renderingPrint && server.canNavigate && server.canEdit)
            #expect(layout.selection?.id == selection.id && layout.canPrint)
            await session.holdDownloads(false)
            let url = try await printPDF(selection, in: workspace)
            defer { try? FileManager.default.removeItem(at: url) }
            #expect(PDFDocument(url: url)?.pageCount == 2)
        }
    }
}
