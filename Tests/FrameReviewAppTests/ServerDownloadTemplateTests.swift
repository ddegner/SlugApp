import AppKit
@testable import FrameReviewCore
import Testing
@testable import FrameReviewApp

extension ServerSessionTests {
    @Test func downloadTemplatesUseCopyNamingAndTheOpenFoldersSlug() async throws {
        try await fixture { root, workspace, session, server in
            let preset = CopyPhotoPreset(name: "JPG for the desk", options: .init(
                destination: .sourceSubfolder, subfolderPattern: "{date}_{slug}_Desk",
                components: .jpegOnly, completion: .open))
            workspace.saved.copyPhotoPresets = [preset]
            let picker = ServerDownloadPicker(photos: server.tab.visible, includeCompanions: false,
                                              workspace: workspace, sourceName: "20261031_Night_Game",
                                              date: Date(timeIntervalSince1970: 3600),
                                              timeZone: try #require(TimeZone(secondsFromGMT: -28800)))
            let controls = picker.accessory()
            #expect(controls.fittingSize.width > 320 && controls.fittingSize.height > 96)
            #expect(picker.pattern.isDescendant(of: controls) && picker.openSheet.isDescendant(of: controls))
            let menu = try #require(picker.templates.menu)
            #expect(menu.item(withTitle: "{slug}_RAW")?.isEnabled == false)
            let number = menu.indexOfItem(withTitle: preset.name)
            try #require(number > 0)
            menu.performActionForItem(at: number)
            #expect(picker.components == .jpegOnly && !picker.includesSidecars)
            #expect(picker.slug.stringValue == "Night_Game")
            #expect(picker.openSheet.state == .on && picker.suggestedParent == nil)
            #expect(try picker.subfolder(in: root) == "19691231_Night_Game_Desk")
            #expect(picker.preview.stringValue.contains("19691231_Night_Game_Desk"))
            picker.slug.stringValue = "Final"
            #expect(try picker.subfolder(in: root) == "19691231_Final_Desk")
            #expect(workspace.saved.copyPhotoPresets == [preset])
            #expect(await session.downloads.isEmpty)
        }
    }

    @Test func downloadTemplatesRestoreFileChoicesAndOpenOnlyTheCompletedLocalSheet() async throws {
        try await fixture { root, workspace, session, server in
            let fm = FileManager.default
            let child = root.appendingPathComponent("Second day")
            try fm.createDirectory(at: child, withIntermediateDirectories: false)
            let source = root.appendingPathComponent("A0.jpg")
            let bytes = try Data(contentsOf: source)
            try bytes.write(to: child.appendingPathComponent("A0.jpg"))
            try Data("note".utf8).write(to: child.appendingPathComponent("A0.wav"))
            server.subfolderAction(for: []).perform()
            try await eventually { !server.loading && server.tab.visible.count == 2 }
            server.writable = false
            let ids = Set(server.tab.visible.map(\.id))
            server.tab.selection = ids
            let parent = root.deletingLastPathComponent().appendingPathComponent("Local")
            try fm.createDirectory(at: parent, withIntermediateDirectories: false)
            let destination = parent.appendingPathComponent("Photos Picks")
            server.downloadAction { picker in
                picker.pattern.stringValue = "{slug} Picks"
                picker.files.selectItem(withTitle: "Primary file (2)")
                picker.sidecars.state = .off
                picker.openSheet.state = .on
                picker.saveTemplate.state = .on
                return parent
            }.perform()
            try await eventually { !server.busy }
            #expect(server.message == nil)
            #expect(workspace.activeTab === server.tab && server.tab.selection == ids)
            let local = try #require(workspace.tabs.first { $0.lease.url.path == destination.path })
            #expect(local.includesSubfolders && !local.isRemote)
            #expect(try Data(contentsOf: destination.appending(path: "Second day/A0.jpg")) == bytes)
            #expect(try Data(contentsOf: destination.appending(path: "A0.jpg")) == bytes)
            #expect(!fm.fileExists(atPath: destination.appending(path: "Second day/A0.wav").path))
            #expect(server.includeCompanions && !server.writable)
            let saved = try #require(workspace.saved.downloadTemplates?.first)
            #expect(saved.primaryOnly && !saved.sidecars && saved.keepSubfolders == true)
            #expect(saved.options.slug == "" && saved.options.chosenFolderPath == parent.path)
            let data = try JSONEncoder().encode(workspace.saved)
            let decoded = try JSONDecoder().decode(SavedWorkspace.self, from: data)
            #expect(decoded.downloadTemplates == [saved])
            let picker = ServerDownloadPicker(photos: server.tab.visible, includeCompanions: true, hasSubfolders: true,
                                              workspace: workspace, sourceName: "Another")
            picker.apply(saved)
            #expect(picker.suggestedParent?.url.path == parent.path)
            #expect(picker.components == nil && !picker.includesSidecars)
            #expect(picker.subfolders.state == .on && picker.openSheet.state == .on)
            #expect(try picker.subfolder(in: parent) == "Another Picks")
            picker.openSheet.state = .off
            let replacement = picker.template(in: parent)
            workspace.rememberDownloadTemplate(replacement, parent: FolderLease(parent))
            #expect(workspace.saved.downloadTemplates == [replacement])
            workspace.removeDownloadTemplate(replacement)
            #expect(workspace.saved.downloadTemplates == nil && workspace.saved.copyPhotoPresets == nil)
            #expect(await session.saveCount == 0)
        }
    }

    @Test func downloadTemplatesRejectBadPatternsAndSymlinksAndCancelCleanly() async throws {
        try await fixture { root, workspace, session, server in
            let destination = root.deletingLastPathComponent()
            let fm = FileManager.default
            try fm.createSymbolicLink(at: destination.appendingPathComponent("Link"), withDestinationURL: root)
            server.tab.selection = Set(server.tab.visible.map(\.id))
            server.downloadAction { picker in
                picker.pattern.stringValue = "Cancelled"
                picker.saveTemplate.state = .on
                picker.openSheet.state = .on
                return nil
            }.perform()
            #expect(workspace.saved.downloadTemplates == nil && !server.busy)
            #expect(!fm.fileExists(atPath: destination.appendingPathComponent("Cancelled").path))
            for pattern in ["../New", ".", "{unknown}", "{sequence}", "bad{", "{slug}", "Link"] {
                server.message = nil
                server.downloadAction { picker in
                    picker.pattern.stringValue = pattern
                    picker.slug.stringValue = ""
                    picker.openSheet.state = .on
                    return destination
                }.perform()
                try await eventually { !server.busy }
                #expect(server.message != nil)
                #expect(workspace.tabs.isEmpty)
            }
            #expect(await session.downloads.isEmpty)
        }
    }

    @Test func downloadStopKeepsFinishedPhotosAndDoesNotOpenAnIncompleteSheet() async throws {
        try await fixture { root, workspace, session, server in
            let child = root.appendingPathComponent("Day")
            let fm = FileManager.default
            try fm.createDirectory(at: child, withIntermediateDirectories: false)
            try fm.copyItem(at: root.appendingPathComponent("A0.jpg"), to: child.appendingPathComponent("A0.jpg"))
            server.subfolderAction(for: []).perform()
            try await eventually { !server.loading && server.tab.visible.count == 2 }
            server.tab.selection = Set(server.tab.visible.map(\.id))
            let location = root.deletingLastPathComponent()
            await session.holdDownloads(true, after: 1)
            server.downloadAction { picker in
                picker.pattern.stringValue = "Partial"
                picker.openSheet.state = .on
                return location
            }.perform()
            try await eventually { server.downloadStatus?.progress?.completed == 1 }
            let status = try #require(server.downloadStatus)
            #expect(status.canStop && status.progress?.total == 2 && !server.canNavigate)
            workspace.stopJob(status)
            #expect(server.downloadStatus?.phase == .stopping)
            try await eventually { !server.busy }
            await session.holdDownloads(false)
            #expect(server.message?.contains("1 of 2") == true)
            #expect(server.downloadStatus == nil && server.canNavigate && workspace.tabs.isEmpty)
            let names = try fm.subpathsOfDirectory(atPath: location.appendingPathComponent("Partial").path)
            #expect(names.filter { $0.hasSuffix(".jpg") }.count == 1)
            #expect(!names.contains { $0.contains(".slug-") })
        }
    }

    @Test func downloadFolderReplacementDuringTransferRetiresOnlyOurTemporaryFile() async throws {
        try await fixture { root, _, _, server in
            let row = try #require(server.rows.values.first)
            let transfer = try #require(RemoteDownload(row, types: [.jpeg], primaryOnly: false))
            let folder = root.deletingLastPathComponent().appendingPathComponent("Local")
            let moved = root.deletingLastPathComponent().appendingPathComponent("Moved")
            let fm = FileManager.default
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
            let expected = try #require(IngestDirectorySnapshot(folder))
            let image = try Data(contentsOf: root.appendingPathComponent(row.name))
            let existing = Data("unrelated".utf8)
            do {
                _ = try await RemoteDownload.write([transfer], to: folder, expected: expected) { _ in
                    let name = try #require(try fm.contentsOfDirectory(atPath: folder.path).first)
                    try fm.moveItem(at: folder, to: moved)
                    try fm.createDirectory(at: folder, withIntermediateDirectories: false)
                    try existing.write(to: folder.appendingPathComponent(name))
                    return [.chunk(image, end: true)]
                }
                Issue.record("Saved through a replaced directory")
            } catch {
                #expect(error.localizedDescription.contains("folder changed"))
            }
            #expect(try fm.contentsOfDirectory(atPath: moved.path).isEmpty)
            let contents = try fm.contentsOfDirectory(atPath: folder.path)
            try #require(contents.count == 1 && contents[0].hasPrefix(".slug-"))
            #expect(try Data(contentsOf: folder.appendingPathComponent(contents[0])) == existing)
            await #expect(throws: RemoteError.self) {
                _ = try await RemoteDownload.write([transfer], to: folder, expected: expected) { _ in
                    Issue.record("Requested a stale destination")
                    return [.chunk(image, end: true)]
                }
            }
        }
    }

