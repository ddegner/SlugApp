import AppKit
import Foundation
import FrameReviewCore
import Observation
import SwiftUI
import Testing
import os
@testable import FrameReviewApp

@MainActor @Suite(.serialized)
struct ReviewWindowTests {
    @Test func reviewSplitDividersPreserveDefaultsAcrossBothOrientations() {
        let size = CGSize(width: 1120, height: 720)
        let configuration = ReviewSplitConfiguration(folders: 220, details: 240, filmstrip: 112, isPreview: true)
        let layout = ReviewPaneLayout(configuration: configuration)
        let frames = layout.frames(in: size)
        #expect(frames[0].width == 220)
        #expect(frames[2].width == 240)
        #expect(frames[3].height == 112)
        for pane in [ReviewResizablePane.folders, .details, .filmstripBottom] {
            let target = layout.dividerHitArea(for: pane, in: size)
            #expect(pane == .filmstripBottom ? target.height >= 10 : target.width >= 10)
        }
        let left = ReviewPaneLayout(configuration: .init(folders: 255, details: 295, filmstrip: 179, position: .left, isPreview: true))
        #expect(left.frames(in: size)[3].width == 179)
    }

    @Test func nativeCustomizationPalettesOfferEachCommandOnce() async throws {
        try await withReview { workspace, _, _ in
            let toolbars = [
                (AnyView(WorkspaceView(workspace: workspace)), ReviewWindow.contactSheet, "contact-sheet.preview"),
                (AnyView(PreviewWindowView(workspace: workspace)), ReviewWindow.preview, "preview.export-photos")
            ]
            for (view, role, expectedCommand) in toolbars {
                let content = view.background {
                    ReviewWindowRegistration(workspace: workspace, role: role, toolbarLayout: .standard)
                }
                let host = NSHostingController(rootView: content)
                host.sceneBridgingOptions = [.toolbars]
                host.sizingOptions = []
                let window = NSWindow(contentViewController: host)
                window.isReleasedWhenClosed = false
                window.setContentSize(NSSize(width: 1380, height: 600))
                ReviewToolbarLayout.compact.apply(to: window)
                window.setFrameOrigin(NSPoint(x: -2000, y: -2000))
                window.orderBack(nil)
                defer { window.close() }

                for _ in 0..<20 where window.toolbar == nil {
                    try await Task.sleep(for: .milliseconds(25))
                }
                let toolbar = try #require(window.toolbar)
                #expect(toolbar.allowsUserCustomization)
                for _ in 0..<20 where !toolbar.itemIdentifiers.contains(role.toolbarTitleIdentifier)
                    || (role == .contactSheet && !(toolbar.delegate is ReviewToolbarPalette)) {
                    try await Task.sleep(for: .milliseconds(25))
                }
                let delegate = try #require(toolbar.delegate)
                #expect(toolbar.centeredItemIdentifiers.isEmpty)
                let defaults = try #require(delegate.toolbarDefaultItemIdentifiers?(toolbar))
                let prefix = role.toolbarItemPrefix
                let filters = ["filter-tag", "filter-stars", "filter-colors"].map {
                    NSToolbarItem.Identifier("\(prefix).\($0)")
                }
                #expect(defaults.first == role.toolbarTitleIdentifier)
                let commandSearch = NSToolbarItem.Identifier("\(prefix).find-commands")
                #expect(defaults.filter { $0 == commandSearch }.count == 1)
                toolbar.itemIdentifiers = defaults
                // The initial toolbar attachment can resize the test window.
                window.setContentSize(NSSize(width: 1380, height: 600))
                window.contentView?.superview?.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                if role == .contactSheet {
                    let visible = defaults.filter { $0 != .space && $0 != .flexibleSpace }
                    #expect(visible == [role.toolbarTitleIdentifier] + filters + [.init("contact-sheet.sort"), commandSearch])
                    #expect(defaults.last == commandSearch)
                    for action in [ReviewToolbarAction.ingest, .exportPhotos, .findFilename] {
                        #expect(!defaults.contains(.init(action.identifier(in: role))))
                    }
                    #expect(!defaults.contains(.init(expectedCommand)))
                    #expect(defaults.filter { $0 == .flexibleSpace }.count == 2)
                    #expect(defaults.contains([filters[0], .space, filters[1], .space, filters[2]]))
                    let title = try #require(toolbar.items.first?.view)
                    let find = try #require(toolbar.items.first { $0.itemIdentifier == commandSearch }?.view)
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
                    #expect(defaults.filter { $0 != .space && $0 != .flexibleSpace } == [role.toolbarTitleIdentifier, commandSearch])
                }
                let title = try #require(toolbar.items.first { $0.itemIdentifier == role.toolbarTitleIdentifier })
                #expect(title.view?.window === window)
                let allowed = try #require(delegate.toolbarAllowedItemIdentifiers?(toolbar))
                #expect(allowed.filter { $0 == .space }.count == 1)
                #expect(allowed.filter { $0 == .flexibleSpace }.count == 1)
                let commands = allowed.filter { $0 != .space && $0 != .flexibleSpace }
                #expect(commands.contains(.init(expectedCommand)))
                #expect(commands.contains(role.toolbarTitleIdentifier))
                #expect(Set(filters).isSubset(of: Set(commands)))
                #expect(!commands.contains(.init("\(prefix).filter")))
                #expect(!commands.contains(.init("\(prefix).external-editor")))
                #expect(!commands.contains(.init("\(prefix).tag")))
                let sharedCommands = ["folders", "open-folder", "ingest", "sort", "compare",
                                      "rename", "copy-photos", "export-photos", "find-filename", "find-commands", "details"]
                #expect(Set(sharedCommands.map { NSToolbarItem.Identifier("\(prefix).\($0)") }).isSubset(of: Set(commands)))
                // AppKit aborts palette presentation when a command identifier appears twice.
                #expect(Set(commands).count == commands.count)
                // Finish resize and drag-registration updates before changing the native configuration.
                try await Task.sleep(for: .milliseconds(100))
                let minimal: [NSToolbarItem.Identifier] = [role.toolbarTitleIdentifier, .flexibleSpace, .init(expectedCommand)]
                let reordered = [filters[2], role.toolbarTitleIdentifier, filters[1], .flexibleSpace, filters[0]]
                let withoutStars = reordered.filter { $0 != filters[1] }
                let repeatedSpaces = [filters[0], .space, .space, filters[1], .flexibleSpace, .flexibleSpace, filters[2]]
                for customized in [reordered, withoutStars, repeatedSpaces, minimal] {
                    toolbar.itemIdentifiers = customized
                    host.rootView = content
                    try await Task.sleep(for: .milliseconds(50))
                    #expect(window.toolbar === toolbar)
                    #expect(toolbar.itemIdentifiers == customized)
                    #expect(toolbar.delegate?.toolbarAllowedItemIdentifiers?(toolbar) == allowed)
                    for filter in filters where customized.contains(filter) {
                        #expect(toolbar.items.first { $0.itemIdentifier == filter }?.view?.window === window)
                    }
                }
            }
        }
    }

