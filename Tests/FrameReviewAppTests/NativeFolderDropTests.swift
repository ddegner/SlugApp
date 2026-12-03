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
    @Test func previewDropHostAcceptsNativeFilePromises() async throws {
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
        host.frame = fixture.container.frame
        fixture.window.contentView = host
        host.layoutSubtreeIfNeeded()
        for _ in 0..<3 { await Task.yield(); host.host.layoutSubtreeIfNeeded() }
        let sender = FolderDraggingInfo(pasteboard: pasteboard, window: fixture.window)
        #expect(host.draggingEntered(sender) == .copy)
        // AppKit requires receipt itself to run inside a real dragging transaction.
        // The signed GUI probe covers publication; here the host validates the native promise boundary.
        #expect(host.prepareForDragOperation(sender))
        fixture.workspace.showTemplateEditor = true
        #expect(host.draggingUpdated(sender).isEmpty)
        withExtendedLifetime((provider, writer)) {}
    }

    @Test(arguments: [false, true], [false, true])
    func commandCanChangeWithoutMovingThePointerAndTheDropUsesTheLastProposal(move: Bool, filteredMask: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let sender = try fixture.sender()
        await fixture.layout()

        #expect(fixture.container.wantsPeriodicDraggingUpdates())
        #expect(fixture.container.draggingEntered(sender) == .copy)
        fixture.modifiers = .command
        if filteredMask { sender.draggingSourceOperationMask = .generic }
        let movingOperation: NSDragOperation = filteredMask ? .generic : .move
        #expect(fixture.container.draggingUpdated(sender) == movingOperation)
        #expect(fixture.container.draggingUpdated(sender) == movingOperation)
        fixture.modifiers = []
        if filteredMask { sender.draggingSourceOperationMask = .copy }
        #expect(fixture.container.draggingUpdated(sender) == .copy)
        if move {
            fixture.modifiers = .command
            if filteredMask { sender.draggingSourceOperationMask = .generic }
            #expect(fixture.container.draggingUpdated(sender) == movingOperation)
        }
        // Do not reinterpret a different modifier state after the last cursor proposal.
        fixture.modifiers = move ? [] : .command
        try #require(fixture.container.prepareForDragOperation(sender))
        try #require(fixture.container.performDragOperation(sender))
        await fixture.workspace.dropTransferTask?.value

        let moved = fixture.output.appending(path: fixture.source.lastPathComponent)
        if move {
            #expect(!FileManager.default.fileExists(atPath: fixture.source.path))
            #expect(try Data(contentsOf: moved.appending(path: "Keep.JPG")) == fixture.bytes)
            #expect(fixture.workspace.jobOutcomes.contains { $0.headline == "Folders Moved" })
        } else {
            #expect(try Data(contentsOf: fixture.source.appending(path: "Keep.JPG")) == fixture.bytes)
            #expect(!FileManager.default.fileExists(atPath: moved.path))
            #expect(fixture.workspace.activeTab?.lease.url == fixture.source)
        }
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

    @Test func lateDestinationReplacementCannotCommitTheDisplayedMove() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let sender = try fixture.sender()
        fixture.modifiers = .command
        await fixture.layout()
        #expect(fixture.container.draggingEntered(sender) == .move)
        try FileManager.default.moveItem(at: fixture.output, to: fixture.root.appending(path: "Parked"))
        try FileManager.default.createDirectory(at: fixture.output, withIntermediateDirectories: false)
        #expect(!fixture.container.performDragOperation(sender))
        #expect(try Data(contentsOf: fixture.source.appending(path: "Keep.JPG")) == fixture.bytes)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.output.path).isEmpty)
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
        try await workspace.awaitMetadataForDelivery(tab.captures)
        let original = try #require(tab.captures.first)
        tab.selection = [original.id]
        tab.focus = original.id
        workspace.marksStore.setLocalMark(LocalMark(picked: true), for: original.id)
        #expect(workspace.canAcceptFolderMove)
        let plan = try FileOperations.previewReviewFolderMove(fixture.source, into: fixture.output)
        let canonicalSource = workspace.reviewDirectory(for: plan.source)
        let sourcePrefix = PhotoLibrary.captureID(for: canonicalSource.appendingPathComponent("identifier-placeholder.jpg"),
                                                  caseSensitive: PhotoLibrary.caseSensitiveNames(at: canonicalSource))
            .dropLast("/identifier-placeholder".count)
        #expect(original.id.hasPrefix(String(sourcePrefix) + "/"))
        #expect(workspace.folderMoveBlock([plan]) == nil)
        let drop = try #require(workspace.previewFolderDrop([fixture.source], into: fixture.output))
        try #require(workspace.moveDroppedFolders(drop))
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
        #expect(fixture.container.draggingEntered(sender) == .copy)
        fixture.workspace.showTemplateEditor = true
        #expect(!fixture.container.performDragOperation(sender))
        fixture.workspace.showTemplateEditor = false
        #expect(fixture.container.draggingEntered(sender) == .copy)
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
            root = FileManager.default.temporaryDirectory.appending(path: "FrameReview-FolderDrag-\(UUID())", directoryHint: .isDirectory)
            source = root.appending(path: "Source", directoryHint: .isDirectory)
            output = root.appending(path: "Destination", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
            try bytes.write(to: source.appending(path: "Keep.JPG"))
            try Data([7, 8, 9]).write(to: source.appending(path: "Notes.txt"))
            domain = "FrameReview.NativeFolderDrop.\(UUID())"
            defaults = try #require(UserDefaults(suiteName: domain))
            workspace = testWorkspace(supportDirectory: root.appending(path: "Support"), folderAccess: FolderAccess(defaults: defaults))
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

        func sender() throws -> FolderDraggingInfo {
            let pasteboard = NSPasteboard.withUniqueName()
            try #require(pasteboard.writeObjects([source as NSURL]))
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
private final class FolderDraggingInfo: NSObject, NSDraggingInfo {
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
