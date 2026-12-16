import AppKit
import FrameReviewCore
import SwiftUI
import Testing
@testable import FrameReviewApp

@MainActor
@Suite(.serialized)
struct MetadataSidebarTests {
    @Test func extendedFieldsMigrateWithoutChangingExistingConfiguration() throws {
        var original = InspectorLayout()
        original.setShown(true, field: .metadata(.creator), section: .metadata)
        original.setShown(true, field: .iptc(.city), section: .metadata)
        original.moveField(.metadata(.headline), before: .metadata(.caption), in: .metadata)
        var legacy = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as? [String: Any])
        legacy.removeValue(forKey: "extendedMetadataOrder")
        legacy.removeValue(forKey: "isExtendedMetadataExpanded")
        var restored = try JSONDecoder().decode(InspectorLayout.self, from: JSONSerialization.data(withJSONObject: legacy))
        #expect(restored.metadataFields == original.metadataFields)
        #expect(restored.photoInfoFields == original.photoInfoFields)
        #expect(restored.visibleMetadataFields(includingExtended: false) == original.metadataFields)
        #expect(restored.extendedMetadataFields.count > 50)
        #expect(!restored.extendedMetadataFields.contains(.metadata(.creator)))
        #expect(!restored.extendedMetadataFields.contains(.iptc(.city)))
        #expect(restored.extendedMetadataFields.contains(.iptc(.licensors)))
        #expect(restored.extendedMetadataFields.contains(.iptc(.digitalSourceType)))
        #expect(!restored.extendedMetadataFields.contains(.iptc(.photoMechanicTag)))

