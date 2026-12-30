import AppKit
import FrameReviewCore
import SwiftUI
import Testing
@testable import FrameReviewApp

@MainActor @Suite(.serialized)
struct ReviewFocusHardeningTests {
    @Test func windowTabPolicyRejectsModelessModalsQuitAndOtherWindows() async throws {
        _ = NSApplication.shared
        let root = testTemporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = testWorkspace(supportDirectory: root)
        let window = makeWindow()
        defer { window.close() }
        workspace.windowRouter.register(window, as: .contactSheet)
        defer { workspace.windowRouter.register(nil, as: .contactSheet) }
        let first = NSTextField(string: "First")
        let second = NSTextField(string: "Second")
        first.frame = CGRect(x: 10, y: 80, width: 200, height: 24)
        second.frame = CGRect(x: 10, y: 30, width: 200, height: 24)
        window.contentView?.addSubview(first)
        window.contentView?.addSubview(second)
        let coordinator = workspace.focusCoordinator(for: .contactSheet)
        for (index, pair) in [(InspectorMetadataField.caption, first), (.headline, second)].enumerated() {
            let owner = UUID()
            coordinator.register(.metadata(pair.0), owner: owner, order: [index], focus: {})
            coordinator.attach(pair.1, to: .metadata(pair.0), owner: owner)
        }
        try #require(window.makeFirstResponder(first))
        let tab = try event("\t", key: 48, in: window)
        workspace.folderPicker = FolderPicker(panel: NSOpenPanel())
        #expect(!workspace.handleReviewTab(tab, in: window, role: .contactSheet))
        #expect(first.currentEditor() === window.firstResponder)
        workspace.folderPicker = nil
        workspace.folderRenameInProgress = true
        #expect(!workspace.handleReviewTab(tab, in: window, role: .contactSheet))
        workspace.folderRenameInProgress = false
        workspace.commandPalette = .manual(.contactSheet)
        #expect(!workspace.handleReviewTab(tab, in: window, role: .contactSheet))
        #expect(first.currentEditor() === window.firstResponder)
        workspace.commandPalette = nil
        #expect(!workspace.handleReviewTab(tab, in: window, role: .preview))
        #expect(workspace.handleReviewTab(tab, in: window, role: .contactSheet))
        #expect(second.currentEditor() === window.firstResponder)
        let quit = workspace.prepareToQuit()
        #expect(workspace.isQuitting)
        #expect(!workspace.handleReviewTab(tab, in: window, role: .contactSheet))
        #expect(second.currentEditor() === window.firstResponder)
        _ = await quit.value
    }

    @Test func searchReservesPhotoKeysBeforeTheFieldTakesFocus() throws {
        _ = NSApplication.shared
        let root = testTemporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = testWorkspace(supportDirectory: root)
        let window = makeWindow()
        defer { window.close() }
        workspace.windowRouter.register(window, as: .contactSheet)
        defer { workspace.windowRouter.register(nil, as: .contactSheet) }
        let photo = PhotoFocusView()
        window.contentView?.addSubview(photo)
        try #require(window.makeFirstResponder(photo))
        try #require(workspace.permitsReviewShortcuts(in: window, surfaceMode: .grid))
        workspace.commandPalette = .manual(.contactSheet)
        #expect(workspace.permitsReviewCommands(in: window))
        #expect(!workspace.permitsReviewShortcuts(in: window, surfaceMode: .grid))
        #expect(!workspace.usesWorkspaceHistory(.undo, in: window))
        workspace.dismissCommandPalette()
        #expect(workspace.permitsReviewShortcuts(in: window, surfaceMode: .grid))
    }

