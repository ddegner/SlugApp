import AppKit
import FrameReviewCore
import Testing
@testable import FrameReviewApp

extension ServerSessionTests {
    private func finderDestination(_ root: URL, _ name: String = "Output") throws -> URL {
        let url = root.deletingLastPathComponent().appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return try #require(IngestDirectorySnapshot(url)?.url)
    }

    private func clipboardURLs(_ board: NSPasteboard) throws -> [URL] {
        try #require(board.pasteboardItems).map { item in
            let path = try #require(item.string(forType: .fileURL))
            return try #require(URL(string: path))
        }
    }

    @Test(arguments: [ReviewMode.grid, .preview, .compare, .survey])
    func remoteFinderUsesSelectionOrInspectedPhotoAndPreservesCompanions(mode: ReviewMode) async throws {
        try await fixture(count: 3) { root, workspace, session, server in
            let tab = server.tab
            try Data("side sound".utf8).write(to: root.appending(path: "A0.wav"))
            try Data("voice".utf8).write(to: root.appending(path: "A2.wav"))
            server.open([])
            try await eventually { !server.loading && server.fields.count == 3 }
            let photos = tab.visible
            if mode == .survey {
                server.policy = .jpeg
                await workspace.registerReviewMark(.tag(true), for: photos, in: tab, mode: .grid)?.value
                workspace.surveyHasFocus = true
            }
            tab.mode = mode
            if mode == .survey {
                workspace.refreshSurvey(in: tab)
                tab.survey.focus = photos[2].id
                tab.survey.isInspecting = true
            } else {
                if mode == .compare { tab.reference = photos[0].id }
                tab.inspect(photos[2].id, in: mode)
            }
            server.writable = false
            tab.selection = [photos[1].id, photos[0].id]
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            let expected = mode == .grid ? ["A0.jpg", "A1.jpg"] : ["A2.jpg"]
            let all = mode == .grid ? ["A0.jpg", "A0.wav", "A1.jpg"] : ["A2.jpg", "A2.wav"]
            let selected = workspace.fileTargets(in: mode)
            #expect(selected.map(\.filename) == expected)
            let copy = workspace.reviewCommandAction(.copyToClipboard, surfaceMode: mode)
            let reveal = workspace.reviewCommandAction(.revealInFinder, surfaceMode: mode)
            #expect(copy.isEnabled && copy.title == "Download and Copy…")
            #expect(reveal.isEnabled && reveal.title == "Download and Reveal in Finder…")
            let folder = try finderDestination(root)
            let jobRequest = workspace.saveServerPhotos(PhotoFileSelection(selected, lease: tab.lease), for: .copy,
                board: board, chooseFolder: { count in
                    #expect(count == expected.count)
                    tab.selection = [photos[2].id]
                    return folder
                })
            let job = try #require(jobRequest)
            try #require(await job.value, "\(workspace.jobOutcomes.last?.message ?? "Clipboard failed")")
            #expect(board.string(forType: .string) == expected.joined(separator: "\n"))
            let urls = try clipboardURLs(board)
            #expect(urls.map(\.lastPathComponent) == all)
            for url in urls {
                #expect(url.isFileURL && url.deletingLastPathComponent().path == folder.path)
                #expect(try Data(contentsOf: url) == Data(contentsOf: root.appending(path: url.lastPathComponent)))
            }
            let second = try finderDestination(root, "Reveal")
            var shown = [URL]()
            let showRequest = workspace.saveServerPhotos(PhotoFileSelection(selected, lease: tab.lease), for: .reveal,
                board: board, chooseFolder: { _ in second }, reveal: { shown = $0 })
            let show = try #require(showRequest)
            try #require(await show.value)
            #expect(shown == expected.map { second.appending(path: $0) })
            #expect(try clipboardURLs(board) == urls)
            #expect(try FileManager.default.contentsOfDirectory(atPath: second.path).sorted() == all.sorted())
            #expect(tab.selection == [photos[2].id])
            #expect(server.canNavigate && server.finderHandoff == nil)
            #expect(await session.downloads.count == 2 * expected.count)
        }
    }

    @Test func remoteFinderClipboardFollowsEarlierCaptionAndNewerClipboardWins() async throws {
        try await fixture { root, workspace, session, server in
            let photo = try #require(server.tab.visible.first)
            try await eventually { server.fields[photo.id] != nil }
            let folder = try finderDestination(root)
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            let inputs = PhotoFileSelection([photo], lease: server.tab.lease)
            server.changeCaption("Desk copy", keys: [photo.id])
            await session.holdDownloads(true)
            let taskRequest = workspace.saveServerPhotos(inputs, for: .copy, board: board, chooseFolder: { _ in folder })
            let task = try #require(taskRequest)
            let end = ContinuousClock.now + .seconds(5)
            while await session.downloads.isEmpty, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(5)) }
            try #require(await session.downloads.count == 1)
            #expect(server.canNavigate && server.canEdit)
            board.clearContents()
            board.setString("Just copied", forType: .string)
            await session.holdDownloads(false)
            #expect(await task.value == false)
            #expect(board.string(forType: .string) == "Just copied")
            #expect(try await XMPStore().read(folder.appending(path: "A0.jpg.xmp")).metadata.caption == "Desk copy")
            #expect(await session.saveCount == 1)
        }
    }

    @Test func remoteFinderStopAndCancellationPublishNothing() async throws {
        try await fixture(count: 2) { root, workspace, session, server in
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            board.setString("Untouched", forType: .string)
            let folder = try finderDestination(root)
            let inputs = PhotoFileSelection(server.tab.visible, lease: server.tab.lease)
            let cancelled = workspace.saveServerPhotos(inputs, for: .copy, board: board, chooseFolder: { _ in nil })
            #expect(cancelled == nil)
            #expect(await session.downloads.isEmpty)
            await session.holdDownloads(true, after: 1)
            let taskRequest = workspace.saveServerPhotos(inputs, for: .copy, board: board, chooseFolder: { _ in folder })
            let task = try #require(taskRequest)
            let end = ContinuousClock.now + .seconds(5)
            while await session.downloads.count < 2, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(5)) }
            let status = try #require(server.finderHandoff?.status)
            #expect(status.progress?.completed == 1)
            workspace.stopJob(status)
            #expect(await task.value == false)
            #expect(board.string(forType: .string) == "Untouched")
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
            #expect(server.canNavigate && server.finderHandoff == nil)
        }
    }


    private func requestPromise(_ provider: NSFilePromiseProvider, to destination: URL) async throws {
        let delegate = try #require(provider.delegate)
        try await withCheckedThrowingContinuation { (result: CheckedContinuation<Void, Error>) in
            delegate.filePromiseProvider(provider, writePromiseTo: destination) { error in
                if let error { result.resume(throwing: error) }
                else { result.resume() }
            }
        }
    }

    @Test func remoteDragUsesPromisesAndDownloadsOnceOnReceipt() async throws {
        try await fixture(count: 3) { root, workspace, session, server in
            for name in ["A0.CR2", "A0.acr", "A0.wav", "A0.xmp"] {
                try Data(name.utf8).write(to: root.appending(path: name))
            }
            server.open([])
            try await eventually { !server.loading && server.connected }
            let photos = server.tab.visible
            server.writable = false
            server.tab.selection = [photos[1].id, photos[0].id]
            let targets = workspace.capturesForDragging(photos[1], in: .grid)
            #expect(targets.map(\.filename) == ["A0.CR2", "A1.jpg"])
            #expect(workspace.capturesForDragging(photos[2], in: .grid) == [photos[2]])
            let inputs = PhotoFileSelection(targets, lease: server.tab.lease)
            let providers = try await ServerPhotoDrag.pickup(inputs, from: server).providers()
            server.tab.selection = [photos[2].id]
            let names = try providers.map { provider in
                let delegate = try #require(provider.delegate)
                return delegate.filePromiseProvider(provider, fileNameForType: provider.fileType)
            }
            #expect(names == ["A0.CR2", "A0.jpg", "A0.acr", "A0.wav", "A0.xmp", "A1.jpg"])
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            try #require(board.writeObjects(providers))
            #expect(board.pasteboardItems?.count == 6)
            #expect(board.string(forType: .fileURL) == nil)
            #expect(await session.downloads.isEmpty)
            let folder = try finderDestination(root)
            let first = try #require(providers.indices.last)
            try await requestPromise(providers[first], to: folder.appending(path: names[first]))
            // This receiver has requested only the final photo so far.
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["A1.jpg"])
            for index in providers.indices.dropLast().reversed() {
                try await requestPromise(providers[index], to: folder.appending(path: names[index]))
            }
            #expect(await session.downloads.count == 2)
            for name in names {
                #expect(try Data(contentsOf: folder.appending(path: name)) == Data(contentsOf: root.appending(path: name)))
            }
            for privateFolder in await session.downloadFolders {
                #expect(!FileManager.default.fileExists(atPath: privateFolder.path))
            }
            #expect(server.canNavigate)
            #expect(server.tab.selection == [photos[2].id])
        }
    }

    @Test func remoteDragWaitsForTheSidecarAndDoesNotFetchForACancelledDrag() async throws {
        try await fixture { _, workspace, session, server in
            let photo = try #require(server.tab.visible.first)
            try await eventually { server.fields[photo.id] != nil }
            server.changeCaption("Ready for pickup", keys: [photo.id])
            let inputs = PhotoFileSelection([photo], lease: server.tab.lease)
            let drag = try await ServerPhotoDrag.pickup(inputs, from: server)
            #expect(drag.files.map(\.url.lastPathComponent) == ["A0.jpg", "A0.jpg.xmp"])
            #expect(drag.providers().count == 2)
            #expect(await session.downloads.isEmpty)
            #expect(await session.saveCount == 1)
            #expect(server.canNavigate)
            #expect(!workspace.canAcceptPhotoDrop)
        }
    }

    @Test(arguments: ["conflict", "sidecar", "changed", "different name", "disconnected"])
    func remoteDragDoesNotReplaceFilesOrSubstituteSources(reason: String) async throws {
        try await fixture { root, _, session, server in
            let inputs = PhotoFileSelection(server.tab.visible, lease: server.tab.lease)
            let drag = try await ServerPhotoDrag.pickup(inputs, from: server)
            let provider = try #require(drag.providers().first)
            let folder = try finderDestination(root)
            let destination = folder.appending(path: reason == "different name" ? "Other.jpg" : "A0.jpg")
            if reason == "changed" { try Data("late".utf8).write(to: root.appending(path: "A0.jpg.xmp")) }
            if reason == "conflict" { try Data("existing".utf8).write(to: destination) }
            if reason == "sidecar" { try Data("existing".utf8).write(to: folder.appending(path: "A0.xmp")) }
            if reason == "disconnected" { server.stop() }
            do {
                try await requestPromise(provider, to: destination)
                Issue.record("Accepted \(reason)")
            } catch {}
            if reason == "conflict" {
                #expect(try Data(contentsOf: destination) == Data("existing".utf8))
            } else if reason == "sidecar" {
                #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["A0.xmp"])
                #expect(try Data(contentsOf: folder.appending(path: "A0.xmp")) == Data("existing".utf8))
            } else {
                #expect(await session.downloads.isEmpty)
                #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
            }
        }
    }


    @Test func remoteFolderInfoUsesTheClickedDirectoryAndLeavesTheSheetAlone() async throws {
        try await fixture(count: 2) { root, workspace, session, server in
            let path = ["Frames #2%"]
            let child = root.appending(path: "Frames #2%")
            try FileManager.default.createDirectory(at: child.appending(path: "Nested"), withIntermediateDirectories: true)
            try Data("audio".utf8).write(to: child.appending(path: "Nested/A.wav"))
            try Data("abc".utf8).write(to: child.appending(path: "note.txt"))
            server.open([])
            try await eventually { !server.loading && server.connected }
            let tab = server.tab
            let selected = try #require(tab.visible.first)
            tab.selection = [selected.id]
            server.writable = false
            #expect(!server.infoAction(for: ["Not Listed"], in: .contactSheet).isEnabled)
            let action = server.infoAction(for: path, in: .preview)
            try #require(action.isEnabled)
            action.perform()
            let prompt = try #require(workspace.folderActionPrompt)
            guard case .info(let snapshot) = prompt.kind else { Issue.record("Missing Get Info"); return }
            let request = try #require(snapshot.remote)
            #expect(request.path == path && request.title == "Frames #2%")
            #expect(prompt.window == .preview && !request.writable)
            var info: RemoteFolderInfo?
            try await request.read { info = $0 }
            #expect(info?.files == 2 && info?.folders == 1)
            #expect(info?.bytes == 8)
            #expect(await session.downloads.isEmpty)
            #expect(server.path.isEmpty && server.tab === tab)
            #expect(tab.selection == [selected.id])
            workspace.folderActionPrompt = nil
            workspace.reviewCommandAction(.folderInfo, surfaceMode: .grid).perform()
            guard case .info(let current) = workspace.folderActionPrompt?.kind else { Issue.record("No prompt"); return }
            #expect(current.remote?.title == "Photos" && current.remote?.path == [])
            workspace.folderActionPrompt = nil
            server.open(path)
            try await eventually { !server.loading && server.path == path }
            action.perform()
            #expect(workspace.folderActionPrompt == nil)
            #expect(server.infoAction(for: [], in: .preview).isEnabled)
            await #expect(throws: (any Error).self) { try await request.read { _ in Issue.record("Stale info") } }
        }
    }

    @Test func remoteFolderInfoStopsWhenDismissedAndAcceptsANewRequest() async throws {
        try await fixture { root, _, session, server in
            for i in 0..<520 { try Data("q".utf8).write(to: root.appending(path: "Note\(i).txt")) }
            let request = ServerFolderInfo(server, path: [])
            let task = Task { @MainActor in
                try await request.read { details in
                    #expect(details.next != nil)
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
            await #expect(throws: CancellationError.self) { try await task.value }
            #expect(await session.stoppedInfo == 1)
            #expect(await session.infoRequests == 1)
            var info: RemoteFolderInfo?
            try await ServerFolderInfo(server, path: []).read { info = $0 }
            #expect(info?.files == 521 && info?.next == nil)
            #expect(await session.downloads.isEmpty)
        }
    }

    @Test func remoteFolderInfoRejectsAReplyAfterDisconnect() async throws {
        try await fixture { _, _, session, server in
            let request = ServerFolderInfo(server, path: [])
            await session.holdInfo(true)
            let task = Task { @MainActor in
                try await request.read { _ in Issue.record("Published a disconnected folder's totals") }
            }
            for _ in 0..<200 where await session.infoRequests == 0 {
                try await Task.sleep(for: .milliseconds(5))
            }
            server.stop()
            await session.holdInfo(false)
            #expect(await session.infoRequests == 1)
            await #expect(throws: RemoteError.self) { try await task.value }
        }
    }

    @Test func remoteFolderInfoStaysUnavailableForAnOlderWorker() async throws {
        try await fixture { _, workspace, session, server in
            server.stop()
            await session.hideFolderInfo()
            let old = try await attach(workspace, session)
            #expect(!old.supportsFolderInfo)
            #expect(!workspace.reviewCommandAction(.folderInfo, surfaceMode: .grid).isEnabled)
            #expect(await session.infoRequests == 0)
            #expect(old.supportsExport)
        }
    }
}
