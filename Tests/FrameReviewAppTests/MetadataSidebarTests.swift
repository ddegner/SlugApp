import AppKit
import FrameReviewCore
import SwiftUI
import Testing
@testable import FrameReviewApp

@MainActor
@Suite(.serialized)
struct MetadataSidebarTests {
    @Test(arguments: [ReviewMode.grid, .preview], [false, true])
    func textEditorsStayMountedAndBindOnlyToTheDisplayedDraft(mode: ReviewMode, staleDraft: Bool) async throws {
        _ = NSApplication.shared
        let root = testTemporaryDirectory.appending(path: "FrameReview-Bindings-\(UUID())")
        let photos = root.appending(path: "Photos", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let jpeg = try testJPEG()
        for name in ["A.JPG", "B.JPG"] { try jpeg.write(to: photos.appending(path: name)) }
        var layout = InspectorLayout()
        layout.setExpanded(true, section: .metadata)
        let (workspace, tab) = try await open(photos, layout: layout)
        defer { workspace.close(tab) }
        tab.mode = mode
        let first = try #require(tab.focused)
        let second = try #require(tab.captures.first { $0.id != first.id })
        if staleDraft {
            let snapshot = try await workspace.metadata.read(second.sidecar)
            let previous = XMPMetadata(caption: "Previous revision")
            let draft = MetadataDraft(capture: second, snapshot: snapshot, baseline: previous, value: previous)
            workspace.draftStore.setDraft(draft, for: second.id)
            workspace.draftStore.session(for: second.id).revision = MetadataDraftRevision(verified: "outdated")
        }
        workspace.updateMetadata(first) {
            $0.caption = "Unfinished caption"
            $0.headline = "First headline"
            $0.keywords = ["Boston"]
        }

        let (window, host, coordinator) = await showInspector(workspace, tab: tab, mode: mode)
        defer { window.close() }
        let caption = try #require(editor("Unfinished caption", in: host) as? NSTextView)
        let headline = try #require(editor("First headline", in: host) as? NSTextView)
        let keywords = try #require(editor("Boston", in: host) as? NSTextField)

        // Change the selection without starting the focused read, as during a rapid repeat.
        tab.choose(second.id, extending: false, toggling: false)
        await settle(host)
        let session = workspace.draftStore.session(for: second.id)
        #expect((session.draft != nil) == staleDraft)
        #expect(workspace.inspectorDraft(for: second) == nil)
        #expect(session.fields.isEmpty)
        #expect(caption.string.isEmpty && headline.string.isEmpty && keywords.stringValue.isEmpty)
        #expect(coordinator.advanceField(backwards: false, in: window))
        #expect(window.firstResponder !== caption)

        // A verified but empty draft must accept the first edit in the same controls.
        workspace.loadFocusedMetadata()
        await workspace.focusedMetadataTask?.value
        await settle(host)
        try #require(workspace.canWriteMetadata(for: second, in: tab))
        #expect(coordinator.advanceField(backwards: false, in: window))
        try #require(window.firstResponder === caption)
        caption.insertText("Second caption", replacementRange: caption.selectedRange())
        await settle(host)
        #expect(session.draft?.value.caption == "Second caption")
        workspace.cancelMetadataAutosave(for: second.id)
        workspace.updateMetadata(second) {
            $0.headline = "Second headline"
            $0.keywords = ["Cambridge"]
        }
        await settle(host)
        #expect(editor("Second caption", in: host) === caption)
        #expect(editor("Second headline", in: host) === headline)
        #expect(editor("Cambridge", in: host) === keywords)

        tab.choose(first.id, extending: false, toggling: false)
        await settle(host)
        #expect(editor("Unfinished caption", in: host) === caption)
        #expect(editor("First headline", in: host) === headline)
        #expect(editor("Boston", in: host) === keywords)
    }

    @Test(arguments: [ShortcutCommand.saveAndNext, .saveAndPrevious])
    func copyUsesFocusAndAdvanceUsesSelectionBeforeDetailsRedraws(_ command: ShortcutCommand) async throws {
        _ = NSApplication.shared
        let root = testTemporaryDirectory.appending(path: "FrameReview-QuickCopy-\(UUID())")
        let photos = root.appending(path: "Photos", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let jpeg = try testJPEG()
        for name in ["A.JPG", "B.JPG", "C.JPG"] { try jpeg.write(to: photos.appending(path: name)) }
        var layout = InspectorLayout()
        layout.setExpanded(true, section: .metadata)
        let (workspace, tab) = try await open(photos, layout: layout)
        defer { workspace.close(tab) }
        tab.mode = .grid
        let first = tab.captures[0], second = tab.captures[1], third = tab.captures[2]
        tab.inspect(second.id, in: .grid)
        workspace.loadFocusedMetadata()
        await workspace.focusedMetadataTask?.value
        workspace.updateMetadata(second) { $0.caption = "Second draft" }
        let selected = command == .saveAndNext ? first : third
        tab.choose(selected.id, extending: false, toggling: false)
        workspace.loadFocusedMetadata()
        await workspace.focusedMetadataTask?.value
        workspace.updateMetadata(selected) { $0.caption = "Selected" }
        let (window, host, _) = await showInspector(workspace, tab: tab, mode: .grid)
        defer { window.close() }
        let caption = try #require(editor("Selected", in: host) as? NSTextView)
        try #require(window.makeFirstResponder(caption))
        caption.insertText(" draft", replacementRange: NSRange(location: caption.string.utf16.count, length: 0))
        await settle(host)
        try #require(workspace.inspectorDraft(for: selected)?.value.caption == "Selected draft")
        try #require(workspace.reviewCommandAction(command, surfaceMode: .grid).isEnabled)

        // Issue both commands before the inspector can redraw for B.
        tab.inspect(second.id, in: .grid)
        try #require(tab.selection == [selected.id])
        workspace.reviewCommandAction(.copyMetadata, surfaceMode: .grid).perform()
        let copy = try #require(workspace.editorialCopyTask)
        workspace.reviewCommandAction(command, surfaceMode: .grid).perform()
        #expect(tab.focus == second.id && tab.selection == [second.id])
        await settle(host)
        #expect(editor("Second draft", in: host) === caption)
        await copy.value
        await workspace.metadataSaves.drainWrites()
        #expect(workspace.editorialClipboard?.sourceName == second.filename)
        #expect(workspace.editorialClipboard?.snapshot.values.caption == "Second draft")
        #expect(try await workspace.metadata.read(selected.sidecar).metadata.caption == "Selected draft")
        #expect(!FileManager.default.fileExists(atPath: second.sidecar.path))
    }

    @Test func extendedDisclosureRemembersEachWindowAcrossReopens() {
        let root = testTemporaryDirectory.appending(path: "FrameReview-Disclosure-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = testDefaults(for: root)
        let first = testWorkspace(supportDirectory: root.appending(path: "First"), defaults: defaults)
        #expect(!first.metadataExpanded(.details, in: .contactSheet))
        first.rememberMetadataPasteFields([.iptc(.city)])
        first.expandMetadata(true, at: .details, in: .contactSheet)
        first.reviewWindowDidClose(.contactSheet)
        let second = testWorkspace(supportDirectory: root.appending(path: "Second"), defaults: defaults)
        #expect(second.metadataExpanded(.details, in: .contactSheet))
        #expect(!second.metadataExpanded(.batch, in: .contactSheet))
        second.expandMetadata(true, at: .details, in: .preview)
        second.expandMetadata(true, at: .batch, in: .contactSheet)
        second.expandMetadata(false, at: .details, in: .contactSheet)
        let third = testWorkspace(supportDirectory: root.appending(path: "Third"), defaults: defaults)
        #expect(third.metadataExpanded(.details, in: .preview))
        #expect(!third.metadataExpanded(.details, in: .contactSheet))
        #expect(third.metadataExpanded(.batch, in: .contactSheet))
        #expect(!third.metadataExpanded(.paste, in: .contactSheet))
        #expect(third.preferences.metadataPasteFields == [.iptc(.city)])
    }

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
        #expect(restored.extendedMetadataFields.count == 6)
        #expect(!restored.extendedMetadataFields.contains(.metadata(.creator)))
        #expect(!restored.extendedMetadataFields.contains(.iptc(.city)))
        #expect(!restored.extendedMetadataFields.contains(.iptc(.licensors)))
        #expect(!restored.extendedMetadataFields.contains(.iptc(.digitalSourceType)))
        #expect(!restored.extendedMetadataFields.contains(.iptc(.photoMechanicTag)))

        restored.setShown(false, field: .iptc(.altText), section: .metadata)
        restored.setShown(false, field: .iptc(.contactEmail), section: .metadata)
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

    @Test(arguments: [false, true], [false, true])
    func expandedFieldsEditAndSaveAndResizingPreservesTheResponder(batch: Bool, paste: Bool) async throws {
        _ = NSApplication.shared
        let root = testTemporaryDirectory.appending(path: "FrameReview-MetadataSidebar-\(UUID())")
        let photos = root.appending(path: "Photos", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = XMPStore()
        let names = batch ? ["First", "Second"] : ["First"]
        let jpeg = try testJPEG()
        for name in names {
            try jpeg.write(to: photos.appending(path: name + ".JPG"))
            let sidecar = photos.appending(path: name + ".xmp")
            let empty = try await store.read(sidecar)
            _ = try await store.apply(XMPPatch(caption: .set("Caption value"), headline: .set("Headline value"),
                                               keywords: .replace(["Keyword"]), creator: .set("Creator value"),
                                               iptc: [.city: .set(.text("Osaka")), .altText: .set(.text("Accessible description"))]),
                                      to: sidecar, expected: empty.version)
        }
        var layout = InspectorLayout()
        layout.setExpanded(true, section: .metadata)
        layout.setShown(false, field: .iptc(.altText), section: .metadata)
        let (workspace, tab) = try await open(photos, layout: layout)
        defer { workspace.close(tab) }
        if paste {
            try await #require(workspace.copyEditorialMetadata(from: tab.captures.first)).value
            try #require(workspace.editorialClipboard?.snapshot.values.iptc[.city] == .text("Osaka"))
            workspace.rememberMetadataPasteFields([.iptc(.city)])
        }
        try #require(tab.selection.isEmpty && tab.focused != nil)
        if batch {
            workspace.selectAll(surfaceMode: .grid)
            workspace.refreshSelectionMetadata()
            await workspace.selectionMetadataLoadTask?.value
            try #require(workspace.selectionMetadataSession?.canEdit == true)
        }
        if paste {
            try #require(workspace.canPasteEditorialMetadata)
            workspace.pasteEditorialMetadata()
            let capture = try #require(tab.captures.first)
            let draft = try #require(workspace.selectionMetadataSession?.draft ?? workspace.editorialPastes[capture.id]?.draft)
            try #require(draft.isPaste && draft.checked == [.iptc(.city)])
        }
        let (window, host, coordinator) = await showInspector(workspace, tab: tab, mode: .grid)
        defer { window.close() }
        let caption = try #require(editor("Caption value", in: host))
        let headline = try #require(editor("Headline value", in: host))
        let editorialDraft = workspace.selectionMetadataSession?.draft ?? workspace.editorialPastes.values.first?.draft
        if paste {
            let draft = try #require(editorialDraft)
            #expect(editor("Osaka", in: host) != nil)
            draft.setAll(true, within: Set(layout.visibleMetadataFields(includingExtended: true)))
            await settle(host)
            #expect(editor("Creator value", in: host) != nil)
            draft.setAll(false)
            await settle(host)
            #expect(editor("Osaka", in: host) == nil)
            #expect(editor("Creator value", in: host) == nil)
            draft.setChecked(true, for: .iptc(.city))
            await settle(host)
        }
        let collapsedCity = editor("Osaka", in: host)
        #expect((collapsedCity != nil) == paste)
        #expect(editor("Accessible description", in: host) == nil)
        #expect(editor("Creator value", in: host) == nil)
        try #require(window.makeFirstResponder(caption))
        let responder = window.firstResponder
        if !batch {
            // A late image result must update the existing inspector without replacing its text editor.
            let capture = try #require(tab.focused)
            let originalY = caption.convert(caption.bounds, to: host).minY
            workspace.marksStore.entry(for: capture.id).failedWrites = [
                capture.primary.url: .init(message: "\(MetadataReadOrder.Source.sidecar.title) saved. JPEG write failed.", publicationUncertain: false)
            ]
            await settle(host)
            #expect(workspace.reviewWarning(in: .contactSheet)?.text.contains("JPEG write failed.") == true)
            #expect(caption.convert(caption.bounds, to: host).minY == originalY)
            #expect(editor("Caption value", in: host) === caption)
            #expect(window.firstResponder === responder)
            workspace.marksStore.entry(for: capture.id).failedWrites = [:]
            await settle(host)
            #expect(caption.convert(caption.bounds, to: host).minY == originalY)
            #expect(window.firstResponder === responder)
        }
        window.setContentSize(NSSize(width: 760, height: 900))
        await settle(host)
        #expect(editor("Caption value", in: host) === caption)
        #expect(window.firstResponder === responder)
        let captionRect = caption.convert(caption.bounds, to: host)
        let headlineRect = headline.convert(headline.bounds, to: host)
        #expect(headlineRect.minX > captionRect.maxX)
        #expect(abs(headlineRect.minY - captionRect.minY) < 1)
        #expect(coordinator.advanceField(backwards: false, in: window))
        #expect(coordinator.actualTarget(in: window) == .metadata(.metadata(.headline)))
        #expect(coordinator.advanceField(backwards: false, in: window))
        #expect(coordinator.actualTarget(in: window) == .metadata(.metadata(.keywords)))
        #expect(coordinator.advanceField(backwards: false, in: window))
        if paste {
            #expect(coordinator.actualTarget(in: window) == .metadata(.iptc(IPTCEditTarget(field: .city))))
            #expect(coordinator.advanceField(backwards: false, in: window))
        }
        #expect(coordinator.actualTarget(in: window) == .metadata(.metadata(.caption)))

        layout.moveFields([.metadata(.headline)], before: .metadata(.caption), in: .metadata)
        workspace.preferences.inspectorLayout = layout
        await settle(host)
        #expect(editor("Caption value", in: host) === caption)
        #expect(coordinator.advanceField(backwards: true, in: window))
        #expect(coordinator.actualTarget(in: window) == .metadata(.metadata(.headline)))
        layout.moveFields([.metadata(.caption)], before: .metadata(.headline), in: .metadata)

        workspace.preferences.inspectorLayout = layout
        let location: MetadataLocation = paste ? .paste : batch ? .batch : .details
        workspace.expandMetadata(true, at: location, in: .preview)
        await settle(host)
        #expect(editor("Osaka", in: host) === collapsedCity)
        #expect(editor("Accessible description", in: host) == nil)
        workspace.expandMetadata(true, at: location, in: .contactSheet)
        await settle(host)
        let city = try #require(editor("Osaka", in: host))
        if paste { #expect(city === collapsedCity) }
        let keywords = try #require(editor("Keyword", in: host))
        try #require(window.makeFirstResponder(keywords))
        #expect(coordinator.advanceField(backwards: false, in: window))
        #expect(coordinator.actualTarget(in: window) == .metadata(.iptc(IPTCEditTarget(field: .altText))))
        #expect(coordinator.advanceField(backwards: false, in: window))
        #expect(coordinator.actualTarget(in: window) == .metadata(.iptc(IPTCEditTarget(field: .city))))
        #expect((city as? NSTextField)?.currentEditor() != nil)
        if let draft = editorialDraft {
            #expect(draft.checked == (paste ? [.iptc(.city)] : []))
            #expect(draft.edits.isEmpty && draft.keywordInput == nil)
            if paste {
                let description = try #require(editor("Accessible description", in: host))
                draft.setChecked(true, for: .iptc(.altText))
                workspace.expandMetadata(false, at: location, in: .contactSheet)
                await settle(host)
                #expect(editor("Accessible description", in: host) === description)
                #expect(editor("Osaka", in: host) === city)
                #expect(editor("Creator value", in: host) == nil)
                workspace.expandMetadata(true, at: location, in: .contactSheet)
                draft.setAll(false)
                await settle(host)
                // Typing into an unchecked extended field must check it without moving it.
                #expect(editor("Osaka", in: host) === city)
                #expect(draft.checked.isEmpty)
                try #require(window.makeFirstResponder(city))
            }
        }
        let cityEditor = try #require((city as? NSTextField)?.currentEditor() as? NSTextView)
        cityEditor.setSelectedRange(NSRange(location: 0, length: cityEditor.string.utf16.count))
        cityEditor.insertText("Kyoto", replacementRange: cityEditor.selectedRange())
        await settle(host)
        if paste {
            #expect(editorialDraft?.checked == [.iptc(.city)])
            #expect(editor("Kyoto", in: host) === city)
            // Apply is enabled. Return still belongs to the active Caption editor.
            let text = try #require(caption as? NSTextView)
            try #require(window.makeFirstResponder(text))
            text.setSelectedRange(NSRange(location: text.string.utf16.count, length: 0))
            let enter = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
                isARepeat: false, keyCode: 36))
            window.sendEvent(enter)
            await settle(host)
            #expect(editorialDraft?.value(for: .metadata(.caption)) == .shared(.text("Caption value\n")))
            #expect(window.firstResponder === text)
            #expect(editorialDraft?.checked == [.metadata(.caption), .iptc(.city)])
            editorialDraft?.setChecked(false, for: .metadata(.caption))
        }
        if batch {
            #expect(workspace.selectionMetadataSession?.draft.checked == [.iptc(.city)])
            workspace.saveSelectionMetadata()
            for _ in 0..<150 where workspace.selectionMetadataSession?.isSaving == true {
                try await Task.sleep(for: .milliseconds(20))
            }
        } else {
            let capture = try #require(tab.focused)
            if paste {
                #expect(workspace.editorialPastes[capture.id]?.draft.value(for: .iptc(.city)) == .shared(.text("Kyoto")))
            } else {
                #expect(workspace.inspectorDraft(for: capture)?.value.iptc[.city] == .text("Kyoto"))
            }
            workspace.saveMetadata(capture)
            await workspace.metadataSaves.write(for: capture.id)?.value
            #expect(tab.selection.isEmpty && tab.focus == capture.id)
        }
        for name in names {
            let saved = try await store.read(photos.appending(path: name + ".xmp"))
            #expect(saved.metadata.iptc[.city] == .text("Kyoto"))
            #expect(saved.metadata.caption == "Caption value")
        }
        if paste {
            await workspace.selectionMetadataLoadTask?.value
            await settle(host)
            #expect(editor("Kyoto", in: host) == nil)
            workspace.expandMetadata(true, at: batch ? .batch : .details, in: .contactSheet)
            await settle(host)
            #expect(editor("Kyoto", in: host) != nil)
            #expect(workspace.preferences.metadataPasteFields == [.iptc(.city)])
            return
        }
        workspace.expandMetadata(false, at: location, in: .contactSheet)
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

    @Test(arguments: [false, true])
    func warningRecoveryUsesThePreviewPhotoEvenWhenTheContactSheetIsActive(keepDraft: Bool) async throws {
        let root = testTemporaryDirectory.appending(path: "FrameReview-Recovery-\(UUID())")
        let photos = root.appending(path: "Photos", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["First", "Second"] { try testJPEG().write(to: photos.appending(path: name + ".JPG")) }
        let (workspace, tab) = try await open(photos, layout: InspectorLayout())
        defer { workspace.close(tab) }
        let first = try #require(tab.focused)
        let second = try #require(tab.captures.first { $0.id != first.id })
        tab.mode = .preview
        tab.selection = [second.id]
        workspace.updateMetadata(first) { $0.caption = "Unfinished caption" }
        workspace.marksStore.setError("Check the caption.", for: first.id)

        try #require(workspace.editingPhoto == second)
        #expect(workspace.reviewWarning(in: .contactSheet) == nil)
        guard case .photo(let photo) = workspace.reviewWarning(in: .preview)?.recovery else {
            Issue.record("Expected a recovery action in Preview")
            return
        }
        #expect(photo == first)
        workspace.reloadMetadata(photo, in: .contactSheet)
        #expect(workspace.drafts[first.id]?.isDirty == true)
        if keepDraft {
            try await #require(workspace.recheckMetadataVersion(photo, in: .preview)).value
        } else {
            workspace.reloadMetadata(photo, in: .preview)
            await workspace.focusedMetadataTask?.value
        }
        let draft = try #require(workspace.drafts[first.id])
        #expect(draft.isDirty == keepDraft)
        #expect(draft.value.caption == (keepDraft ? "Unfinished caption" : nil))
        #expect(workspace.reviewWarning(in: .preview) == nil)
        #expect(tab.selection == [second.id])
        #expect(workspace.editingPhoto == second)
    }

    @Test func batchAndTemplateReflowAtTheSameWidthInTheSharedPane() async throws {
        _ = NSApplication.shared
        let root = testTemporaryDirectory.appending(path: "FrameReview-Columns-\(UUID())")
        let photos = root.appending(path: "Photos", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["First", "Second"] { try testJPEG().write(to: photos.appending(path: name + ".JPG")) }
        let (workspace, tab) = try await open(photos, layout: InspectorLayout())
        defer { workspace.close(tab) }
        workspace.selectAll(surfaceMode: .grid)
        workspace.refreshSelectionMetadata()
        await workspace.selectionMetadataLoadTask?.value
        let session = try #require(workspace.selectionMetadataSession)
        let draft = session.draft
        draft.edit(.metadata(.caption), value: .text("Caption value"))
        draft.edit(.metadata(.headline), value: .text("Headline value"))
        let host = NSHostingView(rootView: ReviewDetailsPane(workspace: workspace, window: .contactSheet))
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 220, height: 700),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        workspace.windowRouter.register(window, as: .contactSheet)
        window.orderBack(nil)
        defer { window.close() }

        @MainActor func checkColumns() async throws {
            window.setContentSize(NSSize(width: 220, height: 700))
            await settle(host)
            let caption = try #require(editor("Caption value", in: host))
            let headline = try #require(editor("Headline value", in: host))
            let narrow = caption.convert(caption.bounds, to: host)
            #expect(narrow.width > 180)
            #expect(abs(narrow.minX - headline.convert(headline.bounds, to: host).minX) < 1)
            window.setContentSize(NSSize(width: 515, height: 700))
            await settle(host)
            #expect(editor("Caption value", in: host) === caption)
            #expect(editor("Headline value", in: host) === headline)
            #expect(headline.convert(headline.bounds, to: host).minX > caption.convert(caption.bounds, to: host).maxX)
        }

        try await checkColumns()
        workspace.discardSelectionMetadataEdits(in: session.scope)
        var template = CaptionTemplate()
        template.editTemplateText("Caption value", for: .caption)
        template.editTemplateText("Headline value", for: .headline)
        workspace.batchEditor.load(template, origin: .detached("Example"), details: CaptionTemplate())
        workspace.batchEditor.window = .contactSheet
        try await checkColumns()
    }

    @Test(arguments: [false, true])
    func pasteWarningsFollowTheCheckedEditsWithoutOverwritingStatus(batch: Bool) async throws {
        let root = testTemporaryDirectory.appending(path: "FrameReview-PasteStatus-\(UUID())")
        let photos = root.appending(path: "Photos", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["First", "Second"] { try testJPEG().write(to: photos.appending(path: name + ".JPG")) }
        let (workspace, tab) = try await open(photos, layout: InspectorLayout())
        defer { workspace.close(tab) }
        let first = try #require(tab.focused)
        try await #require(workspace.copyEditorialMetadata(from: first)).value
        if batch {
            workspace.selectAll(surfaceMode: .grid)
            workspace.refreshSelectionMetadata()
            await workspace.selectionMetadataLoadTask?.value
        }
        workspace.pasteEditorialMetadata()
        let draft = try #require(workspace.selectionMetadataSession?.draft ?? workspace.editorialPastes[first.id]?.draft)
        draft.setAll(false)
        workspace.postReviewStatus("Previous command")
        draft.editKeywords("\"unfinished")
        let warning = try #require(workspace.reviewWarning(in: .contactSheet))
        #expect(warning.text == "Check keyword quotes" && warning.hasInvalidKeywords)
        #expect(!draft.canApply)
        #expect(workspace.focusedMetadataActivity(in: .contactSheet) == nil)
        draft.setChecked(false, for: .metadata(.keywords))
        #expect(workspace.reviewWarning(in: .contactSheet) == nil)
        draft.setChecked(true, for: .metadata(.headline))
        #expect(workspace.reviewWarning(in: .contactSheet)?.text == "Will clear Headline")
        draft.setChecked(false, for: .metadata(.headline))
        #expect(workspace.reviewWarning(in: .contactSheet) == nil)
        #expect(workspace.reviewStatusMessage.text == "Previous command")
        #expect(!FileManager.default.fileExists(atPath: first.sidecar.path))
    }

    private func open(_ photos: URL, layout: InspectorLayout) async throws -> (Workspace, ReviewTab) {
        let workspace = testWorkspace(supportDirectory: photos.deletingLastPathComponent().appending(path: "Support"))
        workspace.preferences.metadataWriteMode = .sidecar
        workspace.refreshHistory()
        await workspace.historyTask?.value
        workspace.preferences.inspectorLayout = layout
        workspace.addTab(FolderLease(photos))
        let tab = try #require(workspace.activeTab)
        await tab.scanTask?.value
        await workspace.focusedMetadataTask?.value
        return (workspace, tab)
    }

    private func showInspector(
        _ workspace: Workspace, tab: ReviewTab, mode: ReviewMode
    ) async -> (NSWindow, NSView, ReviewFocusCoordinator) {
        let host = NSHostingView(rootView: MetadataInspector(workspace: workspace, tab: tab, surfaceMode: mode))
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 320, height: 900),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        let role: ReviewWindow = mode == .preview ? .preview : .contactSheet
        workspace.windowRouter.register(window, as: role)
        window.orderBack(nil)
        await settle(host)
        return (window, host, workspace.focusCoordinator(for: role))
    }

    private func testJPEG() throws -> Data {
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8,
                                                  bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false,
                                                  colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        return try #require(bitmap.representation(using: .jpeg, properties: [:]))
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
