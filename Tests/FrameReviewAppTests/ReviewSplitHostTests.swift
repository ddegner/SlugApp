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

    @Test func reordersTheNativeFilmstripWithoutReplacingTheCanvas() async throws {
        let fixture = PreviewSplitFixture()
        var configuration = ReviewSplitConfiguration(folders: 220, details: 294, filmstrip: 112,
                                                     position: .bottom, isPreview: true)
        try await fixture.apply(configuration, size: CGSize(width: 1160, height: 800))
        let inner = try fixture.innerSplit()
        let canvas = try #require(inner.splitViewItems.first?.viewController)
        let canvasView = canvas.view
        let filmstrip = try #require(inner.splitViewItems.last?.viewController)
        #expect(!inner.splitView.isVertical)
        #expect(abs(filmstrip.view.frame.height - 112) < 0.5)

        configuration.position = .left
        configuration.filmstrip = 144
        try await fixture.apply(configuration)
        #expect(inner.splitView.isVertical)
        #expect(inner.splitViewItems.first?.viewController === filmstrip)
        #expect(inner.splitViewItems.last?.viewController === canvas)
        #expect(canvas.view === canvasView)
        #expect(abs(filmstrip.view.frame.width - 144) < 0.5)

        configuration.position = .bottom
        configuration.filmstrip = 112
        try await fixture.apply(configuration)
        #expect(!inner.splitView.isVertical)
        #expect(inner.splitViewItems.first?.viewController === canvas)
        #expect(inner.splitViewItems.last?.viewController === filmstrip)
        #expect(abs(filmstrip.view.frame.height - 112) < 0.5)
        #expect(fixture.savedSizes.isEmpty)
    }

    @Test func narrowWindowTemporarilyCollapsesPanelsWithoutSavingNewWidths() async throws {
        let fixture = PreviewSplitFixture()
        let configuration = ReviewSplitConfiguration(folders: 265, details: 343, filmstrip: 188,
                                                     position: .left, isPreview: true)
        let wide = CGSize(width: 1320, height: 800)
        try await fixture.apply(configuration, size: wide)
        let outer = try fixture.outerSplit()
        let inner = try fixture.innerSplit()
        let folders = try #require(outer.splitViewItems.first)
        let details = try #require(outer.splitViewItems.last)
        let filmstrip = try #require(inner.splitViewItems.first)

        try await fixture.apply(configuration, size: CGSize(width: 620, height: 440))
        #expect(folders.isCollapsed)
        #expect(filmstrip.isCollapsed)
        #expect(!details.isCollapsed)
        #expect(fixture.savedSizes.isEmpty)

        try await fixture.apply(configuration, size: wide)
        #expect(!folders.isCollapsed)
        #expect(!filmstrip.isCollapsed)
        #expect(abs(folders.viewController.view.frame.width - 265) < 0.5)
        #expect(abs(details.viewController.view.frame.width - 343) < 0.5)
        #expect(abs(filmstrip.viewController.view.frame.width - 188) < 0.5)
        #expect(fixture.savedSizes.isEmpty)
    }

    @Test func recordsAnExplicitNativeDividerAdjustmentAtTheSameWindowSize() async throws {
        let fixture = PreviewSplitFixture()
        let configuration = ReviewSplitConfiguration(folders: 220, details: 294, isPreview: true)
        try await fixture.apply(configuration, size: CGSize(width: 1160, height: 800))
        let outer = try fixture.outerSplit()
        outer.splitView.setPosition(275, ofDividerAt: 0)
        try await Task.sleep(for: .milliseconds(120))
        #expect(fixture.savedSizes[.folders].map { abs($0 - 275) < 0.5 } == true)
        #expect(fixture.savedSizes[.details] == nil)
    }
}

@MainActor
private final class PreviewSplitFixture {
    private let presentation = ReviewSplitPresentation()
    private let controller: ReviewPaneController
    private let window: NSWindow
    private(set) var savedSizes: [ReviewResizablePane: CGFloat] = [:]

    init() {
        _ = NSApplication.shared
        controller = ReviewPaneController(presentation: presentation, hasFilmstrip: true)
        window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1160, height: 800),
                          styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
    }

    func apply(_ configuration: ReviewSplitConfiguration, size: CGSize? = nil) async throws {
        let content = AnyView(Color.clear)
        controller.update(ReviewSplitHost(configuration: configuration, presentation: presentation,
                                          folders: content, canvas: content, details: content, filmstrip: content,
                                          sizeChanged: { [weak self] pane, extent in
            self?.savedSizes[pane] = extent
        }), isEnabled: true)
        if let size { window.setContentSize(size) }
        window.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(120))
        window.contentView?.layoutSubtreeIfNeeded()
    }

    func outerSplit() throws -> NSSplitViewController {
        try #require(controller.children.first as? NSSplitViewController)
    }

    func innerSplit() throws -> NSSplitViewController {
        let outer = try outerSplit()
        try #require(outer.splitViewItems.count == 3)
        return try #require(outer.splitViewItems[1].viewController as? NSSplitViewController)
    }
}
