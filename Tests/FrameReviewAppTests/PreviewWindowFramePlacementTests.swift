import AppKit
import Testing
@testable import FrameReviewApp

struct PreviewWindowFramePlacementTests {
    private let primary = CGRect(x: 0, y: 25, width: 1440, height: 850)
    private let secondary = CGRect(x: -1920, y: -80, width: 1920, height: 1040)
    private let minimum = CGSize(width: 620, height: 464)

    @Test func keepsPreviewOnItsConnectedSecondDisplay() {
        let frame = CGRect(x: -1800, y: 0, width: 1100, height: 800)
        #expect(PreviewWindowFramePlacement.fallbackFrame(for: frame, visibleFrames: [primary, secondary],
                                                          minimumSize: minimum) == nil)
    }

    @Test func fitsPreviewToPrimaryDisplayWhenItsDisplayIsDisconnected() {
        let frame = CGRect(x: -1850, y: -40, width: 1700, height: 950)
        #expect(PreviewWindowFramePlacement.fallbackFrame(for: frame, visibleFrames: [primary],
                                                          minimumSize: minimum) == primary)
    }

    @Test func keepsTitleReachableWhenAvailableDisplayIsShorterThanMinimum() throws {
        let smallDisplay = CGRect(x: 0, y: 25, width: 600, height: 350)
        let frame = CGRect(x: -1500, y: -40, width: 900, height: 800)
        let fallback = try #require(PreviewWindowFramePlacement.fallbackFrame(for: frame, visibleFrames: [smallDisplay],
                                                                            minimumSize: minimum))
        #expect(fallback.size == minimum)
        #expect(fallback.minX == smallDisplay.minX)
        #expect(fallback.maxY == smallDisplay.maxY)
    }

    @MainActor
    @Test func transfersNativeFrameAutosaveWhenClosedWindowIsStillRetained() {
        _ = NSApplication.shared
        let name = "Frame Review Preview Test \(UUID())"
        defer { NSWindow.removeFrame(usingName: name) }
        let autosave = PreviewWindowFrameAutosave(name: name)
        let defaultFrame = CGRect(x: 60, y: 60, width: 700, height: 500)
        let first = NSWindow(contentRect: defaultFrame, styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        first.isReleasedWhenClosed = false
        autosave.attach(first, visibleFrames: [primary])
        let movedFrame = CGRect(x: 110, y: 120, width: 820, height: 590)
        first.setFrame(movedFrame, display: false)
        first.close()

        let replacement = NSWindow(contentRect: defaultFrame, styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        autosave.attach(replacement, visibleFrames: [primary])
        #expect(first.frameAutosaveName.isEmpty)
        #expect(replacement.frameAutosaveName == name)
        #expect(replacement.frame == movedFrame)
    }
}
