import AppKit
import Foundation
import FrameReviewCore
import Observation
import Testing
import os
@testable import FrameReviewApp

@MainActor
struct ReviewWindowTests {
    @Test(arguments: [true, false])
    func focusMetadataOnlyPublishesRatingChanges(_ hasViewportRating: Bool) async throws {
        try await withReview { workspace, tab, captures in
            let capture = captures[0]
            if hasViewportRating { workspace.ratings[capture.id] = 0 }
            tab.focus = capture.id
            let ratingChanged = OSAllocatedUnfairLock(initialState: false)
            withObservationTracking {
                _ = workspace.ratings
            } onChange: {
                ratingChanged.withLock { $0 = true }
            }

            workspace.loadFocusedMetadata()
            await workspace.focusedMetadataTask?.value

            #expect(workspace.drafts[capture.id] != nil)
            #expect(workspace.ratings[capture.id] == 0)
            #expect(ratingChanged.withLock { $0 } == !hasViewportRating)
        }
    }

    @Test func contactSheetCanSelectThePinnedFrameWhileCompareSkipsIt() async throws {
        try await withReview { workspace, tab, captures in
            let first = captures[0]
            let reference = captures[1]
            let candidate = captures[2]
            tab.reference = reference.id
            tab.choose(candidate.id, extending: false, toggling: false)
            tab.choose(first.id, extending: false, toggling: true)

            workspace.moveFocus(by: 1, surfaceMode: .compare)

            #expect(tab.focused == candidate)
            #expect(tab.selection == [first.id, candidate.id])

            tab.focus = first.id
            workspace.moveFocus(by: 1, surfaceMode: .grid)

            #expect(tab.focused == reference)
            #expect(tab.selection == [reference.id])
            #expect(tab.pinned == reference)
            #expect(tab.mode == .compare)
        }
    }

    @Test func contactSheetPickTargetsFocusAndComparePickAutoAdvances() async throws {
        try await withReview { workspace, tab, captures in
            let first = captures[0]
            let candidate = captures[2]
            tab.reference = captures[1].id
            tab.choose(candidate.id, extending: false, toggling: false)
            tab.choose(first.id, extending: false, toggling: true)

            workspace.togglePick(surfaceMode: .grid)

            #expect(workspace.saved.marks[first.id]?.picked == true)
            #expect(workspace.saved.marks[candidate.id] == nil)
            #expect(tab.focused == first)

            workspace.togglePick(surfaceMode: .compare)

            #expect(workspace.saved.marks[first.id]?.picked == false)
            #expect(workspace.saved.marks[candidate.id] == nil)
            #expect(tab.focused == candidate)
            #expect(tab.selection == [first.id, candidate.id])
        }
    }

    @Test(arguments: [true, false])
    func queuedRatingUsesTheSurfaceThatRequestedTheLatestValue(_ finishesInCompare: Bool) async throws {
        try await withReview { workspace, tab, captures in
            let focus = captures[1]
            let reference = captures[2]
            let next = captures[3]
            tab.reference = reference.id
            tab.choose(focus.id, extending: false, toggling: false)

            workspace.rate(2, surfaceMode: finishesInCompare ? .grid : .compare)
            workspace.rate(4, surfaceMode: finishesInCompare ? .compare : .grid)

            try #require(workspace.isRatingWritePending(focus.id))
            let deadline = ContinuousClock.now + .seconds(5)
            while workspace.isRatingWritePending(focus.id), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            try #require(!workspace.isRatingWritePending(focus.id))

            let saved = try await workspace.metadata.read(focus.sidecar)
            #expect(saved.metadata.rating == 4)
            #expect(workspace.ratings[focus.id] == 4)
            let expectedFocus = finishesInCompare ? next : focus
            #expect(tab.focused == expectedFocus)
            #expect(tab.selection == [expectedFocus.id])
            #expect(tab.pinned == reference)
        }
    }

