import AppKit
import Foundation
import FrameReviewCore
import Observation
import SwiftUI
import Testing
import os
@testable import FrameReviewApp

@MainActor
struct ReviewWindowTests {
    @Test func reviewSplitDividersProvideWideMouseTargetsAndPreserveDefaults() async throws {
        let presentation = ReviewSplitPresentation()
        let controller = ReviewPaneController(presentation: presentation, hasFilmstrip: true)
        let window = NSWindow(contentViewController: controller)
        var savedSizes: [ReviewResizablePane: CGFloat] = [:]
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 1120, height: 720))
        defer { window.close() }
        controller.update(ReviewSplitHost(
            configuration: .init(folders: 220, details: 240, filmstrip: 112, isPreview: true),
            presentation: presentation, folders: AnyView(Color.clear), canvas: AnyView(Color.clear),
            details: AnyView(Color.clear), filmstrip: AnyView(Color.clear), sizeChanged: { pane, size in savedSizes[pane] = size }
        ), isEnabled: true)
        controller.view.layoutSubtreeIfNeeded()
        await Task.yield()
        controller.view.layoutSubtreeIfNeeded()
        let outer = try #require(controller.children.first as? NSSplitViewController)
        let inner = try #require(outer.splitViewItems[1].viewController as? NSSplitViewController)

        func check(_ split: NSSplitView, _ divider: Int) throws {
            let view = split.arrangedSubviews[divider]
            let line = split.isVertical
                ? CGRect(x: view.frame.maxX, y: 0, width: split.dividerThickness, height: split.bounds.height)
                : CGRect(x: 0, y: view.frame.maxY, width: split.bounds.width, height: split.dividerThickness)
            let target = try #require(split.delegate?.splitView?(split, effectiveRect: line, forDrawnRect: line,
                                                                 ofDividerAt: divider))
            #expect(split.isVertical ? target.width >= 10 : target.height >= 10)
        }

        try check(outer.splitView, 0)
        try check(outer.splitView, 1)
        try check(inner.splitView, 0)
        #expect(abs(outer.splitView.arrangedSubviews[0].frame.width - 220) <= 1)
        #expect(abs(outer.splitView.arrangedSubviews[2].frame.width - 240) <= 1)
        #expect(abs(inner.splitView.arrangedSubviews[1].frame.height - 112) <= 1)

        func drag(_ split: NSSplitView, divider: Int, delta: CGFloat) throws {
            let frame = split.arrangedSubviews[divider].frame
            let start = split.isVertical
                ? CGPoint(x: frame.maxX + split.dividerThickness / 2, y: split.bounds.midY)
                : CGPoint(x: split.bounds.midX, y: frame.maxY + split.dividerThickness / 2)
            let application = try #require(NSApp)
            let events: [(NSEvent.EventType, CGFloat)] = [(.leftMouseDown, 0), (.leftMouseDragged, delta / 2), (.leftMouseUp, delta)]
            for (kind, offset) in events {
                let point = start.applying(CGAffineTransform(translationX: split.isVertical ? offset : 0,
                                                               y: split.isVertical ? 0 : offset))
                let event = try #require(NSEvent.mouseEvent(
                    with: kind, location: split.convert(point, to: nil), modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
                ))
                application.sendEvent(event)
            }
        }

        try drag(outer.splitView, divider: 1, delta: -55)
        try drag(outer.splitView, divider: 0, delta: 35)
        try drag(inner.splitView, divider: 0, delta: -50)
        #expect(abs((savedSizes[.details] ?? 0) - 295) <= 1)
        #expect(abs((savedSizes[.folders] ?? 0) - 255) <= 1)
        #expect(abs((savedSizes[.filmstripBottom] ?? 0) - 162) <= 1)

        controller.update(ReviewSplitHost(
            configuration: .init(folders: 255, details: 295, filmstrip: 144, position: .left, isPreview: true),
            presentation: presentation, folders: AnyView(Color.clear), canvas: AnyView(Color.clear),
            details: AnyView(Color.clear), filmstrip: AnyView(Color.clear), sizeChanged: { pane, size in savedSizes[pane] = size }
        ), isEnabled: true)
        await Task.yield()
        controller.view.layoutSubtreeIfNeeded()
        #expect(inner.splitView.isVertical)
        try drag(inner.splitView, divider: 0, delta: 35)
        #expect(abs((savedSizes[.filmstripLeft] ?? 0) - 179) <= 1)
    }

    @Test func nativeCustomizationPalettesOfferEachCommandOnce() async throws {
        try await withReview { workspace, _, _ in
            let toolbars = [
                (AnyView(WorkspaceView(workspace: workspace)), ReviewWindow.contactSheet, "contact-sheet.preview"),
                (AnyView(PreviewWindowView(workspace: workspace)), ReviewWindow.preview, "preview.external-editor")
            ]
            for (content, role, expectedCommand) in toolbars {
                let host = NSHostingController(rootView: content)
                host.sceneBridgingOptions = [.toolbars]
                let window = NSWindow(contentViewController: host)
                window.isReleasedWhenClosed = false
                window.setContentSize(NSSize(width: 1380, height: 600))
                ReviewToolbarLayout.standard.apply(to: window)
                window.setFrameOrigin(NSPoint(x: -2000, y: -2000))
                window.orderBack(nil)
                defer { window.close() }

                for _ in 0..<20 where window.toolbar == nil {
                    try await Task.sleep(for: .milliseconds(25))
                }
                let toolbar = try #require(window.toolbar)
                #expect(toolbar.allowsUserCustomization)
                for _ in 0..<20 where toolbar.items.first(where: { $0.itemIdentifier == role.toolbarTitleIdentifier }) == nil {
                    try await Task.sleep(for: .milliseconds(25))
                }
                let delegate = try #require(toolbar.delegate)
                #expect(toolbar.centeredItemIdentifiers.isEmpty)
                let defaults = try #require(delegate.toolbarDefaultItemIdentifiers?(toolbar))
                #expect(defaults.first == role.toolbarTitleIdentifier)
                toolbar.itemIdentifiers = defaults
                window.contentView?.superview?.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                if role == .contactSheet {
                    #expect(!defaults.contains(.init(expectedCommand)))
                    #expect(defaults.filter { $0 == .flexibleSpace }.count == 2)
                    let title = try #require(toolbar.items.first?.view)
                    let find = try #require(toolbar.items.first { $0.itemIdentifier.rawValue == "contact-sheet.find-filename" }?.view)
                    #expect(title.window === window)
                    #expect(find.window === window)
                    let left = title.convert(title.bounds, to: nil)
                    let right = find.convert(find.bounds, to: nil)
                    #expect(title.bounds.width > 0)
                    #expect(right.midX - left.midX > window.frame.width * 0.55)
                    window.setContentSize(NSSize(width: 1640, height: 600))
                    window.contentView?.superview?.layoutSubtreeIfNeeded()
                    window.displayIfNeeded()
                    let wideSpan = find.convert(find.bounds, to: nil).midX - title.convert(title.bounds, to: nil).midX
                    #expect(wideSpan - (right.midX - left.midX) > 200)
                } else {
                    #expect(defaults.filter { $0 != .space && $0 != .flexibleSpace } == [role.toolbarTitleIdentifier])
                }
                let title = try #require(toolbar.items.first { $0.itemIdentifier == role.toolbarTitleIdentifier })
                #expect(title.view?.window === window)
                let allowed = try #require(delegate.toolbarAllowedItemIdentifiers?(toolbar))
                #expect(Set(allowed.filter { $0 == .space || $0 == .flexibleSpace }) == [.space, .flexibleSpace])
                let commands = allowed.filter { $0 != .space && $0 != .flexibleSpace }
                #expect(commands.contains(.init(expectedCommand)))
                #expect(commands.contains(role.toolbarTitleIdentifier))
                let prefix = role == .contactSheet ? "contact-sheet" : "preview"
                let sharedCommands = ["folders", "open-folder", "ingest", "filter", "sort", "compare", "tag",
                                      "rename", "copy-photos", "export-photos", "external-editor", "find-filename", "details"]
                #expect(Set(sharedCommands.map { NSToolbarItem.Identifier("\(prefix).\($0)") }).isSubset(of: Set(commands)))
                // AppKit aborts palette presentation when a command identifier appears twice.
                #expect(Set(commands).count == commands.count)
                // Finish resize and drag-registration updates before changing the native configuration.
                try await Task.sleep(for: .milliseconds(100))
                let customized: [NSToolbarItem.Identifier] = [role.toolbarTitleIdentifier, .flexibleSpace, .init(expectedCommand)]
                toolbar.itemIdentifiers = customized
                host.rootView = content
                try await Task.sleep(for: .milliseconds(50))
                #expect(window.toolbar === toolbar)
                #expect(toolbar.itemIdentifiers == customized)
            }
        }
    }

    @Test(arguments: ["submit", "escape", "blur"], ["Filename", "Folder Name"])
    func toolbarTitleRequiresDoubleClickAndRenamesItsOriginalTarget(finish: String, label: String) async throws {
        var renamed: [String] = []
        let firstURL = URL(filePath: "/tmp/First.jpg")
        let secondURL = URL(filePath: "/tmp/Second.jpg")
        let host = NSHostingView(rootView: ReviewToolbarTitle(title: "First.jpg", label: label, representedURL: firstURL) {
            renamed.append("First: " + $0)
        })
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 300, height: 80),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(25))
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func click(_ count: Int) throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(
                    with: type, location: host.convert(NSPoint(x: host.bounds.midX, y: host.bounds.midY), to: nil),
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: count, clickCount: count, pressure: 1
                ))
                window.sendEvent(event)
            }
        }
        #expect(!descendants(host).contains { ($0 as? NSTextField)?.isEditable == true })
        try click(1)
        try await Task.sleep(for: .milliseconds(25))
        #expect(!descendants(host).contains { ($0 as? NSTextField)?.isEditable == true })
        try click(2)
        try await Task.sleep(for: .milliseconds(50))
        let field = try #require(descendants(host).compactMap { $0 as? NSTextField }.first { $0.isEditable })
        let editor = try #require(field.currentEditor() as? NSTextView)
        try await Task.sleep(for: .milliseconds(25))
        host.rootView = ReviewToolbarTitle(title: "Second.jpg", label: label, representedURL: secondURL) {
            renamed.append("Second: " + $0)
        }
        host.layoutSubtreeIfNeeded()
        editor.selectAll(nil)
        editor.insertText("Renamed.jpg", replacementRange: editor.selectedRange())
        if finish == "blur" {
            try #require(window.makeFirstResponder(nil))
        } else {
            let key = finish == "escape" ? "\u{1b}" : "\r"
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                     windowNumber: window.windowNumber, context: nil, characters: key,
                                                     charactersIgnoringModifiers: key, isARepeat: false,
                                                     keyCode: finish == "escape" ? 53 : 36))
            window.sendEvent(event)
        }
        try await Task.sleep(for: .milliseconds(25))
        #expect(renamed == (finish == "submit" ? ["First: Renamed.jpg"] : []))
        #expect(!descendants(host).contains { ($0 as? NSTextField)?.isEditable == true })
    }

    @Test func toolbarLayoutChangesChromeInPlaceAndKeepsWindowTitlePolicy() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 880, height: 600),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        let toolbar = NSToolbar(identifier: "FrameReview.ReviewWindowTests")
        window.toolbar = toolbar

        window.title = "Folder Name"
        ReviewToolbarLayout.standard.apply(to: window)
        let standardHeight = window.frame.height - window.contentLayoutRect.height
        #expect(window.toolbarStyle == .unified)
        #expect(window.titleVisibility == .hidden)
        #expect(window.title == "Folder Name")

        ReviewToolbarLayout.compact.apply(to: window)
        let compactHeight = window.frame.height - window.contentLayoutRect.height
        #expect(compactHeight < standardHeight)
        #expect(window.toolbarStyle == .unifiedCompact)
        #expect(window.titleVisibility == .hidden)
        #expect(window.toolbar === toolbar)
    }

    @Test func existingPhotoTileRefreshesLayerColorWhenWindowAppearanceChanges() throws {
        let window = NSWindow()
        window.appearance = NSAppearance(named: .aqua)
        let tile = PhotoTile(nibName: nil, bundle: nil)
        window.contentView?.addSubview(tile.view)

        let layer = try #require(tile.view.layer)
        window.appearance = NSAppearance(named: .darkAqua)
        #expect(layer.backgroundColor == nil)
        window.appearance = NSAppearance(named: .aqua)
        #expect(layer.backgroundColor != nil)
    }

    @Test func narrowPhotoTileLabelsRetainFrameNumbers() {
        let filename = "FRQA_0103_SQUARE_GREEN.jpg"
        let fitsWide: (String) -> Bool = { $0.count <= 35 }
        let fitsNarrow: (String) -> Bool = { $0.count <= 8 }
        #expect(PhotoTileFilename.label(filename, fits: fitsWide).text == filename)
        #expect(PhotoTileFilename.label(filename, fits: fitsNarrow).text == "…0103…")
        #expect(PhotoTileFilename.label("FRQA_0104_WIDE_PURPLE.jpg", fits: fitsNarrow).text == "…0104…")
        #expect(PhotoTileFilename.label("20261128_007_Edited-v2.jpeg", fits: fitsNarrow).text == "…007…")
        #expect(PhotoTileFilename.label("Portrait_Élodie-final.jpg", fits: fitsNarrow).text == "Portrait_Élodie-final")
        #expect(PhotoTileFilename.label("DSC_0123.NEF", fits: fitsNarrow).text == "DSC_0123")
        #expect(PhotoTileFilename.label("IMG_123456789.tif", fits: { $0.count <= 5 }).lineBreakMode == .byTruncatingHead)
    }

    @Test func reconnectFocusChangesInvalidateTheCommandScope() async throws {
        try await withReview { workspace, _, _ in
            let log = NSWindow()
            let contactSheet = NSWindow()
            let panel = NSOpenPanel()
            workspace.jobLogWindow = log
            workspace.contactSheetWindow = contactSheet
            workspace.transferReconnectOwner = log
            workspace.transferReconnectPanel = panel
            for window in [contactSheet, log, panel] {
                let invalidated = OSAllocatedUnfairLock(initialState: false)
                withObservationTracking {
                    _ = workspace.transferReconnectIsKey
                } onChange: {
                    invalidated.withLock { $0 = true }
                }
                workspace.reviewWindowDidBecomeKey(window)
                #expect(invalidated.withLock { $0 })
                #expect(workspace.transferReconnectPanel === panel)
            }
        }
    }

    @Test func trackedReconnectDoesNotCaptureReviewShortcutsInAnotherWindow() async throws {
        try await withReview { workspace, tab, captures in
            let contactSheet = NSWindow()
            let preview = NSWindow()
            let log = NSWindow()
            let panel = NSOpenPanel()
            workspace.contactSheetWindow = contactSheet
            workspace.previewWindow = preview
            workspace.jobLogWindow = log
            workspace.transferReconnectOwner = log
            workspace.transferReconnectPanel = panel
            workspace.select(captures[0].id, surfaceMode: .grid)

            #expect(workspace.permitsReviewShortcuts(in: contactSheet, surfaceMode: .grid))
            #expect(workspace.permitsReviewShortcuts(in: preview, surfaceMode: .preview))
            for window in [log, panel] {
                #expect(!workspace.permitsReviewShortcuts(in: window, surfaceMode: .grid))
                #expect(!workspace.permitsReviewShortcuts(in: window, surfaceMode: .preview))
            }
            let right = try keyEvent(124, characters: "\u{F703}", modifiers: .numericPad)
            #expect(workspace.handleReviewShortcut(right, surfaceMode: .grid))
            #expect(tab.focus == captures[1].id)
            let left = try keyEvent(123, characters: "\u{F702}", modifiers: .numericPad)
            #expect(workspace.handleReviewShortcut(left, surfaceMode: .preview))
            #expect(tab.focus == captures[0].id)
            #expect(workspace.transferReconnectPanel === panel)
            #expect(!workspace.canResumeTransfers)
        }
    }

    @Test func aSaveNoticeWithoutReviewWindowsWaitsForAnOrdinaryReopen() async throws {
        try await withReview { workspace, tab, _ in
            let log = UnorderedTestWindow()
            workspace.jobLogWindow = log
            var requestedWindows: [ReviewWindow] = []
            workspace.presentReviewWindow = { requestedWindows.append($0) }
            let state = tab.lease.url.deletingLastPathComponent()
                .appending(path: "Support/Workspace.json", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: state, withIntermediateDirectories: false)

            workspace.saveWorkspace()
            await workspace.writeTask?.value

            #expect(workspace.notice?.contains("Couldn’t save local review state.") == true)
            #expect(workspace.noticeWindow == nil)
            #expect(!workspace.hasReviewModal)
            #expect(requestedWindows.isEmpty)
            workspace.reviewWindowDidBecomeKey(log)
            #expect(workspace.noticeWindow == nil)

            workspace.showGrid()
            #expect(requestedWindows == [.contactSheet])
            workspace.claimPendingNotice(in: .contactSheet)
            #expect(workspace.noticeWindow == .contactSheet)
            #expect(workspace.hasReviewModal)
            workspace.notice = nil
            #expect(!workspace.hasReviewModal)
        }
    }

    @Test func closingTheOnlyPreviewLeavesItsNoticePending() async throws {
        try await withReview { workspace, _, _ in
            let preview = UnorderedTestWindow()
            workspace.previewWindow = preview
            preview.reportVisible(true)
            var requestedWindows: [ReviewWindow] = []
            workspace.presentReviewWindow = { requestedWindows.append($0) }
            workspace.notice = "The selected photo could not be opened."
            try #require(workspace.noticeWindow == .preview)
            #expect(workspace.hasReviewModal)

            workspace.reviewWindowDidClose(.preview)

            #expect(workspace.notice == "The selected photo could not be opened.")
            #expect(workspace.noticeWindow == nil)
            #expect(!workspace.hasReviewModal)
            #expect(requestedWindows.isEmpty)
        }
    }

    @Test func closingTheAlertOwnerMovesTheNoticeToAVisibleReviewWindow() async throws {
        try await withReview { workspace, _, _ in
            let contactSheet = UnorderedTestWindow()
            let preview = UnorderedTestWindow()
            workspace.contactSheetWindow = contactSheet
            workspace.previewWindow = preview
            contactSheet.reportVisible(true)
            preview.reportVisible(true)
            workspace.notice = "The arrangement could not be saved."
            try #require(workspace.noticeWindow == .contactSheet)

            workspace.reviewWindowDidClose(.contactSheet)

            #expect(workspace.notice == "The arrangement could not be saved.")
            #expect(workspace.noticeWindow == .preview)
            #expect(workspace.hasReviewModal)
        }
    }

    @Test func makingARegisteredReviewWindowKeyShowsThePendingNotice() async throws {
        try await withReview { workspace, _, _ in
            let contactSheet = UnorderedTestWindow()
            workspace.contactSheetWindow = contactSheet
            workspace.notice = "The local review state could not be saved."
            #expect(workspace.noticeWindow == nil)
            #expect(!workspace.hasReviewModal)

            contactSheet.reportVisible(true)
            workspace.reviewWindowDidBecomeKey(contactSheet)

            #expect(workspace.noticeWindow == .contactSheet)
            #expect(workspace.hasReviewModal)
        }
    }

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
            #expect(tab.focused?.id == expectedFocus.id)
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

            workspace.setPreviewLayout(.horizontal, from: .contactSheet)
            workspace.closePreview()

            #expect(requestedWindows == [.contactSheet, .preview, .contactSheet])
            #expect(dismissals == 1)
            #expect(tab.mode == .grid)
            #expect(tab.focused == focus)
            #expect(tab.selection == [focus.id])
            #expect(tab.pinned == reference)
        }
    }

    @Test(arguments: [ReviewPreviewLayout.horizontal, .vertical])
    func openingCompareFromContactSheetShowsTheChosenLayoutWithADistinctCandidate(_ layout: ReviewPreviewLayout) async throws {
        try await withReview { workspace, tab, captures in
            let reference = captures[1]
            let candidate = captures[2]
            tab.mode = .grid
            tab.reference = reference.id
            workspace.select(reference.id, surfaceMode: .grid)
            var requestedWindows: [ReviewWindow] = []
            workspace.presentReviewWindow = { requestedWindows.append($0) }

            workspace.setPreviewLayout(layout, from: .contactSheet)

            #expect(requestedWindows == [.preview])
            #expect(tab.previewLayout == layout)
            #expect(tab.pinned == reference)
            #expect(tab.focused == candidate)
            #expect(tab.selection == [candidate.id])
        }
    }

    @Test func showingAnExistingPreviewKeepsItsComparisonLayout() async throws {
        try await withReview { workspace, tab, captures in
            let preview = NSWindow()
            workspace.previewWindow = preview
            tab.reference = captures[0].id
            tab.choose(captures[1].id, extending: false, toggling: false)
            workspace.setPreviewLayout(.vertical)
            var requestedWindows: [ReviewWindow] = []
            workspace.presentReviewWindow = { requestedWindows.append($0) }

            withExtendedLifetime(preview) { workspace.showPreview() }

            #expect(requestedWindows == [.preview])
            #expect(tab.previewLayout == .vertical)
            #expect(tab.pinned == captures[0])
            #expect(tab.focused == captures[1])
        }
    }

    @Test(arguments: [UInt16(36), 49, 76])
    func previewOpensTheSelectedFrameFromTheMenuOrEnter(code: UInt16) async throws {
        try await withReview { workspace, tab, captures in
            tab.mode = .grid
            tab.choose(captures[0].id, extending: false, toggling: false)
            tab.focus = captures[1].id
            var windows: [ReviewWindow] = []
            workspace.presentReviewWindow = { windows.append($0) }
            let key = code == 36 ? "\r" : (code == 49 ? " " : "\u{3}")
            let keypadFlags: NSEvent.ModifierFlags = code == 76 ? .numericPad : []
            let press = try keyEvent(code, characters: key, modifiers: keypadFlags)
            let repeated = try keyEvent(code, characters: key, modifiers: keypadFlags, isRepeat: true)
            let shifted = try keyEvent(code, characters: key, modifiers: keypadFlags.union(.shift))

            let isEnter = code != 49
            #expect(workspace.handleReviewShortcut(repeated, surfaceMode: .grid) == isEnter)
            #expect(!workspace.handleReviewShortcut(shifted, surfaceMode: .grid))
            #expect(tab.mode == .grid)
            #expect(windows.isEmpty)

            if isEnter {
                #expect(workspace.handleReviewShortcut(press, surfaceMode: .grid))
            } else {
                #expect(!workspace.handleReviewShortcut(press, surfaceMode: .grid))
                workspace.showPreview()
            }
            #expect(tab.mode == .preview)
            #expect(tab.focused == captures[0])
            #expect(tab.selection == [captures[0].id])
            #expect(windows == [.preview])
            #expect(!workspace.handleReviewShortcut(press, surfaceMode: .preview))
            #expect(tab.mode == .preview)
        }
    }

    @Test(arguments: [true, false])
    func compareKeysSelectAnOrientationInPlaceAndKeepTheCandidate(vFirst: Bool) async throws {
        try await withReview { workspace, tab, captures in
            let reference = captures[0]
            let candidate = captures[1]
            let next = captures[2]
            tab.mode = .preview
            tab.reference = reference.id
            tab.choose(candidate.id, extending: false, toggling: false)
            tab.scope = .picks
            tab.updateVisible(marks: [candidate.id: LocalMark(picked: true), next.id: LocalMark(picked: true)], ratings: [:])
            #expect(!tab.visible.contains(reference))
            var windows: [ReviewWindow] = []
            workspace.presentReviewWindow = { windows.append($0) }
            let enter = try keyEvent(vFirst ? 9 : 4, characters: vFirst ? "v" : "h")
            let alternate = try keyEvent(vFirst ? 4 : 9, characters: vFirst ? "h" : "v")
            let single = try keyEvent(31, characters: "o")
            let repeated = try keyEvent(vFirst ? 9 : 4, characters: vFirst ? "v" : "h", isRepeat: true)
            let shifted = try keyEvent(vFirst ? 9 : 4, characters: vFirst ? "v" : "h", modifiers: .shift)
            let command = try keyEvent(vFirst ? 9 : 4, characters: vFirst ? "v" : "h", modifiers: .command)

            #expect(!workspace.handleReviewShortcut(enter, surfaceMode: .grid))
            #expect(!workspace.handleReviewShortcut(shifted, surfaceMode: .preview))
            #expect(!workspace.handleReviewShortcut(command, surfaceMode: .preview))
            #expect(tab.mode == .preview)

            #expect(workspace.handleReviewShortcut(enter, surfaceMode: .preview))
            #expect(tab.mode == .compare)
            #expect(tab.previewLayout == (vFirst ? .vertical : .horizontal))
            #expect(tab.pinned == reference)
            #expect(tab.focused == candidate)
            #expect(workspace.handleReviewShortcut(repeated, surfaceMode: .compare))
            #expect(tab.mode == .compare)
            workspace.moveFocus(by: 1, surfaceMode: .compare)
            #expect(tab.focused == next)
            #expect(tab.selection == [next.id])

            #expect(workspace.handleReviewShortcut(alternate, surfaceMode: .compare))
            #expect(tab.previewLayout == (vFirst ? .horizontal : .vertical))
            #expect(workspace.handleReviewShortcut(alternate, surfaceMode: .compare))
            #expect(tab.previewLayout == (vFirst ? .horizontal : .vertical))
            #expect(tab.pinned == reference)
            #expect(tab.focused == next)
            #expect(tab.selection == [next.id])
            #expect(workspace.handleReviewShortcut(single, surfaceMode: .compare))
            #expect(tab.mode == .preview)
            #expect(tab.previewLayout == .single)
            #expect(tab.pinned == reference)
            #expect(tab.focused == next)
            #expect(tab.selection == [next.id])
            #expect(windows.isEmpty)
        }
    }

    @Test func closingPreviewRevealsItsCurrentFrameAndKeepsMultipleSelection() async throws {
        try await withReview { workspace, tab, captures in
            let (first, reference, candidate, last) = (captures[0], captures[1], captures[2], captures[3])
            let batch = Set([first.id, last.id])
            tab.mode = .grid
            tab.selection = batch
            tab.focus = reference.id
            tab.reference = reference.id
            let escape = try keyEvent(53, characters: "\u{1B}")

            workspace.showPreview()
            #expect(tab.mode == .preview)
            #expect(tab.focused == reference)
            #expect(tab.selection == batch)
            workspace.setPreviewLayout(.horizontal)
            #expect(tab.mode == .compare)
            #expect(tab.focused == first)
            #expect(tab.selection == batch)
            workspace.moveFocus(by: 1, surfaceMode: .compare)
            #expect(tab.focused == candidate)
            #expect(tab.selection == batch)
            workspace.activityDetailsWindow = .preview
            #expect(workspace.handleReviewShortcut(escape, surfaceMode: .compare))
            #expect(workspace.activityDetailsWindow == nil)
            #expect(tab.mode == .compare)
            #expect(tab.focused == candidate)
            #expect(workspace.handleReviewShortcut(escape, surfaceMode: .compare))
            #expect(tab.mode == .grid)
            #expect(tab.focused == candidate)
            #expect(tab.selection == batch)
            #expect(tab.contactSheetReveal?.captureID == candidate.id)
        }
    }

    @Test func onePhotoCannotEnterCompare() async throws {
        try await withReview(photoNames: ["Only.JPG"]) { workspace, tab, captures in
            tab.mode = .preview
            tab.choose(captures[0].id, extending: false, toggling: false)
            let key = try keyEvent(9, characters: "v")
            #expect(!workspace.handleReviewShortcut(key, surfaceMode: .preview))
            var requestedWindows: [ReviewWindow] = []
            workspace.presentReviewWindow = { requestedWindows.append($0) }
            workspace.setPreviewLayout(.vertical, from: .contactSheet)
            #expect(requestedWindows.isEmpty)
            #expect(tab.mode == .preview)
            #expect(tab.reference == nil)
            #expect(tab.focused == captures[0])
            #expect(!workspace.canOpenComparison)
        }
    }

    @Test func closingPreviewWithContactSheetClosedDoesNotReopenIt() async throws {
        try await withReview { workspace, tab, captures in
            tab.choose(captures[0].id, extending: false, toggling: false)
            let preview = NSWindow()
            workspace.previewWindow = preview
            var requestedWindows: [ReviewWindow] = []
            workspace.presentReviewWindow = { requestedWindows.append($0) }

            withExtendedLifetime(preview) { workspace.reviewWindowDidClose(.preview) }

            #expect(requestedWindows.isEmpty)
            #expect(tab.mode == .grid)
            #expect(tab.contactSheetReveal == nil)
        }
    }

    @Test func previewZoomStepsBetweenFitAndActualSize() {
        #expect(PreviewMagnification.fit.stepped(by: 1) == .towardPixels(0.25))
        #expect(PreviewMagnification.towardPixels(0.25).stepped(by: -1) == .fit)
        #expect(PreviewMagnification.pixels.stepped(by: -1) == .towardPixels(0.75))
        #expect(PreviewMagnification.towardPixels(0.75).stepped(by: 1) == .pixels)
    }

    @Test func contactSheetTagUsesFilteredSelectionAndPreviewTagUsesOnlyTheCurrentFrame() async throws {
        let names = (1...48).map { String(format: "Frame%03d.JPG", $0) } + ["Excluded.JPG"]
        try await withReview(photoNames: names) { workspace, tab, captures in
            let first = try #require(captures.first { $0.filename == "Frame001.JPG" })
            let last = try #require(captures.first { $0.filename == "Frame048.JPG" })
            let excluded = try #require(captures.first { $0.filename == "Excluded.JPG" })
            let tag = try keyEvent(17, characters: "t")
            let repeatedTag = try keyEvent(17, characters: "t", isRepeat: true)
            workspace.preferences.autoAdvance = false
            workspace.saved.marks[first.id] = LocalMark(picked: true)
            tab.mode = .grid
            tab.focus = first.id
            tab.selection = [first.id, last.id, excluded.id]
            tab.filenameQuery = "Frame"
            tab.updateVisible(marks: workspace.saved.marks, ratings: [:])

            try await withPinchGrid(workspace, tab) { _, scroll, _, layout in
                let lastPosition = try #require(tab.position[last.id])
                let frame = try #require(layout.layoutAttributesForItem(at: IndexPath(item: lastPosition, section: 0))?.frame)
                try #require(!scroll.documentVisibleRect.intersects(frame))
                try #require(tab.selection.contains(excluded.id))
                #expect(workspace.handleReviewShortcut(tag, surfaceMode: .grid))
                #expect(workspace.saved.marks[first.id]?.picked == true)
                #expect(workspace.saved.marks[last.id]?.picked == true)
                #expect(workspace.saved.marks[excluded.id]?.picked != true)

                #expect(workspace.handleReviewShortcut(repeatedTag, surfaceMode: .grid))
                #expect(workspace.saved.marks[last.id]?.picked == true)
                #expect(workspace.handleReviewShortcut(tag, surfaceMode: .grid))
                #expect(workspace.saved.marks[first.id]?.picked == false)
                #expect(workspace.saved.marks[last.id]?.picked == false)

                let preview = try makePresentedPreviewWindow(workspace, tab: tab, capture: first)
                defer { preview.contentView = nil }
                #expect(workspace.handleReviewShortcut(tag, surfaceMode: .preview))
                #expect(workspace.saved.marks[first.id]?.picked == true)
                #expect(workspace.saved.marks[last.id]?.picked == false)

                tab.selection.removeAll()
                #expect(workspace.handleReviewShortcut(tag, surfaceMode: .grid))
                #expect(workspace.saved.marks[first.id]?.picked == false)
            }
        }
    }

    @Test func closingCompareRevealsFilteredFallbackWhenTheCandidateDisappears() async throws {
        try await withReview { workspace, tab, captures in
            let reference = captures[0]
            tab.reference = reference.id
            tab.choose(captures[1].id, extending: false, toggling: false)
            tab.scope = .picks
            tab.sort = .captured
            tab.reverse = true
            tab.updateVisible(marks: [reference.id: LocalMark(picked: true)], ratings: [:])
            #expect(tab.focused == nil)

            workspace.closePreview()
            #expect(tab.mode == .grid)
            #expect(tab.scope == .picks)
            #expect(tab.sort == .captured)
            #expect(tab.reverse)
            #expect(tab.focused == reference)
            #expect(tab.selection == [reference.id])
            #expect(tab.contactSheetReveal?.captureID == reference.id)
        }
    }

    @Test func returningToOnePhotoWorksWhenAFilterHidesTheCandidate() async throws {
        try await withReview { workspace, tab, captures in
            let reference = captures[0]
            tab.reference = reference.id
            tab.choose(captures[1].id, extending: false, toggling: false)
            tab.scope = .picks
            tab.updateVisible(marks: [reference.id: LocalMark(picked: true)], ratings: [:])
            #expect(tab.focused == nil)

            let single = try keyEvent(31, characters: "o")
            #expect(workspace.handleReviewShortcut(single, surfaceMode: .compare))
            #expect(tab.previewLayout == .single)
            #expect(tab.pinned == reference)
            #expect(tab.focused == reference)
        }
    }

    @Test func previewFilmstripPicksOneFrameAndKeepsAnInheritedBatchUntilAnAction() async throws {
        try await withReview { workspace, tab, captures in
            let batch: Set<PhotoCapture.ID> = [captures[0].id, captures[1].id]
            tab.mode = .preview
            tab.focus = captures[0].id
            tab.selection = batch
            workspace.preferences.autoAdvance = false

            try await withPinchGrid(workspace, tab, filmstrip: true) { controller, _, filmstrip, _ in
                controller.surfaceMode = .preview
                controller.update(generation: tab.layoutGeneration, size: 106)
                @MainActor func restoreBatch() {
                    tab.focus = captures[0].id
                    tab.selection = batch
                }
                #expect(!filmstrip.allowsMultipleSelection)
                #expect(tab.selection == batch)
                #expect(workspace.capturesForDragging(captures[0]).map(\.id) == Array(captures.prefix(2).map(\.id)))
                filmstrip.selectAll(nil)
                #expect(tab.selection == batch)
                let selectAll = try keyEvent(0, characters: "a", modifiers: .command)
                #expect(controller.handleFilmstripSelectionKey(selectAll))
                #expect(tab.selection == batch)

                let second = IndexPath(item: try #require(tab.position[captures[1].id]), section: 0)
                controller.choose(at: second, modifiers: [.command, .shift])
                #expect(tab.focus == captures[1].id && tab.selection == [captures[1].id])
                controller.choose(at: second, modifiers: .command)
                #expect(tab.focus == captures[1].id && tab.selection == [captures[1].id])

                restoreBatch()
                let arrow = try keyEvent(124, characters: "\u{F703}", modifiers: [.shift, .numericPad])
                #expect(controller.handleFilmstripSelectionKey(arrow))
                #expect(tab.focus == captures[1].id && tab.selection == [captures[1].id])

                restoreBatch()
                let menu = try #require(controller.contextMenu(at: second))
                #expect(tab.focus == captures[0].id && tab.selection == batch)
                let tag = menu.indexOfItem(withTitle: "Tag Frame")
                try #require(tag >= 0)
                menu.performActionForItem(at: tag)
                #expect(tab.focus == captures[1].id && tab.selection == [captures[1].id])
                #expect(workspace.saved.marks[captures[1].id]?.picked == true)
                #expect(workspace.saved.marks[captures[0].id]?.picked != true)
            }
        }
    }

    @Test(arguments: [true, false])
    func pinnedPhotoMenuWaitsForPendingBatchMetadataDecision(filmstrip: Bool) async throws {
        try await withReview { workspace, tab, captures in
            let reference = captures[0], candidate = captures[1]
            let batch: Set<PhotoCapture.ID> = [candidate.id, captures[2].id]
            tab.reference = reference.id
            tab.focus = candidate.id
            tab.selection = batch
            workspace.preferences.autoAdvance = false

            workspace.refreshSelectionMetadata()
            await workspace.selectionMetadataLoadTask?.value
            let draft = try #require(workspace.selectionMetadataSession)
            workspace.editSelectionMetadata(.metadata(.headline), value: .text("Uncommitted headline"), in: draft.scope)
            try #require(draft.isDirty)

            try await withPinchGrid(workspace, tab, filmstrip: filmstrip) { controller, _, _, _ in
                controller.surfaceMode = filmstrip ? .compare : .grid
                controller.update(generation: tab.layoutGeneration, size: 106)
                let pin = IndexPath(item: try #require(tab.position[reference.id]), section: 0)
                let menu = try #require(controller.contextMenu(at: pin))
                let tag = menu.indexOfItem(withTitle: "Tag Frame")
                try #require(tag >= 0)
                #expect(workspace.selectionMetadataState.departure == nil)
                #expect(tab.focus == candidate.id && tab.selection == batch)

                menu.performActionForItem(at: tag)
                let cancelled = try #require(workspace.selectionMetadataState.departure)
                #expect(tab.mode == .compare)
                #expect(tab.focus == candidate.id && tab.selection == batch)
                #expect(workspace.saved.marks[reference.id]?.picked != true)
                workspace.resolveSelectionMetadataDeparture(cancelled, decision: .cancel)
                #expect(tab.focus == candidate.id && tab.selection == batch && draft.isDirty)

                menu.performActionForItem(at: tag)
                let discarded = try #require(workspace.selectionMetadataState.departure)
                workspace.resolveSelectionMetadataDeparture(discarded, decision: .discard)
                #expect(!draft.isDirty)
                #expect(tab.focus == reference.id && tab.selection == [reference.id])
                #expect(workspace.saved.marks[reference.id]?.picked == true)
                #expect(workspace.saved.marks[candidate.id]?.picked != true)
            }
        }
    }

    @Test func compareFilmstripKeepsThePinDistinctAndTargetsItsOwnFileActions() async throws {
        try await withReview { workspace, tab, captures in
            let reference = captures[0]
            let candidate = captures[1]
            tab.reference = reference.id
            workspace.select(candidate.id, surfaceMode: .compare)
            workspace.preferences.autoAdvance = false
            try await withPinchGrid(workspace, tab, filmstrip: true) { controller, _, _, _ in
                controller.surfaceMode = .compare
                controller.update(generation: tab.layoutGeneration, size: 106)
                let pin = IndexPath(item: try #require(tab.position[reference.id]), section: 0)
                controller.choose(at: pin, modifiers: [])
                #expect(tab.mode == .compare)
                #expect(tab.focused == candidate)
                #expect(tab.selection == [candidate.id])

                controller.choose(at: pin, modifiers: .command)
                #expect(tab.selection == [candidate.id])
                #expect(tab.focused == candidate)
                let menu = try #require(controller.contextMenu(at: pin))
                #expect(tab.mode == .compare)
                #expect(tab.focused == candidate)
                #expect(tab.selection == [candidate.id])
                let tagIndex = menu.indexOfItem(withTitle: "Tag Frame")
                try #require(tagIndex >= 0)
                menu.performActionForItem(at: tagIndex)
                #expect(tab.mode == .preview)
                #expect(tab.focused == reference)
                #expect(tab.selection == [reference.id])
                #expect(workspace.saved.marks[reference.id]?.picked == true)
                #expect(workspace.saved.marks[candidate.id]?.picked != true)

                workspace.setPreviewLayout(.horizontal)
                controller.surfaceMode = .compare
                #expect(tab.focused == candidate)
                controller.choose(at: pin, modifiers: [], opensPreview: true)
                #expect(tab.mode == .preview)
                #expect(tab.focused == reference)
                #expect(tab.pinned == reference)
            }
        }
    }

    @Test func selectingThePinInTheContactSheetKeepsTheClickedPhotoAsTheMarkTarget() async throws {
        try await withReview { workspace, tab, captures in
            let reference = captures[0]
            let candidate = captures[1]
            tab.reference = reference.id
            workspace.select(candidate.id, surfaceMode: .compare)
            try await withPinchGrid(workspace, tab) { controller, _, _, _ in
                let pin = IndexPath(item: try #require(tab.position[reference.id]), section: 0)
                try workspace.admitHandoff([reference])
                #expect(workspace.canBeginCopyPhotos && workspace.canRename)
                let menu = try #require(controller.contextMenu(at: pin))
                #expect(tab.mode == .compare)
                #expect(tab.focused == candidate)
                #expect(tab.selection == [reference.id])
                #expect(menu.indexOfItem(withTitle: "Copy Photos…") == -1)
                #expect(menu.indexOfItem(withTitle: "Rename Selection…") == -1)
                workspace.releaseHandoffAdmission()
                let tagIndex = menu.indexOfItem(withTitle: "Tag Frame")
                try #require(tagIndex >= 0)
                menu.performActionForItem(at: tagIndex)
                #expect(tab.mode == .compare)
                #expect(tab.focused == reference)
                #expect(workspace.saved.marks[reference.id]?.picked == true)
                #expect(workspace.saved.marks[candidate.id]?.picked != true)

                workspace.select(candidate.id, surfaceMode: .grid)
                controller.choose(at: pin, modifiers: [])
                #expect(tab.mode == .compare)
                #expect(tab.focused == reference)
                #expect(tab.selection == [reference.id])
                #expect(tab.pinned == reference)
                workspace.toggleReviewTag(surfaceMode: .grid)
                #expect(workspace.saved.marks[reference.id]?.picked == false)
                #expect(workspace.saved.marks[candidate.id]?.picked != true)
            }
        }
    }

    @Test(arguments: [ReviewMode.preview, .compare])
    func closingPreviewRevealsTheSameFocusAfterTheContactSheetWasScrolledAway(_ mode: ReviewMode) async throws {
        let names = (1...48).map { String(format: "Frame%03d.JPG", $0) }
        try await withReview(photoNames: names) { workspace, tab, captures in
            let focused = try #require(captures.last)
            tab.mode = mode
            tab.choose(focused.id, extending: false, toggling: false)

            try await withPinchGrid(workspace, tab) { controller, scroll, _, layout in
                let focusedRow = IndexPath(item: captures.count - 1, section: 0)
                let focusedFrame = try #require(layout.layoutAttributesForItem(at: focusedRow)?.frame)
                @MainActor func scrollToTop() {
                    scroll.contentView.scroll(to: .zero)
                    scroll.reflectScrolledClipView(scroll.contentView)
                    scroll.layoutSubtreeIfNeeded()
                }
                scrollToTop()
                try #require(!scroll.documentVisibleRect.intersects(focusedFrame))

                let preview = NSWindow()
                workspace.previewWindow = preview
                withExtendedLifetime(preview) { workspace.reviewWindowDidClose(.preview) }
                let reveal = try #require(tab.contactSheetReveal)
                controller.update(generation: tab.layoutGeneration, size: workspace.preferences.thumbnailSize, revealRequest: reveal)
                let deadline = ContinuousClock.now + .seconds(2)
                while !scroll.documentVisibleRect.intersects(focusedFrame), ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(10))
                    scroll.layoutSubtreeIfNeeded()
                }

                #expect(reveal.captureID == focused.id)
                #expect(tab.focused == focused)
                #expect(scroll.documentVisibleRect.intersects(focusedFrame))
                scrollToTop()
                controller.update(generation: tab.layoutGeneration, size: workspace.preferences.thumbnailSize, revealRequest: reveal)
                #expect(!scroll.documentVisibleRect.intersects(focusedFrame))
            }
        }
    }

    @Test func commandOneAppliesRedInContactSheetAndPreview() async throws {
        try await withReview { workspace, tab, captures in
            workspace.preferences.autoAdvance = false
            let commandOne = try keyEvent(18, characters: "1", modifiers: .command)
            let showContactSheet = try keyEvent(18, characters: "1", modifiers: [.command, .option])
            let color = try #require(LocalLabel(photoMechanicClass: 1))

            for (frame, mode) in zip(captures, [ReviewMode.grid, .preview]) {
                tab.choose(frame.id, extending: false, toggling: false)
                let preview = mode == .preview ? try makePresentedPreviewWindow(workspace, tab: tab, capture: frame) : nil
                defer { preview?.contentView = nil }
                #expect(workspace.handleReviewShortcut(commandOne, surfaceMode: mode))
                await workspace.focusedMetadataWrites[frame.id]?.value
                #expect(try await workspace.metadata.read(frame.sidecar).metadata.label == color.title)
            }
            #expect(!workspace.handleReviewShortcut(showContactSheet, surfaceMode: .preview))
        }
    }

    @Test func filterShortcutsKeepBothGridsLinkedWithAReverseSortAndSelectedBatch() async throws {
        let filenames = ["A.JPG", "B.JPG", "C.JPG", "D.JPG", "E.JPG", "F.JPG"]
        try await withReview(photoNames: filenames) { workspace, tab, captures in
            let savedMarks: [(Int, LocalLabel)] = [
                (1, .red), (2, .green), (3, .red), (4, .blue), (4, .red), (5, .blue)
            ]
            var sidecars: [URL: Data] = [:]
            for (capture, (rating, label)) in zip(captures, savedMarks) {
                let snapshot = try await workspace.metadata.read(capture.sidecar)
                _ = try await workspace.metadata.apply(
                    XMPPatch(rating: .set(rating), label: .set(label.title)), to: capture.sidecar,
                    expected: snapshot.version, sourceFiles: [capture.primary]
                )
                sidecars[capture.sidecar] = try Data(contentsOf: capture.sidecar)
            }
            tab.sort = .rating
            tab.reverse = true
            workspace.changeFilters()
            await tab.allRatingsTask?.value

            workspace.select(captures[4].id, surfaceMode: .grid)
            workspace.select(captures[3].id, modifiers: .command, surfaceMode: .grid)
            workspace.openPreviewFromContactSheet()
            let batch: Set<String> = [captures[3].id, captures[4].id]
            let blue = try #require(ReviewFilterCommand.label(.blue).functionKey)
            let red = try #require(ReviewFilterCommand.label(.red).functionKey)
            let four = try #require(ReviewFilterCommand.rating(4).functionKey)
            let blueKey = try keyEvent(96, characters: String(blue), modifiers: [.command, .control])
            let redKey = try keyEvent(122, characters: String(red), modifiers: [.command, .control])
            let fourKey = try keyEvent(118, characters: String(four), modifiers: [.command, .shift])

            try await withPinchGrid(workspace, tab) { contact, _, grid, _ in
                try await withPinchGrid(workspace, tab, filmstrip: true) { preview, _, filmstrip, _ in
                    @MainActor func verify(
                        _ indices: [Int], focus: Int, visibleBatch: [Int], sort: ReviewSort = .rating
                    ) throws {
                        let ids = indices.map { captures[$0].id }
                        for (controller, view) in [(contact, grid), (preview, filmstrip)] {
                            controller.update(generation: tab.layoutGeneration, size: workspace.preferences.thumbnailSize)
                            let source = try #require(view.dataSource as? NSCollectionViewDiffableDataSource<Int, String>)
                            #expect(source.snapshot().itemIdentifiers == ids)
                        }
                        #expect(tab.focus == captures[focus].id)
                        #expect(tab.selection == batch)
                        #expect(workspace.currentSelection.map(\.id) == visibleBatch.map { captures[$0].id })
                        #expect(tab.sort == sort)
                        #expect(tab.reverse)
                    }

                    try verify([0, 1, 2, 4, 3, 5], focus: 3, visibleBatch: [4, 3])
                    #expect(workspace.handleReviewShortcut(blueKey, surfaceMode: .grid))
                    try verify([0, 1, 2, 4], focus: 4, visibleBatch: [4])
                    #expect(workspace.handleReviewShortcut(fourKey, surfaceMode: .preview))
                    try verify([0, 1, 2], focus: 0, visibleBatch: [])
                    #expect(workspace.handleReviewShortcut(blueKey, surfaceMode: .preview))
                    try verify([0, 1, 2, 5], focus: 0, visibleBatch: [])
                    #expect(workspace.handleReviewShortcut(fourKey, surfaceMode: .grid))
                    try verify([0, 1, 2, 4, 3, 5], focus: 0, visibleBatch: [4, 3])

                    workspace.saved.marks[captures[0].id] = LocalMark(picked: true)
                    workspace.saved.marks[captures[4].id] = LocalMark(picked: true)
                    workspace.selectCustomSort(ReviewCustomSortPreset.defaults[2], in: tab)
                    let pending = try #require(tab.customSortTask)
                    #expect(tab.customSortPending)
                    // Keep the main actor through both key events so the worker cannot publish yet.
                    try verify([5, 4, 3, 2, 1, 0], focus: 0, visibleBatch: [4, 3], sort: .custom)
                    #expect(workspace.handleReviewShortcut(redKey, surfaceMode: .grid))
                    try verify([5, 3, 1], focus: 3, visibleBatch: [3], sort: .custom)
                    #expect(workspace.handleReviewShortcut(fourKey, surfaceMode: .preview))
                    try verify([5, 1], focus: 5, visibleBatch: [], sort: .custom)
                    #expect(tab.customSortPending)

                    await pending.value
                    #expect(!tab.customSortPending)
                    try verify([1, 5], focus: 5, visibleBatch: [], sort: .custom)
                    #expect(workspace.handleReviewShortcut(redKey, surfaceMode: .preview))
                    try verify([0, 2, 1, 5], focus: 5, visibleBatch: [], sort: .custom)
                    #expect(workspace.handleReviewShortcut(fourKey, surfaceMode: .grid))
                    try verify([4, 0, 2, 1, 5, 3], focus: 5, visibleBatch: [4, 3], sort: .custom)
                }
            }
            #expect(workspace.focusedMetadataWrites.isEmpty)
            for (url, bytes) in sidecars { #expect(try Data(contentsOf: url) == bytes) }
        }
    }

    @Test func reviewShortcutRoutingDefersToTextControlsAndOtherWindows() async throws {
        try await withReview { workspace, _, _ in
            let grid = NSWindow()
            let preview = NSWindow()
            let otherWindow = NSWindow()
            workspace.contactSheetWindow = grid
            workspace.previewWindow = preview
            #expect(workspace.permitsReviewShortcuts(in: grid, surfaceMode: .grid))
            #expect(workspace.permitsReviewShortcuts(in: preview, surfaceMode: .preview))
            #expect(!workspace.permitsReviewShortcuts(in: grid, surfaceMode: .compare))
            #expect(!workspace.permitsReviewShortcuts(in: otherWindow, surfaceMode: .preview))

            let editor = NSTextView()
            preview.contentView = editor
            try #require(preview.makeFirstResponder(editor))
            #expect(!workspace.permitsReviewShortcuts(in: preview, surfaceMode: .preview))
            editor.insertText("v h", replacementRange: NSRange(location: NSNotFound, length: 0))
            #expect(editor.string == "v h")
            try #require(preview.makeFirstResponder(nil))

            workspace.showTemplateEditor = true
            #expect(!workspace.permitsReviewShortcuts(in: preview, surfaceMode: .preview))
            #expect(!workspace.permitsReviewShortcuts(in: grid, surfaceMode: .grid))
            workspace.showTemplateEditor = false
            #expect(workspace.permitsReviewShortcuts(in: preview, surfaceMode: .preview))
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
            let exportWindow = TransferTestWindow()
            workspace.contactSheetWindow = contactSheet
            workspace.previewWindow = preview
            var presentations: [TransferWindow] = []
            workspace.presentTransferWindow = { presentations.append($0) }
            #expect(workspace.permitsReviewCommands(in: preview))
            #expect(!workspace.permitsReviewCommands(in: exportWindow))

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
            #expect(!workspace.permitsReviewCommands(in: copyWindow))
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

    @Test func thumbnailSelectionStylingFollowsSelectionRatherThanFocus() async throws {
        try await withReview { workspace, tab, captures in
            let capture = captures[0]
            let request = ReviewImageRequest(
                url: capture.primary.url, revision: "selection-test", isRAW: false,
                representation: .thumbnail, maximumPixelSize: 176
            )
            let tile = PhotoTile(nibName: nil, bundle: nil)
            tile.view.appearance = NSAppearance(named: .aqua)
            defer { tile.cancelVisible() }
            let layer = try #require(tile.view.layer)

            @MainActor func show(selected: Bool, focused: Bool) {
                tile.show(capture: capture, request: request, mark: LocalMark(), rating: 3,
                          selected: selected, focused: focused, workspace: workspace, lease: tab.lease)
            }

            show(selected: true, focused: true)
            #expect(layer.borderWidth == 2)
            show(selected: false, focused: true)
            #expect(layer.borderWidth == 0)
            #expect(tile.view.accessibilityHelp() == "Current frame")
            show(selected: false, focused: false)
            #expect(layer.borderWidth == 0)
            #expect(tile.view.accessibilityHelp() == nil)
            show(selected: true, focused: false)
            #expect(layer.borderWidth == 1.5)

            tile.view.appearance = NSAppearance(named: .darkAqua)
            #expect(layer.borderWidth == 0)
            #expect(layer.backgroundColor == ReviewTheme.selectedTile.cgColor)
            #expect(layer.shadowOpacity > 0)
            show(selected: false, focused: true)
            #expect(layer.backgroundColor == nil)
            #expect(layer.shadowOpacity == 0)
            #expect(tile.view.accessibilityHelp() == "Current frame")
        }
    }

    @Test func knownPhotosCanBeScrolledAndSelectedBeforeTheirThumbnailsLoad() async throws {
        let names = (1...96).map { String(format: "Frame %03d.JPG", $0) }
        try await withReview(photoNames: names) { workspace, tab, captures in
            try await withPinchGrid(workspace, tab) { controller, scroll, grid, layout in
                let start = IndexPath(item: 0, section: 0)
                let target = IndexPath(item: 64, section: 0)
                let nextFrame = try #require(layout.layoutAttributesForItem(at: target)?.frame)
                let viewport = scroll.contentView.bounds
                let firstRow = layout.layoutAttributesForElements(in: viewport).map(\.frame)
                    .filter { $0.minY == OriginalAspectGeometry.inset }
                let gutter = OriginalAspectGeometry.spacing
                #expect(firstRow.count == 5)
                #expect(abs((firstRow.first?.minX ?? 0) - gutter) < 1e-6)
                #expect(abs(viewport.width - (firstRow.last?.maxX ?? 0) - gutter) < 1e-6)
                #expect(layout.collectionViewContentSize.height > scroll.contentView.bounds.height)
                #expect(!scroll.documentVisibleRect.intersects(nextFrame))
                grid.layoutSubtreeIfNeeded()
                let first = try #require(grid.item(at: start) as? PhotoTile)
                #expect(first.view.accessibilityLabel()?.contains(names[0]) == true)
                #expect(first.view.accessibilityHelp()?.contains("Thumbnail loading") == true)
                #expect(first.view.subviews.first?.layer?.contents == nil)

                // There is no suspension point before the scroll, so the main-actor decode
                // tasks cannot have completed even on a fast filesystem.
                scroll.contentView.scroll(to: CGPoint(x: 0, y: nextFrame.minY))
                scroll.reflectScrolledClipView(scroll.contentView)
                scroll.layoutSubtreeIfNeeded()
                grid.layoutSubtreeIfNeeded()
                #expect(scroll.documentVisibleRect.intersects(nextFrame))
                let next = try #require(grid.item(at: target) as? PhotoTile)
                #expect(next.view.accessibilityLabel()?.contains(names[target.item]) == true)
                #expect(next.view.accessibilityHelp() == "Thumbnail loading")
                #expect(next.view.subviews.first?.layer?.contents == nil)
                #expect(next.view.accessibilityPerformPress())
                #expect(tab.selection == [captures[target.item].id])
                #expect(layout.layoutAttributesForItem(at: target)?.frame == nextFrame)
            }
        }
    }

    @Test func contactSheetWheelRevealsTheFolderShelfAboveTheFirstRow() async throws {
        let names = (1...96).map { String(format: "Frame %03d.JPG", $0) }
        try await withReview(photoNames: names) { workspace, tab, _ in
            try await withPinchGrid(workspace, tab) { _, scroll, _, layout in
                try #require(layout.collectionViewContentSize.height > scroll.documentVisibleRect.height)
                try #require(scroll.documentVisibleRect.minY == 0)
                scroll.scrollWheel(with: TestContactSheetWheelEvent(delta: 6, time: 0))
                #expect(scroll.contentInsets.top == ContactSheetFolderShelfStyle.current.height)
                #expect(abs(scroll.documentVisibleRect.minY + scroll.contentInsets.top) <= 1)
                scroll.scrollWheel(with: TestContactSheetWheelEvent(delta: -6, time: 0.1))
                #expect(scroll.contentInsets.top == 0)
                #expect(scroll.documentVisibleRect.minY > 0)
                scroll.scrollWheel(with: TestContactSheetWheelEvent(delta: 6, time: 0.2))
                #expect(scroll.contentInsets.top == 0)
            }
        }
    }

    @Test func contactSheetPreloadsTheNextOffscreenRow() async throws {
        let tileSize = CGSize(width: 64, height: 64)
        let image = NSImage(size: tileSize, flipped: false) { bounds in
            NSColor.systemTeal.setFill()
            bounds.fill()
            return true
        }
        let bitmap = try #require(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
        let jpeg = try #require(bitmap.representation(using: .jpeg, properties: [:]))
        let names = (1...96).map { String(format: "Frame %03d.JPG", $0) }
        try await withReview(photoNames: names, photoData: jpeg) { workspace, tab, _ in
            try await withPinchGrid(workspace, tab) { _, scroll, _, layout in
                let viewport = scroll.documentVisibleRect
                let size = OriginalAspectGeometry.contactSheetColumns(width: viewport.width, preferredWidth: 176).side
                let scale = try #require(scroll.window?.backingScaleFactor)
                let pixels = max(128, Int(ceil(size * scale / 64)) * 64)
                let candidates = layout.layoutAttributesForElements(in: CGRect(
                    x: viewport.minX, y: viewport.maxY, width: viewport.width, height: viewport.height
                ))
                let next = try #require(candidates.first { $0.frame.minY >= viewport.maxY })
                let index = try #require(next.indexPath)
                let request = reviewRequest(tab.visible[index.item], representation: .thumbnail, pixels: pixels,
                                            pairedJPEG: workspace.preferences.preferPairedJPEG)
                for _ in 0..<100 {
                    if workspace.media.peekCachedGridThumbnail(for: request) != nil { break }
                    try await Task.sleep(for: .milliseconds(10))
                }
                #expect(workspace.media.peekCachedGridThumbnail(for: request) != nil)
                #expect(!scroll.documentVisibleRect.intersects(next.frame))
            }
        }
    }

    @Test func contactSheetRoutesPinchThroughTheGridAndScrollView() async throws {
        try await withReview { workspace, tab, captures in
            try await withPinchGrid(workspace, tab) { controller, scroll, grid, layout in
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
            try await withPinchGrid(workspace, tab) { controller, scroll, grid, layout in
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
                #expect(updated.width > original.width)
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
            try await withPinchGrid(workspace, tab, filmstrip: true) { controller, _, grid, _ in
                let location = grid.convert(CGPoint(x: 100, y: 45), to: nil)
                let event = TestPinchEvent(phase: .began, amount: 0.25, location: location)
                #expect(!controller.handleThumbnailPinch(event))
                #expect(workspace.preferences.thumbnailSize == 176)
            }

            var quit: Task<Bool, Never>?
            try await withPinchGrid(workspace, tab) { controller, _, grid, _ in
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

    private func keyEvent(
        _ code: UInt16, characters: String, modifiers: NSEvent.ModifierFlags = [], isRepeat: Bool = false
    ) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
            windowNumber: 0, context: nil, characters: characters, charactersIgnoringModifiers: characters,
            isARepeat: isRepeat, keyCode: code
        ))
    }

    private func withPinchGrid(
        _ workspace: Workspace, _ tab: ReviewTab, filmstrip: Bool = false,
        _ body: @MainActor (GridController, NSScrollView, GridSurface, OriginalAspectLayout) async throws -> Void
    ) async throws {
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
        if !filmstrip { workspace.contactSheetWindow = window }
        defer {
            controller.cancelPrefetch()
            window.contentView = nil
        }
        window.reportVisible(true)
        scroll.layoutSubtreeIfNeeded()
        try await body(controller, scroll, grid, layout)
    }

    private final class UnorderedTestWindow: NSWindow {
        private var simulatesVisible = false
        override var isVisible: Bool { simulatesVisible }

        func reportVisible(_ visible: Bool) {
            simulatesVisible = visible
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: self)
        }
    }

    private final class TestContactSheetWheelEvent: NSEvent {
        private let delta: CGFloat
        private let time: TimeInterval

        init(delta: CGFloat, time: TimeInterval) {
            self.delta = delta
            self.time = time
            super.init()
        }

        required init?(coder: NSCoder) { nil }

        override var type: NSEvent.EventType { .scrollWheel }
        override var scrollingDeltaX: CGFloat { 0 }
        override var scrollingDeltaY: CGFloat { delta }
        override var hasPreciseScrollingDeltas: Bool { false }
        override var phase: NSEvent.Phase { [] }
        override var momentumPhase: NSEvent.Phase { [] }
        override var timestamp: TimeInterval { time }
    }

    private func withReview(
        photoNames: [String] = ["A.JPG", "B.JPG", "C.JPG", "D.JPG"],
        photoData: Data = Data([1]),
        _ body: (Workspace, ReviewTab, [PhotoCapture]) async throws -> Void
    ) async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appending(path: "frame-review-window-" + UUID().uuidString, directoryHint: .isDirectory)
        let photos = root.appending(path: "Photos", directoryHint: .isDirectory)
        try manager.createDirectory(at: photos, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        for name in photoNames {
            try photoData.write(to: photos.appending(path: name))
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

    @Test func utilityWindowThemePreservesDarkTitlebarSeparatorAndBothAppearances() async throws {
        _ = NSApplication.shared
        let host = NSHostingController(rootView: Text("Utility").modifier(ReviewUtilityWindowTheme()))
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 480, height: 320))
        window.setFrameOrigin(NSPoint(x: -2000, y: -2000))
        window.appearance = NSAppearance(named: .darkAqua)
        window.orderBack(nil)
        defer { window.close() }
        host.view.layoutSubtreeIfNeeded()

        #expect(window.titlebarSeparatorStyle == .none)
        #expect(window.backgroundColor == ReviewTheme.toolbar)

        window.appearance = NSAppearance(named: .aqua)
        host.view.layoutSubtreeIfNeeded()

        #expect(window.titlebarSeparatorStyle == .automatic)
        #expect(window.backgroundColor == .windowBackgroundColor)
    }

    @Test func customSortShortcutsDoNotStealPlainSInTextEditorsAndRetainDownArrowInPreview() async throws {
        try await withReview { workspace, tab, captures in
            let custom = try workspace.shortcutLibrary.duplicatePreset(ShortcutPreset.defaultID, name: "Sort Keys")
            try workspace.shortcutLibrary.setBinding(ShortcutChord(key: "s"), for: .reverseSort, in: custom.id)
            try workspace.shortcutLibrary.setBinding(ShortcutChord(key: "s", modifiers: [.command, .option]),
                                                     for: .sortRating, in: custom.id)
            try workspace.shortcutLibrary.selectPreset(custom.id)

            let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 480, height: 320),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.orderBack(nil)
            defer { window.close() }
            workspace.contactSheetWindow = window

            // Plain S while editing in FilenameFindTextField or NSTextView must not trigger review shortcuts.
            let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 120, height: 24))
            window.contentView?.addSubview(editor)
            try #require(window.makeFirstResponder(editor))
            #expect(!workspace.permitsReviewShortcuts(in: window, surfaceMode: .grid))

            // On the Contact Sheet canvas, plain S toggles reverse once and updates sort-menu checkmarks.
            _ = window.makeFirstResponder(nil)
            tab.mode = .grid
            let initialReverse = tab.reverse
            let plainS = try keyEvent(1, characters: "s", modifiers: [])
            #expect(workspace.handleReviewShortcut(plainS, surfaceMode: .grid))
            #expect(tab.reverse == !initialReverse)
            #expect(ReviewSortMenuChoice(command: .reverseSort).isChecked(in: tab) == !initialReverse)

            let ratingChord = try keyEvent(1, characters: "s", modifiers: [.command, .option])
            #expect(workspace.handleReviewShortcut(ratingChord, surfaceMode: .grid))
            #expect(tab.sort == .rating)
            #expect(ReviewSortMenuChoice(command: .sortRating).isChecked(in: tab) == true)

            // Down arrow in Preview still advances to the next photo in visible order.
            tab.mode = .preview
            try #require(tab.visible.count >= 2)
            tab.choose(tab.visible[0].id, extending: false, toggling: false)
            let down = try keyEvent(125, characters: "\u{F701}", modifiers: [])
            #expect(workspace.handleReviewShortcut(down, surfaceMode: .preview))
            #expect(tab.focused == tab.visible[1])
        }
    }
}
