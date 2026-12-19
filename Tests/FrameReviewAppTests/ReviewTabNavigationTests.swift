import AppKit
import SwiftUI
import Testing
@testable import FrameReviewApp

@MainActor
@Suite(.serialized)
struct ReviewTabNavigationTests {
    @Test(arguments: [false, true])
    func tabCyclesOnlyBetweenMetadataAndOnePhotoStopInBothDirections(contactSheet: Bool) async throws {
        let photoTarget: ReviewFocusTarget = contactSheet ? .grid : .canvas
        let navigationTarget: ReviewFocusTarget = contactSheet ? .grid : .filmstrip
        let coordinator = ReviewFocusCoordinator(target: photoTarget)
        let (host, window) = makeWindow(Fixture(coordinator: coordinator))
        defer { window.close() }
        await settle(host)
        let caption = try field("Caption", in: host)
        let outside = try field("Search", in: host)
        try #require(window.makeFirstResponder(caption))
        for expected in [metadata(.headline), navigationTarget, metadata(.caption)] {
            try tab(in: window)
            #expect(coordinator.actualTarget(in: window) == expected)
        }
        for expected in [navigationTarget, metadata(.headline), metadata(.caption)] {
            try tab(in: window, backwards: true)
            #expect(coordinator.actualTarget(in: window) == expected)
        }
        try #require(window.makeFirstResponder(outside))
        try tab(in: window)
        #expect(coordinator.actualTarget(in: window) == navigationTarget)
        try #require(window.makeFirstResponder(outside))
        try tab(in: window, backwards: true)
        #expect(coordinator.actualTarget(in: window) == metadata(.headline))
    }

    @Test(arguments: [false, true])
    func hiddenPanesLeaveTheCycleAndRejoinWhenShown(contactSheet: Bool) async throws {
        let photoTarget: ReviewFocusTarget = contactSheet ? .grid : .canvas
        let navigationTarget: ReviewFocusTarget = contactSheet ? .grid : .filmstrip
        let coordinator = ReviewFocusCoordinator(target: photoTarget)
        let (host, window) = makeWindow(Fixture(coordinator: coordinator))
        defer { window.close() }
        await settle(host)
        try #require(window.makeFirstResponder(try field("Caption", in: host)))
        host.rootView = Fixture(coordinator: coordinator, fieldsVisible: false)
        await settle(host)
        for _ in 0..<3 {
            try tab(in: window)
            #expect(coordinator.actualTarget(in: window) == navigationTarget)
        }
        host.rootView = Fixture(coordinator: coordinator, filmstripVisible: false)
        await settle(host)
        for expected in [metadata(.caption), metadata(.headline), metadata(.caption)] {
            try tab(in: window)
            #expect(coordinator.actualTarget(in: window) == expected)
        }
        var photoRequests = 0
        coordinator.focusPhoto = { photoRequests += 1 }
        host.rootView = Fixture(coordinator: coordinator, fieldsVisible: false, filmstripVisible: false)
        await settle(host)
        try tab(in: window)
        #expect(coordinator.target == photoTarget)
        #expect(photoRequests == 1)
        host.rootView = Fixture(coordinator: coordinator)
        await settle(host)
        try tab(in: window)
        #expect(coordinator.actualTarget(in: window) == navigationTarget)
        try tab(in: window)
        #expect(coordinator.actualTarget(in: window) == metadata(.caption))
    }

    @Test(arguments: [false, true])
    func tabRespectsCompositionModifiersWindowsAndPhotoOwnership(contactSheet: Bool) throws {
        _ = NSApplication.shared
        let photoTarget: ReviewFocusTarget = contactSheet ? .grid : .canvas
        let navigationTarget: ReviewFocusTarget = contactSheet ? .grid : .filmstrip
        let coordinator = ReviewFocusCoordinator(target: photoTarget)
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 300, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let caption = NSTextField(string: "Caption")
        caption.frame = NSRect(x: 10, y: 100, width: 240, height: 24)
        window.contentView?.addSubview(caption)
        let captionOwner = UUID()
        coordinator.register(.metadata(.caption), owner: captionOwner, order: [0], focus: {})
        coordinator.attach(caption, to: .metadata(.caption), owner: captionOwner)
        window.orderBack(nil)
        try #require(window.makeFirstResponder(caption))
        let editor = try #require(caption.currentEditor() as? NSTextView)
        editor.setMarkedText("あ", selectedRange: NSRange(location: 1, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(!coordinator.handleTab(try event(in: window), in: window))
        #expect(window.firstResponder === editor)
        #expect(!coordinator.handleTab(try event(in: window, modifiers: .option), in: window))
        editor.unmarkText()
        let nativeField = NSTextField(string: "Other control")
        nativeField.frame = NSRect(x: 10, y: 65, width: 240, height: 24)
        window.contentView?.addSubview(nativeField)
        caption.nextKeyView = nativeField
        nativeField.nextKeyView = caption
        #expect(coordinator.handleTab(try event(in: window, modifiers: .option), in: window))
        #expect(nativeField.currentEditor() === window.firstResponder)
        #expect(coordinator.handleTab(try event(in: window, modifiers: [.option, .shift]), in: window))
        #expect(caption.currentEditor() === window.firstResponder)
        for modifiers in [NSEvent.ModifierFlags.command, .control, [.option, .command], [.option, .control]] {
            #expect(!coordinator.handleTab(try event(in: window, modifiers: modifiers), in: window))
        }

        let other = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 300, height: 150),
                             styleMask: [.titled], backing: .buffered, defer: false)
        other.isReleasedWhenClosed = false
        defer { other.close() }
        let filmstrip = FocusableView(frame: NSRect(x: 10, y: 20, width: 140, height: 30))
        other.contentView?.addSubview(filmstrip)
        let oldOwner = UUID()
        coordinator.registerPhotoNavigation(owner: oldOwner, focus: {})
        coordinator.attachPhotoNavigation(filmstrip, owner: oldOwner)
        #expect(!coordinator.handleTab(try event(in: other), in: window))
        #expect(coordinator.advanceField(backwards: false, in: window))
        #expect(coordinator.actualTarget(in: window) == metadata(.caption))

        let newOwner = UUID()
        coordinator.registerPhotoNavigation(owner: newOwner, focus: {})
        window.contentView?.addSubview(filmstrip)
        coordinator.attachPhotoNavigation(filmstrip, owner: newOwner)
        coordinator.unregisterPhotoNavigation(owner: oldOwner)
        #expect(coordinator.advanceField(backwards: true, in: window))
        #expect(window.firstResponder === filmstrip)
        #expect(coordinator.actualTarget(in: window) == navigationTarget)
    }

