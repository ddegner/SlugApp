import AppKit
import FrameReviewCore
import SwiftUI
import Testing
@testable import FrameReviewApp

@MainActor
@Suite(.serialized)
struct MetadataTabNavigationTests {
    @Test(arguments: [false, true], [false, true])
    func tabAndShiftTabMoveBetweenDetailsFieldsWithoutChangingText(customOrder: Bool, batch: Bool) async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appending(path: "FrameReview-DetailsTab-\(UUID())")
        let photos = root.appending(path: "Photos", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let metadata = XMPStore()
        var sidecars: [URL: Data] = [:]
        for name in batch ? ["First", "Second"] : ["First"] {
            try Data([1]).write(to: photos.appending(path: name + ".JPG"))
            let sidecar = photos.appending(path: name + ".xmp")
            let empty = try await metadata.read(sidecar)
            _ = try await metadata.apply(XMPPatch(caption: .set("A caption"), headline: .set("A headline"),
                                                  keywords: .replace(["Keyword"]), creator: .set("Creator"),
                                                  iptc: [.captionWriter: .set(.text("Writer"))]),
                                         to: sidecar, expected: empty.version)
            sidecars[sidecar] = try Data(contentsOf: sidecar)
        }
        let workspace = Workspace(supportDirectory: root.appending(path: "Support"))
        workspace.preferences.metadataWriteMode = .sidecar
        workspace.refreshHistory()
        await workspace.historyTask?.value
        var layout = InspectorLayout()
        layout.setShown(true, field: .metadata(.creator), section: .metadata)
        layout.setShown(true, field: .iptc(.captionWriter), section: .metadata)
        if customOrder { layout.moveField(.metadata(.headline), before: .metadata(.caption), in: .metadata) }
        workspace.preferences.inspectorLayout = layout
        workspace.addTab(FolderLease(photos))
        let tab = try #require(workspace.activeTab)
        defer { workspace.close(tab) }
        await tab.scanTask?.value
        await workspace.focusedMetadataTask?.value
        try #require(workspace.canWriteMetadata(for: try #require(tab.focused), in: tab))
        if batch {
            tab.selection = Set(tab.captures.map(\.id))
            workspace.refreshSelectionMetadata()
            await workspace.selectionMetadataLoadTask?.value
            try #require(workspace.selectionMetadataSession?.canEdit == true)
        }

        let host = NSHostingView(rootView: MetadataInspector(workspace: workspace, tab: tab,
                                                             surfaceMode: .grid, showsTemplate: false))
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 320, height: 720),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        workspace.contactSheetWindow = window
        window.orderBack(nil)
        defer { window.close() }
        for _ in 0..<8 {
            host.layoutSubtreeIfNeeded()
            await Task.yield()
        }
        let values = (customOrder ? ["A headline", "A caption"] : ["A caption", "A headline"])
            + ["Keyword", "Creator", "Writer"]
        let controls = try values.map { value in
            try #require(descendants(host).first {
                if let field = $0 as? NSTextField { return field.isEditable && field.isEnabled && field.stringValue == value }
                if let editor = $0 as? NSTextView { return editor.isEditable && !editor.isFieldEditor && editor.string == value }
                return false
            })
        }
        try #require(window.makeFirstResponder(controls[0]))
        // Navigate immediately, before proofreading's delayed attachment, then wrap in both directions.
        for target in Array(controls.dropFirst()) + [controls[0]] {
            try sendTab(in: window)
            let matches = ownsFocus(target, in: window)
            #expect(matches, "Forward expected \(editorValue(target)); got \(editorValue(window.firstResponder))")
        }
        for target in Array(controls.dropFirst().reversed()) + [controls[0]] {
            try sendTab(in: window, backwards: true)
            let matches = ownsFocus(target, in: window)
            #expect(matches, "Backward expected \(editorValue(target)); got \(editorValue(window.firstResponder))")
        }
        if batch { #expect(workspace.selectionMetadataSession?.isDirty == false) }
        else { #expect(workspace.inspectorDraft(for: try #require(tab.focused))?.isDirty == false) }
        for (url, bytes) in sidecars { #expect(try Data(contentsOf: url) == bytes) }
    }

    @Test func tabSkipsUnavailableFieldsAndButtonsAndStaysInItsWindow() async throws {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: VStack {
            TextField("Outside", text: .constant("Outside"))
            VStack {
                TextField("First", text: .constant("First"))
                Button("Field actions") {}.focusable(interactions: .edit)
                TextField("Disabled", text: .constant("Disabled")).disabled(true)
                TextField("Hidden", text: .constant("Hidden")).hidden()
                TextEditor(text: .constant("Second"))
            }
            .metadataTabNavigation()
        }.padding())
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 320, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        let first = try #require(descendants(host).compactMap { $0 as? NSTextField }.first { $0.stringValue == "First" })
        let second = try #require(descendants(host).compactMap { $0 as? NSTextView }.first { $0.string == "Second" })
        try #require(window.makeFirstResponder(first))
        try sendTab(in: window)
        #expect(window.firstResponder === second)
        try sendTab(in: window, backwards: true)
        let returned = ownsFocus(first, in: window)
        #expect(returned)

        let other = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 320, height: 120),
                             styleMask: [.titled], backing: .buffered, defer: false)
        other.isReleasedWhenClosed = false
        defer { other.close() }
        let otherFirst = NSTextField(string: "Other first")
        otherFirst.frame = NSRect(x: 10, y: 70, width: 200, height: 24)
        other.contentView?.addSubview(otherFirst)
        other.orderBack(nil)
        try #require(other.makeFirstResponder(otherFirst))
        try sendTab(in: other)
        let originalUnchanged = ownsFocus(first, in: window)
        #expect(originalUnchanged)
    }

    private func ownsFocus(_ view: NSView, in window: NSWindow) -> Bool {
        guard let responder = window.firstResponder else { return false }
        return view === responder || (view as? NSTextField)?.currentEditor() === responder
    }

    private func editorValue(_ responder: NSResponder?) -> String {
        if let field = responder as? NSTextField { return field.stringValue }
        if let text = responder as? NSTextView { return text.string }
        return String(describing: responder)
    }

    private func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }

    private func sendTab(in window: NSWindow, backwards: Bool = false) throws {
        let event = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: backwards ? .shift : [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: backwards ? "\u{19}" : "\t", charactersIgnoringModifiers: "\t",
            isARepeat: false, keyCode: 48
        ))
        NSApplication.shared.sendEvent(event)
    }
}
