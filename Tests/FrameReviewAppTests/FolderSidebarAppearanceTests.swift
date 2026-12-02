import AppKit
import SwiftUI
import Testing
@testable import FrameReviewApp

@MainActor
@Suite(.serialized)
struct FolderSidebarAppearanceTests {
    @Test func folderIconIsGrayAtRestAndColoredOnlyInsideItsTrackingArea() async throws {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: FolderSidebarIcon(includesSubfolders: false).padding(8))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 34, height: 34),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        await layout(host)
        let tracking = try #require(descendants(host).compactMap { $0 as? FolderRowHoverTracking.HoverView }.first)
        #expect(tracking.bounds.width == 18)
        #expect(tracking.bounds.height == 18)
        let resting = try bitmap(host)
        let entered = try #require(NSEvent.enterExitEvent(with: .mouseEntered, location: .zero, modifierFlags: [],
                                                         timestamp: 0, windowNumber: window.windowNumber,
                                                         context: nil, eventNumber: 1, trackingNumber: 0, userData: nil))
        tracking.mouseEntered(with: entered)
        await layout(host)
        let hovered = try bitmap(host)
        tracking.mouseExited(with: entered)
        await layout(host)
        let restored = try bitmap(host)
        #expect(chromaticPixels(resting) == 0)
        #expect(chromaticPixels(hovered) > 10)
        #expect(chromaticPixels(restored) == 0)
        try save(resting, name: "icon-resting")
        try save(hovered, name: "icon-hovered")
    }

    @Test func sidebarRendersBothAppearancesAndKeepsLegacyLocationsReachable() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appending(path: "FrameReview-SidebarAppearance-\(UUID())")
        let domain = "FrameReview.SidebarAppearance.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: root)
        }
        let saved = FolderReference(path: root.appending(path: "Saved Shoot").path, bookmark: nil)
        let offline = FolderReference(path: "/Volumes/Offline Photos/Archive", bookmark: nil)
        defaults.set(try JSONEncoder().encode([saved, offline]), forKey: "browseFolders")
        let workspace = Workspace(supportDirectory: root.appending(path: "Support"), folderAccess: FolderAccess(defaults: defaults))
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
                .preferredColorScheme(scheme)
                .frame(width: 250, height: 280)
                .background(scheme == .dark ? Color(nsColor: ReviewTheme.sidebar) : Color(nsColor: .windowBackgroundColor))
            let host = NSHostingView(rootView: view)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 250, height: 280),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            await layout(host)
            let outline = try #require(descendants(host).compactMap { $0 as? NSOutlineView }.first)
            #expect(outline.selectionHighlightStyle == .none)
            // Two native section containers, their two headers, and the three folder rows.
            #expect(outline.numberOfRows == 7)
            try save(bitmap(host), name: scheme == .light ? "sidebar-light" : "sidebar-dark")
            #expect(window.makeFirstResponder(outline))
            await layout(host)
            try save(bitmap(host), name: scheme == .light ? "sidebar-keyboard-light" : "sidebar-keyboard-dark")
            window.close()
        }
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