        restored.moveFields([.iptc(.altText), .iptc(.contactEmail)], before: restored.extendedMetadataFields.first,
                            in: .extendedMetadata)
        let roundTrip = try JSONDecoder().decode(InspectorLayout.self, from: JSONEncoder().encode(restored))
        #expect(roundTrip == restored)
        #expect(roundTrip.extendedMetadataFields.prefix(2) == [.iptc(.contactEmail), .iptc(.altText)])
        let visible = roundTrip.visibleMetadataFields(includingExtended: true)
        #expect(Set(visible).count == visible.count)
        restored.setShown(false, field: .iptc(.city), section: .metadata)
        #expect(restored.extendedMetadataFields.contains(.iptc(.city)))
    }

    @Test(arguments: [false, true])
    func expandedFieldsEditAndSaveAndResizingPreservesTheResponder(batch: Bool) async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appending(path: "FrameReview-MetadataSidebar-\(UUID())")
        let photos = root.appending(path: "Photos", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = XMPStore()
        let names = batch ? ["First", "Second"] : ["First"]
        for name in names {
            try Data([1]).write(to: photos.appending(path: name + ".JPG"))
            let sidecar = photos.appending(path: name + ".xmp")
            let empty = try await store.read(sidecar)
            _ = try await store.apply(XMPPatch(caption: .set("Caption value"), headline: .set("Headline value"),
                                               keywords: .replace(["Keyword"]), creator: .set("Creator value"),
                                               iptc: [.city: .set(.text("Osaka")), .altText: .set(.text("Accessible description"))]),
                                      to: sidecar, expected: empty.version)
        }
        let workspace = testWorkspace(supportDirectory: root.appending(path: "Support"))
        workspace.preferences.metadataWriteMode = .sidecar
        workspace.refreshHistory()
        await workspace.historyTask?.value
        var layout = InspectorLayout()
        layout.moveFields([.iptc(.city)], before: .metadata(.creator), in: .extendedMetadata)
        layout.moveFields([.iptc(.altText)], before: .iptc(.city), in: .extendedMetadata)
        workspace.preferences.inspectorLayout = layout
        workspace.addTab(FolderLease(photos))
        let tab = try #require(workspace.activeTab)
        defer { workspace.close(tab) }
        await tab.scanTask?.value
        await workspace.focusedMetadataTask?.value
        if batch {
            tab.selection = Set(tab.captures.map(\.id))
            workspace.refreshSelectionMetadata()
            await workspace.selectionMetadataLoadTask?.value
            try #require(workspace.selectionMetadataSession?.canEdit == true)
        }
        let host = NSHostingView(rootView: MetadataInspector(workspace: workspace, tab: tab, surfaceMode: .grid))
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 320, height: 900),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        workspace.windowRouter.register(window, as: .contactSheet)
        window.orderBack(nil)
        defer { window.close() }
        await settle(host)
        let caption = try #require(editor("Caption value", in: host))
        let headline = try #require(editor("Headline value", in: host))
        #expect(editor("Osaka", in: host) == nil)
        try #require(window.makeFirstResponder(caption))
        let responder = window.firstResponder
        window.setContentSize(NSSize(width: 760, height: 900))
        await settle(host)
        #expect(editor("Caption value", in: host) === caption)
        #expect(window.firstResponder === responder)
        let captionRect = caption.convert(caption.bounds, to: host)
        let headlineRect = headline.convert(headline.bounds, to: host)
        #expect(headlineRect.minX > captionRect.maxX)
        #expect(abs(headlineRect.minY - captionRect.minY) < 1)
        let coordinator = workspace.windowRouter.contactSheetFocus
        #expect(coordinator.advanceField(backwards: false, in: window))
        #expect(coordinator.actualTarget(in: window) == .metadata(.metadata(.headline)))
        #expect(coordinator.advanceField(backwards: false, in: window))
        #expect(coordinator.actualTarget(in: window) == .metadata(.metadata(.keywords)))
        #expect(coordinator.advanceField(backwards: false, in: window))
        #expect(coordinator.actualTarget(in: window) == .metadata(.metadata(.caption)))

        layout.moveFields([.metadata(.headline)], before: .metadata(.caption), in: .metadata)
        workspace.preferences.inspectorLayout = layout
        await settle(host)
        #expect(editor("Caption value", in: host) === caption)
        #expect(coordinator.advanceField(backwards: true, in: window))
        #expect(coordinator.actualTarget(in: window) == .metadata(.metadata(.headline)))
        layout.moveFields([.metadata(.caption)], before: .metadata(.headline), in: .metadata)

        workspace.preferences.inspectorLayout = layout
        workspace.setExtendedMetadataExpanded(true, in: .preview)
        await settle(host)
        #expect(editor("Osaka", in: host) == nil)
        workspace.setExtendedMetadataExpanded(true, in: .contactSheet)
        await settle(host)
        let city = try #require(editor("Osaka", in: host))
        let keywords = try #require(editor("Keyword", in: host))
        try #require(window.makeFirstResponder(keywords))
        #expect(coordinator.advanceField(backwards: false, in: window))
        #expect(coordinator.actualTarget(in: window) == .metadata(.iptc(IPTCEditTarget(field: .altText))))
        #expect(coordinator.advanceField(backwards: false, in: window))
        #expect(coordinator.actualTarget(in: window) == .metadata(.iptc(IPTCEditTarget(field: .city))))
        let cityEditor = try #require((city as? NSTextField)?.currentEditor() as? NSTextView)
        cityEditor.setSelectedRange(NSRange(location: 0, length: cityEditor.string.utf16.count))
        cityEditor.insertText("Kyoto", replacementRange: cityEditor.selectedRange())
        await settle(host)
        if batch {
            #expect(workspace.selectionMetadataSession?.draft.checked == [.iptc(.city)])
            workspace.saveSelectionMetadata()
            for _ in 0..<150 where workspace.selectionMetadataSession?.isSaving == true {
                try await Task.sleep(for: .milliseconds(20))
            }
        } else {
            let capture = try #require(tab.focused)
            #expect(workspace.inspectorDraft(for: capture)?.value.iptc[.city] == .text("Kyoto"))
            workspace.saveMetadata(capture)
            await workspace.focusedMetadataWrites[capture.id]?.value
        }
        for name in names {
            let saved = try await store.read(photos.appending(path: name + ".xmp"))
            #expect(saved.metadata.iptc[.city] == .text("Kyoto"))
            #expect(saved.metadata.caption == "Caption value")
        }
        workspace.setExtendedMetadataExpanded(false, in: .contactSheet)
        await settle(host)
        #expect(editor("Kyoto", in: host) == nil)
        window.setContentSize(NSSize(width: 320, height: 900))
        await settle(host)
        #expect(editor("Caption value", in: host) === caption)
        let narrowHeadline = headline.convert(headline.bounds, to: host)
        let narrowCaption = caption.convert(caption.bounds, to: host)
        #expect(abs(narrowHeadline.minX - narrowCaption.minX) < 1)
        #expect(abs(narrowHeadline.minY - narrowCaption.minY) > narrowCaption.height)
    }

    private func settle(_ host: NSView) async {
        for _ in 0..<12 { host.layoutSubtreeIfNeeded(); await Task.yield() }
    }

    private func editor(_ text: String, in view: NSView) -> NSView? {
        if let field = view as? NSTextField, field.isEditable, field.stringValue == text { return field }
        if let field = view as? NSTextView, field.isEditable, !field.isFieldEditor, field.string == text { return field }
        return view.subviews.lazy.compactMap { editor(text, in: $0) }.first
    }
}
