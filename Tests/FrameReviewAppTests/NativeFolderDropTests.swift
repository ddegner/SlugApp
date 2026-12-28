import AppKit
import Foundation
import FrameReviewCore
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import FrameReviewApp

@MainActor
@Suite(.serialized)
struct NativeFolderDropTests {
    @Test func dropTargetStaysInsideItsBounds() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        fixture.host.rootView = AnyView(HStack(spacing: 0) {
            Color.clear
            Color.clear.frame(width: 160)
                .reviewPhotoDrop(workspace: fixture.workspace, into: fixture.output)
        })
        let sender = try fixture.sender(urls: [fixture.source.appending(path: "Keep.JPG")])
        fixture.modifiers = .option
        await fixture.layout()

        sender.draggingLocation.x = 80
        #expect(fixture.container.draggingEntered(sender).isEmpty)
        sender.draggingLocation.x = 240
        #expect(fixture.container.draggingUpdated(sender) == .copy)
    }

    @Test(arguments: [false, true])
    func previewDropHostAcceptsNativeFilePromises(option: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let image = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 24, pixelsHigh: 16,
            bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        image.bitmapData?.initialize(repeating: 128, count: image.bytesPerRow * image.pixelsHigh)
        let bytes = try #require(image.representation(using: .jpeg, properties: [:]))
        let writer = PhotoPromiseWriter(bytes: bytes)
        let provider = NSFilePromiseProvider(fileType: UTType.jpeg.identifier, delegate: writer)
        let pasteboard = NSPasteboard.withUniqueName()
        try #require(pasteboard.writeObjects([provider]))
        let drop = ReviewPhotoDropHost {
            Color.clear.reviewPhotoDrop(workspace: fixture.workspace, into: fixture.output)
        }
        let host = drop.makeHost()
        host.currentModifierFlags = fixture.container.currentModifierFlags
        fixture.modifiers = option ? .option : []
        host.frame = fixture.container.frame
        fixture.window.contentView = host
        host.layoutSubtreeIfNeeded()
        for _ in 0..<3 { await Task.yield(); host.host.layoutSubtreeIfNeeded() }
        let sender = FolderDraggingInfo(pasteboard: pasteboard, window: fixture.window)
        #expect(host.draggingEntered(sender) == .copy)
        // AppKit requires receipt itself to run inside a real dragging transaction.
        // The signed GUI probe covers publication; here the host validates the native promise boundary.
        #expect(host.prepareForDragOperation(sender))
        fixture.modifiers = .command
        #expect(host.draggingUpdated(sender).isEmpty)
        fixture.modifiers = []
        #expect(host.draggingUpdated(sender) == .copy)
        fixture.workspace.folderRenameInProgress = true
        #expect(host.draggingUpdated(sender).isEmpty)
        withExtendedLifetime((provider, writer)) {}
    }

    @Test(arguments: [false, true], [false, true])
    func optionCanChangeWithoutMovingThePointerAndTheDropUsesTheLastProposal(copy: Bool, filteredMask: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let sender = try fixture.sender()
        await fixture.layout()

        #expect(fixture.container.wantsPeriodicDraggingUpdates())
        #expect(fixture.container.draggingEntered(sender) == .move)
        fixture.modifiers = .option
        if filteredMask { sender.draggingSourceOperationMask = .copy }
        #expect(fixture.container.draggingUpdated(sender) == .copy)
        #expect(fixture.container.draggingUpdated(sender) == .copy)
        fixture.modifiers = []
        if filteredMask { sender.draggingSourceOperationMask = [.copy, .move] }
        #expect(fixture.container.draggingUpdated(sender) == .move)
        if copy {
            fixture.modifiers = .option
            if filteredMask { sender.draggingSourceOperationMask = .copy }
            #expect(fixture.container.draggingUpdated(sender) == .copy)
        }
        // The operation follows the cursor proposal displayed at release.
        fixture.modifiers = copy ? [] : .option
        try #require(fixture.container.prepareForDragOperation(sender))
        try #require(fixture.container.performDragOperation(sender))
        await fixture.workspace.dropTransferTask?.value

        let transferred = fixture.output.appending(path: fixture.source.lastPathComponent)
        #expect(FileManager.default.fileExists(atPath: fixture.source.path) == copy)
        #expect(try Data(contentsOf: transferred.appending(path: "Keep.JPG")) == fixture.bytes)
        #expect(try Data(contentsOf: transferred.appending(path: "Notes.txt")) == Data([7, 8, 9]))
        #expect(fixture.workspace.jobOutcomes.contains { $0.headline == (copy ? "Folders Copied" : "Folders Moved") })
    }

    @Test func commandHeldAtEntryAndAnExternalGenericMaskCanMove() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let sender = try fixture.sender()
        sender.draggingSourceOperationMask = .generic
        fixture.modifiers = .command
        await fixture.layout()
        #expect(fixture.container.draggingEntered(sender) == .generic)
        try #require(fixture.container.performDragOperation(sender))
        await fixture.workspace.dropTransferTask?.value
        #expect(!FileManager.default.fileExists(atPath: fixture.source.path))
        #expect(try Data(contentsOf: fixture.output.appending(path: "Source/Keep.JPG")) == fixture.bytes)
    }

    @Test func copyOnlySourceRejectsCommandAndRecoversOnRelease() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let sender = try fixture.sender()
        sender.draggingSourceOperationMask = .copy
        await fixture.layout()
        #expect(fixture.container.draggingEntered(sender) == .copy)
        fixture.modifiers = .command
        #expect(fixture.container.draggingUpdated(sender).isEmpty)
        #expect(!fixture.container.prepareForDragOperation(sender))
        #expect(!fixture.container.performDragOperation(sender))
        fixture.modifiers = []
        #expect(fixture.container.draggingUpdated(sender) == .copy)
        #expect(FileManager.default.fileExists(atPath: fixture.source.path))
    }

    @Test(arguments: [false, true])
    func lateDestinationReplacementCannotCommitTheDisplayedFolderTransfer(copy: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let sender = try fixture.sender()
        fixture.modifiers = copy ? .option : []
        await fixture.layout()
        #expect(fixture.container.draggingEntered(sender) == (copy ? .copy : .move))
        try FileManager.default.moveItem(at: fixture.output, to: fixture.root.appending(path: "Parked"))
        try FileManager.default.createDirectory(at: fixture.output, withIntermediateDirectories: false)
        #expect(!fixture.container.performDragOperation(sender))
        #expect(try Data(contentsOf: fixture.source.appending(path: "Keep.JPG")) == fixture.bytes)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.output.path).isEmpty)
    }

    @Test func fileDragPolicyUsesVolumeAndExplicitModifiers() {
        func action(_ modifiers: NSEvent.ModifierFlags, sameVolume: Bool, offered: NSDragOperation = [.copy, .move],
                    hasOriginals: Bool = true) -> FileTransferAction? {
            ReviewFileDrag.transfer(offered: offered, modifiers: modifiers, sameVolume: sameVolume, hasOriginals: hasOriginals)?.action
        }
        #expect(action([], sameVolume: true) == .move)
        #expect(action([], sameVolume: false) == .copy)
        #expect(action(.option, sameVolume: true) == .copy)
        #expect(action(.command, sameVolume: false) == .move)
        #expect(action(.command, sameVolume: false, offered: .generic) == .move)
        #expect(action([.command, .option], sameVolume: true) == nil)
        #expect(action([], sameVolume: true, hasOriginals: false) == .copy)
        #expect(action(.command, sameVolume: true, offered: .copy) == nil)
    }

    @Test(arguments: [false, true], [false, true])
    func photoDropsUseTheSameOperationOnFolderRowsAndTheContactSheet(onContactSheet: Bool, copy: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let stem = "FrameReviewPhotoDrag-\(UUID())"
        let originals = ["JPG", "xmp"].map { fixture.source.appending(path: "\(stem).\($0)") }
        defer {
            if let trash = try? FileManager.default.url(for: .trashDirectory, in: .userDomainMask, appropriateFor: fixture.source, create: false),
               let files = try? FileManager.default.contentsOfDirectory(at: trash, includingPropertiesForKeys: nil) {
                for file in files where file.lastPathComponent.hasPrefix(stem) { try? FileManager.default.removeItem(at: file) }
            }
        }
        for (index, original) in originals.enumerated() { try Data([UInt8(index + 1)]).write(to: original) }
        if onContactSheet {
            fixture.host.rootView = AnyView(Color.clear.reviewPhotoDrop(workspace: fixture.workspace, into: fixture.output, opensFolders: true))
        }
        let sender = try fixture.sender(urls: originals)
        fixture.modifiers = copy ? .option : []
        await fixture.layout()
        #expect(fixture.container.draggingEntered(sender) == (copy ? .copy : .move))
        try #require(fixture.container.performDragOperation(sender))
        await fixture.workspace.dropTransferTask?.value
        for (index, original) in originals.enumerated() {
            let output = fixture.output.appending(path: original.lastPathComponent)
            #expect(try Data(contentsOf: output) == Data([UInt8(index + 1)]))
            #expect(FileManager.default.fileExists(atPath: original.path) == copy)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_BACKUP_VOLUME"] != nil),
          arguments: [false, true])
    func crossVolumeFileDropCopiesByDefaultAndMovesWithCommand(move: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let path = try #require(ProcessInfo.processInfo.environment["FRAME_REVIEW_TEST_BACKUP_VOLUME"])
        let parent = URL(filePath: path, directoryHint: .isDirectory).appending(path: UUID().uuidString)
        let manager = FileManager.default
        try manager.createDirectory(at: parent, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: parent) }
        let source = parent.appending(path: "Notes.txt")
        let output = fixture.output.appending(path: source.lastPathComponent)
        try fixture.bytes.write(to: source)
        fixture.host.rootView = AnyView(Color.clear.reviewPhotoDrop(
            workspace: fixture.workspace, into: fixture.output, opensFolders: true))
        let sender = try fixture.sender(urls: [source])
        fixture.modifiers = move ? .command : []
        await fixture.layout()
        try #require(fixture.container.draggingEntered(sender) == (move ? .move : .copy))
        try #require(fixture.container.performDragOperation(sender))
        await fixture.workspace.dropTransferTask?.value
        #expect(try Data(contentsOf: output) == fixture.bytes)
        #expect(manager.fileExists(atPath: source.path) == !move)
        fixture.workspace.runReviewHistory(.undo)
        await fixture.workspace.reviewUndoTask?.value
        #expect(try Data(contentsOf: source) == fixture.bytes)
        #expect(!manager.fileExists(atPath: output.path))
    }

    @Test func moveRelocatesOpenTabsFavoritesAndReviewMarks() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let workspace = fixture.workspace
        workspace.access.remember(FolderLease(fixture.source), asRecent: true)
        workspace.setFolderFavorite(true, at: fixture.source)
        workspace.addTab(FolderLease(fixture.source))
        let tab = try #require(workspace.activeTab)
        await tab.scanTask?.value
        workspace.refreshHistory()
        await workspace.historyTask?.value
        try await workspace.flushMetadataAutosaves(for: tab.captures)
        let original = try #require(tab.captures.first)
        tab.selection = [original.id]
        tab.focus = original.id
        workspace.marksStore.setLocalMark(LocalMark(picked: true), for: original.id)
        #expect(workspace.canAcceptFolderTransfer)
        let plan = try FileOperations.previewReviewFolderMove(fixture.source, into: fixture.output)
        let canonicalSource = workspace.reviewDirectory(for: plan.source)
        let sourcePrefix = PhotoLibrary.captureID(for: canonicalSource.appendingPathComponent("identifier-placeholder.jpg"),
                                                  caseSensitive: PhotoLibrary.caseSensitiveNames(at: canonicalSource))
            .dropLast("/identifier-placeholder".count)
        #expect(original.id.hasPrefix(String(sourcePrefix) + "/"))
        let drop = try #require(workspace.previewFolderDrop([fixture.source], into: fixture.output))
        try #require(workspace.transferDroppedFolders(drop))
        await workspace.dropTransferTask?.value
        await tab.scanTask?.value
        await tab.scanTask?.value
        let moved = fixture.output.appending(path: "Source", directoryHint: .isDirectory).resolvingSymlinksInPath()
        #expect(workspace.activeTab === tab)
        #expect(tab.lease.url == moved)
        #expect(workspace.favorites.map(\.path) == [moved.path])
        #expect(workspace.recents.map(\.path).contains(moved.path))
        #expect(!workspace.recents.map(\.path).contains(fixture.source.path))
        let capture = try #require(tab.captures.first)
        #expect(tab.selection == [capture.id])
        #expect(tab.focus == capture.id)
        #expect(workspace.marksStore.localSnapshot[capture.id]?.picked == true)
        #expect(workspace.marksStore.localSnapshot[original.id] == nil)
    }

    @Test func modalOrChangedPasteboardCannotReuseAnEarlierProposal() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let sender = try fixture.sender()
        await fixture.layout()
        #expect(fixture.container.draggingEntered(sender) == .move)
        fixture.workspace.folderRenameInProgress = true
        #expect(!fixture.container.performDragOperation(sender))
        fixture.workspace.folderRenameInProgress = false
        #expect(fixture.container.draggingEntered(sender) == .move)
        sender.draggingPasteboard.clearContents()
        #expect(!fixture.container.performDragOperation(sender))
        #expect(fixture.workspace.tabs.isEmpty)
    }

    @MainActor private final class Fixture {
        let root: URL
        let source: URL
        let output: URL
        let bytes = Data("Keep the complete folder, including non-photo files".utf8)
        let workspace: Workspace
        let defaults: UserDefaults
        let domain: String
        let container = ReviewPhotoDropContainer(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        let window: NSWindow
        let host: NSHostingView<AnyView>
        var modifiers: NSEvent.ModifierFlags = []

        init() throws {
            _ = NSApplication.shared
            root = testTemporaryDirectory.appending(path: "FrameReview-FolderDrag-\(UUID())", directoryHint: .isDirectory)
            source = root.appending(path: "Source", directoryHint: .isDirectory)
            output = root.appending(path: "Destination", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
            try bytes.write(to: source.appending(path: "Keep.JPG"))
            try Data([7, 8, 9]).write(to: source.appending(path: "Notes.txt"))
            domain = testDefaultsDomain("FrameReview.NativeFolderDrop.\(UUID())")
            defaults = try #require(UserDefaults(suiteName: domain))
            let access = FolderAccess(defaults: defaults)
            _ = access.authorize(root)
            workspace = testWorkspace(supportDirectory: root.appending(path: "Support"), folderAccess: access)
            host = NSHostingView(rootView: AnyView(Color.clear.reviewPhotoDrop(workspace: workspace, into: output)))
            window = NSWindow(contentRect: container.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = container
            host.frame = container.bounds
            container.addSubview(host)
            container.currentModifierFlags = { [weak self] in self?.modifiers ?? [] }
        }

        func layout() async {
            workspace.refreshHistory()
            await workspace.historyTask?.value
            for _ in 0..<3 {
                host.layoutSubtreeIfNeeded()
                await Task.yield()
            }
        }

        func sender(urls: [URL]? = nil) throws -> FolderDraggingInfo {
            let pasteboard = NSPasteboard.withUniqueName()
            try #require(pasteboard.writeObjects((urls ?? [source]).map { $0 as NSURL }))
            return FolderDraggingInfo(pasteboard: pasteboard, window: window)
        }

        func remove() {
            for tab in workspace.tabs { workspace.close(tab) }
            window.close()
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: root)
        }
    }
}

@MainActor
final class FolderDraggingInfo: NSObject, NSDraggingInfo {
    let draggingPasteboard: NSPasteboard
    var draggingDestinationWindow: NSWindow?
    var draggingSourceOperationMask: NSDragOperation = [.copy, .move]
    var draggingLocation = NSPoint(x: 160, y: 120)
    var draggedImageLocation: NSPoint { draggingLocation }
    nonisolated var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber = 1
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }

    init(pasteboard: NSPasteboard, window: NSWindow) {
        draggingPasteboard = pasteboard
        draggingDestinationWindow = window
    }

    isolated deinit { draggingPasteboard.releaseGlobally() }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    nonisolated override func namesOfPromisedFilesDropped(atDestination dropDestination: URL) -> [String]? { nil }
    func resetSpringLoading() {}
    func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions, for view: NSView?,
                                classes classArray: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
}

private final class PhotoPromiseWriter: NSObject, NSFilePromiseProviderDelegate, @unchecked Sendable {
    let bytes: Data
    init(bytes: Data) { self.bytes = bytes }
    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        "Promised.JPG"
    }
    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, writePromiseTo url: URL,
                             completionHandler: @escaping ((any Error)?) -> Void) {
        do { try bytes.write(to: url, options: .withoutOverwriting); completionHandler(nil) }
        catch { completionHandler(error) }
    }
}