    @Test func raisingContactSheetRetainsCompareAndClosingPreviewReturnsToGrid() async throws {
        try await withReview { workspace, tab, captures in
            let reference = captures[0]
            let focus = captures[1]
            tab.reference = reference.id
            tab.choose(focus.id, extending: false, toggling: false)
            var requestedWindows: [ReviewWindow] = []
            var dismissals = 0
            workspace.presentReviewWindow = { requestedWindows.append($0) }
            workspace.dismissPreviewWindow = { dismissals += 1 }

            workspace.showGrid()

            #expect(requestedWindows == [.contactSheet])
            #expect(tab.mode == .compare)
            #expect(dismissals == 0)

            workspace.openComparison()
            workspace.closePreview()

            #expect(requestedWindows == [.contactSheet, .preview, .contactSheet])
            #expect(dismissals == 1)
            #expect(tab.mode == .grid)
            #expect(tab.focused == focus)
            #expect(tab.selection == [focus.id])
            #expect(tab.pinned == reference)
        }
    }

    @Test func openingCompareWithThePinnedFrameFocusedSelectsAnotherCandidate() async throws {
        try await withReview { workspace, tab, captures in
            let reference = captures[1]
            let candidate = captures[2]
            tab.reference = reference.id
            workspace.select(reference.id, surfaceMode: .grid)

            workspace.openComparison()

            #expect(tab.pinned == reference)
            #expect(tab.focused == candidate)
            #expect(tab.selection == [reference.id])
        }
    }

    @Test func templateSheetBlocksReviewInASeparateWindow() async throws {
        try await withReview { workspace, _, _ in
            let preview = NSWindow()
            #expect(workspace.permitsReviewInteraction(in: preview))

            workspace.showTemplateEditor = true
            #expect(!workspace.permitsReviewInteraction(in: preview))

            workspace.showTemplateEditor = false
            #expect(workspace.permitsReviewInteraction(in: preview))
        }
    }

    @Test func ingestKeepsItsDraftAndBringsForwardItsOwnWindowWithoutBlockingReview() async throws {
        final class TransferTestWindow: NSWindow {
            var closeRequests = 0
            var frontRequests = 0

            override func close() { closeRequests += 1 }
            override func makeKeyAndOrderFront(_ sender: Any?) { frontRequests += 1 }
        }

        try await withReview { workspace, tab, captures in
            let contactSheet = NSWindow()
            let preview = NSWindow()
            let ingestWindow = TransferTestWindow()
            let copyWindow = TransferTestWindow()
            workspace.contactSheetWindow = contactSheet
            workspace.previewWindow = preview
            var presentations: [TransferWindow] = []
            workspace.presentTransferWindow = { presentations.append($0) }
            #expect(workspace.permitsReviewInteraction(in: preview))

            workspace.beginIngest()
            let ingest = try #require(workspace.dialog)
            ingest.ingestOptions.jobFolderPattern = "Assignment"
            #expect(presentations == [.ingest])
            workspace.beginIngest()
            #expect(workspace.dialog === ingest)
            #expect(presentations == [.ingest, .ingest])
            workspace.registerTransferWindow(ingestWindow, for: ingest)
            workspace.beginIngest()
            #expect(workspace.dialog === ingest)
            #expect(ingest.ingestOptions.jobFolderPattern == "Assignment")
            #expect(workspace.transferWindow(for: ingest) === ingestWindow)
            #expect(ingestWindow.frontRequests == 1)
            #expect(presentations == [.ingest, .ingest])
            #expect(tab.mode == .compare)
            #expect(workspace.permitsReviewInteraction(in: contactSheet))
            #expect(workspace.permitsReviewInteraction(in: preview))
            #expect(!workspace.permitsReviewInteraction(in: ingestWindow))

            workspace.select(captures[1].id, surfaceMode: .compare)
            #expect(workspace.currentSelection == [captures[1]])
            #expect(!workspace.canHandoff)
            workspace.beginCopyPhotos()
            workspace.beginRename()
            #expect(workspace.dialog === ingest)

            ingest.committing = true
            workspace.cancelTransferDraft(ingest)
            #expect(workspace.dialog === ingest)
            #expect(ingestWindow.closeRequests == 0)
            #expect(workspace.transferWindow(for: ingest) === ingestWindow)
            ingest.committing = false
            workspace.cancelTransferDraft(ingest)
            #expect(workspace.dialog == nil)
            #expect(ingestWindow.closeRequests == 1)
            #expect(workspace.transferWindow(for: ingest) == nil)
            #expect(workspace.permitsReviewInteraction(in: preview))
            #expect(workspace.canHandoff)

            workspace.beginCopyPhotos()
            let copy = try #require(workspace.dialog)
            #expect(copy.copyCaptures == [captures[1]])
            #expect(presentations == [.ingest, .ingest, .copyPhotos])
            #expect(tab.mode == .compare)
            #expect(workspace.permitsReviewInteraction(in: preview))
            #expect(workspace.permitsReviewInteraction(in: contactSheet))
            workspace.registerTransferWindow(copyWindow, for: copy)
            #expect(!workspace.permitsReviewInteraction(in: copyWindow))
            workspace.registerTransferWindow(ingestWindow, for: ingest)
            workspace.cancelTransferDraft(ingest)
            #expect(workspace.dialog === copy)
            #expect(workspace.transferWindow(for: copy) === copyWindow)
            copy.committing = true
            workspace.finishTransferDraft(copy)
            #expect(copyWindow.closeRequests == 1)
            #expect(workspace.dialog == nil)
            #expect(workspace.permitsReviewInteraction(in: preview))

            workspace.beginRename()
            let rename = try #require(workspace.dialog)
            #expect(rename.purpose == .rename)
            #expect(presentations == [.ingest, .ingest, .copyPhotos])
            #expect(workspace.transferWindow(for: rename) == nil)
            workspace.cancelTransferDraft(rename)
        }
    }

