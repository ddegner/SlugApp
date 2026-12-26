import AppKit
import Foundation
import Testing
@testable import FrameReviewApp

@MainActor
struct FolderBrowserChromeTests {
    @Test func folderHistoryBindingsStartUnassignedAndRemainAvailableWhileEditing() throws {
        try withFixture { folder, _ in
            let library = ShortcutLibrary(fileURL: folder.appending(path: "Shortcuts.json"))
            for preset in library.presets {
                #expect(preset.bindings[.folderBack] == nil)
                #expect(preset.bindings[.folderForward] == nil)
                #expect(preset.bindings[.saveAndPrevious] == ShortcutChord(key: "[", modifiers: .command))
                #expect(preset.bindings[.saveAndNext] == ShortcutChord(key: "]", modifiers: .command))
            }
            let custom = try library.duplicatePreset(ShortcutPreset.defaultID, name: "Folder navigation")
            let back = ShortcutChord(key: "b", modifiers: [.command, .option])
            let forward = ShortcutChord(key: "f", modifiers: [.command, .option])
            try library.setBinding(back, for: .folderBack, in: custom.id)
            try library.setBinding(forward, for: .folderForward, in: custom.id)
            try library.selectPreset(custom.id)
            #expect(ShortcutCommand.matching(back, in: .metadata, bindings: library.activePreset.bindings) == .folderBack)
            #expect(ShortcutCommand.matching(forward, in: .metadata, bindings: library.activePreset.bindings) == .folderForward)
            #expect(ShortcutCommand.folderBack.usesNativeShortcut(back))
            #expect(ShortcutCommand.folderForward.usesNativeShortcut(forward))
            #expect(throws: ShortcutLibraryError.requiresCommandOrControl(.folderBack)) {
                try library.setBinding(ShortcutChord(key: "b"), for: .folderBack, in: custom.id)
            }
            let imported = try library.importPreset(library.exportPreset(custom.id))
            #expect(imported.bindings[.folderBack] == back)
            #expect(imported.bindings[.folderForward] == forward)
        }
    }

    @Test func importingAPreHistoryShortcutSetPreservesCustomAndClearedBindings() throws {
        try withFixture { folder, _ in
            let library = ShortcutLibrary(fileURL: folder.appending(path: "Shortcuts.json"))
            let custom = try library.duplicatePreset(ShortcutPreset.defaultID, name: "Earlier set")
            try library.setBinding(nil, for: .saveAndPrevious, in: custom.id)
            try library.setBinding(ShortcutChord(key: "k", modifiers: [.command, .option]),
                                   for: .findByFilename, in: custom.id)
            var document = try #require(JSONSerialization.jsonObject(with: library.exportPreset(custom.id)) as? [String: Any])
            let commands = try #require(document["commands"] as? [[String: Any]])
            document["commands"] = commands.filter {
                ![ShortcutCommand.folderBack.rawValue, ShortcutCommand.folderForward.rawValue]
                    .contains($0["command"] as? String ?? "")
            }
            let imported = try library.importPreset(JSONSerialization.data(withJSONObject: document))
            #expect(imported.bindings == library.presets.first { $0.id == custom.id }?.bindings)
            #expect(imported.bindings[.saveAndPrevious] == nil)
            #expect(imported.bindings[.folderBack] == nil)
            #expect(imported.bindings[.folderForward] == nil)

            document["commands"] = (document["commands"] as? [[String: Any]])?.filter {
                $0["command"] as? String != ShortcutCommand.recheckFolder.rawValue
            }
            #expect(throws: ShortcutLibraryError.incompleteSet) {
                try library.importPreset(JSONSerialization.data(withJSONObject: document))
            }
        }
    }

    @Test func folderHistoryCommandAvailabilityTracksHistoryAndModalStateInBothWindows() throws {
        _ = NSApplication.shared
        try withFixture { folder, defaults in
            let workspace = testWorkspace(supportDirectory: folder.appending(path: "Support"), defaults: defaults)
            let first = FolderBrowserLocation(reference: FolderReference(path: folder.appending(path: "First").path, bookmark: nil))
            let second = FolderBrowserLocation(reference: FolderReference(path: folder.appending(path: "Second").path, bookmark: nil))
            for mode in [ReviewMode.grid, .preview] {
                #expect(!workspace.reviewCommandAction(.folderBack, surfaceMode: mode).isEnabled)
                #expect(!workspace.reviewCommandAction(.folderForward, surfaceMode: mode).isEnabled)
            }
            workspace.browser.commit(first, origin: .external)
            workspace.browser.commit(second, origin: .external)
            for mode in [ReviewMode.grid, .preview] {
                #expect(workspace.reviewCommandAction(.folderBack, surfaceMode: mode).isEnabled)
                #expect(!workspace.reviewCommandAction(.folderForward, surfaceMode: mode).isEnabled)
            }
            workspace.browser.commit(first, origin: .history, history: .back)
            for mode in [ReviewMode.grid, .preview] {
                #expect(!workspace.reviewCommandAction(.folderBack, surfaceMode: mode).isEnabled)
                #expect(workspace.reviewCommandAction(.folderForward, surfaceMode: mode).isEnabled)
            }
            workspace.folderRenameInProgress = true
            for mode in [ReviewMode.grid, .preview] {
                #expect(!workspace.reviewCommandAction(.folderBack, surfaceMode: mode).isEnabled)
                #expect(!workspace.reviewCommandAction(.folderForward, surfaceMode: mode).isEnabled)
            }
            workspace.folderRenameInProgress = false
            workspace.browser.clear()
            #expect(!workspace.reviewCommandAction(.folderForward, surfaceMode: .grid).isEnabled)
        }
    }

    @Test func pathAncestorsRemainUnambiguousForRepeatedNamesAndUnicode() {
        let folder = URL(filePath: "/Volumes/Card/Shoots/Shoots/東京 selects", directoryHint: .isDirectory)
        let components = FolderPathComponent.ancestors(of: folder)
        #expect(components.map(\.title) == ["Volumes", "Card", "Shoots", "Shoots", "東京 selects"])
        #expect(Set(components.map(\.id)).count == components.count)
        #expect(components[2].url.path == "/Volumes/Card/Shoots")
        #expect(components[3].url.path == "/Volumes/Card/Shoots/Shoots")
        #expect(components.last?.url == folder.standardizedFileURL)
        #expect(FolderPathComponent.ancestors(of: URL(filePath: "/Volumes")).map(\.title) == ["Volumes"])
        #expect(FolderPathComponent.ancestors(of: URL(filePath: "/")) == [FolderPathComponent(url: URL(filePath: "/"), title: "/")])
    }

    private func withFixture(_ operation: (URL, UserDefaults) throws -> Void) throws {
        let folder = URL(filePath: "/private/tmp", directoryHint: .isDirectory)
            .appending(path: "FrameReview-FolderChrome-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let domain = "FrameReview.FolderChrome.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: folder)
        }
        try operation(folder, defaults)
    }
}