    @Test func emptyFoldersAreSkippedDuringTabAndOpenFocus() throws {
        let window = makeWindow()
        defer { window.close() }
        let outline = FocusableOutlineView(frame: CGRect(x: 0, y: 0, width: 140, height: 200))
        let photo = PhotoFocusView(frame: CGRect(x: 150, y: 0, width: 140, height: 200))
        let caption = NSTextField(string: "Caption")
        caption.frame = CGRect(x: 10, y: 220, width: 200, height: 24)
        for view in [outline, photo, caption] { window.contentView?.addSubview(view) }
        let folders = FolderListFocus()
        folders.outline = outline
        folders.hasNavigableRows = false

        let coordinator = ReviewFocusCoordinator(target: .grid)
        coordinator.folderNavigation = folders
        let photoOwner = UUID()
        coordinator.registerPhotoNavigation(owner: photoOwner, isVisible: true, focus: {})
        coordinator.attachPhotoNavigation(photo, owner: photoOwner)
        let fieldOwner = UUID()
        coordinator.register(.metadata(.caption), owner: fieldOwner, order: [0], focus: {})
        coordinator.attach(caption, to: .metadata(.caption), owner: fieldOwner)

        coordinator.focusFoldersOnOpen(in: window)
        #expect(window.firstResponder !== outline)
        try #require(window.makeFirstResponder(outline))
        #expect(coordinator.actualTarget(in: window) == nil)
        folders.hasNavigableRows = true
        #expect(coordinator.actualTarget(in: window) == .folders)
        coordinator.folderNavigation = nil
        #expect(coordinator.actualTarget(in: window) == nil)
        coordinator.folderNavigation = folders
        folders.hasNavigableRows = false

        try #require(window.makeFirstResponder(photo))
        #expect(coordinator.advanceField(backwards: true, in: window))
        #expect(caption.currentEditor() === window.firstResponder)
        #expect(coordinator.advanceField(backwards: false, in: window))
        #expect(window.firstResponder === photo)

        folders.hasNavigableRows = true
        #expect(coordinator.advanceField(backwards: true, in: window))
        #expect(window.firstResponder === outline)
        #expect(coordinator.advanceField(backwards: false, in: window))
        #expect(window.firstResponder === photo)
    }

    @Test func ingestChoiceAccessibilitySeparatesCursorFromCheckedState() {
        #expect(IngestChoiceAccessibility.label(name: "EOS_DIGITAL", detail: "Card") == "EOS_DIGITAL, Card")
        #expect(IngestChoiceAccessibility.label(name: "Work", detail: nil) == "Work")
        #expect(IngestChoiceAccessibility.hint(checked: false, isCursor: false).isEmpty)
        #expect(IngestChoiceAccessibility.hint(checked: true, isCursor: false).isEmpty)
        #expect(IngestChoiceAccessibility.hint(checked: false, isCursor: true) == "Current row. Press Space to check.")
        #expect(IngestChoiceAccessibility.hint(checked: true, isCursor: true) == "Current row. Press Space to uncheck.")
    }