    @Test func workflowFolderPickerBelongsToOneEditableVisibleWindowUntilItFinishes() async throws {
        final class PickerOwnerWindow: NSWindow {
            var shown = false
            var openSheet: NSWindow?
            var closeRequests = 0

            override var isVisible: Bool { shown }
            override var attachedSheet: NSWindow? { openSheet }
            override func close() { closeRequests += 1 }
        }

        try await withReview { workspace, _, _ in
            workspace.beginIngest()
            let draft = try #require(workspace.dialog)
            let owner = PickerOwnerWindow()
            let picker = NSOpenPanel()
            let contactSheet = NSWindow()
            let preview = NSWindow()
            workspace.contactSheetWindow = contactSheet
            workspace.previewWindow = preview
            workspace.registerTransferWindow(owner, for: draft)

            #expect(workspace.registerTransferPicker(picker, for: draft) == nil)
            owner.shown = true
            owner.openSheet = NSWindow()
            #expect(workspace.registerTransferPicker(picker, for: draft) == nil)
            owner.openSheet = nil
            draft.committing = true
            #expect(workspace.registerTransferPicker(picker, for: draft) == nil)
            draft.committing = false
            let preflight = draft.preparePreview { _ in }
            #expect(workspace.registerTransferPicker(picker, for: draft) == nil)
            draft.cancelPreview()
            await preflight.value

            #expect(workspace.registerTransferPicker(picker, for: draft) === owner)
            owner.openSheet = picker
            #expect(workspace.hasTransferPicker(for: draft))
            #expect(workspace.registerTransferPicker(picker, for: draft) == nil)
            #expect(!workspace.canEditTransferDraft(draft))
            #expect(workspace.permitsReviewInteraction(in: contactSheet))
            #expect(workspace.permitsReviewInteraction(in: preview))
            #expect(!workspace.permitsReviewInteraction(in: owner))
            #expect(workspace.previewTransfer(draft) == nil)
            #expect(workspace.commitTransfer(draft) == nil)
            workspace.cancelTransferDraft(draft, closeNativeWindow: false)
            workspace.cancelTransferDraft(draft)
            workspace.finishTransferDraft(draft)
            #expect(workspace.dialog === draft)
            #expect(owner.closeRequests == 0)

            #expect(!workspace.finishFolderPicker(picker, for: nil))
            #expect(workspace.lastPicker === picker)
            owner.openSheet = nil
            #expect(workspace.finishFolderPicker(picker, for: draft))
            #expect(workspace.lastPicker == nil)
            #expect(workspace.canEditTransferDraft(draft))
            workspace.cancelTransferDraft(draft)
            #expect(workspace.dialog == nil)
            #expect(owner.closeRequests == 1)

            workspace.lastPicker = picker
            #expect(!workspace.permitsReviewInteraction(in: preview))
            #expect(workspace.finishFolderPicker(picker, for: nil))
            #expect(workspace.lastPicker == nil)
        }
    }