    @Test(arguments: [ColorScheme.light, .dark])
    func toolbarTagAndRatingSymbolsStayNeutralWhenFiltersChange(_ scheme: ColorScheme) async throws {
        try await withReview { workspace, tab, _ in
            tab.scope = .picks
            tab.enabledRatings = [3, 4, 5]
            // Host the native click area so the rating strip renders as it does in the toolbar.
            let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 200, height: 40),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            @MainActor func symbolLevels(_ filter: ReviewToolbarFilter, count: Int, active: Bool) throws -> [CGFloat] {
                let palette = ReviewPalette(dark: scheme == .dark, active: active, increased: false)
                let host = NSHostingView(rootView: ReviewToolbarFilterControl(filter: filter, workspace: workspace)
                    .modifier(ReviewToolbarInk())
                    .background(palette.toolbar)
                    .environment(\.colorScheme, scheme)
                    .environment(\.appearsActive, active))
                window.contentView = host
                window.setContentSize(host.fittingSize)
                host.layoutSubtreeIfNeeded()
                let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: image)
                var levels = Array(repeating: CGFloat.zero, count: count)
                var tint: CGFloat = 0
                for x in 0..<image.pixelsWide {
                    let cell = x * count / image.pixelsWide
                    for y in 0..<image.pixelsHigh {
                        guard let pixel = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                        let r = pixel.redComponent, g = pixel.greenComponent, b = pixel.blueComponent
                        tint = max(tint, max(r, g, b) - min(r, g, b))
                        levels[cell] = max(levels[cell], scheme == .dark ? r : 1 - r)
                    }
                }
                #expect(tint < 0.05)
                return levels
            }
            for (filter, count) in [(ReviewToolbarFilter.tag, 2), (.stars, 6)] {
                // AppKit converts the bitmap to the display's color profile. Compare like for like.
                let active = try symbolLevels(filter, count: count, active: true)
                let inactive = try symbolLevels(filter, count: count, active: false)
                for (front, back) in zip(active, inactive) {
                    #expect(front < 0.88)
                    if scheme == .dark { #expect(front - back > 0.035) }
                    #expect(front > 0.45)
                    #expect(back > 0.45)
                }
            }
        }
    }

    @Test(arguments: [ReviewWindow.contactSheet, .preview])
    func statusBarFilterGesturesWorkWithoutAVisibleToolbar(in role: ReviewWindow) async throws {
        try await checkFilterGestures(in: role, usingStatusBar: true)
    }

    @Test func narrowStatusBarCanCollapseTheFiltersToMakeRoomForWarnings() async throws {
        try await withReview { workspace, _, _ in
            var layout = ReviewStatusBarLayout(window: .preview)
            layout.showsAllFilters = true
            layout.setVisible(true, for: .previewZoom)
            layout.setVisible(false, for: .statusMessages)
            let savedLayout = layout.data
            workspace.defaults.set(savedLayout, forKey: ReviewWindow.preview.statusBarLayoutKey)
            workspace.reviewStatusMessage.post("Could not save the caption for the current photo", warning: true)
            let host = NSHostingController(rootView: ReviewFooter(workspace: workspace, window: .preview, height: 34) { _ in
                // Reserve the width of a fully populated Compare footer.
                Color.clear.frame(width: 280)
            })
            let size = host.sizeThatFits(in: NSSize(width: 620, height: 35))
            #expect(size.width <= 620)
            #expect(size.height <= 35)
            #expect(workspace.defaults.data(forKey: ReviewWindow.preview.statusBarLayoutKey) == savedLayout)
        }
    }

    @Test(arguments: [ReviewWindow.contactSheet, .preview])
    func toolbarFilterClicksDragsAndMenusOperateOnOneGroupAtATime(in role: ReviewWindow) async throws {
        try await checkFilterGestures(in: role, usingStatusBar: false)
    }

    private func checkFilterGestures(in role: ReviewWindow, usingStatusBar: Bool) async throws {
        // The test host runs in the background. Keep focus in the user's application.
        final class FilterWindow: NSWindow {
            var simulateKeyWindow = true
            override var isKeyWindow: Bool { simulateKeyWindow }
        }
        try await withReview { workspace, tab, photos in
            let toolbarID = "test-filters-\(UUID())"
            let key = "NSToolbar Configuration \(toolbarID)"
            defer { UserDefaults.standard.removeObject(forKey: key) }
            if role == .preview {
                // Load an already customized Preview so the strips aren't moving during clicks.
                let title = role.toolbarTitleIdentifier.rawValue
                let items = [title, "preview.filter-tag", "preview.filter-colors",
                             NSToolbarItem.Identifier.space.rawValue, "preview.filter-stars"]
                UserDefaults.standard.set(["TB Default Item Identifiers": [title], "TB Item Identifiers": items], forKey: key)
            }
            // The Contact Sheet toolbar is already mounted when the first folder opens.
            if role == .contactSheet { workspace.folderTabs.activate(nil) }
            if usingStatusBar {
                var layout = ReviewStatusBarLayout(window: role)
                layout.showsAllFilters = true
                workspace.defaults.set(layout.data, forKey: role.statusBarLayoutKey)
            }
            let content = Color.clear.safeAreaInset(edge: .bottom) {
                if usingStatusBar {
                    ReviewFooter(workspace: workspace, window: role, height: 32) { _ in EmptyView() }
                }
            }.toolbar(id: toolbarID) {
                ToolbarItem(id: role.toolbarTitleIdentifier.rawValue) { Text("Photos") }
                reviewToolbarFilterItems(in: role, workspace: workspace)
            }
            let host = NSHostingController(rootView: content)
            host.sceneBridgingOptions = [.toolbars]
            let window = FilterWindow(contentViewController: host)
            window.isReleasedWhenClosed = false
            (role == .preview ? ReviewToolbarLayout.compact : .standard).apply(to: window)
            window.setFrame(NSRect(x: -2000, y: -2000, width: 900, height: 400), display: true)
            window.orderBack(nil)
            defer { window.close() }
            for _ in 0..<20 where window.toolbar?.items.isEmpty != false {
                try await Task.sleep(for: .milliseconds(25))
            }
            let toolbar = try #require(window.toolbar)
            toolbar.isVisible = true
            window.contentView?.superview?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()

            @MainActor
            func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
            @MainActor
            func event(_ filter: ReviewToolbarFilter, cell: Int, type: NSEvent.EventType,
                       flags: NSEvent.ModifierFlags = []) throws -> (NSView, NSEvent) {
                let id = filter.identifier(in: role)
                let target: NSView?
                if usingStatusBar && filter != .tag {
                    let strips = descendants(host.view).filter { $0 is ReviewFilterCommandClickArea.EventView }
                        .sorted { $0.convert(NSPoint.zero, to: host.view).x < $1.convert(NSPoint.zero, to: host.view).x }
                    try #require(strips.count == 2)
                    target = strips[filter == .stars ? 0 : 1]
                } else {
                    let item = toolbar.items.first { $0.itemIdentifier.rawValue == id }?.view
                    target = filter == .tag ? item : item.flatMap {
                        descendants($0).first { $0 is ReviewFilterCommandClickArea.EventView }
                    }
                }
                let area = try #require(target, "Missing click area for \(id)")
                let count = switch filter { case .tag: 2; case .stars: 6; case .colors: 9 }
                let x = area.bounds.width * (CGFloat(cell) + 0.5) / CGFloat(count)
                let point = area.convert(NSPoint(x: x, y: area.bounds.midY), to: nil)
                let mouse = try #require(NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
                ))
                return (area, mouse)
            }

            @MainActor
            func click(_ filter: ReviewToolbarFilter, cell: Int, flags: NSEvent.ModifierFlags = []) throws {
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    let (_, mouse) = try event(filter, cell: cell, type: type, flags: flags)
                    NSApplication.shared.sendEvent(mouse)
                }
            }

            if role == .contactSheet {
                let (area, mouse) = try event(.stars, cell: 4, type: .rightMouseDown)
                #expect(area.menu(for: mouse) == nil)
                workspace.folderTabs.activate(tab.id)
                for _ in 0..<20 where area.menu(for: mouse) == nil {
                    try await Task.sleep(for: .milliseconds(25))
                }
                try #require(area.menu(for: mouse) != nil)
            }
            tab.selection = [photos[0].id]
            workspace.reviewCommandAction(.showSelected, surfaceMode: .grid).perform()
            #expect(tab.scope == .selected && tab.visible == [photos[0]])
            for (cell, scope) in [(0, ReviewScope.picks), (1, .untagged), (1, .all), (0, .picks), (0, .all)] {
                try click(.tag, cell: cell)
                try await Task.sleep(for: .milliseconds(25))
                #expect(tab.scope == scope)
                if scope == .picks { #expect(tab.visible.isEmpty) }
                #expect(tab.enabledRatings == ReviewTab.allRatings)
                #expect(tab.enabledColors == ReviewTab.allColors)
            }
            #expect(tab.visible == photos)
            // Exercise the same rating and color gestures with the native toolbar hidden.
            if usingStatusBar {
                toolbar.isVisible = false
                host.view.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
            }
            for flags in [NSEvent.ModifierFlags.option, .command] {
                try click(.stars, cell: 4, flags: flags)
                #expect(tab.enabledRatings == [4])
                try click(.colors, cell: 0, flags: flags)
                #expect(tab.enabledColors == [.red])
                #expect(tab.enabledRatings == [4])
                try click(.stars, cell: 4, flags: flags)
                #expect(tab.enabledRatings == ReviewTab.allRatings)
                #expect(tab.enabledColors == [.red])
                try click(.colors, cell: 8, flags: flags)
                #expect(tab.enabledColors == [.none])
                try click(.colors, cell: 8, flags: flags)
                #expect(tab.enabledColors == ReviewTab.allColors)
            }
            // Command-click can target a visible strip without activating its window.
            window.simulateKeyWindow = false
            try click(.stars, cell: 3, flags: .command)
            #expect(tab.enabledRatings == [3])
            try click(.stars, cell: 3, flags: .command)
            #expect(tab.enabledRatings == ReviewTab.allRatings)
            window.simulateKeyWindow = true

            try click(.stars, cell: 5)
            #expect(tab.enabledRatings == ReviewTab.allRatings.subtracting([5]))
            try click(.colors, cell: 4)
            #expect(tab.enabledColors == ReviewTab.allColors.subtracting([.blue]))

            let (stars, controlClick) = try event(.stars, cell: 2, type: .leftMouseDown, flags: .control)
            let ratings = try #require(stars.menu(for: controlClick))
            try #require(ratings.items.map(\.title) == [
                "Turn all On", "Turn all Off", "Turn On all but 2", "Turn Off all but 2"
            ])
            #expect(tab.enabledRatings == ReviewTab.allRatings.subtracting([5]))
            ratings.performActionForItem(at: 2)
            #expect(tab.enabledRatings == ReviewTab.allRatings.subtracting([2]))
            ratings.performActionForItem(at: 1)
            #expect(tab.enabledRatings.isEmpty)
            ratings.performActionForItem(at: 0)
            #expect(tab.enabledRatings == ReviewTab.allRatings)
            ratings.performActionForItem(at: 3)
            ratings.performActionForItem(at: 3)
            #expect(tab.enabledRatings == [2])
            #expect(tab.enabledColors == ReviewTab.allColors.subtracting([.blue]))

            let (swatches, rightClick) = try event(.colors, cell: 4, type: .rightMouseDown)
            let colors = try #require(swatches.menu(for: rightClick))
            try #require(colors.items.map(\.title) == [
                "Turn all On", "Turn all Off", "Turn On all but Blue", "Turn Off all but Blue"
            ])
            #expect(tab.enabledColors == ReviewTab.allColors.subtracting([.blue]))
            colors.performActionForItem(at: 3)
            #expect(tab.enabledColors == [.blue])
            colors.performActionForItem(at: 2)
            #expect(tab.enabledColors == ReviewTab.allColors.subtracting([.blue]))
            colors.performActionForItem(at: 1)
            #expect(tab.enabledColors.isEmpty)
            colors.performActionForItem(at: 0)
            #expect(tab.enabledColors == ReviewTab.allColors)
            #expect(tab.enabledRatings == [2])

            let (last, noColorClick) = try event(.colors, cell: 8, type: .leftMouseDown, flags: .control)
            let noColor = try #require(last.menu(for: noColorClick))
            try #require(noColor.items.map(\.title) == [
                "Turn all On", "Turn all Off", "Turn On all but No Color", "Turn Off all but No Color"
            ])
            noColor.performActionForItem(at: 3)
            #expect(tab.enabledColors == [.none])
            try click(.colors, cell: 8)
            #expect(tab.enabledColors.isEmpty)
            try click(.colors, cell: 8)
            #expect(tab.enabledColors == [.none])

            @MainActor
            func send(_ type: NSEvent.EventType, _ filter: ReviewToolbarFilter, _ cell: Int) throws {
                NSApplication.shared.sendEvent(try event(filter, cell: cell, type: type).1)
            }

            // Start on an off cell, skip over an on cell, and backtrack before release.
            try send(.leftMouseDown, .stars, 1)
            try send(.leftMouseDragged, .stars, 4)
            #expect(tab.enabledRatings == [1, 2, 3, 4])
            try send(.leftMouseDragged, .stars, 2)
            try send(.leftMouseUp, .stars, 2)
            #expect(tab.enabledRatings == [1, 2, 3, 4])
            #expect(tab.enabledColors == [.none])
            try send(.leftMouseDown, .stars, 3)
            try send(.leftMouseDragged, .stars, 0)
            try send(.leftMouseUp, .stars, 0)
            #expect(tab.enabledRatings == [4])

            // The final two swatches are black and No Color. Overshooting still reaches the edge.
            try send(.leftMouseDown, .colors, 6)
            try send(.leftMouseDragged, .colors, 9)
            try send(.leftMouseUp, .colors, 9)
            #expect(tab.enabledColors == [.violet, .trash, .none])
            try send(.leftMouseDown, .colors, 8)
            try send(.leftMouseDragged, .colors, 7)
            try send(.leftMouseUp, .colors, 7)
            #expect(tab.enabledColors == [.violet])

            // Continue the same drag after the toolbar has redrawn the filter changes.
            try send(.leftMouseDown, .colors, 8)
            try send(.leftMouseDragged, .colors, 7)
            #expect(tab.enabledColors == [.violet, .trash, .none])
            await tab.allRatingsTask?.value
            window.displayIfNeeded()
            try send(.leftMouseDragged, .colors, 5)
            try send(.leftMouseUp, .colors, 4)
            #expect(tab.enabledColors == [.blue, .pink, .violet, .trash, .none])
            #expect(tab.enabledRatings == [4])
            await workspace.metadataSaves.drainWrites()
            for photo in photos {
                #expect(!workspace.marksStore.entry(for: photo.id).isTagged)
                #expect(!FileManager.default.fileExists(atPath: photo.sidecar.path))
            }
        }
    }

    @Test(arguments: [true, false])
    func savedToolbarLayoutsSplitCombinedFiltersInPlace(containsFilter: Bool) throws {
        let suite = testDefaultsDomain("FrameReview.ToolbarMigration.\(UUID().uuidString)")
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        for role in [ReviewWindow.contactSheet, .preview] {
            let key = "NSToolbar Configuration \(role.toolbarIdentifier)"
            let prefix = role.toolbarItemPrefix
            let title = role.toolbarTitleIdentifier.rawValue
            let combined = "\(prefix).filter"
            let separate = ["filter-tag", "filter-stars", "filter-colors"].map { "\(prefix).\($0)" }
            let space = NSToolbarItem.Identifier.space.rawValue
            let spaced = [separate[0], space, separate[1], space, separate[2]]
            let sort = "\(prefix).sort"
            let oldDefault = role == .contactSheet ? [title, combined, sort] : [title]
            let oldLayout = [sort, "\(prefix).tag"] + (containsFilter ? [combined] : []) + [title]
            defaults.set(["TB Item Identifiers": oldLayout, "TB Default Item Identifiers": oldDefault,
                          "TB Is Shown": false, "TB Display Mode": 2], forKey: key)

            for _ in 0..<2 {
                ReviewWindow.migrateSavedToolbarLayouts(in: defaults)
                let saved = try #require(defaults.dictionary(forKey: key))
                #expect(saved["TB Item Identifiers"] as? [String] == [sort] + (containsFilter ? separate : []) + [title])
                let updated = (role == .contactSheet ? [title] + spaced + [sort] : [title]) + ["\(prefix).find-commands"]
                #expect(saved["TB Default Item Identifiers"] as? [String] == updated)
                #expect(saved["TB Is Shown"] as? Bool == false)
                #expect(saved["TB Display Mode"] as? Int == 2)
            }
        }
    }

    @Test func filterSpacingUpdatesOnlyTheDefaultContactSheetLayout() throws {
        let suite = testDefaultsDomain("FrameReview.ToolbarSpacing.\(UUID().uuidString)")
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "NSToolbar Configuration \(ReviewWindow.contactSheet.toolbarIdentifier)"
        let title = "contact-sheet.folder-name"
        let tag = "contact-sheet.filter-tag"
        let stars = "contact-sheet.filter-stars"
        let colors = "contact-sheet.filter-colors"
        let space = NSToolbarItem.Identifier.space.rawValue
        let old = [title, tag, stars, colors, space, "contact-sheet.sort"]
        let updated = [title, tag, space, stars, space, colors, space, "contact-sheet.sort", "contact-sheet.find-commands"]
        for current in [old, [title, tag, stars, colors], [colors, space, space, stars, tag], [title]] {
            defaults.set(["TB Default Item Identifiers": old, "TB Item Identifiers": current], forKey: key)
            for _ in 0..<2 {
                ReviewWindow.migrateSavedToolbarLayouts(in: defaults)
                let saved = try #require(defaults.dictionary(forKey: key))
                #expect(saved["TB Default Item Identifiers"] as? [String] == updated)
                #expect(saved["TB Item Identifiers"] as? [String] == (current == old ? updated : current))
            }
        }
    }

    @Test(arguments: [ReviewWindow.contactSheet, .preview])
    func findCommandsPreservesCustomLayoutsAndStaysRemovedAfterRelaunch(in role: ReviewWindow) throws {
        let suite = testDefaultsDomain("FrameReview.CommandToolbar.\(UUID())")
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "NSToolbar Configuration \(role.toolbarIdentifier)"
        let start = [role.toolbarTitleIdentifier.rawValue, NSToolbarItem.Identifier.flexibleSpace.rawValue]
        let space = NSToolbarItem.Identifier.space.rawValue
        let old = start + (role == .contactSheet ? ["contact-sheet.ingest", space, "contact-sheet.export-photos",
                                                    space, "contact-sheet.find-filename"] : [])
        let updated = start + ["\(role.toolbarItemPrefix).find-commands"]
        let customized = [role.toolbarTitleIdentifier.rawValue, "\(role.toolbarItemPrefix).filter-tag"]
        for (previous, current, expected) in [(old, old, updated), (old, customized, customized), (updated, old, old)] {
            defaults.set(["TB Default Item Identifiers": previous, "TB Item Identifiers": current], forKey: key)
            ReviewWindow.migrateSavedToolbarLayouts(in: defaults)
            let saved = try #require(defaults.dictionary(forKey: key))
            #expect(saved["TB Default Item Identifiers"] as? [String] == updated)
            #expect(saved["TB Item Identifiers"] as? [String] == expected)
        }
    }

    @Test(arguments: ["submit", "escape", "blur"], ["Filename", "Folder Name"])
    func toolbarTitleRequiresDoubleClickAndRenamesItsOriginalTarget(finish: String, label: String) async throws {
        var renamed: [String] = []
        let firstURL = URL(filePath: "/tmp/First.jpg")
        let secondURL = URL(filePath: "/tmp/Second.jpg")
        let host = NSHostingView(rootView: ReviewToolbarTitle(title: "First.jpg", label: label, dragTarget: .folder(firstURL)) {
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
        host.rootView = ReviewToolbarTitle(title: "Second.jpg", label: label, dragTarget: .folder(secondURL)) {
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

    @Test func existingPhotoMountAndLabelsRefreshWhenWindowAppearanceChanges() throws {
        let window = NSWindow()
        window.appearance = NSAppearance(named: .aqua)
        let tile = PhotoTile(nibName: nil, bundle: nil)
        let mounts = ContactSheetMounts()
        window.contentView?.addSubview(mounts)
        window.contentView?.addSubview(tile.view)
        let fill = try #require(mounts.layer?.sublayers?.compactMap { $0 as? CAShapeLayer }.first)
        let light = try #require(fill.fillColor)
        let corners = try #require(mounts.layer?.sublayers?.last as? CAShapeLayer)
        let overlay = try #require(tile.view.subviews.compactMap { $0 as? PhotoTileOverlay }.first)
        #expect(corners.strokeColor == ReviewTheme.lightModeSheetBrackets.cgColor)
        window.appearance = NSAppearance(named: .darkAqua)
        #expect(overlay.usesDarkTheme)
        #expect(fill.fillColor != light)
        #expect(corners.strokeColor == ReviewTheme.brackets.cgColor)
        window.appearance = NSAppearance(named: .aqua)
        #expect(!overlay.usesDarkTheme)
        #expect(fill.fillColor == light)
        #expect(corners.strokeColor == ReviewTheme.lightModeSheetBrackets.cgColor)
        #expect(tile.view.layer?.backgroundColor == nil)
    }

    @Test(arguments: [ColorScheme.light, .dark], [false, true])
    func flatToolbarStaysDistinctFromSidebars(_ scheme: ColorScheme, increased: Bool) throws {
        for active in [true, false] {
            let palette = ReviewPalette(dark: scheme == .dark, active: active, increased: increased)
            let renderer = ImageRenderer(content: VStack(spacing: 0) {
                Rectangle().fill(palette.toolbar).frame(height: 40)
                Rectangle().fill(palette.sidebar).frame(height: 80)
            }.frame(width: 16))
            let bitmap = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
            // Average across each row to account for dithering in the light sidebar.
            func grayLevel(_ y: Int) throws -> CGFloat {
                let samples = try (0..<bitmap.pixelsWide).map { x in
                    try #require(bitmap.colorAt(x: x, y: y)).redComponent
                }
                return samples.reduce(0, +) * 255 / CGFloat(samples.count)
            }
            let bar = try grayLevel(0)
            #expect(try grayLevel(20) == bar)
            #expect(try grayLevel(39) == bar)
            let side = try grayLevel(40)
            if scheme == .dark {
                #expect(bar.rounded() == 0x23)
                #expect(side.rounded() == 0x1D)
                #expect(try grayLevel(119) == side)
                #expect(palette.sheet == ReviewTheme.gray(0x1C))
                #expect(palette.preview == ReviewTheme.gray(0x12))
            } else {
                #expect(bar.rounded() == (active ? 0xEC : (increased ? 0xDC : 0xD7)))
                #expect(side - bar >= (active ? 9 : 7))
                #expect(palette.preview == palette.sheet)
            }
        }
    }

    @Test func windowContrastFollowsActivationAndRespectsIncreaseContrast() {
        var environment = EnvironmentValues()
        environment.appearsActive = true
        let active = environment.reviewWindowContrast
        #expect(active.controls == 1)
        #expect(active.indicators == 1)
        let palette = environment.reviewPalette
        environment.reviewPhotosSubdued = true
        #expect(environment.reviewPalette == palette)
        #expect(environment.reviewWindowContrast.indicators < 1)
        #expect(environment.reviewWindowContrast.windowActive)
        environment.reviewPhotosSubdued = false
        environment.appearsActive = false
        let inactive = environment.reviewWindowContrast
        #expect(0 < inactive.indicators && inactive.indicators < inactive.controls)
        #expect(inactive.controls < 1)
        let accessible = ReviewWindowContrast(active: false, increased: true)
        #expect(inactive.controls < accessible.controls && accessible.controls < 1)
        #expect(inactive.indicators < accessible.indicators && accessible.indicators < 1)
        environment.appearsActive = true
        #expect(environment.reviewWindowContrast == active)
    }

    @Test func inactiveContactSheetKeepsPixelsAndChoicesWhileBrowsing() async throws {
        let names = (1...48).map { "Photo\($0).jpg" }
        try await withReview(photoNames: names) { workspace, tab, captures in
            tab.mode = .grid
            let selected: Set = [captures[0].id, captures[1].id]
            tab.selection = selected
            tab.focus = captures[2].id
            try await withPinchGrid(workspace, tab) { controller, scroll, grid, _ in
                let mounts = try #require(grid.backgroundView as? ContactSheetMounts)
                let inactive = ReviewWindowContrast(active: false, increased: false)
                let active = ReviewWindowContrast(active: true, increased: false)
                let corners = try #require(mounts.layer?.sublayers?.last as? CAShapeLayer)
                let current = try #require(corners.path)
                @MainActor func verify(_ contrast: ReviewWindowContrast) throws {
                    let palette = ReviewPalette(dark: false, active: contrast.windowActive, increased: contrast.increased)
                    controller.setSheetBackground(palette.sheet)
                    #expect(scroll.drawsBackground)
                    #expect(scroll.backgroundColor == palette.sheet)
                    #expect(grid.backgroundColors == [palette.sheet])
                    #expect(abs(mounts.alphaValue - contrast.indicators) < 0.001)
                    let tiles = grid.visibleItems().compactMap { $0 as? PhotoTile }
                    try #require(!tiles.isEmpty)
                    for tile in tiles {
                        let surface = try #require(tile.view as? AccessiblePhotoTile)
                        let caption = try #require(surface.subviews.compactMap { $0 as? PhotoTileOverlay }.first)
                        #expect(abs(caption.alphaValue - contrast.controls) < 0.001)
                        #expect(surface.alphaValue == 1)
                        #expect(surface.pixelsView.alphaValue == 1)
                    }
                    #expect(tab.selection == selected)
                    #expect(tab.focus == captures[2].id)
                }
                try verify(active)
                controller.windowContrast = inactive
                try verify(inactive)
                #expect(corners.path == current)
                controller.windowContrast = active
                #expect(corners.path == current)
                controller.windowContrast = inactive
                grid.scrollToItems(at: [IndexPath(item: 44, section: 0)], scrollPosition: .bottom)
                scroll.layoutSubtreeIfNeeded()
                try #require(scroll.documentVisibleRect.minY > 0)
                try verify(inactive)
                controller.windowContrast = active
                try verify(active)
            }
        }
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

    @Test func collidingTileFilenamesKeepExtensionsAndRatingsStayUniformPerTileSize() async throws {
        let fitsSuffix: (String) -> Bool = { $0.count <= 16 }
        #expect(PhotoTileFilename.label("20260405_0218_AtEdge.jpg", keepExtension: true, fits: fitsSuffix).text == "…0218_AtEdge.jpg")
        #expect(PhotoTileFilename.label("20260405_0218_AtEdge.tif", keepExtension: true, fits: fitsSuffix).text == "…0218_AtEdge.tif")
        #expect(PhotoTileFilename.label("20260405_0218_AtEdge.tif", keepExtension: true, fits: { $0.count <= 9 }).text == "0218.tif")
        #expect(PhotoTileOverlay.ratingText(for: 3, tileWidth: 160) == "★★★")
        #expect(PhotoTileOverlay.ratingText(for: 3, tileWidth: 148) == "★★★")
        #expect(PhotoTileOverlay.ratingText(for: 3, tileWidth: 147) == "3★")
        #expect(PhotoTileOverlay.ratingText(for: -1, tileWidth: 160) == "Rejected")
        #expect(PhotoTileOverlay.ratingText(for: -1, tileWidth: 120) == "×")

        try await withReview(photoNames: ["20260405_0218_AtEdge.jpg", "20260405_0218_AtEdge.tif", "Unique_0219.jpg"]) { _, tab, photos in
            #expect(tab.keepsExtensionInTileLabel(for: "20260405_0218_AtEdge.jpg"))
            #expect(tab.keepsExtensionInTileLabel(for: "20260405_0218_AtEdge.tif"))
            #expect(!tab.keepsExtensionInTileLabel(for: "Unique_0219.jpg"))
            tab.replaceCaptures(photos.filter { $0.filename.hasSuffix(".jpg") }, complete: true, marks: [:], ratings: [:])
            #expect(!tab.keepsExtensionInTileLabel(for: "20260405_0218_AtEdge.jpg"))
        }
    }

    @Test func disabledReasonsExplainNonSelectionCommandsWithoutAskingForSelection() async throws {
        try await withReview { workspace, tab, _ in
            tab.selection = []
            tab.focus = nil
            let inactivePalette = workspace.reviewCommandAction(.findCommands, surfaceMode: .grid)
            #expect(!inactivePalette.isEnabled)
            #expect(inactivePalette.disabledReason == "Activate this window to open Find Commands.")

            workspace.commandPalette = .manual(.contactSheet)
            let openPalette = workspace.reviewCommandAction(.findCommands, surfaceMode: .grid)
            #expect(openPalette.isEnabled)
            let otherWindow = workspace.reviewCommandAction(.findCommands, surfaceMode: .preview)
            #expect(!otherWindow.isEnabled)
            #expect(otherWindow.disabledReason == "Find Commands is already open.")
            openPalette.perform()
            #expect(workspace.commandPalette == nil)

            let preview = workspace.reviewCommandAction(.showPreview, surfaceMode: .grid)
            #expect(!preview.isEnabled)
            #expect(preview.disabledReason == "Focus a photo to inspect it.")

            let deselect = workspace.reviewCommandAction(.deselectPhotos, surfaceMode: .grid)
            #expect(!deselect.isEnabled)
            #expect(deselect.disabledReason == "No selected photos.")
        }
    }

    @Test func reconnectFocusChangesInvalidateTheCommandScope() async throws {
        try await withReview { workspace, _, captures in
            let log = NSWindow()
            let contactSheet = NSWindow()
            let rename = try await #require(workspace.operations)
                .planRename(groups: [[captures[0].primary.url]], recipe: RenameRecipe(prefix: "R_"))
            let folder = try #require(rename.unfinishedRenameItems.first).source.deletingLastPathComponent()
            workspace.jobLogWindow = log
            workspace.windowRouter.register(contactSheet, as: .contactSheet)
            let rawRequest = workspace.beginTransferReconnect(
                folder, for: .init(rename), isSelected: { true }, report: { _ in }
            )
            let request = try #require(rawRequest)
            for window in [contactSheet, log] {
                let invalidated = OSAllocatedUnfairLock(initialState: false)
                withObservationTracking {
                    _ = workspace.transferReconnectIsKey
                } onChange: {
                    invalidated.withLock { $0 = true }
                }
                workspace.reviewWindowDidBecomeKey(window)
                #expect(invalidated.withLock { $0 })
                #expect(workspace.transferReconnectRequest?.id == request.id)
            }
        }
    }

    @Test func trackedReconnectDoesNotCaptureReviewShortcutsInAnotherWindow() async throws {
        try await withReview { workspace, tab, captures in
            let contactSheet = NSWindow()
            let preview = NSWindow()
            let log = NSWindow()
            let rename = try await #require(workspace.operations)
                .planRename(groups: [[captures[0].primary.url]], recipe: RenameRecipe(prefix: "R_"))
            let folder = try #require(rename.unfinishedRenameItems.first).source.deletingLastPathComponent()
            workspace.windowRouter.register(contactSheet, as: .contactSheet)
            workspace.windowRouter.register(preview, as: .preview)
            workspace.jobLogWindow = log
            let rawRequest = workspace.beginTransferReconnect(
                folder, for: .init(rename), isSelected: { true }, report: { _ in }
            )
            let request = try #require(rawRequest)
            workspace.select(captures[0].id, surfaceMode: .grid)

            #expect(workspace.permitsReviewShortcuts(in: contactSheet, surfaceMode: .grid))
            #expect(workspace.permitsReviewShortcuts(in: preview, surfaceMode: .preview))
            #expect(!workspace.permitsReviewShortcuts(in: log, surfaceMode: .grid))
            #expect(!workspace.permitsReviewShortcuts(in: log, surfaceMode: .preview))
            let right = try keyEvent(124, characters: "\u{F703}", modifiers: .numericPad)
            #expect(workspace.handleReviewShortcut(right, surfaceMode: .grid))
            #expect(tab.focus == captures[1].id)
            let left = try keyEvent(123, characters: "\u{F702}", modifiers: .numericPad)
            #expect(workspace.handleReviewShortcut(left, surfaceMode: .preview))
            #expect(tab.focus == captures[0].id)
            #expect(workspace.transferReconnectRequest?.id == request.id)
            #expect(!workspace.canReconnectTransferFolders)
        }
    }

    @Test func aSaveFailureWithoutReviewWindowsSurvivesAnOrdinaryReopen() async throws {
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
            #expect(!workspace.hasReviewModal)
            #expect(requestedWindows.isEmpty)
            workspace.reviewWindowDidBecomeKey(log)
            workspace.showGrid()
            #expect(requestedWindows == [.contactSheet])
            #expect(!workspace.hasReviewModal)
            await workspace.jobLog.flush()
            let summary = await workspace.jobLog.footerSummary(since: .distantPast)
            #expect(summary.occurrences.contains { $0.message == workspace.notice })
        }
    }

    @Test(arguments: [ReviewWindow.contactSheet, .preview])
    func noticesSurviveWindowChangesWithoutBlockingReview(_ closing: ReviewWindow) async throws {
        try await withReview { workspace, _, _ in
            let contactSheet = UnorderedTestWindow()
            let preview = UnorderedTestWindow()
            workspace.windowRouter.register(contactSheet, as: .contactSheet)
            workspace.windowRouter.register(preview, as: .preview)
            contactSheet.reportVisible(true)
            preview.reportVisible(true)
            let messages = ["The arrangement could not be saved.", "The selected photo could not be opened."]
            workspace.notice = messages[0]
            #expect(!workspace.hasReviewModal)
            workspace.reviewWindowDidClose(closing)
            workspace.reviewWindowDidBecomeKey(closing == .preview ? contactSheet : preview)
            workspace.notice = messages[1]
            #expect(!workspace.hasReviewModal)
            await workspace.jobLog.flush()
            let summary = await workspace.jobLog.footerSummary(since: .distantPast)
            #expect(summary.occurrences.filter { messages.contains($0.message) }.count == 2)
        }
    }

    @Test(arguments: [true, false])
    func focusMetadataOnlyPublishesRatingChanges(_ hasViewportRating: Bool) async throws {
        try await withReview { workspace, tab, captures in
            let capture = captures[0]
            if hasViewportRating { workspace.marksStore.setRating(0, for: capture.id) }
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

    @Test func contactSheetCanFocusThePinnedFrameWhileCompareSkipsIt() async throws {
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
            #expect(tab.selection == [first.id, candidate.id])
            #expect(tab.pinned == reference)
            #expect(tab.mode == .compare)
        }
    }

    @Test func contactSheetTagTargetsSelectionAndCompareTagAutoAdvances() async throws {
        try await withReview(sidecarTags: true) { workspace, tab, captures in
            // Exercise synchronous projection of already displayed tags. The
            // uncached path is covered by MetadataBackgroundWritesTests.
            workspace.loadAllReviewMarks(tab)
            await tab.allRatingsTask?.value
            let first = captures[0]
            let candidate = captures[2]
            tab.reference = captures[1].id
            tab.choose(candidate.id, extending: false, toggling: false)
            tab.choose(first.id, extending: false, toggling: true)

            workspace.toggleReviewTag(surfaceMode: .grid)

            #expect(workspace.marksStore.entry(for: first.id).displayedTag)
            #expect(workspace.marksStore.entry(for: candidate.id).displayedTag)
            #expect(tab.focused == first)

            let window = try makePresentedPreviewWindow(workspace, tab: tab, capture: first)
            defer { window.contentView = nil }
            workspace.toggleReviewTag(surfaceMode: .compare)

            #expect(!workspace.marksStore.entry(for: first.id).displayedTag)
            #expect(workspace.marksStore.entry(for: candidate.id).displayedTag)
            #expect(tab.focused == candidate)
            #expect(tab.selection == [first.id, candidate.id])
        }
    }

    @Test(arguments: [true, false])
    func rapidRatingsUseThePhotoVisibleToEachSurface(_ finishesInCompare: Bool) async throws {
        try await withReview { workspace, tab, captures in
            workspace.preferences.metadataWriteMode = .sidecar
            let focus = captures[1]
            let reference = captures[2]
            let next = captures[3]
            tab.reference = reference.id
            tab.choose(focus.id, extending: false, toggling: false)

            let first = try #require(workspace.rate(2, surfaceMode: finishesInCompare ? .grid : .compare))
            #expect(tab.focused?.id == (finishesInCompare ? focus : next).id)
            let second = try #require(workspace.rate(4, surfaceMode: finishesInCompare ? .compare : .grid))
            #expect(tab.focused?.id == next.id)
            await first.value
            await second.value

            let saved = try await workspace.metadata.read(focus.sidecar)
            let expectedRating = 4
            #expect(saved.metadata.rating == expectedRating)
            #expect(workspace.ratings[focus.id] == expectedRating)
            #expect(!FileManager.default.fileExists(atPath: next.sidecar.path))
            #expect(tab.focused?.id == next.id)
            #expect(tab.selection == [focus.id])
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

            let grid = try keyEvent(5, characters: "g")
            #expect(workspace.handleReviewShortcut(grid, surfaceMode: .compare))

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

            let key = try keyEvent(layout == .horizontal ? 4 : 9, characters: layout == .horizontal ? "h" : "v")
            #expect(workspace.handleReviewShortcut(key, surfaceMode: .grid))

            #expect(requestedWindows == [.preview])
            #expect(tab.previewLayout == layout)
            #expect(tab.pinned == reference)
            #expect(tab.focused == candidate)
            #expect(tab.selection == [reference.id])
        }
    }

    @Test func gridComparisonShortcutsRequireADistinctCandidate() async throws {
        try await withReview(photoNames: ["A.JPG"]) { workspace, tab, captures in
            tab.mode = .grid
            workspace.select(captures[0].id, surfaceMode: .grid)
            var windows: [ReviewWindow] = []
            workspace.presentReviewWindow = { windows.append($0) }
            for key in [try keyEvent(4, characters: "h"), try keyEvent(9, characters: "v")] {
                #expect(!workspace.handleReviewShortcut(key, surfaceMode: .grid))
            }
            #expect(windows.isEmpty)
            #expect(tab.mode == .grid)
            #expect(tab.focused == captures[0])
        }
    }

    @Test func showingAnExistingPreviewKeepsItsComparisonLayout() async throws {
        try await withReview { workspace, tab, captures in
            let preview = NSWindow()
            workspace.windowRouter.register(preview, as: .preview)
            tab.reference = captures[0].id
            tab.choose(captures[1].id, extending: false, toggling: false)
            workspace.setPreviewLayout(.vertical)
            var requestedWindows: [ReviewWindow] = []
            workspace.presentReviewWindow = { requestedWindows.append($0) }

            let showPreview = try keyEvent(15, characters: "r")
            withExtendedLifetime(preview) {
                #expect(workspace.handleReviewShortcut(showPreview, surfaceMode: .grid))
            }

            #expect(requestedWindows == [.preview])
            #expect(tab.previewLayout == .vertical)
            #expect(tab.pinned == captures[0])
            #expect(tab.focused == captures[1])
        }
    }

    @Test func spaceTogglesOnlyTheCurrentPhotoWithoutNavigating() async throws {
        try await withReview { workspace, tab, captures in
            tab.mode = .grid
            let current = captures[1].id
            let other = captures[0].id
            let space = try keyEvent(49, characters: " ")
            tab.focus = current
            tab.anchor = other
            let generation = tab.navigationGeneration
            tab.selection = [other]
            let repeated = try keyEvent(49, characters: " ", isRepeat: true)
            let shifted = try keyEvent(49, characters: " ", modifiers: .shift)
            #expect(workspace.handleReviewShortcut(repeated, surfaceMode: .grid))
            #expect(!workspace.handleReviewShortcut(shifted, surfaceMode: .grid))
            #expect(tab.selection == [other])
            for others: Set<String> in [[], [other], [other, captures[3].id, "outside-the-sheet"]] {
                tab.selection = others
                #expect(workspace.handleReviewShortcut(space, surfaceMode: .grid))
                #expect(tab.selection == others.union([current]))
                #expect(tab.focus == current)
                #expect(workspace.handleReviewShortcut(space, surfaceMode: .grid))
                #expect(tab.selection == others)
                #expect(tab.focus == current)
                #expect(tab.anchor == other)
                #expect(tab.navigationGeneration == generation)
                #expect(tab.mode == .grid)
            }
            let action = workspace.reviewCommandAction(.toggleFocusedSelection, surfaceMode: .grid)
            tab.focus = nil
            action.perform()
            #expect(!workspace.reviewCommandAction(.toggleFocusedSelection, surfaceMode: .grid).isEnabled)
            #expect(tab.focus == nil)
            #expect(tab.selection == [other, captures[3].id, "outside-the-sheet"])
        }
    }

    @Test(arguments: [false, true])
    func escapeAndDeselectKeepTheCurrentPhotoReadyForTagging(showSelected: Bool) async throws {
        try await withReview(sidecarTags: true) { workspace, tab, captures in
            tab.mode = .grid
            let current = captures[2]
            let escape = try keyEvent(53, characters: "\u{1B}")
            let deselect = try keyEvent(2, characters: "d", modifiers: .command)
            for key in [escape, deselect] {
                tab.selection = Set(captures.prefix(showSelected ? 3 : 2).map(\.id))
                tab.focus = current.id
                tab.anchor = captures[0].id
                if showSelected { tab.scope = .selected }
                workspace.changeFilters()
                let generation = tab.navigationGeneration
                #expect(workspace.handleReviewShortcut(key, surfaceMode: .grid))
                #expect(tab.selection.isEmpty && tab.anchor == nil)
                #expect(tab.focused == current && tab.navigationGeneration == generation)
                #expect(tab.editingTargets(in: .grid) == [current])
                #expect(!workspace.reviewCommandAction(.exportPhotos, surfaceMode: .grid).isEnabled)
                if showSelected { #expect(tab.visible == [current]) }
            }
            let tag = try keyEvent(17, characters: "t")
            #expect(workspace.handleReviewShortcut(tag, surfaceMode: .grid))
            await workspace.metadataSaves.drainWrites()
            #expect(workspace.marksStore.entry(for: current.id).isTagged)
            #expect(tab.selection.isEmpty && tab.focus == current.id)
        }
    }

    @Test(arguments: [false, true])
    func showSelectedKeepsTheToggledPhotoUntilFocusMoves(commandClick: Bool) async throws {
        try await withReview { workspace, tab, captures in
            tab.mode = .grid
            let current = captures[0].id
            let other = captures[2].id
            tab.selection = [current, other]
            tab.focus = current
            tab.scope = .selected
            workspace.changeFilters()
            let space = try keyEvent(49, characters: " ")
            for selected in [false, true, false] {
                if commandClick {
                    workspace.select(current, modifiers: .command, surfaceMode: .grid)
                } else {
                    #expect(workspace.handleReviewShortcut(space, surfaceMode: .grid))
                }
                #expect(tab.selection == (selected ? [current, other] : [other]))
                #expect(tab.visible.map(\.id) == [current, other])
                #expect(tab.focus == current)
            }
            let enter = try keyEvent(36, characters: "\r")
            #expect(workspace.handleReviewShortcut(enter, surfaceMode: .grid))
            #expect(tab.previewFocused == captures[0])
            #expect(tab.selection == [other])
            workspace.closePreview()
            #expect(tab.focus == current)
            #expect(tab.visible.map(\.id) == [current, other])
            workspace.moveFocus(by: 1, surfaceMode: .grid)
            #expect(tab.focus == other)
            #expect(tab.visible.map(\.id) == [other])
            #expect(tab.selection == [other])
        }
    }

    @Test(arguments: [UInt16(36), 76], [[], [0], [1], [0, 2], [0, 1, 2]])
    func returnPreviewsTheFocusedPhotoAndKeepsTheSelection(code: UInt16, selected: [Int]) async throws {
        try await withReview { workspace, tab, captures in
            tab.mode = .grid
            let selection = Set(selected.map { captures[$0].id })
            let anchor = selected.first.map { captures[$0].id }
            tab.selection = selection
            tab.anchor = anchor
            tab.focus = captures[1].id
            var windows: [ReviewWindow] = []
            workspace.presentReviewWindow = { windows.append($0) }
            let key = code == 36 ? "\r" : "\u{3}"
            let keypadFlags: NSEvent.ModifierFlags = code == 76 ? .numericPad : []
            let press = try keyEvent(code, characters: key, modifiers: keypadFlags)
            let repeated = try keyEvent(code, characters: key, modifiers: keypadFlags, isRepeat: true)
            let shifted = try keyEvent(code, characters: key, modifiers: keypadFlags.union(.shift))

            #expect(workspace.handleReviewShortcut(repeated, surfaceMode: .grid))
            #expect(!workspace.handleReviewShortcut(shifted, surfaceMode: .grid))
            #expect(tab.selection == selection)
            #expect(tab.mode == .grid)
            #expect(windows.isEmpty)

            #expect(workspace.handleReviewShortcut(press, surfaceMode: .grid))
            #expect(tab.mode == .preview)
            #expect(tab.previewFocused == captures[1])
            #expect(tab.selection == selection)
            #expect(tab.anchor == anchor)
            #expect(windows == [.preview])
            #expect(!workspace.handleReviewShortcut(press, surfaceMode: .preview))
            workspace.closePreview()
            #expect(tab.mode == .grid)
            #expect(tab.focused == captures[1])
            #expect(tab.selection == selection)
            #expect(tab.anchor == anchor)
        }
    }

    @Test func returnAndThePreviewMenuInspectFocusAndKeepTheSingleSelection() async throws {
        try await withReview { workspace, tab, captures in
            tab.mode = .grid
            tab.selection = [captures[0].id]
            tab.focus = nil
            let enter = try keyEvent(36, characters: "\r")
            #expect(!workspace.handleReviewShortcut(enter, surfaceMode: .grid))
            #expect(tab.mode == .grid)
            #expect(tab.focus == nil)
            #expect(tab.selection == [captures[0].id])

            tab.focus = captures[1].id
            workspace.reviewCommandAction(.showPreview, surfaceMode: .grid).perform()
            #expect(tab.mode == .preview)
            #expect(tab.previewFocused == captures[1])
            #expect(tab.selection == [captures[0].id])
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

            #expect(!workspace.handleReviewShortcut(shifted, surfaceMode: .grid))
            #expect(!workspace.handleReviewShortcut(command, surfaceMode: .grid))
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
            #expect(tab.selection == [candidate.id])

            #expect(workspace.handleReviewShortcut(alternate, surfaceMode: .compare))
            #expect(tab.previewLayout == (vFirst ? .horizontal : .vertical))
            #expect(workspace.handleReviewShortcut(alternate, surfaceMode: .compare))
            #expect(tab.previewLayout == (vFirst ? .horizontal : .vertical))
            #expect(tab.pinned == reference)
            #expect(tab.focused == next)
            #expect(tab.selection == [candidate.id])
            #expect(workspace.handleReviewShortcut(single, surfaceMode: .compare))
            #expect(tab.mode == .preview)
            #expect(tab.previewLayout == .single)
            #expect(tab.pinned == reference)
            #expect(tab.focused == next)
            #expect(tab.selection == [candidate.id])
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
            workspace.presentActivityDetails(in: .preview, pane: .progress)
            #expect(workspace.handleReviewShortcut(escape, surfaceMode: .compare))
            #expect(workspace.activityPresentation == nil)
            #expect(tab.mode == .compare)
            #expect(tab.focused == candidate)
            #expect(workspace.handleReviewShortcut(escape, surfaceMode: .compare))
            #expect(tab.mode == .grid)
            #expect(tab.focused == candidate)
            #expect(tab.selection == batch)
            #expect(tab.contactSheetReveal?.captureID == candidate.id)
        }
    }

    @Test func staleActivityDismissalKeepsTheReplacementPopoverOpen() async throws {
        try await withReview { workspace, _, _ in
            workspace.presentActivityDetails(in: .preview, pane: .progress)
            let progress = try #require(workspace.activityPresentation)
            workspace.presentActivityDetails(in: .preview, pane: .issues)
            let issues = try #require(workspace.activityPresentation)

            workspace.dismissActivityDetails(progress)
            #expect(workspace.activityPresentation == issues)
            workspace.dismissActivityDetailsFromKeyboard(in: .contactSheet)
            #expect(workspace.activityPresentation == issues)
            workspace.dismissActivityDetailsFromKeyboard(in: .preview)
            #expect(workspace.activityPresentation == nil)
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
            #expect(!workspace.comparisonAction(.horizontal, from: .contactSheet).isEnabled)
        }
    }

    @Test func closingPreviewWithContactSheetClosedDoesNotReopenIt() async throws {
        try await withReview { workspace, tab, captures in
            tab.choose(captures[0].id, extending: false, toggling: false)
            let preview = NSWindow()
            workspace.windowRouter.register(preview, as: .preview)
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
        try await withReview(photoNames: names, sidecarTags: true) { workspace, tab, captures in
            let first = try #require(captures.first { $0.filename == "Frame001.JPG" })
            let last = try #require(captures.first { $0.filename == "Frame048.JPG" })
            let excluded = try #require(captures.first { $0.filename == "Excluded.JPG" })
            let tag = try keyEvent(17, characters: "t")
            let repeatedTag = try keyEvent(17, characters: "t", isRepeat: true)
            workspace.preferences.autoAdvance = false
            workspace.marksStore.setLocalMark(LocalMark(picked: true), for: first.id)
            tab.mode = .grid
            tab.focus = first.id
            tab.selection = [first.id, last.id, excluded.id]
            tab.filenameQuery = "Frame"
            tab.updateVisible(marks: workspace.marksStore.localSnapshot, ratings: [:])

            try await withPinchGrid(workspace, tab) { _, scroll, _, layout in
                let lastPosition = try #require(tab.position[last.id])
                let frame = try #require(layout.layoutAttributesForItem(at: IndexPath(item: lastPosition, section: 0))?.frame)
                try #require(!scroll.documentVisibleRect.intersects(frame))
                try #require(!tab.selection.contains(excluded.id))
                #expect(workspace.handleReviewShortcut(tag, surfaceMode: .grid))
                await workspace.metadataSaves.drainWrites()
                #expect(workspace.marksStore.entry(for: first.id).isTagged == true)
                #expect(workspace.marksStore.entry(for: last.id).isTagged == true)
                #expect(workspace.marksStore.entry(for: excluded.id).isTagged != true)

                #expect(workspace.handleReviewShortcut(repeatedTag, surfaceMode: .grid))
                #expect(workspace.marksStore.entry(for: last.id).isTagged == true)
                #expect(workspace.handleReviewShortcut(tag, surfaceMode: .grid))
                await workspace.metadataSaves.drainWrites()
                #expect(workspace.marksStore.entry(for: first.id).isTagged == false)
                #expect(workspace.marksStore.entry(for: last.id).isTagged == false)

                let preview = try makePresentedPreviewWindow(workspace, tab: tab, capture: try #require(tab.byID[first.id]))
                defer { preview.contentView = nil }
                #expect(workspace.handleReviewShortcut(tag, surfaceMode: .preview))
                await workspace.metadataSaves.drainWrites()
                #expect(workspace.marksStore.entry(for: first.id).isTagged == true)
                #expect(workspace.marksStore.entry(for: last.id).isTagged == false)

                tab.selection.removeAll()
                #expect(workspace.reviewCommandAction(.toggleTag, surfaceMode: .grid).isChecked)
                #expect(workspace.handleReviewShortcut(tag, surfaceMode: .grid))
                await workspace.metadataSaves.drainWrites()
                #expect(!workspace.marksStore.entry(for: first.id).isTagged)
                #expect(tab.selection.isEmpty && tab.focus == first.id)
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
            #expect(tab.selection.isEmpty)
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

    @Test(arguments: [ReviewMode.preview, .compare])
    func inspectionEditsOneFrameAndExportKeepsItsOrderedSelection(_ mode: ReviewMode) async throws {
        try await withReview { workspace, tab, photos in
            let (a, b, c, d) = (photos[0], photos[1], photos[2], photos[3])
            tab.mode = mode
            if mode == .compare { tab.reference = a.id }
            let website = ExportDestination(name: "Gallery", target: .website("https://example.com/"))
            workspace.saved.exportDestinations = .init(items: [website], selection: nil)
            let result = CommandSearch.Result(command: .exportPrimaryDestination, alias: nil,
                                              choice: .destination(website.id, website.name))
            tab.selection = []
            tab.focus = c.id
            for command in [ShortcutCommand.exportPhotos] + ExportDestinationSlot.allCases.map(\.command) {
                #expect(!workspace.reviewCommandAction(command, surfaceMode: mode).isEnabled)
            }
            workspace.paletteAction(result, surfaceMode: mode).perform()
            #expect(workspace.exports.draft == nil)

            tab.selection = [a.id]
            #expect(workspace.reviewCommandAction(.exportPhotos, surfaceMode: mode).title == "Export 1 Selected Photo…")
            tab.selection = [a.id, b.id]
            for candidate in [c, b] {
                tab.inspect(candidate.id, in: mode)
                #expect(tab.editingTargets(in: mode) == [candidate])
                #expect(workspace.fileTargets(in: mode) == [candidate])
                #expect(workspace.selectionMetadataScope(in: mode) == nil)
                #expect(workspace.selectionMetadataScope(in: .grid)?.captureIDs == [a.id, b.id])
                #expect(!workspace.reviewCommandAction(.selectAllPhotos, surfaceMode: mode).isEnabled)
                #expect(!workspace.reviewCommandAction(.deselectPhotos, surfaceMode: mode).isEnabled)
                for view in [ReviewMode.grid, mode] {
                    #expect(workspace.reviewCommandAction(.exportPhotos, surfaceMode: view).title == "Export 2 Selected Photos…")
                }
                workspace.reviewCommandAction(.rename, surfaceMode: mode).perform()
                let rename = try #require(workspace.renameDraft)
                #expect(rename.renameCaptures == [candidate])
                workspace.cancelTransferDraft(rename)
                workspace.reviewCommandAction(.exportPhotos, surfaceMode: mode).perform()
                #expect(workspace.exports.draft?.captures == [a, b])
                workspace.exports.draft = nil
                let menu = PhotoContextActions(workspace: workspace, tab: tab, capture: candidate)
                menu.perform(.exportPhotos)
                if candidate == c { #expect(workspace.exports.draft == nil) }
                else { #expect(workspace.exports.draft?.captures == [a, b]) }
                workspace.exports.draft = nil
                menu.perform(.rename)
                let contextual = try #require(workspace.renameDraft)
                #expect(contextual.renameCaptures == [candidate])
                workspace.cancelTransferDraft(contextual)
                #expect(tab.selection == [a.id, b.id])
            }

            let accepted = workspace.paletteAction(result, surfaceMode: mode)
            try #require(accepted.isEnabled)
            tab.selection = [c.id, d.id]
            tab.inspect(d.id, in: mode)
            accepted.perform()
            let draft = try #require(workspace.exports.draft)
            #expect(draft.captures == [a, b])
            tab.selection = [d.id]
            #expect(workspace.reviewCommandAction(.exportPhotos, surfaceMode: mode).title == ShortcutCommand.exportPhotos.title)
            #expect(draft.source === tab.lease)
            #expect(draft.destinations.selection == website.id)
            tab.selection = []
            workspace.beginExport(in: mode)
            #expect(workspace.exports.draft === draft)
            #expect(draft.captures == [a, b])
        }
    }

    @Test(arguments: [0, 1, 2])
    func inspectionLeavesSelectionAndAnchorIntact(count: Int) async throws {
        try await withReview { workspace, tab, frames in
            tab.mode = .preview
            let selected = Array(frames.prefix(count))
            tab.selection = Set(selected.map(\.id))
            tab.anchor = selected.first?.id
            tab.focus = frames[0].id
            let original = tab.selection
            let frame = frames[2]
            for modifiers: NSEvent.ModifierFlags in [[], .shift, .command] {
                FrozenMenuTarget(workspace: workspace, tab: tab, capture: frame).choosePreviewFrame(modifiers: modifiers)
                #expect(tab.selection == original && tab.anchor == selected.first?.id)
                #expect(tab.focus == frame.id)
                #expect(workspace.fileTargets(in: .preview) == [frame])
                #expect(workspace.fileTargets(in: .grid) == selected)
                workspace.moveFocus(by: -1, surfaceMode: .preview)
                #expect(tab.selection == original && tab.anchor == selected.first?.id)
            }
            #expect(workspace.fileTargets(in: .preview) == [frames[1]])
            let menu = PhotoContextActions(workspace: workspace, tab: tab, capture: frames[0])
            #expect(menu.captures == [frames[0]])
            #expect(workspace.fileTargets(in: .grid, clicked: frame) == [frame])
            workspace.closePreview()
            #expect(tab.selection == original && tab.anchor == selected.first?.id)
        }
    }

    @Test func previewFilmstripPreservesSelectionAndMenuCannotMarkAnUndisplayedPhoto() async throws {
        try await withReview(sidecarTags: true) { workspace, tab, captures in
            let batch: Set<String> = [captures[0].id, captures[1].id]
            tab.mode = .preview; tab.focus = captures[0].id; tab.selection = batch
            workspace.preferences.autoAdvance = false
            #expect(workspace.capturesForDragging(captures[0], in: .preview) == [captures[0]])
            #expect(workspace.capturesForDragging(captures[0], in: .grid) == Array(captures.prefix(2)))
            #expect(workspace.routeReviewKey(.init(chord: .init(key: "a", modifiers: .command)), surface: .filmstrip, mode: .preview))
            #expect(tab.selection == batch)
            let second = FrozenMenuTarget(workspace: workspace, tab: tab, capture: captures[1])
            second.choosePreviewFrame()
            #expect(tab.focus == captures[1].id && tab.selection == batch)
            second.choosePreviewFrame()
            #expect(tab.selection == batch)
            tab.focus = captures[0].id; tab.selection = batch
            #expect(workspace.routeReviewKey(.init(chord: .init(key: "rightArrow", modifiers: .shift)), surface: .filmstrip, mode: .preview))
            #expect(tab.focus == captures[1].id && tab.selection == batch)
            tab.focus = captures[0].id; tab.selection = batch
            // A filmstrip click names one photo. Marks still require a displayed candidate.
            let menu = PhotoContextActions(workspace: workspace, tab: tab, capture: captures[1])
            #expect(menu.captures == [captures[1]])
            #expect(!menu.entries.contains { entry in
                if case .item(let item) = entry { return item.action == .batchTemplate }
                return false
            })
            #expect(tab.selection == batch)
            menu.perform(.toggleTag)
            await workspace.metadataSaves.drainWrites()
            #expect(tab.focus == captures[0].id && tab.selection == batch)
            #expect(workspace.marksStore.entry(for: captures[0].id).isTagged != true)
            #expect(workspace.marksStore.entry(for: captures[1].id).isTagged != true)
            let third = FrozenMenuTarget(workspace: workspace, tab: tab, capture: captures[2])
            third.choosePreviewFrame(modifiers: .command)
            #expect(tab.visibleSelectionIDs == batch && tab.focus == captures[2].id)
        }
    }

    @Test(arguments: [true, false])
    func pinnedPhotoMenuKeepsUnrelatedBatchDraftAndSelection(filmstrip: Bool) async throws {
        try await withReview(sidecarTags: true) { workspace, tab, captures in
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

            tab.mode = .compare
            @MainActor func verify(_ performTag: @MainActor () -> Void) async throws {
                #expect(workspace.selectionMetadataState.departure == nil)
                #expect(tab.focus == candidate.id && tab.selection == batch)

                performTag()
                await workspace.metadataSaves.drainWrites()
                #expect(workspace.selectionMetadataState.departure == nil)
                #expect(tab.mode == .compare)
                #expect(tab.focus == candidate.id && tab.selection == batch && draft.isDirty)
                #expect(workspace.marksStore.entry(for: reference.id).isTagged == true)
                #expect(workspace.marksStore.entry(for: candidate.id).isTagged != true)
            }
            if filmstrip {
                let menu = PhotoContextActions(workspace: workspace, tab: tab, capture: reference)
                menu.perform(.toggleTag)
                await workspace.metadataSaves.drainWrites()
                #expect(workspace.selectionMetadataState.departure == nil)
                #expect(tab.focus == candidate.id && tab.selection == batch && draft.isDirty)
                #expect(workspace.marksStore.entry(for: reference.id).isTagged != true)
            } else {
                try await withPinchGrid(workspace, tab) { controller, _, _, _ in
                    workspace.setContactSheetThumbnailSize(106)
                    controller.update(generation: tab.layoutGeneration)
                    let pin = IndexPath(item: try #require(tab.position[reference.id]), section: 0)
                    let menu = try #require(controller.contextMenu(at: pin))
                    let tag = menu.indexOfItem(withTitle: "Tag Photo")
                    try #require(tag >= 0)
                    try await verify { menu.performActionForItem(at: tag) }
                }
            }
        }
    }

    @Test func compareFilmstripKeepsThePinDistinctAndTargetsItsOwnFileActions() async throws {
        try await withReview(sidecarTags: true) { workspace, tab, captures in
            let reference = captures[0]
            let candidate = captures[1]
            tab.reference = reference.id
            workspace.select(candidate.id, surfaceMode: .compare)
            workspace.preferences.autoAdvance = false
            let pin = FrozenMenuTarget(workspace: workspace, tab: tab, capture: reference)
            pin.choosePreviewFrame()
            #expect(tab.mode == .compare)
            #expect(tab.focused == candidate && tab.selection == [candidate.id])
            pin.choosePreviewFrame()
            #expect(tab.focused == candidate && tab.selection == [candidate.id])
            PhotoContextActions(workspace: workspace, tab: tab, capture: reference).perform(.toggleTag)
            await workspace.metadataSaves.drainWrites()
            #expect(tab.mode == .compare)
            #expect(tab.focused?.id == candidate.id && tab.selection == [candidate.id])
            #expect(workspace.marksStore.entry(for: reference.id).isTagged != true)
            #expect(workspace.marksStore.entry(for: candidate.id).isTagged != true)
            workspace.setPreviewLayout(.horizontal)
            #expect(tab.focused == candidate)
            FrozenMenuTarget(workspace: workspace, tab: tab, capture: try #require(tab.byID[reference.id]))
                .choosePreviewFrame(opensReference: true)
            #expect(tab.mode == .preview && tab.focused?.id == reference.id && tab.pinned?.id == reference.id)
        }
    }

    @Test func clickingThePinInTheContactSheetKeepsTheSelectedCandidateAsTheMarkTarget() async throws {
        try await withReview(sidecarTags: true) { workspace, tab, captures in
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
                #expect(tab.selection == [candidate.id])
                #expect(menu.item(withTitle: "Rename Photo…")?.isEnabled == false)
                workspace.releaseHandoffAdmission()
                let editableMenu = try #require(controller.contextMenu(at: pin))
                let tagIndex = editableMenu.indexOfItem(withTitle: "Tag Photo")
                try #require(tagIndex >= 0)
                editableMenu.performActionForItem(at: tagIndex)
                await workspace.metadataSaves.drainWrites()
                #expect(tab.mode == .compare)
                #expect(tab.focused?.id == candidate.id)
                #expect(tab.selection == [candidate.id])
                #expect(workspace.marksStore.entry(for: reference.id).isTagged == true)
                #expect(workspace.marksStore.entry(for: candidate.id).isTagged != true)

                workspace.select(candidate.id, surfaceMode: .grid)
                controller.click(try #require(controller.capture(at: pin)))
                #expect(tab.mode == .compare)
                #expect(tab.focused?.id == reference.id)
                #expect(tab.selection == [candidate.id])
                #expect(tab.pinned?.id == reference.id)
                workspace.toggleReviewTag(surfaceMode: .grid)
                await workspace.metadataSaves.drainWrites()
                #expect(workspace.marksStore.entry(for: reference.id).isTagged == true)
                #expect(workspace.marksStore.entry(for: candidate.id).isTagged == true)
            }
        }
    }

    @Test(arguments: ["selected", "unselected", "shortcut"])
    func photoMenuAndDeleteShortcutMoveOnlyTheIntendedPhotos(_ source: String) async throws {
        try await withReview { workspace, tab, captures in
            let batch = Array(captures.prefix(2))
            tab.mode = .preview
            tab.focus = batch[0].id
            tab.selection = Set(batch.map(\.id))
            let expected = source == "unselected" ? [captures[2]] : [batch[0]]
            if source == "shortcut" {
                let delete = ReviewKeyEvent(chord: ShortcutChord(key: "delete", modifiers: .command))
                #expect(!workspace.routeReviewKey(delete, surface: .metadata, mode: .preview))
                #expect(workspace.dropTransferTask == nil)
                #expect(workspace.routeReviewKey(delete, surface: .canvas, mode: .preview))
            } else {
                PhotoContextActions(workspace: workspace, tab: tab, capture: expected.last!).perform(.moveToTrash)
            }
            #expect(workspace.pendingTrashCaptureIDs == Set(expected.map(\.id)))
            #expect(tab.selection == Set(batch.map(\.id)).subtracting(expected.map(\.id)))
            #expect(tab.visible.allSatisfy { !expected.contains($0) })
            await workspace.dropTransferTask?.value
            await tab.scanTask?.value
            for photo in captures {
                #expect(FileManager.default.fileExists(atPath: photo.primary.url.path) == !expected.contains(photo))
            }
            workspace.runReviewHistory(.undo)
            await workspace.reviewUndoTask?.value
            #expect(captures.allSatisfy { FileManager.default.fileExists(atPath: $0.primary.url.path) })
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
                workspace.windowRouter.register(preview, as: .preview)
                withExtendedLifetime(preview) { workspace.reviewWindowDidClose(.preview) }
                let reveal = try #require(tab.contactSheetReveal)
                controller.update(generation: tab.layoutGeneration, revealRequest: reveal)
                let deadline = ContinuousClock.now + .seconds(2)
                while !scroll.documentVisibleRect.intersects(focusedFrame), ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(10))
                    scroll.layoutSubtreeIfNeeded()
                }

                #expect(reveal.captureID == focused.id)
                #expect(tab.focused == focused)
                #expect(scroll.documentVisibleRect.intersects(focusedFrame))
                scrollToTop()
                controller.update(generation: tab.layoutGeneration, revealRequest: reveal)
                #expect(!scroll.documentVisibleRect.intersects(focusedFrame))
            }
        }
    }

    @Test func commandOneAppliesRedInContactSheetAndPreview() async throws {
        try await withReview { workspace, tab, captures in
            workspace.preferences.metadataWriteMode = .sidecar
            workspace.preferences.autoAdvance = false
            let commandOne = try keyEvent(18, characters: "1", modifiers: .command)
            let optionCommandOne = try keyEvent(18, characters: "1", modifiers: [.command, .option])
            let color = try #require(LocalLabel(photoMechanicClass: 1))

            for (frame, mode) in zip(captures, [ReviewMode.grid, .preview]) {
                tab.choose(frame.id, extending: false, toggling: false)
                let preview = mode == .preview ? try makePresentedPreviewWindow(workspace, tab: tab, capture: frame) : nil
                defer { preview?.contentView = nil }
                #expect(workspace.handleReviewShortcut(commandOne, surfaceMode: mode))
                await workspace.metadataSaves.write(for: frame.id)?.value
                #expect(try await workspace.metadata.read(frame.sidecar).metadata.label == color.title)
            }
            #expect(!workspace.handleReviewShortcut(optionCommandOne, surfaceMode: .preview))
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
            workspace.openPreview()
            let blue = try #require(ReviewFilterCommand.label(.blue).functionKey)
            let red = try #require(ReviewFilterCommand.label(.red).functionKey)
            let four = try #require(ReviewFilterCommand.rating(4).functionKey)
            let blueKey = try keyEvent(96, characters: String(blue), modifiers: [.command, .control])
            let redKey = try keyEvent(122, characters: String(red), modifiers: [.command, .control])
            let fourKey = try keyEvent(118, characters: String(four), modifiers: [.command, .shift])

            try await withPinchGrid(workspace, tab) { contact, _, grid, _ in
                do {
                    @MainActor func verify(
                        _ indices: [Int], focus: Int, visibleBatch: [Int], sort: ReviewSort = .rating
                    ) throws {
                        let ids = indices.map { captures[$0].id }
                        for (controller, view) in [(contact, grid)] {
                            controller.update(generation: tab.layoutGeneration)
                            let source = try #require(view.dataSource as? NSCollectionViewDiffableDataSource<Int, String>)
                            #expect(source.snapshot().itemIdentifiers == ids)
                            #expect(tab.visible.map(\.id) == ids)
                        }
                        #expect(tab.focus == captures[focus].id)
                        #expect(tab.selection == Set(visibleBatch.map { captures[$0].id }))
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
                    try verify([0, 1, 2, 4, 3, 5], focus: 0, visibleBatch: [])

                    tab.choose(captures[4].id, extending: false, toggling: false, focusTarget: false)
                    tab.choose(captures[3].id, extending: false, toggling: true, focusTarget: false)
                    workspace.marksStore.setLocalMark(LocalMark(picked: true), for: captures[0].id)
                    workspace.marksStore.setLocalMark(LocalMark(picked: true), for: captures[4].id)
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
                    try verify([4, 0, 2, 1, 5, 3], focus: 5, visibleBatch: [], sort: .custom)
                }
            }
            #expect(!workspace.metadataSaves.hasWork)
            for (url, bytes) in sidecars { #expect(try Data(contentsOf: url) == bytes) }
        }
    }

    @Test func reviewShortcutRoutingDefersToTextControlsAndOtherWindows() async throws {
        try await withReview { workspace, _, _ in
            let grid = NSWindow()
            let preview = NSWindow()
            let otherWindow = NSWindow()
            workspace.windowRouter.register(grid, as: .contactSheet)
            workspace.windowRouter.register(preview, as: .preview)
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

            workspace.folderRenameInProgress = true
            #expect(!workspace.permitsReviewShortcuts(in: preview, surfaceMode: .preview))
            #expect(!workspace.permitsReviewShortcuts(in: grid, surfaceMode: .grid))
            workspace.folderRenameInProgress = false
            #expect(workspace.permitsReviewShortcuts(in: preview, surfaceMode: .preview))
        }
    }

    @Test func batchTemplateFollowsTheCommandIntoEitherSidebarAndLeavesReviewAvailable() async throws {
        try await withReview { workspace, tab, captures in
            let preview = NSWindow()
            let grid = NSWindow()
            let editor = NSWindow()
            workspace.windowRouter.register(grid, as: .contactSheet)
            workspace.windowRouter.register(preview, as: .preview)
            var openings = 0
            let context = ReviewWindowCommandContext()
            context.update(actions: [:]) { openings += 1 }
            workspace.setWindowCommands(context, for: .contactSheet)
            workspace.setWindowCommands(context, for: .preview)
            defer { withExtendedLifetime(context) {} }
            for mode in [ReviewMode.grid, .preview] {
                let action = workspace.reviewCommandAction(.batchTemplate, surfaceMode: mode)
                #expect(action.isEnabled)
                action.perform()
                #expect(workspace.batchEditor.window == (mode == .preview ? .preview : .contactSheet))
                #expect(!workspace.hasReviewModal)
                #expect(workspace.permitsReviewCommands(in: preview))
                #expect(workspace.permitsReviewCommands(in: grid))
                #expect(!workspace.permitsReviewCommands(in: editor))
            }
            #expect(openings == 2)
            tab.selection = [captures[0].id]
            let original = try #require(BatchTemplateSelection(tab: tab))
            tab.selection = [captures[1].id]
            #expect(throws: BatchTemplateReviewError.self) {
                _ = try workspace.startBatchTemplate(CaptionTemplate(caption: "Story"), matching: original)
            }
            #expect(workspace.metadataSaves.acceptedEdits.isEmpty)
            #expect(!captures.contains { FileManager.default.fileExists(atPath: $0.sidecar.path) })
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
            workspace.windowRouter.register(contactSheet, as: .contactSheet)
            workspace.windowRouter.register(preview, as: .preview)
            var presentations: [TransferWindow] = []
            workspace.presentTransferWindow = { presentations.append($0) }
            #expect(workspace.permitsReviewCommands(in: preview))
            #expect(!workspace.permitsReviewCommands(in: exportWindow))

            workspace.beginIngest()
            let ingest = try #require(workspace.ingestDraft)
            ingest.ingestOptions.folderPattern = "Assignment"
            #expect(presentations == [.ingest])
            workspace.beginIngest()
            #expect(workspace.dialog === ingest)
            #expect(presentations == [.ingest, .ingest])
            workspace.registerTransferWindow(ingestWindow, for: ingest)
            workspace.beginIngest()
            #expect(workspace.dialog === ingest)
            #expect(ingest.ingestOptions.folderPattern == "Assignment")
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
            let copy = try #require(workspace.copyDraft)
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
            workspace.windowRouter.register(contactSheet, as: .contactSheet)
            workspace.windowRouter.register(preview, as: .preview)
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
            #expect(workspace.folderPicker?.panel === picker)
            owner.openSheet = nil
            #expect(workspace.finishFolderPicker(picker, for: draft))
            #expect(workspace.folderPicker == nil)
            #expect(workspace.canEditTransferDraft(draft))
            workspace.cancelTransferDraft(draft)
            #expect(workspace.dialog == nil)
            #expect(owner.closeRequests == 1)

            workspace.folderPicker = FolderPicker(panel: picker)
            #expect(!workspace.permitsReviewInteraction(in: preview))
            #expect(workspace.finishFolderPicker(picker, for: nil))
            #expect(workspace.folderPicker == nil)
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

            let replacement = CopyDraft()
            workspace.transferWorkflow.draft = replacement
            #expect(!workspace.finishFolderPicker(picker, for: original))
            #expect(workspace.folderPicker == nil)
            #expect(!workspace.hasTransferPicker(for: original))
            #expect(workspace.dialog === replacement)
            workspace.cancelTransferDraft(replacement)
        }
    }

    @Test func hiddenContactSheetAppliesOnlyTheLatestPicksOnRestore() async throws {
        try await withReview(sidecarTags: true) { workspace, tab, captures in
            // Exercise synchronous projection of already displayed tags. The
            // uncached path is covered by MetadataBackgroundWritesTests.
            workspace.loadAllReviewMarks(tab)
            await tab.allRatingsTask?.value
            workspace.marksStore.replaceLocalMarks(Dictionary(uniqueKeysWithValues: captures.map { ($0.id, LocalMark(picked: true)) }))
            tab.scope = .picks
            tab.updateVisible(marks: workspace.marksStore.localSnapshot, ratings: [:])
            workspace.select(captures[0].id, surfaceMode: .grid)
            let controller = GridController(workspace: workspace, tab: tab)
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
                workspace.registerReviewMark(nil, for: tab.editingTargets(in: .preview), in: tab, mode: .preview)
                controller.update(generation: tab.layoutGeneration)
                #expect(grid.numberOfItems(inSection: 0) == 4)
            }
            #expect(tab.visible == Array(captures.suffix(2)))
            #expect(tab.focus == captures[2].id)

            window.reportVisible(true)
            #expect(grid.numberOfItems(inSection: 0) == 2)
            #expect(tab.selection.isEmpty)
        }
    }

    @Test func visibleContactSheetUpdatesForOneDeletionAndForDeletionWithReorder() async throws {
        try await withReview(sidecarTags: true) { workspace, tab, captures in
            // Exercise synchronous projection of already displayed tags. The
            // uncached path is covered by MetadataBackgroundWritesTests.
            workspace.loadAllReviewMarks(tab)
            await tab.allRatingsTask?.value
            workspace.marksStore.replaceLocalMarks(Dictionary(uniqueKeysWithValues: captures.map { ($0.id, LocalMark(picked: true)) }))
            tab.scope = .picks
            tab.updateVisible(marks: workspace.marksStore.localSnapshot, ratings: [:])
            workspace.select(captures[1].id, surfaceMode: .grid)
            let controller = GridController(workspace: workspace, tab: tab)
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

            workspace.registerReviewMark(nil, for: tab.editingTargets(in: .preview), in: tab, mode: .preview)
            controller.update(generation: tab.layoutGeneration)
            #expect(data.snapshot().itemIdentifiers == [captures[0].id, captures[2].id, captures[3].id])
            #expect(tab.focus == captures[2].id)
            #expect(tab.selection.isEmpty)

            tab.reverse = true
            workspace.registerReviewMark(nil, for: tab.editingTargets(in: .preview), in: tab, mode: .preview)
            controller.update(generation: tab.layoutGeneration)
            #expect(data.snapshot().itemIdentifiers == [captures[3].id, captures[0].id])
            #expect(tab.focus == captures[3].id)
            #expect(tab.selection.isEmpty)
        }
    }

    @Test func thumbnailCornersFollowTheCurrentPhotoIndependentlyOfSelection() async throws {
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 32, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let jpeg = try #require(bitmap.representation(using: .jpeg, properties: [:]))
        try await withReview(photoData: jpeg) { workspace, tab, captures in
            tab.mode = .grid
            tab.choose(captures[0].id, extending: false, toggling: false)
            try await withPinchGrid(workspace, tab) { controller, _, grid, layout in
                let mounts = try #require(grid.backgroundView as? ContactSheetMounts)
                let fill = try #require(mounts.layer?.sublayers?.compactMap { $0 as? CAShapeLayer }.first)
                let tile = try #require(grid.item(at: IndexPath(item: 0, section: 0)) as? PhotoTile)
                let corners = try #require(mounts.layer?.sublayers?.last as? CAShapeLayer)
                let first = try #require(layout.thumbnailGrid?.frame(at: 0))
                let second = try #require(layout.thumbnailGrid?.frame(at: 1))
                for _ in 0..<100 where tile.thumbnailImage == nil { try await Task.sleep(for: .milliseconds(10)) }
                let image = try #require(tile.thumbnailImage)
                #expect(fill.path?.boundingBoxOfPath.contains(first) == true)
                #expect(corners.path == ContactSheetMounts.cornerPath(for: first))
                tab.selection.insert(captures[1].id)
                controller.update(generation: tab.layoutGeneration)
                #expect(fill.path?.boundingBoxOfPath.contains(second) == true)
                #expect(corners.path == ContactSheetMounts.cornerPath(for: first))
                tab.focus = captures[1].id
                controller.update(generation: tab.layoutGeneration)
                #expect(corners.path == ContactSheetMounts.cornerPath(for: second))
                #expect(tile.view.accessibilityHelp() == nil)
                let space = try keyEvent(49, characters: " ")
                #expect(workspace.handleReviewShortcut(space, surfaceMode: .grid))
                controller.update(generation: tab.layoutGeneration)
                #expect(corners.path == ContactSheetMounts.cornerPath(for: second))
                #expect(fill.path?.boundingBoxOfPath.contains(first) == true)
                #expect(fill.path?.boundingBoxOfPath.intersects(second) == false)
                #expect(grid.selectionIndexPaths == [IndexPath(item: 0, section: 0)])
                tab.focus = captures[0].id
                tab.selection = [captures[0].id, "outside-the-sheet"]
                controller.update(generation: tab.layoutGeneration)
                #expect(corners.path == ContactSheetMounts.cornerPath(for: first))
                #expect(fill.path?.boundingBoxOfPath.intersects(second) == false)
                tab.selection.removeAll()
                controller.update(generation: tab.layoutGeneration)
                #expect(fill.path == nil)
                #expect(grid.selectionIndexPaths.isEmpty)
                #expect(corners.path == ContactSheetMounts.cornerPath(for: first))
                #expect(tile.view.accessibilityHelp() == "Current photo")
                #expect(tile.thumbnailImage === image)
                #expect(tile.view.layer?.shadowOpacity == 0)
                #expect(tile.view.layer?.backgroundColor == nil)
                tab.advance(by: 1, surfaceMode: .grid)
                controller.update(generation: tab.layoutGeneration)
                #expect(corners.path == ContactSheetMounts.cornerPath(for: second))
                #expect(fill.path == nil)
                #expect(tab.selection.isEmpty && grid.selectionIndexPaths.isEmpty)
                tab.focus = nil
                controller.update(generation: tab.layoutGeneration)
                #expect(corners.path == nil)
            }
        }
    }

    @Test func contactSheetFinishesTheFilteredListAfterVisibleTilesSettle() async throws {
        try await ServerSessionTests().fixture(count: 96) { _, workspace, session, server in
            let tab = server.tab
            tab.mode = .grid
            tab.selection = Set(tab.visible.prefix(72).map(\.id))
            tab.scope = .selected
            workspace.updateVisible(in: tab)
            let rows = try tab.visible.map { try #require(server.rows[$0.id]?.id) }
            try #require(rows.count == 72)
            await session.renderPreviews(using: workspace.media)
            await session.holdPreviews([384, 512])
            await session.omitPreview(rows[1])
            let selection = tab.selection
            let focus = tab.focus
            try await withPinchGrid(workspace, tab) { controller, _, grid, _ in
                grid.layoutSubtreeIfNeeded()
                let visible = Set(controller.capturesInViewport().compactMap { server.rows[$0.id]?.id })
                try #require(!visible.isEmpty && visible.count < rows.count / 2)
                try await Task.sleep(for: .milliseconds(80))
                let held = await session.previewGroups.flatMap { $0 }
                let tiny = await session.tinyGroups
                #expect(!held.isEmpty && Set(held).isSubset(of: visible))
                #expect(Set(tiny.flatMap { $0 }) == visible)
                #expect(tiny.allSatisfy { $0.count <= SlugWire.thumbnailLimit })
                await session.holdPreviews([])
                let deadline = ContinuousClock.now + .seconds(6)
                while await session.previewGroups.flatMap({ $0 }).count < rows.count, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                let groups = await session.previewGroups
                let requested = groups.flatMap { $0 }
                #expect(Set(requested.prefix(visible.count)) == visible)
                #expect(Set(requested) == Set(rows))
                #expect(requested.count == rows.count)
                #expect(groups.allSatisfy { $0.count <= MediaPipeline.thumbnailBatchSize })
                #expect(await session.readerAttempts == 0)
                #expect(grid.item(at: IndexPath(item: rows.count - 1, section: 0)) == nil)
                #expect(tab.selection == selection && tab.focus == focus)
            }
        }
    }

    @Test func contactSheetMovesBackgroundWorkToTheNewViewportAndStopsWhenHidden() async throws {
        try await ServerSessionTests().fixture(count: 144) { _, workspace, session, server in
            let tab = server.tab
            tab.mode = .grid
            await session.renderPreviews(using: workspace.media)
            try await withPinchGrid(workspace, tab) { controller, scroll, grid, layout in
                let window = try #require(scroll.window as? UnorderedTestWindow)
                let target = IndexPath(item: 96, section: 0)
                let frame = try #require(layout.layoutAttributesForItem(at: target)?.frame)
                let first = controller.capturesInViewport().count
                let deadline = ContinuousClock.now + .seconds(5)
                while await session.previewGroups.flatMap({ $0 }).count <= first, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(5))
                }
                await session.holdPreviews([384, 512])
                let previous = await session.previewGroups.count
                scroll.contentView.scroll(to: CGPoint(x: 0, y: frame.minY))
                scroll.reflectScrolledClipView(scroll.contentView)
                scroll.layoutSubtreeIfNeeded()
                grid.layoutSubtreeIfNeeded()
                let visible = Set(controller.capturesInViewport().compactMap { server.rows[$0.id]?.id })
                try #require(!visible.isEmpty)
                await session.holdPreviews([])
                try await Task.sleep(for: .milliseconds(180))
                let newGroups = await session.previewGroups.dropFirst(previous)
                #expect(newGroups.prefix(3).contains { !visible.isDisjoint(with: $0) })
                window.reportVisible(false)
                try await Task.sleep(for: .milliseconds(100))
                let stopped = await session.previewGroups.count
                try await Task.sleep(for: .milliseconds(140))
                #expect(await session.previewGroups.count == stopped)
                #expect(await session.previewGroups.flatMap { $0 }.count < tab.visible.count)
            }
        }
    }

    @Test func localContactSheetPreloadsAfterMemoryPressureClears() async throws {
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 32, pixelsHigh: 24, bitsPerSample: 8, samplesPerPixel: 3,
            hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let jpeg = try #require(bitmap.representation(using: .jpeg, properties: [:]))
        let names = (1...80).map { String(format: "Frame %03d.JPG", $0) }
        try await withReview(photoNames: names, photoData: jpeg) { workspace, tab, photos in
            tab.mode = .grid
            let media = workspace.media
            await media.handleMemoryPressure(.warning)
            try await withPinchGrid(workspace, tab) { _, _, grid, _ in
                grid.layoutSubtreeIfNeeded()
                let sample = try #require((grid.visibleItems().first as? PhotoTile)?.request)
                let last = reviewRequest(photos[79], representation: .thumbnail,
                                         pixels: sample.maximumPixelSize, pairedJPEG: true)
                try await ServerSessionTests().eventually {
                    grid.visibleItems().allSatisfy { ($0 as? PhotoTile)?.imageState == .displayed }
                }
                #expect(media.peekCachedGridThumbnail(for: last) == nil)
                await media.handleMemoryPressure(.normal)
                try await ServerSessionTests().eventually { media.peekCachedGridThumbnail(for: last) != nil }
                #expect(grid.item(at: IndexPath(item: 79, section: 0)) == nil)
            }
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
                let gutter = try #require(layout.thumbnailGrid?.horizontalGap)
                #expect(firstRow.count == 4)
                #expect(firstRow.allSatisfy { $0.width == 176 })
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
                let selection = tab.selection
                #expect(next.view.accessibilityPerformPress())
                #expect(tab.focus == captures[target.item].id && tab.selection == selection)
                #expect(layout.layoutAttributesForItem(at: target)?.frame == nextFrame)
            }
        }
    }

    @Test func plannedIngestTileGainsItsPhotoInPlaceAfterVerification() async throws {
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 32, pixelsHigh: 32,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let jpeg = try #require(bitmap.representation(using: .jpeg, properties: [:]))
        let names = (1...96).map { String(format: "Frame %03d.JPG", $0) }
        try await withReview(photoNames: [names[0]], photoData: jpeg) { workspace, tab, captures in
            tab.mode = .grid
            let folder = captures[0].directory
            let slots = plannedIngestSlots(Array(names.dropFirst()), in: folder)
            tab.setIngestGridSlots(slots)
            #expect(tab.showsPlannedIngestSlots)
            tab.choose(captures[0].id, extending: false, toggling: false)
            try await withPinchGrid(workspace, tab) { controller, scroll, grid, layout in
                updatePlannedIngestGrid(controller, tab: tab)
                let target = IndexPath(item: 64, section: 0)
                let slot = slots[target.item - 1]
                let frame = try #require(layout.layoutAttributesForItem(at: target)?.frame)
                scroll.contentView.scroll(to: CGPoint(x: 0, y: frame.minY))
                scroll.reflectScrolledClipView(scroll.contentView)
                scroll.layoutSubtreeIfNeeded()
                grid.layoutSubtreeIfNeeded()
                let pending = try #require(grid.item(at: target) as? PhotoTile)
                #expect(pending.view.accessibilityLabel()?.contains(slot.filename) == true)
                #expect(pending.view.accessibilityHelp() == "Waiting for ingest")
                #expect(pending.pendingIngestFilename == slot.filename)
                #expect(pending.view.subviews.first?.layer?.contents == nil)
                #expect(!pending.view.accessibilityPerformPress())
                #expect(controller.capture(at: target) == nil)
                #expect(tab.visible.map(\.id) == [captures[0].id])
                #expect(tab.selection == [captures[0].id])
                #expect(!FileManager.default.fileExists(atPath: slot.imageURLs[0].path))
                let scrollOrigin = scroll.documentVisibleRect.origin

                try jpeg.write(to: slot.imageURLs[0])
                for try await batch in PhotoLibrary.scan(folder) where batch.isComplete {
                    tab.replaceCaptures(batch.captures, complete: true, marks: [:], ratings: [:])
                }
                #expect(!tab.plannedIngestSlots.contains { $0.id == slot.id })
                updatePlannedIngestGrid(controller, tab: tab)
                for _ in 0..<100 {
                    if (grid.item(at: target) as? PhotoTile)?.imageState == .displayed { break }
                    try await Task.sleep(for: .milliseconds(10))
                }
                let ready = try #require(grid.item(at: target) as? PhotoTile)
                #expect(ready.pendingIngestFilename == nil)
                #expect(ready.imageState == .displayed)
                let arrived = try #require(controller.capture(at: target))
                #expect(arrived.filename == slot.filename)
                #expect(layout.layoutAttributesForItem(at: target)?.frame == frame)
                #expect(abs(scroll.documentVisibleRect.origin.y - scrollOrigin.y) <= 0.5)
                #expect(scroll.documentVisibleRect.origin.x == scrollOrigin.x)
                let selection = tab.selection
                #expect(ready.view.accessibilityPerformPress())
                #expect(tab.focus == arrived.id && tab.selection == selection)
            }
        }
    }

    @Test func tenThousandPlannedIngestTilesOnlyMaterializeTheViewportWithoutImageRequests() async throws {
        let names = (1...10_000).map { String(format: "Pending %05d.JPG", $0) }
        try await withReview(photoNames: []) { workspace, tab, _ in
            tab.mode = .grid
            let slots = plannedIngestSlots(names, in: tab.lease.url)
            tab.setIngestGridSlots(slots)
            try await withPinchGrid(workspace, tab) { controller, scroll, grid, layout in
                let data = try #require(grid.dataSource as? NSCollectionViewDiffableDataSource<Int, String>)
                #expect(data.snapshot().numberOfItems == slots.count)
                #expect(tab.visible.isEmpty)

                @MainActor func checkViewport(at target: IndexPath, withOffscreen other: IndexPath) throws {
                    let frame = try #require(layout.layoutAttributesForItem(at: target)?.frame)
                    scroll.contentView.scroll(to: CGPoint(x: 0, y: frame.minY))
                    scroll.reflectScrolledClipView(scroll.contentView)
                    scroll.layoutSubtreeIfNeeded()
                    grid.layoutSubtreeIfNeeded()
                    #expect(scroll.documentVisibleRect.intersects(frame))
                    let visible = grid.visibleItems().compactMap { $0 as? PhotoTile }
                    #expect(!visible.isEmpty)
                    #expect(visible.count <= 30)
                    #expect(visible.allSatisfy {
                        $0.pendingIngestFilename != nil && $0.request == nil &&
                            $0.view.subviews.first?.layer?.contents == nil
                    })
                    #expect(grid.item(at: other) == nil)
                    #expect(controller.capturesInViewport().isEmpty)
                    #expect(controller.capture(at: target) == nil)
                    let tile = try #require(grid.item(at: target) as? PhotoTile)
                    #expect(tile.pendingIngestFilename == names[target.item])
                    #expect(tile.view.accessibilityHelp() == "Waiting for ingest")
                }

                let first = IndexPath(item: 0, section: 0)
                let deep = IndexPath(item: 7_500, section: 0)
                try checkViewport(at: first, withOffscreen: deep)
                await controller.prefetchThumbnails(at: [deep.item])
                try checkViewport(at: deep, withOffscreen: first)
                #expect(tab.selection.isEmpty)
            }
        }
    }

    @Test func plannedIngestTilesMergeInFilenameOrderAndReturnAfterFiltersOrOtherSorts() async throws {
        try await withReview(photoNames: ["Frame 2.JPG", "Frame 10.JPG"]) { workspace, tab, _ in
            tab.mode = .grid
            let folder = try #require(tab.visible.first?.directory)
            let slots = plannedIngestSlots(["Frame 1.JPG", "Frame 3.JPG", "Frame 11.JPG"], in: folder)
            tab.setIngestGridSlots(slots)
            let namesByID = Dictionary(uniqueKeysWithValues: slots.map { ($0.id, $0.filename) } +
                tab.visible.map { ($0.id, $0.filename) })
            let ascending = ["Frame 1.JPG", "Frame 2.JPG", "Frame 3.JPG", "Frame 10.JPG", "Frame 11.JPG"]
            let reversed = Array(ascending.reversed())

            try await withPinchGrid(workspace, tab) { controller, _, grid, _ in
                let data = try #require(grid.dataSource as? NSCollectionViewDiffableDataSource<Int, String>)
                func displayedFilenames() -> [String] {
                    data.snapshot().itemIdentifiers.compactMap { namesByID[$0] }
                }
                @MainActor func refresh() {
                    tab.updateVisible(marks: [:], ratings: [:])
                    updatePlannedIngestGrid(controller, tab: tab)
                }

                updatePlannedIngestGrid(controller, tab: tab)
                #expect(displayedFilenames() == ascending)
                tab.reverse = true
                refresh()
                #expect(displayedFilenames() == reversed)

                let selected = try #require(tab.visible.first { $0.filename == "Frame 10.JPG" })
                tab.choose(selected.id, extending: false, toggling: false)
                tab.scope = .selected
                refresh()
                #expect(!tab.showsPlannedIngestSlots)
                #expect(displayedFilenames() == ["Frame 10.JPG"])
                tab.scope = .all
                refresh()
                #expect(displayedFilenames() == reversed)

                tab.filenameQuery = "Frame 11.JPG"
                refresh()
                #expect(!tab.showsPlannedIngestSlots)
                #expect(displayedFilenames().isEmpty)
                tab.filenameQuery = ""
                refresh()
                #expect(displayedFilenames() == reversed)

                tab.sort = .modified
                refresh()
                #expect(!tab.showsPlannedIngestSlots)
                #expect(Set(displayedFilenames()) == ["Frame 2.JPG", "Frame 10.JPG"])
                tab.sort = .filename
                refresh()
                #expect(tab.showsPlannedIngestSlots)
                #expect(displayedFilenames() == reversed)
                #expect(tab.selection.isEmpty)
            }
        }
    }

    private func plannedIngestSlots(_ filenames: [String], in directory: URL) -> [IngestGridSlot] {
        let canonical = directory.resolvingSymlinksInPath()
        let caseSensitive = PhotoLibrary.caseSensitiveNames(at: canonical)
        return filenames.map { name in
            let image = canonical.appending(path: name)
            let id = PhotoLibrary.captureID(for: directory.appending(path: name), caseSensitive: caseSensitive)
            return IngestGridSlot(id: "ingest:\(name)", filename: name, sortStem: IngestGridSlot.sortStem(forCaptureID: id),
                                  directory: canonical,
                                  imageURLs: [image])
        }
    }

    private func updatePlannedIngestGrid(_ controller: GridController, tab: ReviewTab) {
        let presentation = tab.showsPlannedIngestSlots
            ? IngestGridPresentation(generation: tab.ingestGridGeneration, reverse: tab.reverse)
            : nil
        controller.update(generation: tab.layoutGeneration, ingestPresentation: presentation)
    }

    @Test func remoteFolderShelfOpensByWheelAndAccessibilityWithoutLocalObservation() async throws {
        try await ServerSessionTests().fixture(count: 3) { root, workspace, session, server in
            let child = "Day #2 %"
            try FileManager.default.createDirectory(at: root.appending(path: child), withIntermediateDirectories: false)
            await server.checkFolder()
            let tab = server.tab
            tab.selection = [tab.visible[1].id]
            let selection = tab.selection
            let tickets = workspace.folderObservationBudget.activeCount
            try await withPinchGrid(workspace, tab) { _, scroll, _, _ in
                let surface = try #require(scroll as? GridScrollView)
                surface.scrollWheel(with: TestContactSheetWheelEvent(delta: 4, time: 0))
                #expect(tab.folderDrawer.isOpen && !tab.folderDrawer.isLoading)
                let drawer = ContactSheetFolderDrawerView(workspace: workspace, tab: tab)
                #expect(drawer.shelf.parent == nil)
                #expect(drawer.shelf.children == [.remote([child])])
                #expect(drawer.shelf.children.first?.name == child)
                surface.scrollWheel(with: TestContactSheetWheelEvent(delta: -3, time: 0.6))
                #expect(!tab.folderDrawer.isOpen)
                #expect(surface.showFolderShelfForAccessibility())
                #expect(!surface.showFolderShelfForAccessibility())
                #expect(tab.folderDrawer.isOpen && !tab.folderDrawer.isLoading)
                drawer.shelf.close()
                #expect(!tab.folderDrawer.isOpen && tab.selection == selection)
            }
            #expect(workspace.folderObservationBudget.activeCount == tickets)
            #expect(workspace.notice == nil && server.connected)
            #expect(await session.downloads.isEmpty)
        }
    }

    @Test func contactSheetWheelRevealsTheFolderShelfAboveTheFirstRow() async throws {
        let names = (1...96).map { String(format: "Frame %03d.JPG", $0) }
        try await withReview(photoNames: names) { workspace, tab, _ in
            try await withPinchGrid(workspace, tab) { _, scroll, _, layout in
                try #require(layout.collectionViewContentSize.height > scroll.documentVisibleRect.height)
                try #require(scroll.documentVisibleRect.minY == 0)
                // Each notch is smaller than the threshold. Together they form one pull.
                for step in 0..<3 {
                    #expect(!tab.folderDrawer.isOpen)
                    scroll.scrollWheel(with: TestContactSheetWheelEvent(delta: 1, time: Double(step) * 0.1))
                }
                #expect(tab.folderDrawer.isOpen)
                #expect(scroll.contentInsets.top == 0)
                // The next gesture begins half a second after the last notch.
                scroll.scrollWheel(with: TestContactSheetWheelEvent(delta: -6, time: 0.7))
                #expect(!tab.folderDrawer.isOpen)
                #expect(scroll.contentInsets.top == 0)
                #expect(scroll.documentVisibleRect.minY > 0)
                scroll.scrollWheel(with: TestContactSheetWheelEvent(delta: 6, time: 0.8))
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
                let size = ContactSheetZoomSizing(width: viewport.width).grid(forPreference: 176).side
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

    @Test func contactSheetReflowsWholeColumnsAtTheSameThumbnailSizeWhenTheWindowResizes() async throws {
        let names = (1...96).map { String(format: "Frame %03d.JPG", $0) }
        try await withReview(photoNames: names) { workspace, tab, _ in
            try await withPinchGrid(workspace, tab) { controller, scroll, _, layout in
                let window = try #require(scroll.window)
                workspace.setContactSheetThumbnailSize(76)
                controller.update(generation: tab.layoutGeneration)
                let firstIndex = IndexPath(item: 0, section: 0)
                var columns: [Int] = []
                for width: CGFloat in [620, 2380, 620] {
                    window.setContentSize(NSSize(width: width, height: 580))
                    scroll.layoutSubtreeIfNeeded()
                    let fitted = try #require(layout.thumbnailGrid)
                    let first = try #require(layout.frame(at: firstIndex))
                    let last = try #require(layout.frame(at: IndexPath(item: fitted.columns - 1, section: 0)))
                    #expect(workspace.preferences.thumbnailSize == 76)
                    #expect(first.size == CGSize(width: 76, height: 76))
                    #expect(first.minY == OriginalAspectGeometry.inset)
                    #expect(first.minX == fitted.horizontalGap)
                    #expect(abs(scroll.documentVisibleRect.width - last.maxX - fitted.horizontalGap) < 1e-6)
                    #expect(!scroll.hasHorizontalScroller)
                    columns.append(fitted.columns)
                }
                #expect(columns == [6, 26, 6])
            }
        }
    }

    @Test(arguments: [true, false])
    func contactSheetReflowKeepsTheVisibleSelectionOrCenterPhotoAtTheSameHeight(_ hasVisibleSelection: Bool) async throws {
        let names = (1...240).map { String(format: "Frame %03d.JPG", $0) }
        try await withReview(photoNames: names) { workspace, tab, captures in
            let focus = hasVisibleSelection ? 123 : 220
            workspace.select(captures[focus].id, surfaceMode: .grid)
            try await withPinchGrid(workspace, tab) { controller, scroll, _, layout in
                let window = try #require(scroll.window)
                workspace.setContactSheetThumbnailSize(152)
                controller.update(generation: tab.layoutGeneration)
                let anchor = IndexPath(item: hasVisibleSelection ? focus : 122, section: 0)
                let initial = try #require(layout.frame(at: anchor))
                let viewport = scroll.documentVisibleRect
                let height = hasVisibleSelection ? 210 : viewport.height / 2
                controller.scrollContactSheet(by: initial.midY - height - viewport.minY)
                scroll.layoutSubtreeIfNeeded()
                let before = scroll.documentVisibleRect
                let selected = try #require(layout.frame(at: IndexPath(item: focus, section: 0)))
                try #require(before.intersects(selected) == hasVisibleSelection)
                if !hasVisibleSelection {
                    #expect(abs(initial.midX - before.midX) <= 1)
                    #expect(abs(initial.midY - before.midY) <= 1)
                }
                let anchorHeight = initial.midY - before.minY

                for (width, columns) in [(1290, 7), (715, 4), (880, 5)] {
                    window.setContentSize(NSSize(width: width, height: 580))
                    scroll.layoutSubtreeIfNeeded()
                    let fitted = try #require(layout.frame(at: anchor))
                    #expect(layout.thumbnailGrid?.columns == columns)
                    #expect(fitted.size == initial.size)
                    #expect(abs(fitted.midY - scroll.documentVisibleRect.minY - anchorHeight) <= 1)
                    #expect(tab.selection == [captures[focus].id])
                }
            }
        }
    }

    @Test(arguments: [true, false])
    func contactSheetKeyboardZoomImmediatelyFitsColumnsAroundTheVisibleAnchor(_ startsVisible: Bool) async throws {
        let names = (1...160).map { String(format: "Frame%03d.JPG", $0) }
        try await withReview(photoNames: names) { workspace, tab, captures in
            let earlier = captures[45].id
            let latest = captures[50].id
            workspace.select(earlier, surfaceMode: .grid)
            workspace.select(latest, modifiers: .command, surfaceMode: .grid)

            try await withPinchGrid(workspace, tab) { controller, scroll, grid, layout in
                let window = try #require(scroll.window as? UnorderedTestWindow)
                window.simulatesUnoccluded = true
                workspace.setContactSheetThumbnailSize(152)
                controller.update(generation: tab.layoutGeneration)
                let index = IndexPath(item: 50, section: 0)
                let original = try #require(layout.frame(at: index))
                let clip = scroll.documentVisibleRect
                let top = startsVisible ? original.midY - clip.height * 0.64 : original.minY - 40 - clip.height
                controller.scrollContactSheet(by: top - clip.minY)
                scroll.layoutSubtreeIfNeeded()
                let viewport = scroll.documentVisibleRect
                try #require(viewport.intersects(original) == startsVisible)
                let earlierFrame = try #require(layout.frame(at: IndexPath(item: 45, section: 0)))
                try #require(viewport.intersects(earlierFrame))
                let point = startsVisible ? CGPoint(x: original.midX, y: original.midY)
                    : CGPoint(x: viewport.midX, y: viewport.midY)
                let anchorIndex = startsVisible ? index : try #require(grid.indexPathForItem(at: point))
                let before = try #require(layout.frame(at: anchorIndex))
                let originalColumns = try #require(layout.thumbnailGrid?.columns)
                let fraction = (point.y - before.minY) / before.height
                let startingY = point.y - viewport.minY

                for key in ["=", "-"] {
                    let zoom = ReviewKeyEvent(chord: ShortcutChord(key: key, modifiers: .command))
                    try #require(workspace.routeReviewKey(zoom, surface: .grid, mode: .grid))
                    // Inspect the native geometry before a display tick or the SwiftUI preference update.
                    let resized = try #require(layout.frame(at: anchorIndex))
                    let after = scroll.documentVisibleRect
                    let fitted = try #require(layout.thumbnailGrid)
                    let first = try #require(layout.frame(at: IndexPath(item: 0, section: 0)))
                    #expect(fitted.columns == (key == "=" ? originalColumns - 1 : originalColumns))
                    #expect(abs(resized.width - (key == "=" ? 182.4 : 152)) < 1e-6)
                    #expect(first.minX == fitted.horizontalGap)
                    #expect(first.minY == OriginalAspectGeometry.inset)
                    #expect(abs(after.width - fitted.x(of: fitted.columns - 1) - resized.width - fitted.horizontalGap) < 1e-6)
                    #expect(!scroll.hasHorizontalScroller)
                    #expect(abs(after.minX) <= 1)
                    #expect(grid.frame.width <= after.width + 1)
                    #expect(abs(resized.minY + fraction * resized.height - after.minY - startingY) <= 1)
                    #expect(resized.minX == fitted.x(of: anchorIndex.item % fitted.columns))
                    if startsVisible, key == "=" { #expect(abs(resized.minX - before.minX) > 1) }
                    controller.update(generation: tab.layoutGeneration)
                }
                if startsVisible {
                    workspace.setContactSheetThumbnailSize(148)
                    controller.update(generation: tab.layoutGeneration)
                    let frame = try #require(layout.frame(at: index))
                    #expect(abs(frame.midY - scroll.documentVisibleRect.minY - startingY) <= 1)
                    #expect(abs(scroll.documentVisibleRect.minX) <= 1)
                }
                #expect(tab.focus == latest)
                #expect(tab.selection == [earlier, latest])
            }
        }
    }

    @Test func contactSheetRoutesPinchThroughTheGridAndScrollView() async throws {
        try await withReview { workspace, tab, captures in
            try await withPinchGrid(workspace, tab) { controller, scroll, grid, layout in
                let data = try #require(grid.dataSource as? NSCollectionViewDiffableDataSource<Int, String>)
                try #require(data.snapshot().itemIdentifiers == captures.map(\.id))
                let location = grid.convert(CGPoint(x: 100, y: 80), to: nil)
                let original = try #require(layout.thumbnailSide)

                grid.magnify(with: TestPinchEvent(phase: .began, amount: 0, location: location))
                #expect(layout.thumbnailSide == original)
                let columns = try #require(layout.thumbnailGrid?.columns)
                scroll.magnify(with: TestPinchEvent(phase: .changed, amount: 0.03, location: location))
                let first = try #require(layout.thumbnailSide)
                #expect(first > original)
                #expect(workspace.preferences.thumbnailSize == 176)
                scroll.magnify(with: TestPinchEvent(phase: .changed, amount: 0.04, location: location))
                let second = try #require(layout.thumbnailSide)
                #expect(second > first)
                #expect(layout.thumbnailGrid?.columns == columns)
                #expect(workspace.preferences.thumbnailSize == 176)
                grid.magnify(with: TestPinchEvent(phase: .cancelled, amount: 1, location: location))
                let committed = workspace.preferences.thumbnailSize
                #expect(committed == Double(second))
                grid.magnify(with: TestPinchEvent(phase: .changed, amount: 1, location: location))
                #expect(workspace.preferences.thumbnailSize == committed)

                controller.update(generation: tab.layoutGeneration)
                #expect(layout.thumbnailSide == second)
                #expect(data.snapshot().itemIdentifiers == captures.map(\.id))
            }
        }
    }

    @Test(arguments: [true, false], [true, false])
    func contactSheetShowsOnlyTheZoomAnchorUntilTheInputSettles(_ usesPinch: Bool, _ zoomsIn: Bool) async throws {
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: usesPinch ? 32 : 64, pixelsHigh: usesPinch ? 64 : 32,
            bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let jpeg = try #require(bitmap.representation(using: .jpeg, properties: [:]))
        let names = (1...24).map { String(format: "Frame %03d.JPG", $0) }
        try await withReview(photoNames: names, photoData: jpeg) { workspace, tab, captures in
            workspace.select(captures[1].id, surfaceMode: .grid)
            if !usesPinch {
                workspace.select(captures[4].id, modifiers: .command, surfaceMode: .grid)
                workspace.select(captures[3].id, modifiers: .command, surfaceMode: .grid)
            }
            let selection = tab.selection
            try await withPinchGrid(workspace, tab) { _, scroll, grid, layout in
                grid.window?.appearance = NSAppearance(named: zoomsIn ? .aqua : .darkAqua)
                let anchorIndex = IndexPath(item: 3, section: 0)
                for _ in 0..<100 {
                    if (grid.item(at: anchorIndex) as? PhotoTile)?.thumbnailImage != nil { break }
                    try await Task.sleep(for: .milliseconds(10))
                }
                let initial = try #require(grid.item(at: anchorIndex) as? PhotoTile)
                try #require(initial.thumbnailImage != nil)
                let frame = try #require(layout.frame(at: anchorIndex))
                let location = grid.convert(CGPoint(x: frame.midX, y: frame.midY), to: nil)
                if usesPinch {
                    grid.magnify(with: TestPinchEvent(phase: .began, amount: zoomsIn ? 0.15 : -0.15, location: location))
                } else {
                    let zoom = ReviewKeyEvent(chord: ShortcutChord(key: zoomsIn ? "=" : "-", modifiers: .command))
                    try #require(workspace.routeReviewKey(zoom, surface: .grid, mode: .grid))
                }
                scroll.layoutSubtreeIfNeeded()
                let anchor = try #require(grid.item(at: anchorIndex) as? PhotoTile)
                #expect(anchor.thumbnailImage != nil)
                let overlay = try #require(scroll.subviews.compactMap { $0 as? ContactSheetZoomOverlay }.first)
                #expect(!overlay.isHidden)
                #expect(layout.layoutAttributesForElements(in: scroll.documentVisibleRect).map(\.indexPath) == [anchorIndex])
                #expect(tab.selection == selection)
                let resized = try #require(layout.frame(at: anchorIndex))
                #expect(zoomsIn ? resized.width > frame.width : resized.width < frame.width)
                let mount = try #require(overlay.subviews.compactMap { $0 as? ContactSheetMounts }.first)
                let caption = try #require(overlay.subviews.compactMap { $0 as? PhotoTileOverlay }.first)
                #expect(caption.metadata?.filename == captures[3].filename)
                #expect(mount.frame.contains(caption.frame))
                let corners = try #require(mount.layer?.sublayers?.last as? CAShapeLayer)
                let fill = try #require(mount.layer?.sublayers?.first as? CAShapeLayer)
                #expect(corners.path == ContactSheetMounts.cornerPath(for: resized))
                mount.effectiveAppearance.performAsCurrentDrawingAppearance {
                    #expect(corners.strokeColor == NSColor.systemBlue.cgColor)
                }
                #expect(tab.focus == captures[usesPinch ? 1 : 3].id)
                #expect((fill.path != nil) == selection.contains(captures[3].id))
                let outset = OriginalAspectGeometry.spacing / 2
                let expected = resized.insetBy(dx: -outset, dy: -outset)
                let actual = overlay.convert(mount.frame, to: grid)
                #expect(abs(actual.minX - expected.minX) < 0.01 && abs(actual.minY - expected.minY) < 0.01)
                #expect(abs(actual.width - expected.width) < 0.01 && abs(actual.height - expected.height) < 0.01)
                #expect(!overlay.subviews.contains { ($0.layer?.borderWidth ?? 0) > 0 })

                if usesPinch { grid.magnify(with: TestPinchEvent(phase: .ended, amount: 0, location: location)) }
                @MainActor func visiblePhotosAreRestored() -> Bool {
                    overlay.isHidden && grid.visibleItems().count > 1
                }
                for _ in 0..<100 {
                    if visiblePhotosAreRestored() { break }
                    try await Task.sleep(for: .milliseconds(10))
                }
                #expect(visiblePhotosAreRestored())
                #expect(mount.superview == nil)
                let restored = try #require(grid.backgroundView?.layer?.sublayers?.last as? CAShapeLayer)
                let current = try #require(layout.thumbnailGrid?.frame(at: usesPinch ? 1 : 3))
                #expect(restored.path == ContactSheetMounts.cornerPath(for: current))
                let expectedColor = zoomsIn ? ReviewTheme.lightModeSheetBrackets : ReviewTheme.brackets
                #expect(restored.strokeColor == expectedColor.cgColor)
                #expect(tab.focus == captures[usesPinch ? 1 : 3].id)
                #expect(tab.selection == selection)
            }
        }
    }

    @Test(arguments: [true, false])
    func successivePinchesLeaveNoExtraCornersOnTheSheet(selected: Bool) async throws {
        try await withReview { workspace, tab, captures in
            workspace.select(captures[2].id, surfaceMode: .grid)
            if !selected { tab.selection.removeAll() }
            let selection = tab.selection
            try await withPinchGrid(workspace, tab) { _, scroll, grid, layout in
                let overlay = try #require(scroll.subviews.compactMap { $0 as? ContactSheetZoomOverlay }.first)
                let mounts = try #require(grid.backgroundView as? ContactSheetMounts)
                for (index, amount) in [(0, 0.15), (1, -0.15)] {
                    let path = IndexPath(item: index, section: 0)
                    let frame = try #require(layout.frame(at: path))
                    let location = grid.convert(CGPoint(x: frame.midX, y: frame.midY), to: nil)
                    grid.magnify(with: TestPinchEvent(phase: .began, amount: amount, location: location))
                    let live = try #require(overlay.subviews.compactMap { $0 as? ContactSheetMounts }.first)
                    let resized = try #require(layout.frame(at: path))
                    #expect(overlay.convert(live.frame, to: grid).contains(resized))
                    let corners = try #require(live.layer?.sublayers?.last as? CAShapeLayer)
                    #expect(corners.path == ContactSheetMounts.cornerPath(for: resized))
                    grid.magnify(with: TestPinchEvent(phase: .ended, amount: 0, location: location))
                    #expect(live.superview == nil)
                    #expect(mounts.subviews.isEmpty)
                    let restored = try #require(mounts.layer?.sublayers?.last as? CAShapeLayer)
                    let current = try #require(layout.thumbnailGrid?.frame(at: 2))
                    #expect(restored.path == ContactSheetMounts.cornerPath(for: current))
                    #expect(tab.selection == selection)
                }
            }
        }
    }

    @Test(arguments: [true, false])
    func contactSheetKeyboardCanReverseFromEitherLimitWithinOneBurst(_ startsZoomedIn: Bool) async throws {
        let names = (1...48).map { String(format: "Frame %03d.JPG", $0) }
        try await withReview(photoNames: names) { workspace, tab, _ in
            try await withPinchGrid(workspace, tab) { controller, _, _, layout in
                let range = ReviewPreferences.thumbnailSizeRange
                let savedSize = startsZoomedIn ? range.upperBound : range.lowerBound
                workspace.setContactSheetThumbnailSize(savedSize)
                controller.update(generation: tab.layoutGeneration)
                let away = ReviewKeyEvent(chord: ShortcutChord(key: startsZoomedIn ? "-" : "=", modifiers: .command))
                let back = ReviewKeyEvent(chord: ShortcutChord(key: startsZoomedIn ? "=" : "-", modifiers: .command))
                try #require(workspace.routeReviewKey(away, surface: .grid, mode: .grid))
                controller.update(generation: tab.layoutGeneration)
                #expect(workspace.preferences.thumbnailSize == savedSize)
                let stepped = try #require(layout.thumbnailSide)
                let expected = startsZoomedIn ? savedSize / 1.2 : savedSize * 1.2
                #expect(abs(stepped - CGFloat(expected)) < 1e-6)
                try #require(workspace.routeReviewKey(back, surface: .grid, mode: .grid))
                let returned = try #require(layout.thumbnailSide)
                #expect(abs(returned - CGFloat(savedSize)) < 1e-6)
            }
        }
    }

    @Test func contactSheetSavesTheLastZoomSizeWhenTheKeyboardBurstEnds() async throws {
        try await withReview { workspace, tab, _ in
            try await withPinchGrid(workspace, tab) { controller, _, _, layout in
                workspace.savePreferences()
                let before = try #require(workspace.defaults.data(forKey: "reviewPreferences"))
                let zoom = ReviewKeyEvent(chord: ShortcutChord(key: "=", modifiers: .command), repeating: true)
                try #require(workspace.routeReviewKey(zoom, surface: .grid, mode: .grid))
                try #require(workspace.routeReviewKey(zoom, surface: .grid, mode: .grid))
                let shown = layout.preferredWidth
                #expect(workspace.preferences.thumbnailSize == 176)
                #expect(workspace.defaults.data(forKey: "reviewPreferences") == before)

                controller.finishThumbnailZoomForInteraction()
                let data = try #require(workspace.defaults.data(forKey: "reviewPreferences"))
                let saved = try JSONDecoder().decode(ReviewPreferences.self, from: data)
                #expect(data != before)
                #expect(saved.thumbnailSize == shown && workspace.preferences.thumbnailSize == shown)
            }
        }
    }

    @Test func contactSheetZoomAnchorsAnUnselectedFocusedPhoto() async throws {
        let names = (0..<24).map { String(format: "Frame_%03d.JPG", $0) }
        try await withReview(photoNames: names) { workspace, tab, captures in
            try await withPinchGrid(workspace, tab) { controller, scroll, _, layout in
                let targetIndex = 16
                let target = captures[targetIndex]
                tab.selection = []
                tab.focus = target.id
                let frameBefore = try #require(layout.frame(at: IndexPath(item: targetIndex, section: 0)))
                scroll.contentView.scroll(to: CGPoint(x: 0, y: max(0, frameBefore.minY - 60)))
                scroll.reflectScrolledClipView(scroll.contentView)
                try #require(scroll.documentVisibleRect.intersects(frameBefore))

                let zoom = ReviewKeyEvent(chord: ShortcutChord(key: "=", modifiers: .command))
                try #require(workspace.routeReviewKey(zoom, surface: .grid, mode: .grid))
                try #require(workspace.routeReviewKey(zoom, surface: .grid, mode: .grid))
                controller.finishThumbnailZoomForInteraction()

                let frameAfter = try #require(layout.frame(at: IndexPath(item: targetIndex, section: 0)))
                #expect(tab.selection.isEmpty)
                #expect(tab.focus == target.id)
                #expect(scroll.documentVisibleRect.intersects(frameAfter))
            }
        }
    }

    @Test func contactSheetKeyboardZoomInterruptedByUpdateKeepsZoomAndNeverOverwritesNewerSize() async throws {
        try await withReview { workspace, tab, _ in
            try await withPinchGrid(workspace, tab) { controller, _, _, layout in
                let zoomIn = ReviewKeyEvent(chord: ShortcutChord(key: "=", modifiers: .command))
                try #require(workspace.routeReviewKey(zoomIn, surface: .grid, mode: .grid))
                let firstZoom = Double(layout.preferredWidth)
                #expect(firstZoom > 176)

                // Interrupting during a layout update must neither mutate preferences synchronously nor snap back.
                tab.layoutGeneration += 1
                controller.update(generation: tab.layoutGeneration)
                #expect(workspace.preferences.thumbnailSize == 176)
                #expect(Double(layout.preferredWidth) == firstZoom)
                #expect(workspace.contactSheetZoomSize == firstZoom)

                await Task.yield()
                #expect(workspace.preferences.thumbnailSize == firstZoom)

                // A newer explicit size change before the deferred commit runs must win.
                try #require(workspace.routeReviewKey(zoomIn, surface: .grid, mode: .grid))
                let staleZoom = Double(layout.preferredWidth)
                #expect(staleZoom > firstZoom)
                tab.layoutGeneration += 1
                controller.update(generation: tab.layoutGeneration)
                workspace.setContactSheetThumbnailSize(120)
                await Task.yield()
                #expect(workspace.preferences.thumbnailSize == 120)

                // Returning to the already-saved preference while a deferred commit is pending must also resync the grid.
                controller.update(generation: tab.layoutGeneration)
                #expect(layout.preferredWidth == 120)
                try #require(workspace.routeReviewKey(zoomIn, surface: .grid, mode: .grid))
                #expect(layout.preferredWidth > 120)
                tab.layoutGeneration += 1
                controller.update(generation: tab.layoutGeneration)
                workspace.setContactSheetThumbnailSize(120)
                #expect(layout.preferredWidth == 120)
                await Task.yield()
                #expect(workspace.preferences.thumbnailSize == 120)
                #expect(layout.preferredWidth == 120)
            }
        }
    }

    @Test func contactSheetSliderZoomAnchorsCenterPhotoWhenFocusedPhotoIsOffscreen() async throws {
        let names = (1...160).map { String(format: "Frame%03d.JPG", $0) }
        try await withReview(photoNames: names) { workspace, tab, captures in
            workspace.select(captures[0].id, surfaceMode: .grid)
            try await withPinchGrid(workspace, tab) { controller, scroll, grid, layout in
                workspace.setContactSheetThumbnailSize(152)
                controller.update(generation: tab.layoutGeneration)
                let focusedFrame = try #require(layout.frame(at: IndexPath(item: 0, section: 0)))
                controller.scrollContactSheet(by: 900)
                scroll.layoutSubtreeIfNeeded()
                let viewport = scroll.documentVisibleRect
                try #require(!viewport.intersects(focusedFrame))

                let center = CGPoint(x: viewport.midX, y: viewport.midY)
                let centerIndex = try #require(grid.indexPathForItem(at: center))
                let before = try #require(layout.frame(at: centerIndex))
                let fraction = (center.y - before.minY) / before.height
                let startingY = center.y - viewport.minY

                workspace.setContactSheetThumbnailSize(120)
                controller.update(generation: tab.layoutGeneration)
                let after = try #require(layout.frame(at: centerIndex))
                #expect(abs(after.minY + fraction * after.height - scroll.documentVisibleRect.minY - startingY) <= 1)
                #expect(tab.focus == captures[0].id)
                #expect(tab.selection == [captures[0].id])
            }
        }
    }

    @Test func contactSheetPinchCountsAReversalBeforeTheNextDisplayFrame() async throws {
        try await withReview { workspace, tab, _ in
            try await withPinchGrid(workspace, tab) { _, scroll, grid, layout in
                let window = try #require(scroll.window as? UnorderedTestWindow)
                window.simulatesUnoccluded = true
                let initial = try #require(layout.thumbnailGrid)
                let frame = initial.frame(at: 0)
                let location = grid.convert(CGPoint(x: frame.midX, y: frame.midY), to: nil)

                grid.magnify(with: TestPinchEvent(phase: .began, amount: 0.01, location: location))
                let started = try #require(layout.thumbnailSide)
                grid.magnify(with: TestPinchEvent(phase: .changed, amount: 0.24, location: location))
                grid.magnify(with: TestPinchEvent(phase: .changed, amount: -0.09, location: location))
                #expect(layout.thumbnailSide == started)
                grid.magnify(with: TestPinchEvent(phase: .ended, amount: 0, location: location))
                let expected = started * (1 + 1.3 * 0.24) * (1 - 1.3 * 0.09)
                let settled = try #require(layout.thumbnailSide)
                #expect(abs(settled - expected) < 1e-6)
            }
        }
    }

    @Test(arguments: [true, false], [true, false])
    func contactSheetRetainsThePinchedPhotoInAScrolledGrid(
        _ interruptsWithNotice: Bool, _ startsInGutter: Bool
    ) async throws {
        let photoNames = (1...160).map { String(format: "Frame%03d.JPG", $0) }
        try await withReview(photoNames: photoNames) { workspace, tab, captures in
            workspace.select(captures[55].id, surfaceMode: .grid)
            try await withPinchGrid(workspace, tab) { controller, scroll, grid, layout in
                let index = IndexPath(item: 50, section: 0)
                let original = try #require(layout.layoutAttributesForItem(at: index)?.frame)
                let clip = scroll.contentView
                clip.scroll(to: CGPoint(x: 0, y: original.midY - 190))
                scroll.reflectScrolledClipView(clip)
                scroll.layoutSubtreeIfNeeded()
                let viewport = scroll.documentVisibleRect
                try #require(viewport.minY > 0 && viewport.contains(original))
                let selectedFrame = try #require(layout.frame(at: IndexPath(item: 55, section: 0)))
                try #require(viewport.contains(selectedFrame))
                let fraction = CGPoint(x: startsInGutter ? 0 : 0.29, y: 0.61)
                let point = CGPoint(x: original.minX + fraction.x * original.width - (startsInGutter ? 1 : 0),
                                    y: original.minY + fraction.y * original.height)
                try #require(grid.indexPathForItem(at: point) == (startsInGutter ? nil : index))
                let location = grid.convert(point, to: nil)
                let anchorY = point.y - viewport.minY

                @MainActor func checkAnchor(_ frame: CGRect, offsetY: CGFloat = 0) throws {
                    let visible = scroll.documentVisibleRect
                    let fitted = try #require(layout.thumbnailGrid)
                    let first = try #require(layout.frame(at: IndexPath(item: 0, section: 0)))
                    #expect(first.minX == fitted.horizontalGap && first.minY == OriginalAspectGeometry.inset)
                    #expect(frame.minX == fitted.x(of: index.item % fitted.columns))
                    #expect(abs(frame.minY + fraction.y * frame.height - visible.minY - anchorY - offsetY) <= 1)
                    #expect(!scroll.hasHorizontalScroller)
                    #expect(layout.itemFrames(in: grid.bounds).allSatisfy { $0.frame.minX >= 0 && $0.frame.maxX <= visible.maxX + 1 })
                    #expect(tab.focus == captures[55].id)
                }

                grid.magnify(with: TestPinchEvent(phase: .began, amount: 0.15, location: location))
                let updated = try #require(layout.frame(at: index))
                #expect(updated.width > original.width)
                #expect(abs(updated.minX - original.minX) > 1)
                try checkAnchor(updated)
                if interruptsWithNotice {
                    workspace.notice = "Background problem"
                    #expect(controller.handleThumbnailPinch(TestPinchEvent(phase: .changed, amount: 0.12, location: location)))
                    let continued = try #require(layout.frame(at: index))
                    #expect(continued.width > updated.width)
                    try checkAnchor(continued)
                    workspace.folderRenameInProgress = true
                    #expect(!controller.handleThumbnailPinch(TestPinchEvent(phase: .changed, amount: 1, location: location)))
                    workspace.folderRenameInProgress = false
                    grid.magnify(with: TestPinchEvent(phase: .changed, amount: 0.12, location: location))
                    #expect(layout.frame(at: index) == continued)
                } else {
                    let moved = CGPoint(x: location.x + 12, y: location.y - 8)
                    scroll.magnify(with: TestPinchEvent(phase: .ended, amount: -0.27, location: moved))
                    controller.update(generation: tab.layoutGeneration)
                    let final = try #require(layout.frame(at: index))
                    #expect(final.width < original.width)
                    try checkAnchor(final, offsetY: 8)
                }
            }
        }
    }

    @Test(arguments: [true, false])
    func contactSheetPinchUsesTheNaturalScrollBounds(_ startsAtTop: Bool) async throws {
        let names = (1...96).map { String(format: "Frame %03d.JPG", $0) }
        try await withReview(photoNames: names) { workspace, tab, captures in
            try await withPinchGrid(workspace, tab) { controller, scroll, grid, layout in
                let firstIndex = IndexPath(item: 0, section: 0)
                let lastIndex = IndexPath(item: captures.count - 1, section: 0)
                let targetIndex = startsAtTop ? firstIndex : lastIndex
                let height = layout.collectionViewContentSize.height
                controller.scrollContactSheet(by: startsAtTop ? -height : height)
                let original = try #require(layout.frame(at: targetIndex))
                let point = CGPoint(x: original.midX, y: original.midY)
                try #require(scroll.documentVisibleRect.contains(point))
                let location = grid.convert(point, to: nil)
                grid.magnify(with: TestPinchEvent(phase: .began, amount: -0.20, location: location))
                grid.magnify(with: TestPinchEvent(phase: .ended, amount: 0, location: location))

                let fitted = try #require(layout.thumbnailGrid)
                let first = try #require(layout.frame(at: firstIndex))
                let last = try #require(layout.frame(at: lastIndex))
                let contentHeight = layout.collectionViewContentSize.height
                let viewport = scroll.documentVisibleRect
                #expect(fitted.side < original.width)
                #expect(first.minX == fitted.horizontalGap)
                #expect(first.minY == OriginalAspectGeometry.inset)
                #expect(abs(contentHeight - last.maxY - OriginalAspectGeometry.inset) <= 1)
                #expect(viewport.intersects(startsAtTop ? first : last))
                if startsAtTop {
                    #expect(abs(viewport.minY) <= 1)
                } else {
                    #expect(abs(viewport.maxY - contentHeight) <= 1)
                }
            }
        }
    }

    @Test func contactSheetIgnoresPinchDuringQuit() async throws {
        try await withReview { workspace, tab, _ in
            var quit: Task<Bool, Never>?
            try await withPinchGrid(workspace, tab) { controller, _, grid, _ in
                let location = grid.convert(CGPoint(x: 100, y: 80), to: nil)
                let event = TestPinchEvent(phase: .began, amount: 0.25, location: location)
                quit = workspace.prepareToQuit()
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

    @Test(arguments: [false, true])
    func commandClickSurvivesAnArrivalOnlyForTheOriginalPhoto(replacePressedPhoto: Bool) async throws {
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let jpeg = try #require(bitmap.representation(using: .jpeg, properties: [:]))
        try await withReview(photoData: jpeg, sidecarTags: true) { workspace, tab, photos in
            tab.mode = .grid
            tab.replaceCaptures(Array(photos.dropLast()), complete: true, marks: [:], ratings: [:])
            workspace.select(photos[0].id, surfaceMode: .grid)
            try await withPinchGrid(workspace, tab) { controller, scroll, grid, layout in
                let window = try #require(grid.window)
                let index = IndexPath(item: 1, section: 0)
                let frame = try #require(layout.frame(at: index))
                let point = NSPoint(x: frame.midX, y: frame.midY)
                @MainActor func event(_ type: NSEvent.EventType) throws -> NSEvent {
                    try #require(grid.indexPathForItem(at: point) == index)
                    return try #require(NSEvent.mouseEvent(
                        with: type, location: grid.convert(point, to: nil), modifierFlags: .command,
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                }
                grid.mouseDown(with: try event(.leftMouseDown))
                var incoming = photos
                if replacePressedPhoto {
                    try (jpeg + Data([0])).write(to: photos[1].primary.url, options: .atomic)
                    incoming = try await scanTestCaptures(in: tab.lease.url)
                    try #require(incoming[1].id == photos[1].id && incoming[1].primary != photos[1].primary)
                }
                tab.replaceCaptures(incoming, complete: true, marks: [:], ratings: [:])
                controller.update(generation: tab.layoutGeneration)
                scroll.layoutSubtreeIfNeeded()
                grid.mouseUp(with: try event(.leftMouseUp))
                let targets = replacePressedPhoto ? [photos[0].id] : [photos[0].id, photos[1].id]
                #expect(tab.selection == Set(targets))
                try await #require(workspace.rate(3, surfaceMode: .grid)).value
                for photo in incoming {
                    let saved = try await workspace.metadata.read(photo.sidecar)
                    #expect(saved.metadata.rating == (targets.contains(photo.id) ? 3 : nil))
                }
            }
        }
    }

    @Test func emptyViewportDefersFocusUntilLayoutWithoutQueuingRetries() async throws {
        let names = (1...48).map { String(format: "Frame%03d.JPG", $0) }
        try await withReview(photoNames: names) { workspace, tab, photos in
            tab.mode = .grid
            workspace.select(photos[0].id, surfaceMode: .grid)
            try await withPinchGrid(workspace, tab) { controller, scroll, _, layout in
                let size = scroll.frame.size
                scroll.autoresizingMask = []
                scroll.setFrameSize(NSSize(width: size.width, height: 0))
                scroll.layoutSubtreeIfNeeded()
                try #require(scroll.contentView.documentVisibleRect.isEmpty)
                for photo in photos.suffix(2) {
                    tab.focus = photo.id
                    controller.update(generation: tab.layoutGeneration)
                    #expect(controller.pendingFocusReveal == photo.id)
                    #expect(!controller.scheduledFocusReveal)
                }
                scroll.setFrameSize(size)
                scroll.layoutSubtreeIfNeeded()
                controller.viewDidLayout()
                let last = try #require(layout.frame(at: IndexPath(item: photos.count - 1, section: 0)))
                #expect(scroll.documentVisibleRect.intersects(last))
                #expect(controller.pendingFocusReveal == nil)
                #expect(tab.selection == [photos[0].id])
            }
        }
    }

    private func withPinchGrid(
        _ workspace: Workspace, _ tab: ReviewTab,
        _ body: @MainActor (GridController, NSScrollView, GridSurface, OriginalAspectLayout) async throws -> Void
    ) async throws {
        workspace.preferences.thumbnailSize = 176
        let controller = GridController(workspace: workspace, tab: tab)
        let scroll = try #require(controller.view as? NSScrollView)
        let grid = try #require(scroll.documentView as? GridSurface)
        let layout = try #require(grid.collectionViewLayout as? OriginalAspectLayout)
        let window = UnorderedTestWindow(
            contentRect: NSRect(x: 0, y: 0, width: 880, height: 580),
            styleMask: [.titled], backing: .buffered, defer: true
        )
        window.contentView = scroll
        workspace.windowRouter.register(window, as: .contactSheet)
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
        var simulatesUnoccluded = false
        override var isVisible: Bool { simulatesVisible }
        override var occlusionState: NSWindow.OcclusionState { simulatesUnoccluded ? .visible : super.occlusionState }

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
        sidecarTags: Bool = false,
        _ body: (Workspace, ReviewTab, [PhotoCapture]) async throws -> Void
    ) async throws {
        let manager = FileManager.default
        let root = testTemporaryDirectory.appending(path: "frame-review-window-" + UUID().uuidString, directoryHint: .isDirectory)
        let photos = root.appending(path: "Photos", directoryHint: .isDirectory)
        try manager.createDirectory(at: photos, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        for name in photoNames {
            try photoData.write(to: photos.appending(path: name))
        }

        let workspace = testWorkspace(supportDirectory: root.appending(path: "Support", directoryHint: .isDirectory))
        workspace.preferences.autoAdvance = true
        if sidecarTags {
            workspace.preferences.metadataWriteMode = .sidecar
            workspace.preferences.metadataReadOrder = .sidecarRAWJPEG
        }
        workspace.transferWorkflow.reservations = [:]
        let tab = ReviewTab(lease: FolderLease(photos))
        workspace.folderTabs.append(tab)
        workspace.folderTabs.activate(tab.id)
        tab.isLoading = false
        tab.mode = .compare
        defer { workspace.close(tab) }
        for try await batch in PhotoLibrary.scan(photos) where batch.isComplete {
            tab.replaceCaptures(batch.captures, complete: true, marks: [:], ratings: [:])
        }
        try #require(tab.captures.count == photoNames.count)

        try await body(workspace, tab, tab.captures)
        await workspace.metadataSaves.drainWrites()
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
            workspace.windowRouter.register(window, as: .contactSheet)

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
            #expect(workspace.reviewCommandAction(.reverseSort, surfaceMode: .grid).isChecked == !initialReverse)

            let ratingChord = try keyEvent(1, characters: "s", modifiers: [.command, .option])
            #expect(workspace.handleReviewShortcut(ratingChord, surfaceMode: .grid))
            #expect(tab.sort == .rating)
            #expect(workspace.reviewCommandAction(.sortRating, surfaceMode: .grid).isChecked == true)

            // Down arrow in Preview still advances to the next photo in visible order.
            tab.mode = .preview
            try #require(tab.visible.count >= 2)
            tab.choose(tab.visible[0].id, extending: false, toggling: false)
            let down = try keyEvent(125, characters: "\u{F701}", modifiers: [])
            #expect(workspace.handleReviewShortcut(down, surfaceMode: .preview))
            #expect(tab.focused == tab.visible[1])
        }
    }

    @Test func commandSuggestionsUseTheCurrentViewAndTheVisibleSelection() async throws {
        try await withReview { workspace, tab, captures in
            tab.mode = .grid
            let context = ReviewWindowCommandContext()
            context.update(actions: [:]) {}
            workspace.setWindowCommands(context, for: .contactSheet)
            workspace.setWindowCommands(context, for: .preview)
            defer { withExtendedLifetime(context) {} }
            tab.focus = captures[0].id
            tab.selection = [captures[0].id, captures[1].id]
            #expect(workspace.commandSuggestions(in: .grid).first == .batchTemplate)
            tab.filenameQuery = captures[0].filename
            tab.updateVisible(marks: [:], ratings: [:])
            #expect(workspace.commandSuggestions(in: .grid).first == .showPreview)
            workspace.marksStore.setLocalMark(LocalMark(picked: true), for: captures[0].id)
            #expect(workspace.commandSuggestions(in: .grid).prefix(2) == [.survey, .showTagged])
            tab.filenameQuery = "no-matching-file"
            tab.updateVisible(marks: workspace.marksStore.localSnapshot, ratings: [:])
            for mode in [ReviewMode.grid, .preview] {
                let results = workspace.commandSuggestions(in: mode)
                #expect(results.prefix(2) == [.clearFilters, .findByFilename])
                #expect(results.allSatisfy { workspace.reviewCommandAction($0, surfaceMode: mode).isEnabled })
            }
            workspace.folderRenameInProgress = true
            #expect(workspace.commandSuggestions(in: .grid).isEmpty)
            workspace.folderRenameInProgress = false
        }
    }

    @Test func sharedToolbarFindButtonMatchesReviewAvailabilityAcrossWindows() async throws {
        let root = testTemporaryDirectory
            .appending(path: "frame-review-toolbar-find-" + UUID().uuidString, directoryHint: .isDirectory)
        let photos = root.appending(path: "Photos", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data([1]).write(to: photos.appending(path: "A.JPG"))

        let workspace = testWorkspace(supportDirectory: root.appending(path: "Support", directoryHint: .isDirectory))
        workspace.transferWorkflow.reservations = [:]

        #expect(!ReviewToolbarAction.findFilename.isEnabled(in: workspace))
        #expect(ReviewToolbarAction.openFolder.isEnabled(in: workspace))

        let tab = ReviewTab(lease: FolderLease(photos))
        tab.isLoading = false
        for try await batch in PhotoLibrary.scan(photos) where batch.isComplete {
            tab.replaceCaptures(batch.captures, complete: true, marks: [:], ratings: [:])
        }
        workspace.folderTabs.append(tab)
        workspace.folderTabs.activate(tab.id)
        defer { workspace.close(tab) }

        #expect(ReviewToolbarAction.findFilename.isEnabled(in: workspace))
        #expect(workspace.reviewCommandAction(.findByFilename, surfaceMode: .grid).isEnabled)
        #expect(workspace.reviewCommandAction(.findByFilename, surfaceMode: .preview).isEnabled)

        tab.scanError = "Unavailable"
        #expect(!ReviewToolbarAction.findFilename.isEnabled(in: workspace))
        #expect(!workspace.reviewCommandAction(.findByFilename, surfaceMode: .grid).isEnabled)
        #expect(!workspace.reviewCommandAction(.findByFilename, surfaceMode: .preview).isEnabled)

        tab.scanError = nil
        workspace.folderRenameInProgress = true
        #expect(!ReviewToolbarAction.findFilename.isEnabled(in: workspace))
        workspace.folderRenameInProgress = false

        for window in [ReviewWindow.contactSheet, .preview] {
            let identifiers = ReviewToolbarAction.allCases.map { "\(window.toolbarItemPrefix).\($0.itemSuffix)" }
            #expect(Set(identifiers).count == ReviewToolbarAction.allCases.count)
        }
    }

    @Test func contactSheetGridUpdatesMarksRatingsLabelsAndSelectionThroughIsolatedGridHost() async throws {
        try await withReview { workspace, tab, captures in
            tab.mode = .grid
            let host = NSHostingController(rootView: WorkspaceView(workspace: workspace))
            let window = NSWindow(contentViewController: host)
            window.isReleasedWhenClosed = false
            window.setContentSize(NSSize(width: 1120, height: 720))
            window.setFrameOrigin(NSPoint(x: -2000, y: -2000))
            window.orderBack(nil)
            defer {
                workspace.windowRouter.register(nil, as: .contactSheet)
                window.close()
            }
            workspace.windowRouter.register(window, as: .contactSheet)

            for _ in 0..<20 where GridSurface.find(in: window.contentView, for: tab) == nil {
                window.contentView?.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(25))
            }
            let grid = try #require(GridSurface.find(in: window.contentView, for: tab))
            let controller = try #require(grid.owner)
            for _ in 0..<10 where grid.visibleItems().count < captures.count {
                window.contentView?.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            try #require(grid.visibleItems().count == captures.count)
            // This test injects store values directly, outside the normal write-generation guard.
            // Establish the initial disk version before changing the marks.
            await workspace.loadViewportReviewMarks(captures, in: tab)
            await workspace.focusedMetadataTask?.value
            try #require(workspace.ratingVersions[captures[0].id] != nil)

            workspace.marksStore.setLocalMark(LocalMark(picked: true, label: .red), for: captures[0].id)
            workspace.marksStore.setRating(4, for: captures[0].id)
            workspace.marksStore.setLabel(KnownLabel(portable: "Red"), for: captures[0].id)
            workspace.select(captures[1].id, surfaceMode: .grid)

            let deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline {
                window.contentView?.layoutSubtreeIfNeeded()
                let tiles = grid.visibleItems().compactMap { $0 as? PhotoTile }
                let first = tiles.first { $0.captureID == captures[0].id }
                let second = tiles.first { $0.captureID == captures[1].id }
                if (first?.view.accessibilityValue() as? String)?.contains("4 stars") == true,
                   (second?.view.accessibilityValue() as? String)?.hasPrefix("Selected,") == true { break }
                try await Task.sleep(for: .milliseconds(20))
            }

            #expect(GridSurface.find(in: window.contentView, for: tab) === grid)
            #expect(grid.owner === controller)
            let tiles = grid.visibleItems().compactMap { $0 as? PhotoTile }
            let first = try #require(tiles.first { $0.captureID == captures[0].id })
            let second = try #require(tiles.first { $0.captureID == captures[1].id })
            let label = first.view.accessibilityValue() as? String ?? ""
            #expect(label.contains("4 stars"))
            #expect(label.contains("Tagged"))
            #expect(label.contains("Red label"))
            #expect((second.view.accessibilityValue() as? String)?.hasPrefix("Selected,") == true)

            #expect(grid.selectionIndexPaths == [IndexPath(item: 1, section: 0)])
            #expect(second.isSelected && second.view.isAccessibilitySelected())
            #expect(!first.isSelected && !first.view.isAccessibilitySelected())
            #expect(second.view.accessibilityRole() == .cell)
            #expect(grid.responds(to: #selector(NSText.copy(_:))))

            // Changing a mark alone must wake the grid, even with the same selection.
            workspace.marksStore.setRating(2, for: captures[0].id)
            let ratingDeadline = ContinuousClock.now + .seconds(2)
            while ContinuousClock.now < ratingDeadline,
                  (first.view.accessibilityValue() as? String)?.contains("2 stars") != true {
                window.contentView?.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect((first.view.accessibilityValue() as? String)?.contains("2 stars") == true)
            #expect((second.view.accessibilityValue() as? String)?.hasPrefix("Selected,") == true)
        }
    }

    @Test func frozenMenuTargetRejectsStaleTabLeaseFocusAndModalStates() async throws {
        try await withReview { workspace, tab, captures in
            let first = captures[0]
            let second = captures[1]
            let originalLease = tab.lease
            let frozen = FrozenMenuTarget(workspace: workspace, tab: tab, capture: first)

            tab.choose(first.id, extending: false, toggling: false)
            #expect(frozen.resolveVisible() == first)
            #expect(frozen.isStillFocused(first))

            workspace.folderRenameInProgress = true
            #expect(frozen.resolveVisible() == nil)
            workspace.folderRenameInProgress = false

            workspace.folderTabs.activate(nil)
            #expect(frozen.resolveVisible() == nil)
            #expect(!frozen.isStillFocused(first))
            workspace.folderTabs.activate(tab.id)

            tab.choose(second.id, extending: false, toggling: false)
            #expect(!frozen.isStillFocused(first))
            tab.choose(first.id, extending: false, toggling: false)
            #expect(frozen.isStillFocused(first))

            let staleLeaseTarget = FrozenMenuTarget(
                workspace: workspace, tab: tab, target: PreviewMarkTarget(tab: tab, capture: first),
                lease: FolderLease(originalLease.url)
            )
            #expect(!staleLeaseTarget.isStillFocused(first))

            tab.scope = .picks
            tab.updateVisible(marks: [:], ratings: [:])
            #expect(frozen.resolveVisible(noticeOnMissing: "Missing") == nil)
            #expect(workspace.notice == "Missing")
        }
    }

    @Test func contactSheetStartsOnPhotosWithFoldersClosedAndOnlyResetsOnReopen() async throws {
        try await withReview { workspace, tab, _ in
            tab.mode = .grid
            let foldersKey = "reviewContactSheetShowsSources"
            workspace.defaults.set(false, forKey: foldersKey)
            let host = NSHostingController(rootView: WorkspaceView(workspace: workspace))
            let window = NSWindow(contentViewController: host)
            window.isReleasedWhenClosed = false
            window.setContentSize(NSSize(width: 1120, height: 720))
            window.setFrameOrigin(NSPoint(x: -2000, y: -2000))
            workspace.windowRouter.register(window, as: .contactSheet)
            window.orderBack(nil)
            defer {
                workspace.windowRouter.register(nil, as: .contactSheet)
                window.close()
            }
            @MainActor func settle() async {
                for _ in 0..<10 { host.view.layoutSubtreeIfNeeded(); await Task.yield() }
            }
            await settle()
            let grid = try #require(GridSurface.find(in: host.view, for: tab))
            #expect(window.firstResponder === grid)
            workspace.defaults.set(true, forKey: foldersKey)
            await settle()
            #expect(window.firstResponder === grid)
            workspace.windowRouter.register(nil, as: .contactSheet)
            workspace.windowRouter.register(window, as: .contactSheet)
            await settle()
            #expect(window.firstResponder is NSOutlineView)
            let tile = try #require(grid.item(at: IndexPath(item: 1, section: 0)) as? PhotoTile)
            #expect(tile.view.accessibilityPerformPress())
            #expect(window.firstResponder === grid)
            #expect(tab.focus == tab.visible[1].id)
        }
    }

    @Test func hidingDetailsReturnsFocusToGridOnlyWhenDetailsOwnsFocus() async throws {
        let sourcesKey = "reviewContactSheetShowsSources"
        let root = testTemporaryDirectory
            .appending(path: "frame-review-focus-handoff-" + UUID().uuidString, directoryHint: .isDirectory)
        let photos = root.appending(path: "Photos", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let metadata = XMPStore()
        for name in ["A", "B"] {
            try Data([1]).write(to: photos.appending(path: name + ".JPG"))
            let sidecar = photos.appending(path: name + ".xmp")
            let empty = try await metadata.read(sidecar)
            _ = try await metadata.apply(XMPPatch(caption: .set("Caption \(name)")), to: sidecar, expected: empty.version)
        }

        let workspace = testWorkspace(supportDirectory: root.appending(path: "Support", directoryHint: .isDirectory))
        workspace.preferences.metadataWriteMode = .sidecar
        var layout = InspectorLayout()
        layout.setExpanded(true, section: .metadata)
        workspace.preferences.inspectorLayout = layout
        workspace.preferences.showInspector = true
        workspace.transferWorkflow.reservations = [:]
        workspace.addTab(FolderLease(photos))
        let tab = try #require(workspace.activeTab)
        defer { workspace.close(tab) }
        await tab.scanTask?.value
        await workspace.focusedMetadataTask?.value
        tab.mode = .grid

        let host = NSHostingController(rootView: WorkspaceView(workspace: workspace))
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 1120, height: 720))
        window.setFrameOrigin(NSPoint(x: -2000, y: -2000))
        window.makeKeyAndOrderFront(nil)
        workspace.windowRouter.register(window, as: .contactSheet)
        defer {
            workspace.windowRouter.register(nil, as: .contactSheet)
            window.close()
        }

        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func settle() async {
            for _ in 0..<8 {
                window.contentView?.layoutSubtreeIfNeeded()
                await Task.yield()
            }
        }

        for _ in 0..<25 where GridSurface.find(in: window.contentView, for: tab) == nil {
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }
        await settle()
        let grid = try #require(GridSurface.find(in: window.contentView, for: tab))

        // Focus an editable Details text editor and hide Details: GridSurface must reclaim focus.
        let captionEditor = try #require(descendants(host.view).compactMap { $0 as? NSTextView }
            .first { $0.isEditable && !$0.isFieldEditor && $0.string == "Caption A" })
        try #require(window.makeFirstResponder(captionEditor))
        #expect(window.firstResponder === captionEditor)

        workspace.preferences.showInspector = false
        await settle()
        #expect(window.firstResponder === grid)

        // Show Details again, focus the Folders sidebar outline, then hide Details: sidebar must keep focus.
        workspace.preferences.showInspector = true
        await settle()
        let outline = try #require(descendants(host.view).compactMap { $0 as? NSOutlineView }.first)
        try #require(window.makeFirstResponder(outline))
        #expect(window.firstResponder === outline)

        workspace.preferences.showInspector = false
        await settle()
        #expect(window.firstResponder === outline)
        #expect(window.firstResponder !== grid)

        // Hide Folders while the sidebar outline owns focus: GridSurface must reclaim focus.
        workspace.defaults.set(false, forKey: sourcesKey)
        await settle()
        #expect(window.firstResponder === grid)

        // Show Folders again, focus FilenameFindField, and hide Folders: find field must keep focus.
        workspace.defaults.set(true, forKey: sourcesKey)
        await settle()
        tab.showsFilenameFind = true
        await settle()
        let findField = try #require(descendants(host.view).compactMap { $0 as? FilenameFindTextField }.first)
        try #require(window.makeFirstResponder(findField))
        await settle()
        workspace.defaults.set(false, forKey: sourcesKey)
        await settle()
        #expect(window.firstResponder !== grid)
        #expect((window.firstResponder as? NSView)?.isDescendant(of: findField) == true)
    }

    @Test func fullContactSheetWindowSupportsMetadataTabOrderAndSaveAndNextFocusRestoration() async throws {
        let root = testTemporaryDirectory
            .appending(path: "frame-review-full-tab-next-" + UUID().uuidString, directoryHint: .isDirectory)
        let photos = root.appending(path: "Photos", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let metadata = XMPStore()
        let names = ["First", "Second"] + (1...48).map { String(format: "Third_%02d", $0) }
        for name in names {
            try Data([1]).write(to: photos.appending(path: name + ".JPG"))
            let sidecar = photos.appending(path: name + ".xmp")
            let empty = try await metadata.read(sidecar)
            _ = try await metadata.apply(
                XMPPatch(caption: .set("\(name) caption"), headline: .set("\(name) headline")),
                to: sidecar, expected: empty.version
            )
        }

        let workspace = testWorkspace(supportDirectory: root.appending(path: "Support", directoryHint: .isDirectory))
        workspace.preferences.metadataWriteMode = .sidecar
        var layout = InspectorLayout()
        layout.setExpanded(true, section: .metadata)
        workspace.preferences.inspectorLayout = layout
        workspace.preferences.showInspector = true
        workspace.transferWorkflow.reservations = [:]
        workspace.addTab(FolderLease(photos))
        let tab = try #require(workspace.activeTab)
        defer { workspace.close(tab) }
        await tab.scanTask?.value
        await workspace.focusedMetadataTask?.value
        tab.mode = .grid

        let host = NSHostingController(rootView: WorkspaceView(workspace: workspace).metadataTabNavigation(workspace: workspace))
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 1120, height: 720))
        window.setFrameOrigin(NSPoint(x: -2000, y: -2000))
        window.makeKeyAndOrderFront(nil)
        workspace.windowRouter.register(window, as: .contactSheet)
        defer {
            workspace.windowRouter.register(nil, as: .contactSheet)
            window.close()
        }

        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func settle() async {
            for _ in 0..<8 {
                window.contentView?.layoutSubtreeIfNeeded()
                await Task.yield()
            }
        }

        for _ in 0..<25 where descendants(host.view).compactMap({ $0 as? NSTextView })
            .contains(where: { $0.isEditable && !$0.isFieldEditor && $0.string == "First caption" }) == false
        {
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }
        await settle()

        let caption = try #require(descendants(host.view).compactMap { $0 as? NSTextView }
            .first { $0.isEditable && !$0.isFieldEditor && $0.string == "First caption" })
        let headline = try #require(descendants(host.view).compactMap { $0 as? NSTextView }
            .first { $0.isEditable && !$0.isFieldEditor && $0.string == "First headline" })
        let outline = try #require(descendants(host.view).compactMap { $0 as? NSOutlineView }.first)
        let grid = try #require(GridSurface.find(in: host.view, for: tab))
        #expect(window.firstResponder === outline)

        func keyDown(_ code: UInt16, characters: String, ignoring: String? = nil, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: modifiers,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: characters, charactersIgnoringModifiers: ignoring ?? characters,
                isARepeat: false, keyCode: code
            ))
        }

        NSApplication.shared.sendEvent(try keyDown(48, characters: "\t"))
        #expect(window.firstResponder === grid)
        NSApplication.shared.sendEvent(try keyDown(48, characters: "\u{19}", ignoring: "\t", modifiers: .shift))
        #expect(window.firstResponder === outline)
        NSApplication.shared.sendEvent(try keyDown(48, characters: "\t"))
        #expect(window.firstResponder === grid)
        NSApplication.shared.sendEvent(try keyDown(48, characters: "\t"))
        #expect(window.firstResponder === caption)
        await settle()
        NSApplication.shared.sendEvent(try keyDown(48, characters: "\t"))
        #expect(window.firstResponder === headline)

        NSApplication.shared.sendEvent(try keyDown(48, characters: "\u{19}", ignoring: "\t", modifiers: .shift))
        #expect(window.firstResponder === caption)
        await settle()

        let scroll = try #require(grid.enclosingScrollView)
        let firstFrame = try #require(grid.layoutAttributesForItem(at: IndexPath(item: 0, section: 0))?.frame)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, grid.bounds.height - scroll.contentView.bounds.height)))
        scroll.reflectScrolledClipView(scroll.contentView)
        #expect(!scroll.documentVisibleRect.intersects(firstFrame))
        NSApplication.shared.sendEvent(try keyDown(48, characters: "\u{19}", ignoring: "\t", modifiers: .shift))
        #expect(window.firstResponder === grid)
        await settle()
        #expect(scroll.documentVisibleRect.intersects(firstFrame))
        NSApplication.shared.sendEvent(try keyDown(48, characters: "\t"))
        #expect(window.firstResponder === caption)
        NSApplication.shared.sendEvent(try keyDown(48, characters: "\t"))
        #expect(window.firstResponder === headline)
        NSApplication.shared.sendEvent(try keyDown(48, characters: "\t"))
        #expect(workspace.windowRouter.contactSheetFocus.actualTarget(in: window) == .metadata(.metadata(.keywords)))
        NSApplication.shared.sendEvent(try keyDown(48, characters: "\t"))
        #expect(window.firstResponder === outline)
        NSApplication.shared.sendEvent(try keyDown(48, characters: "\t"))
        #expect(window.firstResponder === grid)
        NSApplication.shared.sendEvent(try keyDown(48, characters: "\t"))
        #expect(window.firstResponder === caption)
        await settle()

        // Exercise the inspector's registered save-and-advance actions in both directions.
        caption.insertText(" edited", replacementRange: NSRange(location: caption.string.utf16.count, length: 0))
        await settle()
        for _ in 0..<20 where !workspace.reviewCommandAction(.saveAndNext, surfaceMode: .grid).isEnabled {
            try await Task.sleep(for: .milliseconds(25))
        }
        let saveAndNext = workspace.reviewCommandAction(.saveAndNext, surfaceMode: .grid)
        try #require(saveAndNext.isEnabled)
        saveAndNext.perform()

        for _ in 0..<40 where tab.focused != tab.visible[1]
            || (window.firstResponder as? NSTextView)?.string != "Second caption"
        {
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(tab.focused == tab.visible[1])
        #expect((window.firstResponder as? NSTextView)?.string == "Second caption")
        await workspace.metadataSaves.write(for: tab.visible[0].id)?.value
        #expect(try await metadata.read(photos.appending(path: "First.xmp")).metadata.caption == "First caption edited")

        let secondCaption = try #require(window.firstResponder as? NSTextView)
        secondCaption.insertText(" edited", replacementRange: NSRange(location: secondCaption.string.utf16.count, length: 0))
        await settle()
        let saveAndPrevious = workspace.reviewCommandAction(.saveAndPrevious, surfaceMode: .grid)
        try #require(saveAndPrevious.isEnabled)
        saveAndPrevious.perform()

        for _ in 0..<40 where tab.focused != tab.visible[0]
            || (window.firstResponder as? NSTextView)?.string != "First caption edited"
        {
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(tab.focused == tab.visible[0])
        #expect((window.firstResponder as? NSTextView)?.string == "First caption edited")
        await workspace.metadataSaves.write(for: tab.visible[1].id)?.value
        #expect(try await metadata.read(photos.appending(path: "Second.xmp")).metadata.caption == "Second caption edited")
    }

    @Test func sectionDragCancelsOnEscapeWhileGridRetainsFocus() async throws {
        let root = testTemporaryDirectory
            .appending(path: "frame-review-drag-escape-" + UUID().uuidString, directoryHint: .isDirectory)
        let photos = root.appending(path: "Photos", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data([1]).write(to: photos.appending(path: "A.JPG"))

        let workspace = testWorkspace(supportDirectory: root.appending(path: "Support", directoryHint: .isDirectory))
        workspace.preferences.showInspector = true
        workspace.transferWorkflow.reservations = [:]
        workspace.addTab(FolderLease(photos))
        let tab = try #require(workspace.activeTab)
        defer { workspace.close(tab) }
        await tab.scanTask?.value
        tab.mode = .grid

        let host = NSHostingController(rootView: WorkspaceView(workspace: workspace))
        let window = NSWindow(contentViewController: host)
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 1120, height: 720))
        window.setFrameOrigin(NSPoint(x: -2000, y: -2000))
        window.makeKeyAndOrderFront(nil)
        workspace.windowRouter.register(window, as: .contactSheet)
        defer {
            workspace.windowRouter.register(nil, as: .contactSheet)
            window.close()
        }

        for _ in 0..<25 where GridSurface.find(in: window.contentView, for: tab) == nil {
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }
        let grid = try #require(GridSurface.find(in: window.contentView, for: tab))
        try #require(window.makeFirstResponder(grid))
        #expect(window.firstResponder === grid)

        let drag = PaneDragController<InspectorSection>()
        var moves = 0
        drag.setViewport(CGRect(x: 0, y: 0, width: 240, height: 300))
        drag.register(item: .marks, isEnabled: true, spansListSection: false) { _, _ in moves += 1 }
        drag.register(item: .metadata, isEnabled: true, spansListSection: false) { _, _ in moves += 1 }
        drag.updateGeometry(CGRect(x: 0, y: 0, width: 240, height: 29), for: .marks, spansListSection: false)
        drag.updateGeometry(CGRect(x: 0, y: 29, width: 240, height: 140), for: .metadata, spansListSection: false)

        let session = UUID()
        drag.begin(.marks, session: session, window: window)
        drag.track(.marks, session: session, at: CGPoint(x: 80, y: 50))
        #expect(drag.isDragging)
        #expect(drag.target == PaneDragController.Target(item: .metadata, edge: .top))

        let escape = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
            isARepeat: false, keyCode: 53
        ))
        NSApplication.shared.sendEvent(escape)

        #expect(!drag.isDragging)
        #expect(drag.target == nil)
        #expect(window.firstResponder === grid)

        // Late events for the cancelled session must neither resume dragging nor commit a move.
        drag.track(.marks, session: session, at: CGPoint(x: 80, y: 140))
        #expect(!drag.isDragging)
        #expect(drag.target == nil)
        drag.finish(.marks, session: session, at: CGPoint(x: 80, y: 140))
        #expect(moves == 0)
        #expect(window.firstResponder === grid)
    }

    @Test func disabledZoomReasonsFollowTheCurrentView() async throws {
        try await withReview { workspace, tab, photos in
            let range = ReviewPreferences.thumbnailSizeRange
            workspace.preferences.thumbnailSize = range.lowerBound
            #expect(workspace.reviewCommandAction(.zoomOut, surfaceMode: .grid).disabledReason ==
                    "Already at the minimum thumbnail size.")
            workspace.preferences.thumbnailSize = range.upperBound
            #expect(workspace.reviewCommandAction(.zoomIn, surfaceMode: .grid).disabledReason ==
                    "Already at the maximum thumbnail size.")
            tab.mode = .preview
            tab.focus = nil
            let host = NSHostingController(rootView: PreviewWindowView(workspace: workspace))
            let window = NSWindow(contentViewController: host)
            window.isReleasedWhenClosed = false
            window.setContentSize(NSSize(width: 1120, height: 720))
            window.setFrameOrigin(NSPoint(x: -2000, y: -2000))
            window.orderBack(nil)
            defer { window.close() }
            @MainActor func settle() async {
                for _ in 0..<8 {
                    host.view.layoutSubtreeIfNeeded()
                    await Task.yield()
                }
            }
            await settle()
            for command in [ShortcutCommand.zoomIn, .zoomOut] {
                #expect(workspace.reviewCommandAction(command, surfaceMode: .preview).disabledReason == "Focus a photo to zoom.")
            }
            tab.focus = photos[0].id
            await settle()
            #expect(workspace.reviewCommandAction(.zoomIn, surfaceMode: .preview).isEnabled)
            tab.mode = .survey
            await settle()
            #expect(workspace.reviewCommandAction(.zoomOut, surfaceMode: .survey).disabledReason ==
                    "Already showing the Light Table overview.")
        }
    }

    @Test func previewCommandsReflectPanelVisibilityAndFilmstripPosition() async throws {
        try await withReview { workspace, tab, _ in
            tab.mode = .preview
            let host = NSHostingController(rootView: PreviewWindowView(workspace: workspace))
            let window = NSWindow(contentViewController: host)
            window.isReleasedWhenClosed = false
            window.setContentSize(NSSize(width: 1120, height: 720))
            window.setFrameOrigin(NSPoint(x: -2000, y: -2000))
            window.orderBack(nil)
            defer { window.close() }

            @MainActor func settle() async {
                for _ in 0..<8 {
                    window.contentView?.layoutSubtreeIfNeeded()
                    await Task.yield()
                }
            }
            await settle()
            let commands = try #require(workspace.windowCommands(for: .preview))
            #expect(commands.presentation[.toggleDetails]?.isChecked == true)
            #expect(commands.presentation[.toggleFilmstrip]?.isChecked == true)
            #expect(commands.presentation[.filmstripBottom]?.isChecked == true)
            #expect(!workspace.reviewCommandAction(.togglePanels, surfaceMode: .grid).isEnabled)

            workspace.reviewCommandAction(.filmstripLeft, surfaceMode: .preview).perform()
            await settle()
            #expect(commands.presentation[.filmstripLeft]?.isChecked == true)
            #expect(commands.presentation[.filmstripBottom]?.isChecked == false)
            workspace.reviewCommandAction(.togglePanels, surfaceMode: .preview).perform()
            await settle()
            #expect(commands.presentation[.togglePanels]?.isChecked == true)
            #expect(commands.presentation[.toggleDetails]?.isChecked == false)
            #expect(commands.presentation[.toggleFilmstrip]?.isChecked == false)

            workspace.reviewCommandAction(.toggleDetails, surfaceMode: .preview).perform()
            await settle()
            #expect(commands.presentation[.togglePanels]?.isChecked == false)
            #expect(commands.presentation[.toggleDetails]?.isChecked == true)
            #expect(commands.presentation[.toggleFilmstrip]?.isChecked == true)
            #expect(commands.presentation[.filmstripLeft]?.isChecked == true)
        }
    }

    @Test func contactSheetUsesUnifiedReviewWindowCommandContextWithMetadataPrecedenceAndCleanup() async throws {
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let jpeg = try #require(bitmap.representation(using: .jpeg, properties: [:]))
        try await withReview(photoData: jpeg) { workspace, tab, captures in
            workspace.preferences.metadataWriteMode = .sidecar
            workspace.preferences.showInspector = false
            workspace.transferWorkflow.reservations = [:]
            tab.mode = .grid
            workspace.select(captures[0].id, surfaceMode: .grid)

            let host = NSHostingController(rootView: WorkspaceView(workspace: workspace))
            let window = NSWindow(contentViewController: host)
            window.isReleasedWhenClosed = false
            window.setContentSize(NSSize(width: 1120, height: 720))
            window.setFrameOrigin(NSPoint(x: -2000, y: -2000))
            window.makeKeyAndOrderFront(nil)
            workspace.windowRouter.register(window, as: .contactSheet)
            defer {
                workspace.windowRouter.register(nil, as: .contactSheet)
                window.close()
            }
            @MainActor func settle() async {
                for _ in 0..<8 {
                    window.contentView?.layoutSubtreeIfNeeded()
                    await Task.yield()
                }
            }
            await settle()

            let activeContext = try #require(workspace.windowCommands(for: .contactSheet))
            // Canvas layout commands and revealDetails route through ReviewWindowCommandContext.
            #expect(activeContext.presentation[.toggleDetails]?.isChecked == false)
            let toggleDetails = workspace.reviewCommandAction(.toggleDetails, surfaceMode: .grid)
            #expect(toggleDetails.isEnabled)
            toggleDetails.perform()
            #expect(workspace.preferences.showInspector)
            await settle()
            #expect(activeContext.presentation[.toggleDetails]?.isChecked == true)

            workspace.preferences.showInspector = false
            await settle()
            #expect(activeContext.presentation[.toggleDetails]?.isChecked == false)
            let focusCaption = workspace.reviewCommandAction(.focusCaption, surfaceMode: .grid)
            #expect(focusCaption.isEnabled)
            focusCaption.perform()
            #expect(workspace.preferences.showInspector)
            #expect(workspace.captionFocusRequest?.window == .contactSheet)

            // Stage editorial paste so .pasteMetadata reveals Details via ReviewWindowCommandContext.
            workspace.loadFocusedMetadata()
            await workspace.focusedMetadataTask?.value
            workspace.updateMetadata(captures[0]) { $0.caption = "Copied" }
            await workspace.copyEditorialMetadata()?.value
            try #require(workspace.editorialClipboard != nil)
            try #require(!workspace.hasReviewModal)
            workspace.select(captures[1].id, surfaceMode: .grid)
            workspace.loadFocusedMetadata()
            await workspace.focusedMetadataTask?.value
            workspace.preferences.showInspector = false
            await settle()
            let paste = workspace.reviewCommandAction(.pasteMetadata, surfaceMode: .grid)
            #expect(paste.isEnabled)
            paste.perform()
            #expect(workspace.preferences.showInspector)

            // Metadata surface overrides still take precedence over canvas context actions.
            let metadataOwner = UUID()
            var metadataSaveRan = false
            workspace.reviewShortcutSurfaces.update(
                window: .contactSheet, owner: metadataOwner,
                actions: [.toggleDetails: ReviewCommandAction(isEnabled: true) { metadataSaveRan = true }],
                acceptsTextEditingShortcuts: true
            )
            let shadowed = workspace.reviewCommandAction(.toggleDetails, surfaceMode: .grid)
            shadowed.perform()
            #expect(metadataSaveRan)
            workspace.reviewShortcutSurfaces.remove(window: .contactSheet, owner: metadataOwner)

            // Clearing a non-matching context must leave the active Contact Sheet context intact.
            let staleContext = ReviewWindowCommandContext()
            workspace.clearWindowCommands(staleContext, for: .contactSheet)
            #expect(workspace.windowCommands(for: .contactSheet) === activeContext)
            workspace.clearWindowCommands(activeContext, for: .contactSheet)
            #expect(workspace.windowCommands(for: .contactSheet) == nil)
        }
    }

    @Test func returnPromptsBeforeInspectionWhetherDetailsIsCollapsedOrVisible() async throws {
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let jpeg = try #require(bitmap.representation(using: .jpeg, properties: [:]))
        try await withReview(photoData: jpeg) { workspace, tab, captures in
            workspace.preferences.metadataWriteMode = .sidecar
            workspace.preferences.showInspector = true
            workspace.transferWorkflow.reservations = [:]
            tab.mode = .grid
            tab.selection = Set(captures.prefix(2).map(\.id))
            tab.focus = captures[2].id

            let host = NSHostingController(rootView: WorkspaceView(workspace: workspace))
            let window = NSWindow(contentViewController: host)
            window.isReleasedWhenClosed = false
            window.setContentSize(NSSize(width: 1120, height: 720))
            window.setFrameOrigin(NSPoint(x: -2000, y: -2000))
            window.makeKeyAndOrderFront(nil)
            workspace.windowRouter.register(window, as: .contactSheet)
            defer {
                workspace.windowRouter.register(nil, as: .contactSheet)
                window.close()
            }

            @MainActor func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
            @MainActor func settle() async {
                for _ in 0..<10 {
                    window.contentView?.layoutSubtreeIfNeeded()
                    await Task.yield()
                }
            }
            @MainActor func hasEditableInspectorText() -> Bool {
                descendants(host.view).contains {
                    guard let textView = $0 as? NSTextView else { return false }
                    return textView.isEditable && !textView.isFieldEditor
                }
            }
            @MainActor func key(_ code: UInt16, _ characters: String, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
                try #require(NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: modifiers,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, characters: characters, charactersIgnoringModifiers: characters,
                    isARepeat: false, keyCode: code
                ))
            }

            await settle()
            workspace.refreshSelectionMetadata()
            await workspace.selectionMetadataLoadTask?.value
            let scope = try #require(workspace.selectionMetadataScope(in: .grid))
            workspace.editSelectionMetadata(.metadata(.caption), value: .text("Batch edit"), in: scope)
            let session = try #require(workspace.selectionMetadataSession(for: scope))
            await settle()
            #expect(workspace.contactSheetPanes?.visible.contains(.details) == true)
            #expect(hasEditableInspectorText())
            let caption = try #require(descendants(host.view).compactMap { $0 as? NSTextView }
                .first { $0.isEditable && !$0.isFieldEditor && $0.string == "Batch edit" })
            try #require(window.makeFirstResponder(caption))
            caption.setSelectedRange(NSRange(location: caption.string.utf16.count, length: 0))
            NSApplication.shared.sendEvent(try key(36, "\r"))
            await settle()
            #expect(caption.string == "Batch edit\n")
            #expect(tab.mode == .grid && session.saveTask == nil)
            let coordinator = workspace.focusCoordinator(for: .contactSheet)
            #expect(coordinator.advanceField(backwards: false, in: window))
            await settle()
            #expect(workspace.selectionMetadataState.departure == nil)
            #expect(window.firstResponder !== caption)
            #expect(coordinator.handleMetadataEscape(in: window))
            let leavingField = try #require(workspace.selectionMetadataState.departure)
            workspace.resolveSelectionMetadataDeparture(leavingField, decision: .cancel)
            #expect(session.isDirty && session.saveTask == nil)
            await settle()
            let grid = try #require(GridSurface.find(in: host.view, for: tab))
            try #require(window.makeFirstResponder(grid))

            // Narrow the window enough for ReviewSplitConfiguration to collapse Details.
            window.setContentSize(NSSize(width: 620, height: 720))
            await settle()
            #expect(workspace.contactSheetPanes?.visible.contains(.details) == false)
            #expect(!hasEditableInspectorText())
            // An offscreen test window can own first responder without becoming NSApp.keyWindow.
            #expect(window.firstResponder === grid)
            #expect(workspace.handleReviewShortcut(try key(36, "\r"), surfaceMode: .grid))
            let collapsed = try #require(workspace.selectionMetadataState.departure)
            #expect(tab.mode == .grid && tab.focused == captures[2])
            #expect(tab.selection == Set(captures.prefix(2).map(\.id)))
            #expect(session.saveTask == nil)
            workspace.resolveSelectionMetadataDeparture(collapsed, decision: .cancel)
            #expect(workspace.selectionMetadataState.departure == nil && session.isDirty)

            window.setContentSize(NSSize(width: 1120, height: 720))
            await settle()
            #expect(workspace.contactSheetPanes?.visible.contains(.details) == true)
            #expect(hasEditableInspectorText())
            #expect(window.defaultButtonCell == nil)
            try #require(window.makeFirstResponder(grid))
            let keypadEnter = try key(76, "\u{3}", modifiers: .numericPad)
            #expect(!window.performKeyEquivalent(with: try key(36, "\r")))
            #expect(workspace.handleReviewShortcut(keypadEnter, surfaceMode: .grid))
            let visible = try #require(workspace.selectionMetadataState.departure)
            #expect(tab.mode == .grid && tab.focused == captures[2])
            #expect(session.saveTask == nil && session.isDirty)
            #expect(session.value(for: .metadata(.caption)) == .shared(.text("Batch edit\n")))
            workspace.resolveSelectionMetadataDeparture(visible, decision: .cancel)
            #expect(tab.selection == Set(captures.prefix(2).map(\.id)))
            #expect(workspace.handleReviewShortcut(try key(1, "s", modifiers: .command), surfaceMode: .grid))
            try await #require(session.saveTask).value
        }
    }
}

extension PhotoContextActions {
    func perform(_ command: ShortcutCommand) {
        for entry in entries {
            switch entry {
            case .item(let item) where item.action == command: return perform(item)
            case .submenu(_, let items):
                if let item = items.first(where: { $0.action == command }) { return perform(item) }
            default: continue
            }
        }
        Issue.record("Missing photo menu command \(command)")
    }
}
