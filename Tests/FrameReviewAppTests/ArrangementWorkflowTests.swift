import AppKit
import Foundation
import FrameReviewCore
import Testing
@testable import FrameReviewApp

@MainActor
struct ArrangementWorkflowTests {
    @Test func filteredReverseMovePreservesHiddenOrderAndPersistsAcrossRelaunch() async throws {
        let fixture = try makeFixture(names: ["A", "B", "C", "D", "E", "F"])
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let workspace = testWorkspace(supportDirectory: fixture.support)
        let visibleNames = Set(["A.jpg", "C.jpg", "E.jpg", "F.jpg"])
        for try await batch in PhotoLibrary.scan(fixture.photos) where batch.isComplete {
            for capture in batch.captures {
                let matches = visibleNames.contains(capture.filename)
                let snapshot = try await workspace.metadata.read(capture.sidecar)
                _ = try await workspace.metadata.apply(
                    XMPPatch(rating: .set(matches ? 2 : 1), label: matches ? .unchanged : .set("Blue")),
                    to: capture.sidecar, expected: snapshot.version, sourceFiles: [capture.primary]
                )
            }
        }
        let originals = try contents(of: fixture.photos)
        workspace.addTab(FolderLease(fixture.photos))
        let tab = try #require(workspace.activeTab)
        await settle(tab)
        #expect(workspace.canMakeArrangement(in: tab))
        workspace.makeArrangement(in: tab)
        #expect(tab.sort == .arrangement)

        workspace.applyReviewFilter(.rating(2), isolate: true)
        workspace.applyReviewFilter(.label(.none), isolate: true)
        await tab.allRatingsTask?.value
        #expect(names(tab) == ["A.jpg", "C.jpg", "E.jpg", "F.jpg"])
        tab.reverse = true
        workspace.changeFilters()
        #expect(names(tab) == ["F.jpg", "E.jpg", "C.jpg", "A.jpg"])
        let captures = Dictionary(uniqueKeysWithValues: tab.captures.map { ($0.filename, $0.id) })
        let a = try #require(captures["A.jpg"])
        let c = try #require(captures["C.jpg"])
        let d = try #require(captures["D.jpg"])
        tab.selection = [a, c]
        tab.focus = c
        tab.reference = d

        #expect(workspace.moveArrangement([a, c], to: 0, in: tab))
        #expect(names(tab) == ["C.jpg", "A.jpg", "F.jpg", "E.jpg"])
        #expect(tab.selection == [a, c])
        #expect(tab.focus == c)
        #expect(tab.reference == d)
        workspace.clearReviewFilters(in: tab)
        #expect(names(tab) == ["C.jpg", "A.jpg", "F.jpg", "E.jpg", "D.jpg", "B.jpg"])
        tab.reverse = false
        workspace.changeFilters()
        let canonical = ["B.jpg", "D.jpg", "E.jpg", "F.jpg", "A.jpg", "C.jpg"]
        #expect(names(tab) == canonical)
        if let flush = workspace.flushPendingSaves() { #expect(await flush.value) }
        workspace.close(tab)

        let reopened = testWorkspace(supportDirectory: fixture.support)
        reopened.addTab(FolderLease(fixture.photos))
        let restored = try #require(reopened.activeTab)
        defer { reopened.close(restored) }
        await settle(restored)
        #expect(restored.sort == .arrangement)
        #expect(names(restored) == canonical)
        #expect(restored.focused?.filename == "C.jpg")
        #expect(try contents(of: fixture.photos) == originals)
    }

    @Test func undoAndRedoRestoreManualOrderAndPreserveSelection() async throws {
        let fixture = try makeFixture(names: ["A", "B", "C"])
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let workspace = testWorkspace(supportDirectory: fixture.support)
        workspace.addTab(FolderLease(fixture.photos))
        let tab = try #require(workspace.activeTab)
        defer { workspace.close(tab) }
        await settle(tab)
        workspace.makeArrangement(in: tab)
        let c = try #require(tab.captures.first { $0.filename == "C.jpg" })
        tab.focus = c.id
        tab.selection = [c.id]
        #expect(workspace.moveArrangement([c.id], to: 0, in: tab))
        #expect(names(tab) == ["C.jpg", "A.jpg", "B.jpg"])
        workspace.runReviewHistory(.undo)
        await workspace.reviewUndoTask?.value
        #expect(names(tab) == ["A.jpg", "B.jpg", "C.jpg"])
        #expect(tab.focus == c.id && tab.selection == [c.id])
        workspace.runReviewHistory(.redo)
        await workspace.reviewUndoTask?.value
        #expect(names(tab) == ["C.jpg", "A.jpg", "B.jpg"])
        let folder = try #require(tab.arrangementFolderIdentity)
        let stored = try await workspace.arrangementStore.load(for: folder)
        #expect(stored == tab.arrangement)
    }

    @Test func realFileRenameAndReturnKeepTheSlotWhileNewAndReplacedFilesAppend() async throws {
        let fixture = try makeFixture(names: ["A", "B", "C"])
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let workspace = testWorkspace(supportDirectory: fixture.support)
        workspace.addTab(FolderLease(fixture.photos))
        let tab = try #require(workspace.activeTab)
        defer { workspace.close(tab) }
        await settle(tab)
        workspace.makeArrangement(in: tab)
        let c = try #require(tab.captures.first { $0.filename == "C.jpg" })
        let identity = try #require(c.primary.physicalIdentity)
        #expect(workspace.moveArrangement([c.id], to: 0, in: tab))
        #expect(names(tab) == ["C.jpg", "A.jpg", "B.jpg"])

        let renamed = fixture.photos.appending(path: "Z.jpg")
        try FileManager.default.moveItem(at: c.primary.url, to: renamed)
        workspace.refresh()
        await settle(tab)
        #expect(names(tab) == ["Z.jpg", "A.jpg", "B.jpg"])
        #expect(tab.visible.first?.primary.physicalIdentity == identity)

        let raw = fixture.photos.appending(path: "Z.arw")
        try Data([3]).write(to: raw)
        workspace.refresh()
        await settle(tab)
        #expect(names(tab) == ["Z.arw", "A.jpg", "B.jpg"])
        #expect(tab.visible.first?.raster?.physicalIdentity == identity)
        try FileManager.default.removeItem(at: raw)

        let outside = fixture.root.appending(path: "Holding.jpg")
        try FileManager.default.moveItem(at: renamed, to: outside)
        try Data([4]).write(to: fixture.photos.appending(path: "0.jpg"))
        workspace.refresh()
        await settle(tab)
        #expect(names(tab) == ["A.jpg", "B.jpg", "0.jpg"])

        let returned = fixture.photos.appending(path: "Y.jpg")
        try FileManager.default.moveItem(at: outside, to: returned)
        workspace.refresh()
        await settle(tab)
        #expect(names(tab) == ["Y.jpg", "A.jpg", "B.jpg", "0.jpg"])
        #expect(tab.visible.first?.primary.physicalIdentity == identity)

        try Data([5, 6]).write(to: returned, options: .atomic)
        workspace.refresh()
        await settle(tab)
        #expect(names(tab) == ["A.jpg", "B.jpg", "0.jpg", "Y.jpg"])
        #expect(tab.visible.last?.primary.physicalIdentity != identity)
    }

    @Test func firstArrangementUsesFilenameOrderAndMakeArrangementUsesTheCurrentOrder() async throws {
        let fixture = try makeFixture(names: ["10", "2", "1"])
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let workspace = testWorkspace(supportDirectory: fixture.support)
        workspace.addTab(FolderLease(fixture.photos))
        let tab = try #require(workspace.activeTab)
        defer { workspace.close(tab) }
        await settle(tab)
        tab.sort = .arrangement
        workspace.changeFilters()
        await settle(tab)
        #expect(names(tab) == ["1.jpg", "2.jpg", "10.jpg"])
        tab.sort = .filename
        tab.reverse = true
        workspace.changeFilters()
        workspace.makeArrangement(in: tab)
        #expect(!tab.reverse)
        #expect(names(tab) == ["10.jpg", "2.jpg", "1.jpg"])
    }

    @Test func contactSheetReordersOnPointerReleaseWithoutANativeDragSession() async throws {
        let fixture = try makeFixture(names: ["A", "B", "C"])
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let workspace = testWorkspace(supportDirectory: fixture.support)
        workspace.addTab(FolderLease(fixture.photos))
        let tab = try #require(workspace.activeTab)
        defer { workspace.close(tab) }
        await settle(tab)
        workspace.makeArrangement(in: tab)
        let source = try #require(tab.visible.first)

        let controller = GridController(workspace: workspace, tab: tab)
        let scroll = try #require(controller.view as? NSScrollView)
        let grid = try #require(scroll.documentView as? GridSurface)
        let layout = try #require(grid.collectionViewLayout)
        let window = ArrangementTestWindow(
            contentRect: CGRect(x: 0, y: 0, width: 880, height: 580),
            styleMask: [.titled], backing: .buffered, defer: true
        )
        window.contentView = scroll
        defer {
            controller.cancelPrefetch()
            window.contentView = nil
        }
        controller.update(generation: tab.layoutGeneration, size: workspace.preferences.thumbnailSize)
        scroll.layoutSubtreeIfNeeded()
        await Task.yield()

        let first = try #require(layout.layoutAttributesForItem(at: IndexPath(item: 0, section: 0))).frame
        let last = try #require(layout.layoutAttributesForItem(at: IndexPath(item: 2, section: 0))).frame
        let start = grid.convert(CGPoint(x: first.midX, y: first.midY), to: nil)
        let end = grid.convert(CGPoint(x: last.maxX - 2, y: last.midY), to: nil)
        func event(_ type: NSEvent.EventType, at point: NSPoint) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 0, pressure: 1
            ))
        }

        grid.mouseDown(with: try event(.leftMouseDown, at: start))
        grid.mouseDragged(with: try event(.leftMouseDragged, at: end))
        #expect(names(tab) == ["A.jpg", "B.jpg", "C.jpg"])
        grid.mouseUp(with: try event(.leftMouseUp, at: end))
        #expect(names(tab) == ["B.jpg", "C.jpg", "A.jpg"])
        #expect(tab.selection == [source.id])
    }

    private final class ArrangementTestWindow: NSWindow {
        override var isVisible: Bool { true }
    }

    private func makeFixture(names: [String]) throws -> (root: URL, photos: URL, support: URL) {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "frame-review-arrangement-\(UUID())", directoryHint: .isDirectory
        )
        let photos = root.appending(path: "Photos", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        for name in names { try Data([1]).write(to: photos.appending(path: "\(name).jpg")) }
        return (root, photos, root.appending(path: "Support", directoryHint: .isDirectory))
    }

    private func settle(_ tab: ReviewTab) async {
        while let scan = tab.scanTask { await scan.value }
        while let arrangement = tab.arrangementTask { await arrangement.value }
    }

    private func names(_ tab: ReviewTab) -> [String] { tab.visible.map(\.filename) }

    private func contents(of folder: URL) throws -> [String: Data] {
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        return try Dictionary(uniqueKeysWithValues: files.map { ($0.lastPathComponent, try Data(contentsOf: $0)) })
    }
}