    @Test func batchFieldsShareTheWindowCycleAndSkipDisabledControls() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 320, height: 160),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let coordinator = ReviewFocusCoordinator(target: .grid)
        let batch = IngestTabNavigation()
        let controls = ["Photos", "Title", "Disabled", "Caption"].map { NSTextField(string: $0) }
        for (index, field) in controls.enumerated() {
            field.frame = NSRect(x: 5, y: 30 * index, width: 220, height: 24)
            window.contentView?.addSubview(field)
            let owner = UUID()
            if index == 0 {
                coordinator.registerPhotoNavigation(owner: owner, focus: {})
                coordinator.attachPhotoNavigation(field, owner: owner)
            } else {
                batch.attach(field, owner: owner, order: [index])
            }
        }
        controls[2].isEnabled = false
        window.orderBack(nil)
        try #require(window.makeFirstResponder(controls[0]))
        for (backwards, index) in [(false, 1), (false, 3), (false, 0), (true, 3), (true, 1), (true, 0)] {
            let key = try event(in: window, modifiers: backwards ? .shift : [])
            #expect(coordinator.handleTab(key, in: window, template: batch))
            #expect(controls[index].currentEditor() === window.firstResponder)
        }
    }

    private struct Fixture: View {
        let coordinator: ReviewFocusCoordinator
        var fieldsVisible = true
        var filmstripVisible = true

        var body: some View {
            VStack {
                TextField("Search", text: .constant("Search"))
                Button("Toolbar action") {}.focusable(interactions: .edit)
                VStack {
                    TextField("Caption", text: .constant("Caption"))
                        .reviewMetadataFocus(.metadata(.caption), isFocused: false, focus: {})
                    TextField("Headline", text: .constant("Headline"))
                        .reviewMetadataFocus(.metadata(.headline), isFocused: false, focus: {})
                }
                .environment(\.reviewPaneIsVisible, fieldsVisible)
                Text("Selected photo").frame(width: 250, height: 60)
                    .focusable()
                    .modifier(PreviewFilmstripFocus(focus: {}))
                    .environment(\.reviewPaneIsVisible, filmstripVisible)
            }
            .padding()
            .metadataTabNavigation()
            .environment(\.reviewFocusCoordinator, coordinator)
            .environment(\.reviewMetadataFieldOrder, [.metadata(.caption), .metadata(.headline)])
        }
    }

    private final class FocusableView: NSView {
        override var acceptsFirstResponder: Bool { true }
    }

    private func metadata(_ field: InspectorMetadataField) -> ReviewFocusTarget { .metadata(.metadata(field)) }

    private func makeWindow(_ fixture: Fixture) -> (NSHostingView<Fixture>, NSWindow) {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: fixture)
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 320, height: 360),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        return (host, window)
    }

    private func settle(_ host: NSView) async {
        for _ in 0..<8 { host.layoutSubtreeIfNeeded(); await Task.yield() }
    }

    private func field(_ value: String, in view: NSView) throws -> NSTextField {
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        return try #require(descendants(view).compactMap { $0 as? NSTextField }.first { $0.stringValue == value })
    }

    private func tab(in window: NSWindow, backwards: Bool = false) throws {
        NSApplication.shared.sendEvent(try event(in: window, modifiers: backwards ? .shift : []))
    }

    private func event(in window: NSWindow, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                     timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                     context: nil, characters: "\t", charactersIgnoringModifiers: "\t",
                                     isARepeat: false, keyCode: 48))
    }
}
