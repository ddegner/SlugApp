import AppKit
import FrameReviewCore
import SwiftUI
import Testing
@testable import FrameReviewApp

@MainActor
@Suite(.serialized)
struct MetadataTabNavigationTests {
    @Test func optionTabUsesNativeControlsWithoutChangingTheEditingRoute() throws {
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 260, height: 90),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let field = NSTextField(string: "Caption")
        let setup = NSButton(checkboxWithTitle: "Apply", target: nil, action: nil)
        window.contentView?.addSubview(field)
        window.contentView?.addSubview(setup)
        field.nextKeyView = setup
        setup.nextKeyView = field
        window.makeFirstResponder(field)
        var editingSteps = 0
        let optionTab = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .option, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\t",
            charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48
        ))
        #expect(ReviewFocusCoordinator.routeTab(optionTab, in: window) { _ in editingSteps += 1; return true })
        #expect(editingSteps == 0)
        let tab = try tabEvent(in: window, backwards: false)
        #expect(ReviewFocusCoordinator.routeTab(tab, in: window) { _ in editingSteps += 1; return true })
        #expect(editingSteps == 1)
        #expect(field.stringValue == "Caption")
    }

    @Test func templateSidebarUsesTheReviewWindowsOwnTabRoute() async throws {
        _ = NSApplication.shared
        let workspace = testWorkspace()
        workspace.showBatchTemplate(in: .contactSheet)
        workspace.batchEditor.load(CaptionTemplate(caption: "Photo story", headline: "Desk"),
                                   origin: .detached("Story"), details: CaptionTemplate())
        let host = NSHostingView(rootView: TemplateEditor(workspace: workspace).frame(width: 330, height: 550))
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 330, height: 550),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        workspace.windowRouter.register(window, as: .contactSheet)
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(75))
        let inputs = descendants(host).compactMap { $0 as? NSTextField }
        let caption = try #require(inputs.first { $0.stringValue == "Photo story" })
        let headline = try #require(inputs.first { $0.stringValue == "Desk" })
        try #require(window.makeFirstResponder(caption))
        let next = try tabEvent(in: window, backwards: false)
        let previous = try tabEvent(in: window, backwards: true)
        #expect(workspace.handleReviewTab(next, in: window, role: .contactSheet))
        #expect(ownsFocus(headline, in: window))
        #expect(workspace.handleReviewTab(previous, in: window, role: .contactSheet))
        #expect(ownsFocus(caption, in: window))
        #expect(!workspace.batchEditor.editing.hasChanges)
    }

    @Test func expandingExtendedMetadataRevealsCreditAndWriterInACompactBatchSidebar() async throws {
        _ = NSApplication.shared
        let preset = IngestMetadataPresets.freelance
        let workspace = testWorkspace()
        let layout = workspace.metadataLayout(for: .batch)
        let details = CaptionTemplate(credit: "Test Credit", iptc: [.captionWriter: .set(.text("Test Writer"))])
        let fields = BatchTemplateFields(layout: layout, template: preset.template.populated(with: details),
                                         lookupAllowed: true)
        func form(expanded: Bool) -> some View {
            workspace.expandMetadata(expanded, at: .batch, in: .contactSheet)
            return ScrollView {
                MetadataTemplateForm(workspace: workspace, window: .contactSheet, template: .constant(fields.templateToApply),
                                     fields: fields, inherited: [.common(.credit), .iptc(.captionWriter)])
            }.frame(width: 340, height: 383)
        }
        let host = NSHostingView(rootView: form(expanded: false))
        let window = NSWindow(contentRect: NSRect(x: -2200, y: -2200, width: 608, height: 383),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        func inputs() -> [NSTextField] {
            descendants(host).compactMap { $0 as? NSTextField }.filter {
                ["Test Credit", "Test Writer"].contains($0.stringValue)
            }
        }
        #expect(inputs().isEmpty)
        host.rootView = form(expanded: true)
        let deadline = ContinuousClock.now + .seconds(3)
        repeat {
            try await Task.sleep(for: .milliseconds(25))
            host.layoutSubtreeIfNeeded()
            if inputs().count == 2 { break }
        } while ContinuousClock.now < deadline
        let editors = inputs()
        #expect(editors.count == 2)
        for input in editors {
            input.scrollToVisible(input.bounds)
            #expect(input.visibleRect.height >= input.bounds.height - 1)
        }
    }

    @Test(arguments: [false, true], [true, false])
    func ingestTabsFromDrivesThroughDestinationsToNaming(drivesAppearAfterOpening: Bool, usesSlug: Bool) async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appending(path: "FrameReview-IngestSources-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let drives = try ["First Drive", "Second Drive"].map { name in
            let url = root.appending(path: name, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return IngestMountedVolume(url: url.standardizedFileURL, name: name, kind: .drive)
        }
        let workspace = testWorkspace(supportDirectory: root.appending(path: "Support"))
        _ = workspace.access.authorize(root)
        let outputs = try ["Working", "Archive"].map { name in
            let url = root.appending(path: name, directoryHint: .isDirectory).standardizedFileURL
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return IngestDestination(name: name, folder: .init(path: url.path, bookmark: nil))
        }
        if !drivesAppearAfterOpening { workspace.saved.ingestDestinations = outputs }
        let draft = IngestDraft()
        draft.ingestOptions = IngestOptions(slug: "Test Slug", filenamePattern: usesSlug ? "{slug}" : "{sequence}",
                                           sequenceStart: 37, sequenceDigits: 5)
        if !drivesAppearAfterOpening { draft.ingestMountedVolumes = drives }
        workspace.transferWorkflow.draft = draft
        defer { workspace.cancelTransferDraft(draft) }

        let host = NSHostingView(rootView: IngestOptionsView(workspace: workspace, draft: draft))
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 820, height: 650),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }

        func layout() async {
            for _ in 0..<8 { host.layoutSubtreeIfNeeded(); await Task.yield() }
        }
        func press(_ code: UInt16, _ characters: String, modifiers: NSEvent.ModifierFlags = []) async throws {
            let event = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: characters, charactersIgnoringModifiers: characters,
                isARepeat: false, keyCode: code
            ))
            window.sendEvent(event)
            await layout()
        }

        await layout()
        let monitor = try #require(descendants(host).compactMap { $0 as? IngestTabKeyMonitor.Monitor }.first)
        let tab = try tabEvent(in: window, backwards: false)
        if drivesAppearAfterOpening {
            draft.ingestMountedVolumes = drives
            await layout()
        }
        try await press(49, " ")
        try #require(draft.ingestSources.map(\.lease.url.path) == [drives[0].url.path])
        try await press(126, "\u{F700}", modifiers: [.numericPad, .function]) // Up wraps from the first drive to the last.
        try await press(49, " ")
        #expect(Set(draft.ingestSources.map(\.lease.url.path)) == Set(drives.map(\.url.path)))
        try await press(125, "\u{F701}", modifiers: [.numericPad, .function]) // Down wraps from the last drive to the first.
        try await press(49, " ")
        #expect(draft.ingestSources.map(\.lease.url.path) == [drives[1].url.path])

        #expect(monitor.handleTab(tab, in: window))
        await layout()
        if drivesAppearAfterOpening {
            // An empty list remains a Tab stop and can gain rows without losing focus.
            workspace.saved.ingestDestinations = outputs
            await layout()
        }
        try await press(49, " ")
        #expect(draft.primary?.url.path == outputs[0].id)
        try await press(126, "\u{F700}", modifiers: [.numericPad, .function])
        #expect(draft.ingestOptions.destinationPaths == [outputs[0].id])
        try await press(49, " ")
        #expect(draft.backup?.url.path == outputs[1].id)
        try await press(125, "\u{F701}", modifiers: [.numericPad, .function])
        try await press(49, " ")
        #expect(draft.primary?.url.path == outputs[1].id)
        #expect(draft.backup == nil)
        #expect(draft.ingestSources.map(\.lease.url.path) == [drives[1].url.path])

        let name = usesSlug ? "Test Slug" : "00037"
        let namingField = try #require(descendants(host).compactMap { $0 as? NSTextField }.first { $0.stringValue == name })
        #expect(monitor.handleTab(tab, in: window))
        await layout()
        let focusedNaming = ownsFocus(namingField, in: window)
        #expect(focusedNaming, "Focus after the second Tab is \(editorValue(window.firstResponder))")
        #expect(monitor.handleTab(try tabEvent(in: window, backwards: true), in: window))
        await layout()
        try await press(49, " ")
        #expect(draft.ingestOptions.destinationPaths == outputs.map(\.id))
        #expect(monitor.handleTab(try tabEvent(in: window, backwards: true), in: window))
        await layout()
        try await press(49, " ")
        #expect(Set(draft.ingestSources.map(\.lease.url.path)) == Set(drives.map(\.url.path)))

        try #require(window.makeFirstResponder(nil))
        await layout()
        #expect(monitor.handleTab(tab, in: window))
        await layout()
        try await press(49, " ")
        #expect(draft.ingestSources.map(\.lease.url.path) == [drives[1].url.path])
    }

    @Test(arguments: [true, false])
    func ingestTabsThroughTemplatePickerInBothDirections(hasSelection: Bool) async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appending(path: "FrameReview-IngestTab-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = testWorkspace(supportDirectory: root)
        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        draft.ingestOptions = IngestOptions(
            slug: "Test Slug", filenamePattern: "{slug}",
            template: hasSelection ? .named(IngestMetadataPresets.freelance.id) : nil,
            metadata: CaptionTemplate(caption: "Test caption")
        )
        let host = NSHostingView(rootView: IngestOptionsView(workspace: workspace, draft: draft))
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 820, height: 650),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        for _ in 0..<8 { host.layoutSubtreeIfNeeded(); await Task.yield() }

        let views = descendants(host)
        let monitor = try #require(views.compactMap { $0 as? IngestTabKeyMonitor.Monitor }.first)
        let slug = try #require(views.compactMap { $0 as? NSTextField }.first { $0.stringValue == "Test Slug" })
        let picker = try #require(views.compactMap { $0 as? NSPopUpButton }.first { $0.accessibilityLabel() == "Template" })
        let caption = try #require(views.first {
            ($0 as? NSTextView)?.string == "Test caption" || ($0 as? NSTextField)?.stringValue == "Test caption"
        })
        #expect(picker.titleOfSelectedItem == (hasSelection ? "Freelance Client" : "Choose Template…"))
        #expect(picker.acceptsFirstResponder)
        try #require(window.makeFirstResponder(slug))

        for (target, backwards) in [(picker as NSView, false), (caption, false), (picker, true), (slug, true)] {
            let event = try tabEvent(in: window, backwards: backwards)
            #expect(monitor.handleTab(event, in: window))
            #expect(ownsFocus(target, in: window))
        }
        #expect(draft.ingestOptions.metadata.caption == "Test caption")
        #expect(draft.ingestOptions.slug == "Test Slug")
        #expect(picker.itemTitles.contains("Save as Template…"))

        draft.ingestOptions.filenamePattern = "{slug}_{sequence}"
        draft.ingestOptions.sequenceStart = 37
        draft.ingestOptions.sequenceDigits = 5
        for _ in 0..<8 { host.layoutSubtreeIfNeeded(); await Task.yield() }
        let sequence = try #require(descendants(host).compactMap { $0 as? NSTextField }.first { $0.stringValue == "00037" })
        #expect(sequence.isEditable)
        draft.ingestOptions.resetsSequenceDaily = true
        draft.ingestOptions.dailySequences[IngestOptions.day(.now, in: .current)] = 37
        for _ in 0..<8 { host.layoutSubtreeIfNeeded(); await Task.yield() }
        #expect(!descendants(host).compactMap { $0 as? NSTextField }.contains { $0.stringValue == "00037" && $0.isEditable })
    }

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
        let workspace = testWorkspace(supportDirectory: root.appending(path: "Support"))
        workspace.preferences.metadataWriteMode = .sidecar
        workspace.refreshHistory()
        await workspace.historyTask?.value
        var layout = InspectorLayout()
        layout.setExpanded(true, section: .metadata)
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
                                                             surfaceMode: .grid).metadataTabNavigation(workspace: workspace))
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 320, height: 720),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        workspace.windowRouter.register(window, as: .contactSheet)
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
        let coordinator = ReviewFocusCoordinator(target: .grid)
        let host = NSHostingView(rootView: VStack {
            TextField("Outside", text: .constant("Outside"))
            VStack {
                TextField("First", text: .constant("First"))
                    .reviewMetadataFocus(.metadata(.caption), isFocused: false, focus: {})
                Button("Field actions") {}.focusable(interactions: .edit)
                TextField("Disabled", text: .constant("Disabled")).disabled(true)
                TextField("Hidden", text: .constant("Hidden")).hidden()
                TextEditor(text: .constant("Second"))
                    .reviewMetadataFocus(.metadata(.headline), isFocused: false, focus: {})
            }
            .metadataTabNavigation()
        }.padding()
            .environment(\.reviewFocusCoordinator, coordinator)
            .environment(\.reviewMetadataFieldOrder, [.metadata(.caption), .metadata(.headline)]))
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

    @Test func tabIncludesControlledVocabularyAndPhotoMechanicChoices() async throws {
        _ = NSApplication.shared
        let coordinator = ReviewFocusCoordinator(target: .grid)
        let fields: [IPTCField] = [.captionWriter, .digitalSourceType, .photoMechanicTag, .photoMechanicColorClass, .city]
        let host = NSHostingView(rootView: ChoiceFieldsFixture(fields: fields)
            .environment(\.reviewFocusCoordinator, coordinator)
            .environment(\.reviewMetadataFieldOrder, fields.map(InspectorField.iptc)))
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 360, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        for _ in 0..<8 { host.layoutSubtreeIfNeeded(); await Task.yield() }
        let first = try #require(descendants(host).compactMap { $0 as? NSTextField }
            .first { $0.isEditable && $0.stringValue == "Writer" })
        try #require(window.makeFirstResponder(first))
        let identities = fields.map { ReviewFocusTarget.metadata(.iptc(IPTCEditTarget(field: $0))) }
        for expected in Array(identities.dropFirst()) + [identities[0]] {
            try sendTab(in: window)
            #expect(coordinator.actualTarget(in: window) == expected)
        }
        for expected in Array(identities.dropFirst().reversed()) + [identities[0]] {
            try sendTab(in: window, backwards: true)
            #expect(coordinator.actualTarget(in: window) == expected)
        }
    }

    @Test func metadataEscapeRespectsNativeMarkedTextState() async throws {
        _ = NSApplication.shared
        let coordinator = ReviewFocusCoordinator(target: .grid)
        var photoFocusRequests = 0
        coordinator.focusPhoto = { photoFocusRequests += 1 }
        let host = NSHostingView(rootView: CompositionFixture()
            .environment(\.reviewFocusCoordinator, coordinator)
            .environment(\.reviewMetadataFieldOrder, [.metadata(.caption)]))
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 320, height: 160),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        for _ in 0..<8 { host.layoutSubtreeIfNeeded(); await Task.yield() }
        let field = try #require(descendants(host).compactMap { $0 as? NSTextField }.first { $0.isEditable })
        try #require(window.makeFirstResponder(field))
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.setMarkedText("あ", selectedRange: NSRange(location: 1, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        try #require(editor.hasMarkedText())
        #expect(!coordinator.handleMetadataEscape(in: window))
        #expect(photoFocusRequests == 0)
        #expect(field.currentEditor() === window.firstResponder)
        editor.unmarkText()
        #expect(coordinator.handleMetadataEscape(in: window))
        #expect(photoFocusRequests == 1)
    }

    private struct CompositionFixture: View {
        @State private var text = "Existing caption"
        var body: some View {
            TextField("Caption", text: $text)
                .reviewMetadataFocus(.metadata(.caption), isFocused: false, focus: {})
                .padding().metadataTabNavigation()
        }
    }

    private struct ChoiceFieldsFixture: View {
        let fields: [IPTCField]
        @FocusState private var focus: IPTCEditTarget?
        var body: some View {
            VStack {
                ForEach(fields, id: \.self) { field in
                    IPTCFieldsEditor(value: { candidate in
                        switch candidate {
                        case .captionWriter: .text("Writer")
                        case .city: .text("Tokyo")
                        default: nil
                        }
                    }, edit: { _, _ in }, focus: $focus, captureID: "test-photo", visibleField: field)
                }
            }
            .padding().metadataTabNavigation()
        }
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
        NSApplication.shared.sendEvent(try tabEvent(in: window, backwards: backwards))
    }

    private func tabEvent(in window: NSWindow, backwards: Bool) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: backwards ? .shift : [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: backwards ? "\u{19}" : "\t", charactersIgnoringModifiers: "\t",
            isARepeat: false, keyCode: 48
        ))
    }
}
