import AppKit
import SwiftUI
import Testing
@testable import FrameReviewApp

@MainActor
@Suite(.serialized)
struct FolderSidebarAppearanceTests {
    @Test func folderIconsUseTheirNaturalColorForKeyboardFocusOrHover() throws {
        _ = NSApplication.shared
        // AppKit cacheDisplay omits SwiftUI compositor effects such as saturation.
        let resting = try iconBitmap(includesSubfolders: false)
        let hovered = try iconBitmap(includesSubfolders: false, isHovered: true)
        let focused = try iconBitmap(includesSubfolders: false, sidebarFocused: true)
        let stacked = try iconBitmap(includesSubfolders: true)
        let focusedStack = try iconBitmap(includesSubfolders: true, sidebarFocused: true)
        let inactive = try iconBitmap(includesSubfolders: true, isHovered: true, sidebarFocused: true, active: false)

        #expect(chromaticPixels(resting) == 0)
        #expect(chromaticPixels(hovered) > 10)
        #expect(chromaticPixels(focused) == chromaticPixels(hovered))
        #expect(chromaticPixels(stacked) == 0)
        #expect(chromaticPixels(focusedStack) > 10)
        #expect(chromaticPixels(inactive) == 0)
        try save(resting, name: "icon-resting")
        try save(hovered, name: "icon-hovered")
    }

    @Test func keyboardHighlightMovesIndependentlyOfTheOpenFolder() {
        let root = UUID()
        let opened = FolderSidebarView.RowID.open(root)
        let child = FolderSidebarView.RowID.openChild(parent: root, path: "/Shoot/Edited")
        let favorite = FolderSidebarView.RowID.favorite("/Shoot/Edited")
        let active = Color(nsColor: .selectedContentBackgroundColor)
        let current = Color(nsColor: .unemphasizedSelectedContentBackgroundColor)
        var highlights = FolderSidebarHighlights(opened: opened, selection: opened)
        #expect(highlights.background(for: opened) == current)
        highlights.hasFocus = true
        #expect(highlights.background(for: opened) == active)
        highlights.selection = child
        #expect(highlights.background(for: child) == active)
        #expect(highlights.background(for: opened) == current)
        #expect(highlights.background(for: favorite) == .clear)
        highlights.hasFocus = false
        #expect(highlights.background(for: child) == .clear)
        #expect(highlights.background(for: opened) == current)
    }