    @Test func aPickerCompletionCannotApplyToAReplacedTransferDraft() async throws {
        final class VisiblePickerOwner: NSWindow {
            override var isVisible: Bool { true }
        }

        try await withReview { workspace, _, _ in
            workspace.beginIngest()
            let original = try #require(workspace.dialog)
            let owner = VisiblePickerOwner()
            let picker = NSOpenPanel()
            workspace.registerTransferWindow(owner, for: original)
            try #require(workspace.registerTransferPicker(picker, for: original) === owner)

            let replacement = TransferDraft(purpose: .copyPhotos, prefix: "")
            workspace.dialog = replacement
            #expect(!workspace.finishFolderPicker(picker, for: original))
            #expect(workspace.lastPicker == nil)
            #expect(!workspace.hasTransferPicker(for: original))
            #expect(workspace.dialog === replacement)
            workspace.cancelTransferDraft(replacement)
        }
    }

    @Test func hiddenContactSheetAppliesOnlyTheLatestPicksOnRestore() async throws {
        try await withReview { workspace, tab, captures in
            workspace.saved.marks = Dictionary(uniqueKeysWithValues: captures.map { ($0.id, LocalMark(picked: true)) })
            tab.scope = .picks
            tab.updateVisible(marks: workspace.saved.marks, ratings: [:])
            workspace.select(captures[0].id, surfaceMode: .grid)
            let controller = GridController(workspace: workspace, tab: tab, filmstrip: false)
            let scroll = try #require(controller.view as? NSScrollView)
            let grid = try #require(scroll.documentView as? GridSurface)
            let window = UnorderedTestWindow(
                contentRect: NSRect(x: 0, y: 0, width: 880, height: 580),
                styleMask: [.titled], backing: .buffered, defer: true
            )
            window.contentView = scroll
            defer {
                controller.cancelPrefetch()
                window.contentView = nil
            }

            window.reportVisible(true)
            try #require(grid.numberOfItems(inSection: 0) == 4)
            window.reportVisible(false)
            for _ in 0..<2 {
                workspace.togglePick(surfaceMode: .preview)
                controller.update(generation: tab.layoutGeneration, size: workspace.preferences.thumbnailSize)
                #expect(grid.numberOfItems(inSection: 0) == 4)
            }
            #expect(tab.visible == Array(captures.suffix(2)))
            #expect(tab.focus == captures[2].id)

            window.reportVisible(true)
            #expect(grid.numberOfItems(inSection: 0) == 2)
            #expect(tab.selection == [captures[2].id])
        }
    }

    @Test func visibleContactSheetUpdatesForOneDeletionAndForDeletionWithReorder() async throws {
        try await withReview { workspace, tab, captures in
            workspace.saved.marks = Dictionary(uniqueKeysWithValues: captures.map { ($0.id, LocalMark(picked: true)) })
            tab.scope = .picks
            tab.updateVisible(marks: workspace.saved.marks, ratings: [:])
            workspace.select(captures[1].id, surfaceMode: .grid)
            let controller = GridController(workspace: workspace, tab: tab, filmstrip: false)
            let scroll = try #require(controller.view as? NSScrollView)
            let grid = try #require(scroll.documentView as? GridSurface)
            let data = try #require(grid.dataSource as? NSCollectionViewDiffableDataSource<Int, String>)
            let window = UnorderedTestWindow(
                contentRect: NSRect(x: 0, y: 0, width: 880, height: 580),
                styleMask: [.titled], backing: .buffered, defer: true
            )
            window.contentView = scroll
            defer {
                controller.cancelPrefetch()
                window.contentView = nil
            }
            window.reportVisible(true)
            try #require(data.snapshot().itemIdentifiers == captures.map(\.id))

            workspace.togglePick(surfaceMode: .preview)
            controller.update(generation: tab.layoutGeneration, size: workspace.preferences.thumbnailSize)
            #expect(data.snapshot().itemIdentifiers == [captures[0].id, captures[2].id, captures[3].id])
            #expect(tab.focus == captures[2].id)
            #expect(tab.selection == [captures[2].id])

            tab.reverse = true
            workspace.togglePick(surfaceMode: .preview)
            controller.update(generation: tab.layoutGeneration, size: workspace.preferences.thumbnailSize)
            #expect(data.snapshot().itemIdentifiers == [captures[3].id, captures[0].id])
            #expect(tab.focus == captures[3].id)
            #expect(tab.selection == [captures[3].id])
        }
    }

