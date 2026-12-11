import AppKit
import CoreGraphics
@testable import FrameReviewApp
@testable import FrameReviewCore
import SwiftUI
import Testing
import UniformTypeIdentifiers

@MainActor
struct InlineNameEditorTests {
    @Test(arguments: ["submit", "escape", "blur"])
    func contactSheetFilenameRequiresDoubleClickSelectsStemHandlesFinishModesAndKeepsDownNavigation(
        finish: String
    ) async throws {
        let fixture = try GUIFixture(names: ["Alpha.JPG", "Bravo.JPG"])
        defer { fixture.remove() }
        let (workspace, tab) = await fixture.open()
        defer { workspace.close(tab) }
        tab.mode = .grid
        tab.choose(tab.captures[0].id, extending: false, toggling: false)

        let controller = GridController(workspace: workspace, tab: tab)
        let scroll = try #require(controller.view as? NSScrollView)
        let grid = try #require(scroll.documentView as? GridSurface)
        let window = NSWindow(
            contentRect: NSRect(x: -2200, y: -2200, width: 210, height: 640),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = scroll
        workspace.windowRouter.register(window, as: .contactSheet)
        window.makeKeyAndOrderFront(nil)
        controller.update(generation: tab.layoutGeneration, size: workspace.preferences.thumbnailSize)
        defer {
            controller.cancelPrefetch()
            workspace.windowRouter.register(nil, as: .contactSheet)
            window.close()
        }

        scroll.layoutSubtreeIfNeeded()
        grid.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        try await Task.sleep(for: .milliseconds(30))

        let firstTile = try #require(grid.item(at: IndexPath(item: 0, section: 0)) as? PhotoTile)
        let overlay = try #require(descendants(firstTile.view).compactMap { $0 as? PhotoTileOverlay }.first)
        let hit = try #require(overlay.filenameHitFrame)
        let clickPoint = overlay.convert(NSPoint(x: hit.midX, y: hit.midY), to: nil)

        // Single-click selects without entering inline edit mode.
        try sendMouseClicks(count: 1, at: clickPoint, in: window, grid: grid)
        try await Task.sleep(for: .milliseconds(25))
        #expect(descendants(firstTile.view).compactMap { $0 as? InlineNameField }.isEmpty)
        #expect(tab.selection == [tab.captures[0].id])

        // Double-click opens shared InlineNameField and selects stem only.
        try sendMouseClicks(count: 2, at: clickPoint, in: window, grid: grid)
        try await Task.sleep(for: .milliseconds(25))
        let field = try #require(descendants(firstTile.view).compactMap { $0 as? InlineNameField }.first)
        let editor = try #require(field.currentEditor() as? NSTextView)
        #expect(window.firstResponder === editor)
        #expect(field.stringValue == "Alpha.JPG")
        #expect(editor.selectedRange() == NSRange(location: 0, length: "Alpha".utf16.count))

        editor.insertText("Renamed", replacementRange: editor.selectedRange())
        #expect(editor.string == "Renamed.JPG")

        let alpha = fixture.photos.appending(path: "Alpha.JPG")
        let renamed = fixture.photos.appending(path: "Renamed.JPG")

        switch finish {
        case "submit":
            try sendKey("\r", code: 36, in: window)
            for _ in 0..<100 where !FileManager.default.fileExists(atPath: renamed.path) {
                try await Task.sleep(for: .milliseconds(20))
            }
            await workspace.transferTask?.value
            await tab.scanTask?.value
            #expect(FileManager.default.fileExists(atPath: renamed.path))
            #expect(!FileManager.default.fileExists(atPath: alpha.path))
            #expect(window.firstResponder === grid)
        case "escape":
            try sendKey("\u{1b}", code: 53, in: window)
            try await Task.sleep(for: .milliseconds(25))
            #expect(FileManager.default.fileExists(atPath: alpha.path))
            #expect(!FileManager.default.fileExists(atPath: renamed.path))
            #expect(window.firstResponder === grid)
        case "blur":
            let otherTarget = NSView()
            #expect(window.makeFirstResponder(otherTarget) || window.makeFirstResponder(nil))
            try await Task.sleep(for: .milliseconds(25))
            #expect(FileManager.default.fileExists(atPath: alpha.path))
            #expect(!FileManager.default.fileExists(atPath: renamed.path))
        default:
            Issue.record("Unexpected finish mode \(finish)")
        }

        #expect(descendants(firstTile.view).compactMap { $0 as? InlineNameField }.isEmpty)

        // Down arrow in Contact Sheet still advances focus cleanly.
        try #require(tab.visible.count == 2)
        window.makeFirstResponder(grid)
        tab.choose(tab.visible[0].id, extending: false, toggling: false)
        controller.update(generation: tab.layoutGeneration, size: workspace.preferences.thumbnailSize)
        scroll.layoutSubtreeIfNeeded()
        grid.layoutSubtreeIfNeeded()
        let down = try keyEvent(String(UnicodeScalar(NSDownArrowFunctionKey)!), code: 125, in: window)
        #expect(workspace.permitsReviewShortcuts(in: window, surfaceMode: .grid))
        #expect(workspace.handleReviewShortcut(down, verticalGridStep: controller.verticalStep(for: down), surfaceMode: .grid))
        #expect(tab.focus == tab.visible[1].id)
    }

    @Test(arguments: ["submit", "escape", "blur"])
    func previewFilmstripFilenameDoubleClickSelectsStemAndHandlesSubmitEscapeBlur(finish: String) async throws {
        let fixture = try GUIFixture(names: ["Alpha.JPG"])
        defer { fixture.remove() }
        let (workspace, tab) = await fixture.open()
        defer { workspace.close(tab) }
        tab.mode = .preview
        tab.choose(tab.captures[0].id, extending: false, toggling: false)

        let hosting = NSHostingController(rootView: FilmstripHost(workspace: workspace, tab: tab))
        let window = NSWindow(contentViewController: hosting)
        window.setContentSize(NSSize(width: 320, height: 140))
        window.setFrameOrigin(NSPoint(x: -2200, y: -2200))
        window.isReleasedWhenClosed = false
        let host = hosting.view
        workspace.windowRouter.register(window, as: .preview)
        window.makeKeyAndOrderFront(nil)
        defer {
            workspace.windowRouter.register(nil, as: .preview)
            window.close()
        }

        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        try await Task.sleep(for: .milliseconds(50))

        let position = FilmstripPosition.bottom
        let viewport = host.bounds.size
        let geometry = OriginalAspectGeometry(itemCount: 1, viewportExtent: position.crossAxisExtent(of: viewport),
                                              preferredWidth: 106, filmstrip: true, filmstripPosition: position) { _ in nil }
        let tile = try #require(geometry.frame(at: 0))
        let padding = PreviewFilmstrip.endPadding(geometry: geometry, count: 1, viewport: viewport, position: position)
        let yFromTop = tile.maxY - 13
        let filename = host.convert(NSPoint(x: padding.leading + tile.minX + 24,
                                           y: host.isFlipped ? yFromTop : viewport.height - yFromTop), to: nil)
        try sendMouseClicks(count: 2, at: filename, in: window)
        for _ in 0..<40 where descendants(host).compactMap({ $0 as? InlineNameField }).isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }

        let field = try #require(descendants(host).compactMap { $0 as? InlineNameField }.first)
        for _ in 0..<40 where field.currentEditor() == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        let editor = try #require(field.currentEditor() as? NSTextView)
        #expect(window.firstResponder === editor)
        #expect(field.stringValue == "Alpha.JPG")
        #expect(editor.selectedRange() == NSRange(location: 0, length: "Alpha".utf16.count))
        #expect(field.bounds.width >= (field.stringValue as NSString).size(withAttributes: [.font: try #require(field.font)]).width)

        editor.insertText("Renamed", replacementRange: editor.selectedRange())
        #expect(editor.string == "Renamed.JPG")

        let alpha = fixture.photos.appending(path: "Alpha.JPG")
        let renamed = fixture.photos.appending(path: "Renamed.JPG")

        switch finish {
        case "submit":
            try sendKey("\r", code: 36, in: window)
            for _ in 0..<100 where !FileManager.default.fileExists(atPath: renamed.path) {
                try await Task.sleep(for: .milliseconds(20))
            }
            await workspace.transferTask?.value
            #expect(FileManager.default.fileExists(atPath: renamed.path))
            #expect(!FileManager.default.fileExists(atPath: alpha.path))
        case "escape":
            try sendKey("\u{1b}", code: 53, in: window)
            try await Task.sleep(for: .milliseconds(25))
            #expect(FileManager.default.fileExists(atPath: alpha.path))
            #expect(!FileManager.default.fileExists(atPath: renamed.path))
        case "blur":
            window.makeFirstResponder(nil)
            try await Task.sleep(for: .milliseconds(25))
            #expect(FileManager.default.fileExists(atPath: alpha.path))
            #expect(!FileManager.default.fileExists(atPath: renamed.path))
        default:
            Issue.record("Unexpected finish mode \(finish)")
        }

        try await Task.sleep(for: .milliseconds(25))
        #expect(descendants(host).compactMap { $0 as? InlineNameField }.isEmpty)
    }

