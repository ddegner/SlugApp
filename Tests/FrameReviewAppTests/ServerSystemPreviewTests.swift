import AppKit
import FrameReviewCore
import Testing
@testable import FrameReviewApp

extension ServerSessionTests {
    @Test(arguments: [ReviewMode.grid, .preview, .compare, .survey])
    func remoteSystemPreviewUsesTheInvokingViewOnReadOnlyServers(mode: ReviewMode) async throws {
        try await fixture(count: 3) { root, workspace, session, server in
            let tab = server.tab
            let frames = tab.visible
            try await eventually { server.fields.count == 3 }
            #expect(!workspace.reviewCommandAction(.systemPreview, surfaceMode: .grid).isEnabled)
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
            let action = workspace.reviewCommandAction(.systemPreview, surfaceMode: mode)
            try #require(action.isEnabled)
            #expect(action.title == "Open in macOS Preview…")
            let expected = mode == .grid ? ["A0.jpg", "A1.jpg"] : ["A2.jpg"]
            let destination = root.deletingLastPathComponent()
            let application = destination.appending(path: "Preview.app")
            let photos = workspace.fileTargets(in: mode)
            var opened = [URL]()
            let task = workspace.openPhotosInPreview(photos, lease: tab.lease, chooseFolder: { count in
                #expect(count == expected.count)
                tab.selection = [frames[2].id]
                tab.inspect(frames[1].id, in: mode)
                return destination
            }, application: application) { urls, app, lease in
                opened = urls
                #expect(app == application)
                #expect(lease !== tab.lease && lease.url.path == destination.path)
                #expect(server.previewHandoff?.status?.canStop == false)
                #expect(urls.allSatisfy { $0.isFileURL && $0.deletingLastPathComponent().path == destination.path })
            }
            try #require(task != nil)
            await task?.value
            #expect(opened.map(\.lastPathComponent) == expected)
            #expect(await session.downloadedFiles.flatMap { $0.map(\.name) } == expected)
            for url in opened {
                let source = root.appendingPathComponent(url.lastPathComponent)
                let bytes = try Data(contentsOf: source)
                #expect(try Data(contentsOf: url) == bytes)
                try Data("local edit".utf8).write(to: url, options: .atomic)
                #expect(try Data(contentsOf: source) == bytes)
            }
            #expect(tab.selection == [frames[2].id])
            #expect(server.canNavigate && !server.transferring && server.previewHandoff == nil)
        }
    }