    @Test func contactSheetRoutesPinchThroughTheGridAndScrollView() async throws {
        try await withReview { workspace, tab, captures in
            try withPinchGrid(workspace, tab) { controller, scroll, grid, layout in
                let data = try #require(grid.dataSource as? NSCollectionViewDiffableDataSource<Int, String>)
                try #require(data.snapshot().itemIdentifiers == captures.map(\.id))
                let location = grid.convert(CGPoint(x: 100, y: 80), to: nil)

                grid.magnify(with: TestPinchEvent(phase: .began, amount: 0.02, location: location))
                #expect(workspace.preferences.thumbnailSize == 176)
                scroll.magnify(with: TestPinchEvent(phase: .changed, amount: 0.02, location: location))
                #expect(workspace.preferences.thumbnailSize == 190)
                grid.magnify(with: TestPinchEvent(phase: .cancelled, amount: 1, location: location))
                grid.magnify(with: TestPinchEvent(phase: .changed, amount: 1, location: location))
                #expect(workspace.preferences.thumbnailSize == 190)

                controller.update(generation: tab.layoutGeneration, size: workspace.preferences.thumbnailSize)
                #expect(layout.preferredWidth == 190)
                #expect(data.snapshot().itemIdentifiers == captures.map(\.id))
            }
        }
    }

    @Test(arguments: [true, false], [true, false])
    func contactSheetRetainsThePinchedPhotoInAScrolledGrid(
        _ interruptsWithNotice: Bool, _ startsInGutter: Bool
    ) async throws {
        let photoNames = (1...160).map { String(format: "Frame%03d.JPG", $0) }
        try await withReview(photoNames: photoNames) { workspace, tab, _ in
            try withPinchGrid(workspace, tab) { controller, scroll, grid, layout in
                let index = IndexPath(item: 50, section: 0)
                let original = try #require(layout.layoutAttributesForItem(at: index)?.frame)
                let clip = scroll.contentView
                clip.scroll(to: CGPoint(x: 0, y: original.midY - 190))
                scroll.reflectScrolledClipView(clip)
                scroll.layoutSubtreeIfNeeded()
                let viewport = scroll.documentVisibleRect
                try #require(viewport.minY > 0 && viewport.contains(original))
                let offset = original.midY - viewport.minY
                let point = CGPoint(x: startsInGutter ? original.minX - 1 : original.midX, y: original.midY)
                try #require(grid.indexPathForItem(at: point) == (startsInGutter ? nil : index))
                let location = grid.convert(point, to: nil)

                grid.magnify(with: TestPinchEvent(phase: .began, amount: 0.15, location: location))
                try #require(workspace.preferences.thumbnailSize == 204)
                if interruptsWithNotice {
                    workspace.notice = "Test interruption"
                    #expect(!controller.handleThumbnailPinch(TestPinchEvent(phase: .changed, amount: 1, location: location)))
                    workspace.notice = nil
                }
                controller.update(generation: tab.layoutGeneration, size: workspace.preferences.thumbnailSize)
                let updated = try #require(layout.layoutAttributesForItem(at: index)?.frame)
                let updatedOffset = updated.midY - scroll.documentVisibleRect.minY

                if interruptsWithNotice {
                    #expect(abs(updatedOffset - offset) > 10)
                    grid.magnify(with: TestPinchEvent(phase: .changed, amount: 0.12, location: location))
                    #expect(workspace.preferences.thumbnailSize == 204)
                    grid.magnify(with: TestPinchEvent(phase: .began, amount: 0.12, location: location))
                    #expect(workspace.preferences.thumbnailSize == 232)
                } else {
                    #expect(abs(updatedOffset - offset) <= 1)
                    scroll.magnify(with: TestPinchEvent(phase: .ended, amount: 0.12, location: location))
                    try #require(workspace.preferences.thumbnailSize == 232)
                    controller.update(generation: tab.layoutGeneration, size: workspace.preferences.thumbnailSize)
                    let final = try #require(layout.layoutAttributesForItem(at: index)?.frame)
                    #expect(abs(final.midY - scroll.documentVisibleRect.minY - offset) <= 1)
                }
            }
        }
    }