    @Test func closedWindowIsNotPresentedAndSidebarNodeCancelsClearedAuthorization() async throws {
        let router = WindowRouter()
        #expect(router.isPresented(.contactSheet))
        let window = makeWindow()
        defer { window.close() }
        router.register(window, as: .contactSheet)
        window.orderFront(nil)
        #expect(router.isPresented(.contactSheet))
        router.register(nil, as: .contactSheet)
        #expect(!router.isPresented(.contactSheet))

        let root = testTemporaryDirectory.appending(path: "SidebarNode-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let node = FolderSidebarNode(FolderReference(path: root.path, bookmark: nil))
        let gate = AsyncStream<Void>.makeStream()
        // Register the request synchronously before testing cancellation.
        let pending = Task.immediate {
            try await node.rootLease(for: AnyHashable("src")) {
                for await _ in gate.stream {}
                try Task.checkCancellation()
                return FolderLease(root)
            }
        }
        node.clearAuthorization()
        gate.continuation.finish()
        await #expect(throws: CancellationError.self) { _ = try await pending.value }
    }

    @Test func disabledSwiftUIProxiesLeaveTheTabOrderAndRejoinWhenEnabled() async throws {
        let state = ChoiceState()
        let coordinator = ReviewFocusCoordinator(target: .grid)
        let host = NSHostingView(rootView: ChoiceFixture(state: state)
            .metadataTabNavigation()
            .environment(\.reviewFocusCoordinator, coordinator)
            .environment(\.reviewMetadataFieldOrder, [.metadata(.caption), .iptc(.digitalSourceType), .metadata(.headline)]))
        let window = makeWindow()
        window.contentView = host
        defer { window.close() }
        await settle(host)
        let first = try #require(descendants(host).compactMap { $0 as? NSTextField }.first { $0.stringValue == "First" })
        try #require(window.makeFirstResponder(first))
        NSApp.sendEvent(try event("\t", key: 48, in: window))
        #expect(coordinator.actualTarget(in: window) == .metadata(.iptc(IPTCEditTarget(field: .digitalSourceType))))
        try #require(window.makeFirstResponder(first))
        state.disabled = true
        await settle(host)
        NSApp.sendEvent(try event("\t", key: 48, in: window))
        #expect(coordinator.actualTarget(in: window) == .metadata(.metadata(.headline)))
        state.disabled = false
        await settle(host)
        try #require(window.makeFirstResponder(first))
        NSApp.sendEvent(try event("\t", key: 48, in: window))
        #expect(coordinator.actualTarget(in: window) == .metadata(.iptc(IPTCEditTarget(field: .digitalSourceType))))
    }

    @Test func photoAttachmentIgnoresInlineRenameTextControls() throws {
        let window = makeWindow()
        defer { window.close() }
        let parent = NSView(frame: CGRect(x: 0, y: 0, width: 300, height: 120))
        window.contentView = parent
        let rename = NSTextField(string: "Renaming a photo")
        let photo = PhotoFocusView(frame: parent.bounds)
        rename.frame = parent.bounds
        parent.addSubview(rename)
        parent.addSubview(photo)
        let attachment = ReviewNativeFocusAttachment.Attachment(frame: parent.bounds)
        attachment.isPhotoNavigation = true
        var connected: NSView?
        attachment.connect = { connected = $0 }
        parent.addSubview(attachment)
        attachment.layout()
        #expect(connected === photo)
        photo.isHidden = true
        attachment.layout()
        #expect(connected === attachment)
        #expect(attachment.acceptsFirstResponder)
        attachment.isPhotoNavigation = false
        #expect(!attachment.acceptsFirstResponder)
        attachment.layout()
        #expect(connected === rename)
    }

    @Test func escapeFromAnEditorButtonWaitsForTheDepartureDecision() throws {
        let window = makeWindow()
        defer { window.close() }
        let button = NSButton(title: "Apply", target: nil, action: nil)
        window.contentView?.addSubview(button)
        try #require(window.makeFirstResponder(button))
        let coordinator = ReviewFocusCoordinator(target: .grid)
        var resume: (@MainActor () -> Void)?
        coordinator.deferLeavingMetadata = { action in resume = action; return true }
        var returned = false
        coordinator.focusPhoto = { returned = true }
        #expect(coordinator.handleMetadataEscape(in: window))
        #expect(!returned && window.firstResponder === button)
        let finish = try #require(resume)
        finish()
        #expect(returned)
    }

    @Test func metadataCommandsAcceptFocusedChoiceControls() throws {
        let root = testTemporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = testWorkspace(supportDirectory: root)
        let window = makeWindow()
        defer { window.close() }
        workspace.windowRouter.register(window, as: .contactSheet)
        defer { workspace.windowRouter.register(nil, as: .contactSheet) }
        let choice = NSPopUpButton(frame: CGRect(x: 10, y: 40, width: 180, height: 30))
        choice.addItems(withTitles: ["Unset", "Digital capture"])
        window.contentView?.addSubview(choice)
        let owner = UUID()
        let identity = ReviewFieldIdentity.iptc(IPTCEditTarget(field: .digitalSourceType))
        let coordinator = workspace.focusCoordinator(for: .contactSheet)
        coordinator.register(identity, owner: owner, order: [0], focus: {})
        coordinator.attach(choice, to: identity, owner: owner)
        try #require(window.makeFirstResponder(choice))
        #expect(coordinator.actualTarget(in: window) == .metadata(identity))
        var commands: [ShortcutCommand] = []
        workspace.reviewShortcutSurfaces.update(window: .contactSheet, owner: owner, actions: [
            .saveAndNext: ReviewCommandAction(isEnabled: true) { commands.append(.saveAndNext) },
            .copyMetadata: ReviewCommandAction(isEnabled: true) { commands.append(.copyMetadata) }
        ], acceptsTextEditingShortcuts: true)
        #expect(workspace.handleMetadataEditorShortcut(try event("]", key: 30, modifiers: .command, in: window),
                                                       in: window, role: .contactSheet, owner: owner))
        #expect(workspace.handleMetadataEditorShortcut(try event("C", key: 8, modifiers: [.command, .shift], in: window),
                                                       in: window, role: .contactSheet, owner: owner))
        workspace.commandPalette = .manual(.contactSheet)
        #expect(!workspace.handleMetadataEditorShortcut(try event("]", key: 30, modifiers: .command, in: window),
                                                        in: window, role: .contactSheet, owner: owner))
        #expect(commands == [.saveAndNext, .copyMetadata])
    }

    @Test func batchCaptionRequestRevealsTheEditorWithoutChangingSavedFieldChoices() async throws {
        let root = testTemporaryDirectory.appending(path: UUID().uuidString)
        let photos = root.appending(path: "Photos")
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = XMPStore()
        for name in ["First", "Second"] {
            try Data([1]).write(to: photos.appending(path: name + ".JPG"))
            let sidecar = photos.appending(path: name + ".xmp")
            let empty = try await store.read(sidecar)
            _ = try await store.apply(XMPPatch(caption: .set("Shared caption")), to: sidecar, expected: empty.version)
        }
        let workspace = testWorkspace(supportDirectory: root.appending(path: "Support"))
        workspace.preferences.metadataWriteMode = .sidecar
        var layout = InspectorLayout()
        layout.setShown(false, field: .metadata(.caption), section: .metadata)
        workspace.preferences.inspectorLayout = layout
        workspace.addTab(FolderLease(photos))
        let tab = try #require(workspace.activeTab)
        defer { workspace.close(tab) }
        await tab.scanTask?.value
        await workspace.focusedMetadataTask?.value
        tab.selection = Set(tab.captures.map(\.id))
        workspace.refreshSelectionMetadata()
        await workspace.selectionMetadataLoadTask?.value
        let host = NSHostingView(rootView: MetadataInspector(workspace: workspace, tab: tab, surfaceMode: .grid))
        let window = makeWindow()
        window.contentView = host
        workspace.windowRouter.register(window, as: .contactSheet)
        defer { window.close() }
        await settle(host)
        func caption() -> NSTextView? {
            descendants(host).compactMap { $0 as? NSTextView }.first { $0.isEditable && !$0.isFieldEditor && $0.string == "Shared caption" }
        }
        #expect(caption() == nil)
        workspace.captionFocusRequest = (.contactSheet, UUID())
        await settle(host)
        #expect(caption() != nil)
        #expect(workspace.preferences.inspectorLayout == layout)
        #expect(workspace.extendedMetadataWindows.isEmpty)
    }

    @Observable fileprivate final class ChoiceState { var disabled = false }
    private struct ChoiceFixture: View {
        let state: ChoiceState
        var body: some View {
            VStack {
                TextField("First", text: .constant("First"))
                    .reviewMetadataFocus(.metadata(.caption), isFocused: false, focus: {})
                // SwiftUI focus proxies have no NSControl.isEnabled flag. Exercise the
                // registration's environment policy independently of a menu's native backend.
                ProxyControl().frame(height: 24)
                    .reviewMetadataFocus(.iptc(IPTCEditTarget(field: .digitalSourceType)), isFocused: false, focus: {})
                    .disabled(state.disabled)
                TextField("Last", text: .constant("Last"))
                    .reviewMetadataFocus(.metadata(.headline), isFocused: false, focus: {})
            }.padding()
        }
    }
    private final class FocusableOutlineView: NSOutlineView {
        override var acceptsFirstResponder: Bool { true }
    }
    private final class PhotoFocusView: NSView {
        override var acceptsFirstResponder: Bool { true }
    }
    private struct ProxyControl: NSViewRepresentable {
        func makeNSView(context: Context) -> PhotoFocusView { PhotoFocusView() }
        func updateNSView(_ view: PhotoFocusView, context: Context) {}
    }
    private func makeWindow() -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: CGRect(x: -2000, y: -2000, width: 320, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        return window
    }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func settle(_ host: NSView) async {
        for _ in 0..<12 { host.layoutSubtreeIfNeeded(); await Task.yield() }
    }
    private func event(_ text: String, key: UInt16, modifiers: NSEvent.ModifierFlags = [], in window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                     timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                     context: nil, characters: text, charactersIgnoringModifiers: text,
                                     isARepeat: false, keyCode: key))
    }
}