    @Test func remoteSystemPreviewContextTargetsAndCancelledPicker() async throws {
        try await fixture(count: 3) { root, workspace, session, server in
            let tab = server.tab
            let photos = tab.visible
            tab.selection = [photos[0].id, photos[1].id]
            for (index, strip, count) in [(1, false, 2), (2, false, 1), (0, true, 1)] {
                let menu = PhotoContextActions(workspace: workspace, tab: tab, capture: photos[index],
                                               window: strip ? .preview : .contactSheet, filmstrip: strip)
                let entries = menu.entries.compactMap { entry -> PhotoContextActions.Item? in
                    guard case .item(let item) = entry else { return nil }
                    return item
                }
                let item = try #require(entries.first { $0.action == .systemPreview })
                #expect(item.enabled && item.title == "Open in macOS Preview…")
                let reveal = try #require(entries.first { $0.action == .revealInFinder })
                #expect(reveal.enabled && reveal.title == "Download and Reveal in Finder…")
                #expect(menu.captures.count == count && menu.captures.contains(photos[index]))
            }
            let app = root.deletingLastPathComponent().appending(path: "Preview.app")
            var prompts = 0
            let choose: @MainActor (Int) -> URL? = { _ in
                prompts += 1
                return nil
            }
            let targets = workspace.fileTargets(in: .grid)
            #expect(workspace.openPhotosInPreview(targets, lease: tab.lease, chooseFolder: choose, application: nil) == nil)
            #expect(workspace.notice == "Couldn’t find Preview.")
            #expect(workspace.openPhotosInPreview(targets, lease: tab.lease, chooseFolder: choose, application: app) == nil)
            #expect(prompts == 1 && server.previewHandoff == nil && server.canNavigate)
            let lease = tab.lease
            try #require(workspace.leaveSlugServer())
            #expect(workspace.openPhotosInPreview(targets, lease: lease, chooseFolder: choose, application: app) == nil)
            #expect(prompts == 1)
            #expect(await session.downloads.isEmpty)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_SONY_ARW"] != nil))
    func remoteSystemPreviewOpensThePairedJPEGAndTheStandaloneRAW() async throws {
        try await fixture { root, workspace, session, server in
            let raw = URL(filePath: try #require(ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_SONY_ARW"]))
            for name in ["A0.ARW", "B.ARW"] { try FileManager.default.copyItem(at: raw, to: root.appending(path: name)) }
            try Data("voice".utf8).write(to: root.appending(path: "A0.wav"))
            server.open([])
            try await eventually { !server.loading && server.connected }
            let photos = server.tab.visible
            try #require(photos.count == 2 && photos.allSatisfy { $0.primary.kind == .raw })
            let selected = try photos.map { photo in try #require(server.rows[photo.id]?.id) }
            workspace.preferences.preferPairedJPEG = false
            let folder = root.deletingLastPathComponent()
            let app = folder.appending(path: "Preview.app")
            var opened = [URL]()
            await workspace.openPhotosInPreview(photos, lease: server.tab.lease, chooseFolder: { _ in folder }, application: app) {
                urls, _, _ in opened = urls
            }?.value
            #expect(opened.map(\.lastPathComponent) == ["A0.jpg", "B.ARW"])
            #expect(await session.downloads.flatMap { $0 } == selected)
            #expect(await session.downloadedFiles.flatMap { $0.map(\.name) } == ["A0.jpg", "B.ARW"])
            #expect(FileManager.default.contentsEqual(atPath: folder.appending(path: "B.ARW").path, andPath: raw.path))
            #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "A0.ARW").path))
            #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "A0.wav").path))
        }
    }

    @Test(arguments: [false, true])
    func remoteSystemPreviewWaitsForVerifiedEditsWithPrintLayoutOpen(refuse: Bool) async throws {
        try await fixture(count: 2) { root, workspace, session, server in
            try await eventually { server.fields.count == 2 }
            let tab = server.tab
            let photos = tab.visible
            tab.selection = Set(photos.map(\.id))
            server.changeCaption("Keep until applied", keys: photos.map(\.id))
            #expect(!workspace.reviewCommandAction(.systemPreview, surfaceMode: .grid).isEnabled)
            #expect(server.dirty)
            server.discardDraft()
            let first = photos[0]
            tab.selection = [first.id]
            server.policy = .jpeg
            workspace.presentPrintLayout = {}
            workspace.printPhotosAction(in: .grid).perform()
            let selection = try #require(workspace.printLayout.selection)
            defer { workspace.printLayout.close() }
            server.changeCaption("For the editor", keys: [first.id])
            if refuse { await session.refuseNextSave() }
            else { await session.holdSaves(true) }
            let folder = root.deletingLastPathComponent()
            var opened = [URL]()
            let task = workspace.openPhotosInPreview([first], lease: tab.lease, chooseFolder: { _ in folder },
                                                      application: folder.appending(path: "Preview.app")) { urls, _, _ in opened = urls }
            try #require(task != nil)
            if !refuse {
                try await eventually { server.pending != nil }
                #expect(await session.downloads.isEmpty)
                await session.holdSaves(false)
            }
            await task?.value
            if refuse {
                #expect(server.dirty && server.caption == "For the editor")
                #expect(opened.isEmpty)
                #expect(await session.downloads.isEmpty)
                #expect(workspace.jobOutcomes.first?.phase == .failed)
            } else {
                let latest = try #require(tab.byID[first.id])
                #expect(first.primary != latest.primary && selection.photo(at: 0).file == latest.primary)
                let file = try #require(opened.first)
                #expect(FileManager.default.contentsEqual(atPath: file.path, andPath: root.appending(path: "A0.jpg").path))
                #expect(await session.downloadedFiles.first?.first?.revision == latest.primary.revision)
                let row = try #require(server.rows[first.id])
                #expect(try await session.value(row.id).values.caption == "For the editor")
            }
            #expect(server.previewHandoff == nil && !server.transferring)
        }
    }

    @Test(arguments: ["stop", "local replacement", "server replacement"])
    func remoteSystemPreviewRefusesSubstitutionsAndPreservesCompletedWork(issue: String) async throws {
        try await fixture(count: 2) { root, workspace, session, server in
            let tab = server.tab
            tab.selection = Set(tab.visible.map(\.id))
            let folder = root.deletingLastPathComponent()
            let first = folder.appending(path: "A0.jpg")
            let second = folder.appending(path: "A1.jpg")
            await session.holdDownloads(true, after: 1)
            let task = workspace.openPhotosInPreview(tab.visible, lease: tab.lease, chooseFolder: { _ in folder },
                                                      application: folder.appending(path: "Preview.app")) { _, _, _ in
                Issue.record("Preview received a changed or incomplete selection")
            }
            try #require(task != nil)
            try await eventually { server.previewHandoff?.status?.progress?.completed == 1 }
            let status = try #require(server.previewHandoff?.status)
            #expect(status.canStop && server.transferring && !server.canNavigate && !server.canEdit)
            #expect(!workspace.reviewCommandAction(.systemPreview, surfaceMode: .grid).isEnabled)
            #expect(!workspace.leaveSlugServer())
            #expect(FileManager.default.fileExists(atPath: first.path))
            let replacement = Data("new copy".utf8)
            if issue == "stop" {
                workspace.stopJob(status)
                #expect(server.previewHandoff?.status?.phase == .stopping)
            } else if issue == "local replacement" {
                try replacement.write(to: first, options: .atomic)
            } else {
                try replacement.write(to: root.appending(path: "A1.jpg"), options: .atomic)
            }
            await session.holdDownloads(false)
            await task?.value
            let outcome = try #require(workspace.jobOutcomes.first { $0.id == status.id })
            #expect(outcome.phase == (issue == "stop" ? .stopped : .failed))
            #expect(outcome.progress?.completed == (issue == "local replacement" ? 2 : 1))
            #expect(FileManager.default.fileExists(atPath: second.path) == (issue == "local replacement"))
            if issue == "local replacement" { #expect(try Data(contentsOf: first) == replacement) }
            else { #expect(FileManager.default.contentsEqual(atPath: first.path, andPath: root.appending(path: "A0.jpg").path)) }
            let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            #expect(!files.contains { $0.hasPrefix(".slug-") })
            #expect(server.canNavigate && server.canEdit && server.previewHandoff == nil)
        }
    }

    @Test(arguments: [false, true])
    func remoteSystemPreviewKeepsCopiesAfterConflictOrRefusedOpen(conflict: Bool) async throws {
        try await fixture(count: 2) { root, workspace, _, server in
            let folder = root.deletingLastPathComponent()
            let existing = folder.appending(path: "A1.jpg")
            let original = Data("another file".utf8)
            if conflict { try original.write(to: existing) }
            var launched = false
            await workspace.openPhotosInPreview(server.tab.visible, lease: server.tab.lease,
                chooseFolder: { _ in folder }, application: folder.appending(path: "Preview.app")) { urls, _, _ in
                launched = true
                #expect(urls.count == 2)
                throw HandoffAdmissionError(reason: "Preview declined these photos")
            }?.value
            #expect(launched != conflict)
            let result = try #require(workspace.jobOutcomes.first)
            #expect(result.phase == .failed && result.progress?.completed == (conflict ? 1 : 2))
            #expect(result.message?.contains(conflict ? "already exists" : "Preview declined these photos") == true)
            #expect(result.destination == folder.path)
            let first = folder.appending(path: "A0.jpg")
            #expect(FileManager.default.contentsEqual(atPath: first.path, andPath: root.appending(path: "A0.jpg").path))
            if conflict { #expect(try Data(contentsOf: existing) == original) }
            else { #expect(FileManager.default.contentsEqual(atPath: existing.path, andPath: root.appending(path: "A1.jpg").path)) }
        }
    }
}
