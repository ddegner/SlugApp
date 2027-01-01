import Foundation
import FrameReviewCore
import Testing
@testable import FrameReviewApp

struct ServerDownloadPresentationTests {
    @MainActor @Test func bothToolbarsDescribeTheirOwnDownloadTargets() throws {
        let workspace = testWorkspace()
        let local = ReviewTab(lease: FolderLease(testTemporaryDirectory))
        workspace.folderTabs.append(local)
        workspace.folderTabs.activate(local.id)
        let server = ServerReview(workspace: workspace)
        workspace.serverReview = server
        server.attach()
        defer { if workspace.serverReview === server { server.stop() } }
        let photos = ["A", "B", "C"].map { name in
            let file = RemoteFile(name: name + ".jpg", kind: .raster, revision: name, bytes: 10, modified: .distantPast)
            return RemotePhoto(id: name, files: [file], ambiguous: false)
        }
        server.display(RemoteFolder(path: [], children: [], photos: photos, revision: "one"))
        let tab = server.tab
        let buttons = [ReviewWindow.contactSheet, .preview].map {
            ReviewToolbarActionButton(workspace: workspace, action: .copyPhotos, window: $0)
        }
        for (index, button) in buttons.enumerated() {
            let (label, command) = button.presentation
            #expect(command.isEnabled == (index == 1))
            #expect(label.title == (index == 0 ? "Download Selected…" : "Download Photo…"))
            if index == 0 { #expect(label.help == "Select photos in this view.") }
            else { #expect(label.help?.contains("displayed photo") == true) }
        }
        tab.selection = Set(tab.captures.prefix(2).map(\.id))
        let inspected = try #require(tab.captures.last)
        tab.inspect(inspected.id, in: .preview)
        #expect(tab.previewFocused?.filename == "C.jpg")
        let shortcut = try #require(workspace.shortcutLibrary.binding(for: .copyPhotos))
        for (index, button) in buttons.enumerated() {
            let (label, command) = button.presentation
            #expect(command.isEnabled)
            #expect(label.title == command.title)
            #expect(label.systemImage == "arrow.down.circle")
            #expect(label.help?.contains(index == 0 ? "selected photos in this view" : "displayed photo") == true)
            #expect(label.help?.contains(shortcut.displayLabel) == true)
        }
        #expect(workspace.leaveSlugServer())
        for button in buttons {
            #expect(button.presentation.button.title == "Copy Photos")
            #expect(button.presentation.button.systemImage == "document.on.document")
        }
    }

    @Test func findCommandsKeepsTheCopyShortcutAndOffersOnlyRelevantControls() throws {
        let bindings = ShortcutPreset.builtIns[0].bindings
        let options = CommandSearch.OptionIndex()
        func search(_ text: String, remote: Bool) -> [CommandSearch.Result] {
            CommandSearch.results(for: text, among: ShortcutCommand.allCases,
                                  bindings: bindings, options: options, remote: remote)
        }
        let shortcut = try #require(bindings[.copyPhotos])
        let suggested = CommandSearch.results(for: "", among: [.copyPhotos], bindings: bindings, remote: true)
        #expect(suggested.first?.title == "Download Selected…")
        for query in ["download", "Download Selected…", "download originals", "copy photos", shortcut.displayLabel] {
            let match = try #require(search(query, remote: true).first)
            #expect(match.command == .copyPhotos)
            #expect(match.title == "Download Selected…")
            #expect(match.menuPath == "File → Download Selected…")
            #expect(match.symbol == "arrow.down.circle")
        }
        #expect(!search("files to copy", remote: true).contains { $0.choice == .option(.components) })
        #expect(search("files to copy", remote: false).first?.choice == .option(.components))
        #expect(search("copy photos", remote: false).first?.title == "Copy Photos…")
        #expect(!search("Download Selected", remote: false).contains { $0.command == .copyPhotos })
        #expect(search("download card", remote: false).first?.command == .ingest)
    }
}
