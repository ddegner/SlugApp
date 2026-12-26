import AppKit
import SwiftUI
import Testing
@testable import FrameReviewApp

@MainActor
struct ReviewSplitHostTests {
    @Test func protectsCanvasBeforeShrinkingOrSuppressingPanels() {
        let configuration = ReviewSplitConfiguration(folders: 270, details: 330, filmstrip: 190,
                                                     position: .left, isPreview: true)

        #expect(configuration.resolve(in: CGSize(width: 980, height: 800), divider: 1) == [
            .folders: 160, .filmstripLeft: 107, .details: 330,
        ])
        #expect(configuration.resolve(in: CGSize(width: 850, height: 800), divider: 1) == [
            .filmstripLeft: 138, .details: 330,
        ])
        #expect(configuration.resolve(in: CGSize(width: 690, height: 800), divider: 1) == [
            .filmstripLeft: 88, .details: 220,
        ])
        #expect(configuration.resolve(in: CGSize(width: 689, height: 800), divider: 1) == [.details: 308])
        #expect(configuration.resolve(in: CGSize(width: 600, height: 800), divider: 1).isEmpty)
    }

    @Test func givesTheBottomFilmstripOnlyTheHeightAboveTheCanvasMinimum() {
        let configuration = ReviewSplitConfiguration(folders: nil, details: nil, filmstrip: 160,
                                                     position: .bottom, isPreview: true)

        #expect(configuration.resolve(in: CGSize(width: 620, height: 392), divider: 1).isEmpty)
        #expect(configuration.resolve(in: CGSize(width: 620, height: 393), divider: 1) == [.filmstripBottom: 72])
        #expect(configuration.resolve(in: CGSize(width: 620, height: 440), divider: 1) == [.filmstripBottom: 119])
        #expect(configuration.resolve(in: CGSize(width: 620, height: 500), divider: 1) == [.filmstripBottom: 160])
    }

    @Test func movingFilmstripKeepsCanvasAndInspectorIdentity() async throws {
        let fixture = PreviewSplitFixture()
        var configuration = ReviewSplitConfiguration(folders: 220, details: 294, filmstrip: 112,
                                                     position: .bottom, isPreview: true)
        try await fixture.apply(configuration, size: CGSize(width: 1160, height: 800))
        #expect(fixture.appearances == [0: 1, 1: 1, 2: 1, 3: 1])
        let bottom = ReviewPaneLayout(configuration: configuration).frames(in: fixture.size)
        #expect(bottom[3].height == 112)
        configuration.position = .left
        configuration.filmstrip = 144
        try await fixture.apply(configuration)
        #expect(ReviewPaneLayout(configuration: configuration).frames(in: fixture.size)[3].width == 144)
        configuration.position = .bottom
        configuration.filmstrip = 112
        try await fixture.apply(configuration)
        #expect(fixture.appearances == [0: 1, 1: 1, 2: 1, 3: 1])
        #expect(fixture.savedSizes.isEmpty)
    }

    @Test func narrowWindowCollapsesPanelsWithoutSavingPreferredWidths() async throws {
        let fixture = PreviewSplitFixture()
        let configuration = ReviewSplitConfiguration(folders: 265, details: 343, filmstrip: 188,
                                                     position: .left, isPreview: true)
        let wide = CGSize(width: 1320, height: 800)
        try await fixture.apply(configuration, size: wide)
        #expect(fixture.presentation.visible == [.folders, .details, .filmstripLeft])
        try await fixture.apply(configuration, size: CGSize(width: 620, height: 440))
        #expect(fixture.presentation.visible == [.details])
        #expect(fixture.savedSizes.isEmpty)
        try await fixture.apply(configuration, size: wide)
        let frames = ReviewPaneLayout(configuration: configuration).frames(in: wide)
        #expect(frames[0].width == 265)
        #expect(frames[2].width == 343)
        #expect(frames[3].width == 188)
        #expect(fixture.savedSizes.isEmpty)
    }

    @Test func savedDividerSizesKeepTheExistingPreferenceKeysAndLimits() {
        let preferences = UserDefaults(suiteName: testDefaultsDomain("FrameReview-PaneSizes-" + UUID().uuidString))!
        let keys = ["reviewLayout.preview.folders", "reviewLayout.preview.details", "reviewLayout.preview.filmstripBottom", "reviewLayout.preview.filmstripLeft"]
        let saved = keys.map { preferences.object(forKey: $0) }
        defer { for (key, value) in zip(keys, saved) { if let value { preferences.set(value, forKey: key) } else { preferences.removeObject(forKey: key) } } }
        let sizes = ReviewPaneSizes(window: .preview, defaults: preferences)
        sizes[.folders] = 275
        sizes[.details] = 295
        sizes[.filmstripBottom] = 162
        sizes[.filmstripLeft] = 179
        #expect(keys.map { preferences.double(forKey: $0) } == [275, 295, 162, 179])
        sizes[.folders] = 1
        #expect(preferences.double(forKey: keys[0]) == 160)
        sizes[.details] = 840
        #expect(preferences.double(forKey: keys[1]) == 840)
        #expect(ReviewSplitConfiguration(folders: 220, details: 840)
            .resolve(in: CGSize(width: 1600, height: 900), divider: 1)[.details] == 840)
    }

    @Test func constrainedDividerDragPersistsResolvedExtentWithoutOverwritingSiblings() {
        let configuration = ReviewSplitConfiguration(folders: 220, details: 240)
        let narrow = CGSize(width: 900, height: 600)
        let resolved = configuration.resolvedExtent(for: .details, requested: 520, in: narrow, divider: 1)
        #expect(resolved == 298)

        let widened = ReviewSplitConfiguration(folders: 220, details: resolved)
            .resolve(in: CGSize(width: 1200, height: 600), divider: 1)
        #expect(widened[.folders] == 220)
        #expect(widened[.details] == 298)
    }

    @Test func contactSheetThreePaneLayoutHidesFilmstripAndPositionsDividers() async throws {
        let fixture = ContactSheetSplitFixture()
        let configuration = ReviewSplitConfiguration(folders: 220, details: 240)
        try await fixture.apply(configuration, size: CGSize(width: 1120, height: 720))
        #expect(fixture.presentation.visible == [.folders, .details])
        #expect(fixture.appearances == [0: 1, 1: 1, 2: 1])

        let layout = ReviewPaneLayout(configuration: configuration)
        let frames = layout.frames(in: fixture.size)
        #expect(frames[0].width == 220)
        #expect(frames[2].width == 240)
        let expectedCanvasWidth: CGFloat = 658
        #expect(frames[1].width == expectedCanvasWidth)
        for pane in [ReviewResizablePane.folders, .details] {
            #expect(layout.dividerHitArea(for: pane, in: fixture.size).width >= 10)
        }
    }

    @Test func replacingPresentationSyncsVisiblePanesWithoutResize() async throws {
        let shared = ReviewSplitPresentation()
        let session = PreviewSession(panes: shared)
        #expect(session.panes === shared)

        let fixture = PreviewSplitFixture()
        let configuration = ReviewSplitConfiguration(folders: 220, details: 240, filmstrip: 112,
                                                     position: .bottom, isPreview: true)
        try await fixture.apply(configuration, size: CGSize(width: 1160, height: 800))
        #expect(fixture.presentation.visible == [.folders, .details, .filmstripBottom])

        let replacement = ReviewSplitPresentation()
        fixture.presentation = replacement
        try await fixture.apply(configuration, size: CGSize(width: 1160, height: 800))
        #expect(replacement.visible == [.folders, .details, .filmstripBottom])
    }
}

