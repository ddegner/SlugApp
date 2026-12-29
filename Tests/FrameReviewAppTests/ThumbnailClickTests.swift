import AppKit
import FrameReviewCore
import Testing
@testable import FrameReviewApp

@MainActor
struct ThumbnailClickTests {
    private final class TestWindow: NSWindow {
        override var isVisible: Bool { true }
    }

    enum Surface: CaseIterable { case sheet, arrangement, lightTable }

    @Test(arguments: Surface.allCases)
    func clickBrowsesAndDoubleClickInspectsWithoutChangingSelectionOrRangeAnchor(surface: Surface) async throws {
        let mode: ReviewMode = surface == .lightTable ? .survey : .grid
        let root = testTemporaryDirectory.appending(path: UUID().uuidString)
        let folder = root.appending(path: "Photos", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["A.jpg", "B.jpg", "C.jpg"] {
            try Data([1]).write(to: folder.appending(path: name))
        }
        let workspace = testWorkspace(supportDirectory: root.appending(path: "Support"))
        workspace.addTab(FolderLease(folder))
        let tab = try #require(workspace.activeTab)
        defer { workspace.close(tab) }
        while let scan = tab.scanTask { await scan.value }
        await tab.allRatingsTask?.value
        let photos = tab.visible
        try #require(photos.count == 3)
        let session = PreviewSession()
        workspace.previewSession = session
        let window = TestWindow(contentRect: NSRect(x: 0, y: 0, width: 880, height: 580),
                                styleMask: [.titled], backing: .buffered, defer: true)
        let controller = GridController(workspace: workspace, tab: tab)
        defer { controller.cancelPrefetch(); window.contentView = nil }
        let view: NSView
        let tiles: [CGRect]
        if mode == .grid {
            if surface == .arrangement { workspace.makeArrangement(in: tab) }
            let scroll = try #require(controller.view as? NSScrollView)
            let grid = try #require(scroll.documentView as? GridSurface)
            window.contentView = scroll
            controller.update(generation: tab.layoutGeneration)
            scroll.layoutSubtreeIfNeeded()
            await Task.yield()
            try #require(controller.canReorderArrangement == (surface == .arrangement))
            let layout = try #require(grid.collectionViewLayout)
            tiles = try photos.indices.map { i in
                try #require(layout.layoutAttributesForItem(at: IndexPath(item: i, section: 0))).frame
            }
            view = grid
        } else {
            for photo in photos {
                var mark = LocalMark()
                mark.picked = true
                workspace.marksStore.setLocalMark(mark, for: photo.id)
            }
            workspace.showSurvey()
            try #require(tab.survey.frames == photos)
            let surface = SurveyPointerSurface.Surface()
            window.contentView = surface
            tiles = photos.indices.map { CGRect(x: 200 * $0, y: 0, width: 200, height: 200) }
            surface.input = SurveyPointerSurface(workspace: workspace, tab: tab, photos: photos,
                                                tiles: tiles, orientation: .rows, lift: .constant(nil))
            view = surface
        }
        func click(_ index: Int, count: Int = 1, modifiers: NSEvent.ModifierFlags = []) throws {
            let tile = tiles[index]
            let location = view.convert(NSPoint(x: tile.midX, y: tile.midY), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(with: type, location: location, modifierFlags: modifiers,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: count, clickCount: count, pressure: 1))
                if type == .leftMouseDown { view.mouseDown(with: event) } else { view.mouseUp(with: event) }
            }
        }
        let a = photos[0].id, b = photos[1].id, c = photos[2].id
        for (selection, index) in [(Set([a, b]), 1), ([a, b], 2), ([a], 2), ([], 2)] {
            tab.mode = mode
            tab.selection = selection
            tab.anchor = selection.isEmpty ? nil : a
            tab.inspect(a, in: mode)
            let anchor = tab.anchor
            try click(index)
            #expect(tab.thumbnailFocus(in: mode) == photos[index].id)
            #expect(tab.selection == selection)
            #expect(tab.anchor == anchor)
            #expect(tab.editingTargets(in: mode) == (selection.isEmpty ? [photos[index]] : photos.filter { selection.contains($0.id) }))
            try click(index, count: 2)
            #expect(tab.previewFocused == photos[index])
            #expect(tab.mode == (mode == .grid ? .preview : .survey))
            if mode == .survey {
                #expect(tab.survey.isInspecting)
                #expect(session.magnification == .pixels)
                workspace.restoreSurvey()
            } else {
                #expect(workspace.fileTargets(in: .preview) == [photos[index]])
                #expect(workspace.selectionMetadataScope(in: .preview) == nil)
                let export = workspace.reviewCommandAction(.exportPhotos, surfaceMode: .preview)
                #expect(export.isEnabled == !selection.isEmpty)
                if !selection.isEmpty {
                    export.perform()
                    #expect(workspace.exports.draft?.captures == photos.filter { selection.contains($0.id) })
                    workspace.exports.draft = nil
                }
            }
            #expect(tab.selection == selection)
            #expect(tab.anchor == anchor)
        }
        tab.mode = mode
        try click(1)
        try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval + 0.05))
        #expect(tab.thumbnailFocus(in: mode) == b)
        #expect(tab.selection.isEmpty && tab.anchor == nil)
        #expect(!workspace.exportAction(in: mode).isEnabled)

        // Browse inside and outside a group. The next key must see the original group.
        try click(0, modifiers: .command)
        try click(1, modifiers: .shift)
        try #require(tab.selection == [a, b] && tab.anchor == a)
        try click(0)
        try click(2)
        let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: " ", charactersIgnoringModifiers: " ",
            isARepeat: false, keyCode: 49))
        workspace.windowRouter.thumbnailClick.finish(before: key)
        #expect(tab.thumbnailFocus(in: mode) == c)
        #expect(tab.selection == [a, b] && tab.anchor == a)
        #expect(tab.editingTargets(in: mode) == Array(photos.prefix(2)))
        try #require(workspace.routeReviewKey(.init(chord: .init(key: "space")),
                                               surface: mode == .grid ? .grid : .lightTable, mode: mode))
        #expect(tab.selection == [a, b, c] && tab.anchor == a)
        try click(2, modifiers: .command)
        #expect(tab.selection == [a, b] && tab.anchor == a)
        try click(2, count: 2, modifiers: .command)
        #expect(tab.selection == [a, b, c])
        #expect(tab.mode == mode && !tab.survey.isInspecting)
        if surface == .arrangement { await tab.arrangementTask?.value }
    }
}