    @Test func contactSheetIgnoresPinchDuringQuitAndInFilmstrip() async throws {
        try await withReview { workspace, tab, _ in
            try withPinchGrid(workspace, tab, filmstrip: true) { controller, _, grid, _ in
                let location = grid.convert(CGPoint(x: 100, y: 45), to: nil)
                let event = TestPinchEvent(phase: .began, amount: 0.25, location: location)
                #expect(!controller.handleThumbnailPinch(event))
                #expect(workspace.preferences.thumbnailSize == 176)
            }

            var quit: Task<Bool, Never>?
            try withPinchGrid(workspace, tab) { controller, _, grid, _ in
                let location = grid.convert(CGPoint(x: 100, y: 80), to: nil)
                let event = TestPinchEvent(phase: .began, amount: 0.25, location: location)
                quit = workspace.prepareToQuit { true }
                try #require(workspace.isQuitting)
                #expect(!controller.handleThumbnailPinch(event))
                #expect(workspace.preferences.thumbnailSize == 176)
            }
            #expect(await quit?.value == true)
        }
    }

    private func withPinchGrid(
        _ workspace: Workspace, _ tab: ReviewTab, filmstrip: Bool = false,
        _ body: (GridController, NSScrollView, GridSurface, OriginalAspectLayout) throws -> Void
    ) throws {
        workspace.preferences.thumbnailSize = 176
        let controller = GridController(workspace: workspace, tab: tab, filmstrip: filmstrip)
        let scroll = try #require(controller.view as? NSScrollView)
        let grid = try #require(scroll.documentView as? GridSurface)
        let layout = try #require(grid.collectionViewLayout as? OriginalAspectLayout)
        let window = UnorderedTestWindow(
            contentRect: NSRect(x: 0, y: 0, width: 880, height: 580),
            styleMask: [.titled], backing: .buffered, defer: true
        )
        window.contentView = scroll
        defer {
            controller.cancelPrefetch()
            window.contentView = nil
        }
        window.reportVisible(true)
        scroll.layoutSubtreeIfNeeded()
        try body(controller, scroll, grid, layout)
    }

    private final class UnorderedTestWindow: NSWindow {
        private var simulatesVisible = false
        override var isVisible: Bool { simulatesVisible }

        func reportVisible(_ visible: Bool) {
            simulatesVisible = visible
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: self)
        }
    }

    private func withReview(
        photoNames: [String] = ["A.JPG", "B.JPG", "C.JPG", "D.JPG"],
        _ body: (Workspace, ReviewTab, [PhotoCapture]) async throws -> Void
    ) async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appending(path: "frame-review-window-" + UUID().uuidString, directoryHint: .isDirectory)
        let photos = root.appending(path: "Photos", directoryHint: .isDirectory)
        try manager.createDirectory(at: photos, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        for name in photoNames {
            try Data([1]).write(to: photos.appending(path: name))
        }

        let workspace = Workspace(supportDirectory: root.appending(path: "Support", directoryHint: .isDirectory))
        workspace.preferences.autoAdvance = true
        workspace.transferReservations = [:]
        let tab = ReviewTab(lease: FolderLease(photos))
        workspace.tabs = [tab]
        workspace.activeID = tab.id
        tab.isLoading = false
        tab.mode = .compare
        defer { workspace.close(tab) }
        for try await batch in PhotoLibrary.scan(photos) where batch.isComplete {
            tab.replaceCaptures(batch.captures, complete: true, marks: [:], ratings: [:])
        }
        try #require(tab.captures.count == photoNames.count)

        try await body(workspace, tab, tab.captures)
        await workspace.writeTask?.value
        await workspace.focusedMetadataTask?.value
    }
}