@MainActor @Observable
private final class ContactSheetSplitFixture {
    var configuration = ReviewSplitConfiguration()
    var presentation = ReviewSplitPresentation()
    var appearances: [Int: Int] = [:]
    var savedSizes: [ReviewResizablePane: CGFloat] = [:]
    var size = CGSize(width: 1120, height: 720)
    private var host: NSHostingView<AnyView>?
    private var window: NSWindow?

    func apply(_ configuration: ReviewSplitConfiguration, size: CGSize? = nil) async throws {
        self.configuration = configuration
        if let size { self.size = size }
        if host == nil {
            let host = NSHostingView(rootView: AnyView(ContactSheetSplitContents(fixture: self)))
            let window = NSWindow(
                contentRect: CGRect(origin: .zero, size: self.size), styleMask: [.titled],
                backing: .buffered, defer: true
            )
            window.contentView = host
            self.host = host
            self.window = window
        }
        window?.setContentSize(self.size)
        host?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(30))
        host?.layoutSubtreeIfNeeded()
    }
}

private struct ContactSheetSplitContents: View {
    let fixture: ContactSheetSplitFixture
    var body: some View {
        ReviewPanes(
            configuration: fixture.configuration,
            presentation: fixture.presentation,
            folders: { probe(0) },
            canvas: { probe(1) },
            details: { probe(2) },
            sizeChanged: { fixture.savedSizes[$0] = $1 }
        )
    }

    private func probe(_ index: Int) -> some View {
        Color.clear.onAppear { fixture.appearances[index, default: 0] += 1 }
    }
}

@MainActor @Observable
private final class PreviewSplitFixture {
    var configuration = ReviewSplitConfiguration()
    var presentation = ReviewSplitPresentation()
    var appearances: [Int: Int] = [:]
    var savedSizes: [ReviewResizablePane: CGFloat] = [:]
    var size = CGSize(width: 1160, height: 800)
    private var host: NSHostingView<AnyView>?
    private var window: NSWindow?

    func apply(_ configuration: ReviewSplitConfiguration, size: CGSize? = nil) async throws {
        self.configuration = configuration
        if let size { self.size = size }
        if host == nil {
            let host = NSHostingView(rootView: AnyView(PreviewSplitContents(fixture: self)))
            let window = NSWindow(contentRect: CGRect(origin: .zero, size: self.size), styleMask: [.titled], backing: .buffered, defer: true)
            window.contentView = host
            self.host = host; self.window = window
        }
        window?.setContentSize(self.size)
        host?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(30))
        host?.layoutSubtreeIfNeeded()
    }
}

private struct PreviewSplitContents: View {
    let fixture: PreviewSplitFixture
    var body: some View {
        ReviewPanes(configuration: fixture.configuration, presentation: fixture.presentation,
            folders: { probe(0) }, canvas: { probe(1) }, details: { probe(2) }, filmstrip: { probe(3) },
            sizeChanged: { fixture.savedSizes[$0] = $1 })
    }
    private func probe(_ index: Int) -> some View {
        Color.clear.onAppear { fixture.appearances[index, default: 0] += 1 }
    }
}