    @Test func sharedMetadataTemplateFormsLayoutCleanlyInRealWindows() async throws {
        let fixture = try GUIFixture(names: ["Alpha.JPG"])
        defer { fixture.remove() }
        let (workspace, tab) = await fixture.open()
        defer { workspace.close(tab) }
        workspace.beginIngest()
        let draft = try #require(workspace.dialog)

        let forms: [AnyView] = [
            AnyView(IngestFormHost(workspace: workspace, draft: draft).frame(width: 680)),
            AnyView(CreatorDefaultsSettings(workspace: workspace).frame(width: 660, height: 515)),
            AnyView(TemplateEditor(workspace: workspace))
        ]
        for form in forms {
            let host = NSHostingView(rootView: form.modifier(ReviewWindowSurface()))
            let window = NSWindow(
                contentRect: NSRect(x: -2200, y: -2200, width: 700, height: 600),
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.makeKeyAndOrderFront(nil)
            defer { window.close() }
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
            #expect(host.fittingSize.width > 0)
            #expect(host.fittingSize.height > 0)
        }
    }

    private struct FilmstripHost: View {
        let workspace: Workspace
        let tab: ReviewTab
        @FocusState private var focus: PreviewFocus?

        var body: some View {
            PreviewFilmstrip(
                workspace: workspace,
                tab: tab,
                mode: .preview,
                position: .bottom,
                focus: $focus
            )
        }
    }

    private struct IngestFormHost: View {
        let workspace: Workspace
        let draft: TransferDraft
        @FocusState private var focus: IngestFocus?

        var body: some View {
            IngestMetadataSection(
                workspace: workspace,
                draft: draft,
                focus: $focus,
                highlightedField: nil
            )
        }
    }

    private func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }

    private func sendMouseClicks(count: Int, at point: NSPoint, in window: NSWindow, grid: GridSurface? = nil) throws {
        for click in 1...count {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try #require(NSEvent.mouseEvent(
                    with: type,
                    location: point,
                    modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber,
                    context: nil,
                    eventNumber: click,
                    clickCount: click,
                    pressure: 1
                ))
                // Route directly to the collection view in its offscreen host.
                if let grid {
                    if type == .leftMouseDown { grid.mouseDown(with: event) }
                    else { grid.mouseUp(with: event) }
                } else {
                    window.sendEvent(event)
                }
            }
        }
    }

    private func sendKey(_ characters: String, code: UInt16, in window: NSWindow) throws {
        window.sendEvent(try keyEvent(characters, code: code, in: window))
    }

    private func keyEvent(_ characters: String, code: UInt16, in window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: code
        ))
    }

    @MainActor
    private struct GUIFixture {
        let root: URL
        let photos: URL
        let workspace: Workspace

        init(names: [String]) throws {
            root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
                .appending(path: UUID().uuidString, directoryHint: .isDirectory)
            photos = root.appending(path: "Photos", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)

            let context = try #require(CGContext(
                data: nil, width: 180, height: 120, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ))
            context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 180, height: 120))
            let image = try #require(context.makeImage())
            let data = NSMutableData()
            let encoder = try #require(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(encoder, image, nil)
            try #require(CGImageDestinationFinalize(encoder))
            let jpegBytes = data as Data

            for name in names {
                try jpegBytes.write(to: photos.appending(path: name))
            }
            workspace = testWorkspace(supportDirectory: root.appending(path: "Support"))
            _ = workspace.access.authorize(root)
        }

        func open() async -> (Workspace, ReviewTab) {
            _ = NSApplication.shared
            let tab = ReviewTab(lease: FolderLease(photos))
            workspace.folderTabs.append(tab)
            workspace.folderTabs.activate(tab.id)
            workspace.refreshHistory()
            await workspace.historyTask?.value
            workspace.scan(tab)
            await tab.scanTask?.value
            return (workspace, tab)
        }

        func remove() {
            if let tab = workspace.activeTab { workspace.close(tab) }
            try? FileManager.default.removeItem(at: root)
        }
    }
}