    @Test func downloadTemplatesRequireAChosenParentWhenTheSavedFolderIsUnavailable() async throws {
        try await fixture { root, workspace, session, server in
            let inaccessible = root.deletingLastPathComponent().appendingPathComponent("Unmounted")
            let chosen = root.deletingLastPathComponent().appendingPathComponent("Local")
            try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: false)
            let options = CopyPhotoOptions(destination: .chosenFolder, chosenFolderPath: inaccessible.path,
                                           subfolderPattern: "Selects", components: .jpegOnly)
            let saved = ServerDownloadTemplate(options: options, primaryOnly: false, sidecars: false, keepSubfolders: false)
            workspace.saved.downloadTemplates = [saved]
            server.tab.selection = Set(server.tab.visible.map(\.id))
            server.downloadAction { picker in
                picker.apply(saved)
                #expect(picker.templateWarning != nil)
                return chosen
            }.perform()
            #expect(server.message?.contains("unavailable") == true)
            #expect(await session.downloads.isEmpty)
            server.downloadAction { picker in
                picker.apply(saved)
                picker.useSelectedFolder()
                #expect(picker.templateWarning == nil && picker.components == .jpegOnly)
                return chosen
            }.perform()
            try await eventually { !server.busy }
            #expect(FileManager.default.fileExists(atPath: chosen.appending(path: "Selects/A0.jpg").path))
            #expect(!FileManager.default.fileExists(atPath: inaccessible.path))
            #expect(workspace.saved.downloadTemplates == [saved])
        }
    }

    @Test func downloadTemplatesCheckTheWholeNamedDestinationBeforeReceivingPhotos() async throws {
        try await fixture(count: 2) { root, workspace, session, server in
            let parent = root.deletingLastPathComponent()
            let folder = parent.appendingPathComponent("Selects")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let existing = folder.appendingPathComponent("A1.NEF")
            let original = Data("existing RAW".utf8)
            try original.write(to: existing)
            server.tab.selection = Set(server.tab.visible.map(\.id))
            server.downloadAction { picker in
                picker.pattern.stringValue = "Selects"
                picker.openSheet.state = .on
                picker.saveTemplate.state = .on
                return parent
            }.perform()
            try await eventually { !server.busy }
            #expect(server.message != nil)
            #expect(await session.downloads.isEmpty)
            #expect(workspace.tabs.isEmpty && workspace.saved.downloadTemplates == nil)
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["A1.NEF"])
            #expect(try Data(contentsOf: existing) == original)
        }
    }
}