    @Test func sidebarRendersBothAppearancesAndKeepsLegacyLocationsReachable() async throws {
        _ = NSApplication.shared
        let root = testTemporaryDirectory.appending(path: "FrameReview-SidebarAppearance-\(UUID())")
        let domain = testDefaultsDomain("FrameReview.SidebarAppearance.\(UUID())")
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: root)
        }
        let saved = FolderReference(path: root.appending(path: "Saved Shoot").path, bookmark: nil)
        let offline = FolderReference(path: "/Volumes/Offline Photos/Archive", bookmark: nil)
        defaults.set(try JSONEncoder().encode([saved, offline]), forKey: "browseFolders")
        let workspace = testWorkspace(supportDirectory: root.appending(path: "Support"), folderAccess: FolderAccess(defaults: defaults))
        let open = root.appending(path: "Open Shoot", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: open, withIntermediateDirectories: true)
        workspace.addTab(FolderLease(open))
        await workspace.activeTab?.scanTask?.value
        defer { for tab in workspace.tabs { workspace.close(tab) } }
        #expect(workspace.favorites == [saved, offline])
        #expect(FolderSidebarView.visibleSections(storedOrder: "browse,open,favorites") == [.open, .favorites])
        for scheme in [ColorScheme.light, .dark] {
            let view = FolderSidebarView(workspace: workspace)
                .defaultAppStorage(defaults)
                .frame(width: 250, height: 280)
                .background { ReviewSidebarBackground(edge: .trailing) }
                .environment(\.appearsActive, true)
                .preferredColorScheme(scheme)
            let host = NSHostingView(rootView: view)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 250, height: 280),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            await layout(host)
            let outline = try #require(descendants(host).compactMap { $0 as? NSOutlineView }.first)
            #expect(outline.selectionHighlightStyle == .none) // Slug draws the two highlights.
            // Three groups, three header rows including Remote, and three folder rows.
            #expect(outline.numberOfRows == 9)
            try save(bitmap(host), name: scheme == .light ? "sidebar-light" : "sidebar-dark")
            #expect(window.makeFirstResponder(outline))
            await layout(host)
            try save(bitmap(host), name: scheme == .light ? "sidebar-current-light" : "sidebar-current-dark")
            let otherRow = outline.selectedRow == 2 ? outline.numberOfRows - 3 : 2
            outline.selectRowIndexes(IndexSet(integer: otherRow), byExtendingSelection: false)
            await layout(host)
            #expect(outline.selectedRow == otherRow)
            #expect(workspace.browser.current?.reference.path == open.path)
            try save(bitmap(host), name: scheme == .light ? "sidebar-keyboard-light" : "sidebar-keyboard-dark")
            outline.selectRowIndexes(IndexSet(integer: 4), byExtendingSelection: false)
            await layout(host)
            #expect(outline.selectedRow == 4)
            #expect(workspace.folderPicker == nil)
            try save(bitmap(host), name: scheme == .light ? "sidebar-add-light" : "sidebar-add-dark")
            window.close()
        }
    }

    @Test func nativeOutlineDisclosesSubfoldersWithoutOpeningKeyboardSelection() async throws {
        _ = NSApplication.shared
        let root = testTemporaryDirectory.appending(path: "FrameReview-SidebarNav-\(UUID())")
        let domain = testDefaultsDomain("FrameReview.SidebarNav.\(UUID())")
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: root)
        }
        let open = root.appending(path: "Open Shoot", directoryHint: .isDirectory)
        let child = open.appending(path: "Selects", directoryHint: .isDirectory)
        let favorite = root.appending(path: "Saved Favorite", directoryHint: .isDirectory)
        for directory in [child, favorite] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try Data([1]).write(to: open.appending(path: "Parent.JPG"))
        try Data([2]).write(to: favorite.appending(path: "Fav.JPG"))

        let workspace = testWorkspace(supportDirectory: root.appending(path: "Support"), folderAccess: FolderAccess(defaults: defaults))
        workspace.setFolderFavorite(true, at: favorite)
        workspace.addTab(FolderLease(open))
        let parentTab = try #require(workspace.activeTab)
        await parentTab.scanTask?.value
        defer { for tab in workspace.tabs { workspace.close(tab) } }

        let view = FolderSidebarView(workspace: workspace)
            .defaultAppStorage(defaults)
            .frame(width: 250, height: 320)
        let container = ReviewPhotoDropContainer(frame: NSRect(x: 0, y: 0, width: 250, height: 320))
        let host = NSHostingView(rootView: view)
        host.frame = container.bounds
        container.addSubview(host)
        let window = NSWindow(contentRect: container.frame,
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = container
        defer { window.close() }

        // Wait for async subfolder listing to populate the open folder's disclosure group.
        let deadline = ContinuousClock.now + .seconds(3)
        // The list has a structural group and a visible header before its first folder.
        let parentRow = 2
        let collapsedRowCount = 8
        var outline: NSOutlineView?
        while ContinuousClock.now < deadline {
            await layout(host)
            if let found = descendants(host).compactMap({ $0 as? NSOutlineView }).first,
               found.numberOfRows == collapsedRowCount,
               let openItem = found.item(atRow: parentRow),
               found.isExpandable(openItem) {
                outline = found
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        let sidebarOutline = try #require(outline)
        let openItem = try #require(sidebarOutline.item(atRow: parentRow))
        #expect(sidebarOutline.isExpandable(openItem))
        // Selection must stay on the active open folder after its children load.
        #expect(sidebarOutline.selectedRow == parentRow)
        // Native list reordering must not claim fileURL drops away from ReviewPhotoDropContainer.
        #expect(!sidebarOutline.registeredDraggedTypes.contains(.fileURL))

        // Check section header controls do not overlap each other inside the native group row.
        if let headerRowView = sidebarOutline.rowView(atRow: parentRow - 1, makeIfNecessary: false) {
            let buttons = descendants(headerRowView).compactMap { $0 as? NSButton }
                .filter { !$0.isHidden && $0.frame.width > 0 && $0.frame.height > 0 }
            for firstIndex in buttons.indices {
                let firstFrame = buttons[firstIndex].convert(buttons[firstIndex].bounds, to: headerRowView)
                for secondIndex in buttons.indices where secondIndex > firstIndex {
                    let secondFrame = buttons[secondIndex].convert(buttons[secondIndex].bounds, to: headerRowView)
                    #expect(!firstFrame.intersects(secondFrame))
                }
            }
        }

        // Expanding the open folder discloses its immediate child row.
        sidebarOutline.expandItem(openItem)
        await layout(host)
        #expect(sidebarOutline.numberOfRows == collapsedRowCount + 1)

        // Selecting the disclosed child must not open a new tab until activated.
        sidebarOutline.selectRowIndexes(IndexSet(integer: parentRow + 1), byExtendingSelection: false)
        await layout(host)
        #expect(workspace.tabs.count == 1)
        #expect(workspace.sidebarFolderTask == nil)

        // Collapsing hides the child row and restores selection to the parent open folder.
        sidebarOutline.collapseItem(openItem)
        await layout(host)
        #expect(sidebarOutline.numberOfRows == collapsedRowCount)
        #expect(sidebarOutline.selectedRow == parentRow)

        // Selecting the favorite row in the outline must not open or scan it until activated.
        let favoriteRow = sidebarOutline.numberOfRows - 3
        sidebarOutline.selectRowIndexes(IndexSet(integer: favoriteRow), byExtendingSelection: false)
        await layout(host)
        #expect(workspace.tabs.count == 1)
        #expect(workspace.activeTab === parentTab)
        #expect(workspace.sidebarFolderTask == nil)

    }

    private func iconBitmap(includesSubfolders: Bool, isHovered: Bool = false, sidebarFocused: Bool = false,
                            active: Bool = true) throws -> NSBitmapImageRep {
        let renderer = ImageRenderer(content: FolderSidebarIcon(
            includesSubfolders: includesSubfolders, isHovered: isHovered, sidebarFocused: sidebarFocused
        ).padding(8).environment(\.appearsActive, active))
        renderer.scale = 2
        return NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
    }

    private func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }

    private func layout(_ view: NSView) async {
        for _ in 0..<4 {
            view.layoutSubtreeIfNeeded()
            view.displayIfNeeded()
            await Task.yield()
        }
    }

    private func bitmap(_ view: NSView) throws -> NSBitmapImageRep {
        let result = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: result)
        return result
    }

    private func chromaticPixels(_ bitmap: NSBitmapImageRep) -> Int {
        var count = 0
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB), color.alphaComponent > 0.5 else { continue }
                let components = [color.redComponent, color.greenComponent, color.blueComponent]
                if (components.max() ?? 0) - (components.min() ?? 0) > 0.06 { count += 1 }
            }
        }
        return count
    }

    private func save(_ bitmap: NSBitmapImageRep, name: String) throws {
        guard let directory = ProcessInfo.processInfo.environment["FRAME_REVIEW_FOLDER_QA_DIRECTORY"] else { return }
        let url = URL(filePath: directory, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: url.appending(path: name + ".png"))
    }
}
