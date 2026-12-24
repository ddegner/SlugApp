import AppKit
import Testing
@testable import FrameReviewApp

struct PreviewWindowFramePlacementTests {
    private let primary = CGRect(x: 0, y: 25, width: 1440, height: 850)
    private let secondary = CGRect(x: -1920, y: -80, width: 1920, height: 1040)
    private let minimum = CGSize(width: 620, height: 464)

    @Test func surveyTargetsTheOtherDisplayOrUsesTheCurrentScreen() {
        let screens = [primary, secondary]
        #expect(PreviewWindowFramePlacement.surveyFrame(awayFrom: primary, screens: screens) == secondary)
        #expect(PreviewWindowFramePlacement.surveyFrame(awayFrom: secondary, screens: screens) == primary)
        #expect(PreviewWindowFramePlacement.surveyFrame(awayFrom: primary, screens: [primary]) == nil)
        #expect(PreviewWindowFramePlacement.surveyFrame(awayFrom: nil, screens: []) == nil)
    }

    @MainActor
    @Test func surveyCoversTheWholeScreenAndRestoresThePreviewWindow() throws {
        _ = NSApplication.shared
        let screen = try #require(NSScreen.main)
        let workspace = testWorkspace()
        let name = "Frame Review Survey Test \(UUID())"
        defer { NSWindow.removeFrame(usingName: name) }
        let content = CGRect(x: screen.frame.midX - 350, y: screen.frame.midY - 250, width: 700, height: 500)
        let window = NSWindow(contentRect: content, styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let original = window.frame
        let style = window.styleMask
        let options = NSApp.presentationOptions
        let presentation = workspace.surveyPresentation
        defer { presentation.leaveSurvey(); window.close() }
        #expect(window.setFrameAutosaveName(name))
        for _ in 0..<2 {
            presentation.request(otherDisplay: nil)
            presentation.present(window, workspace: workspace)
            let safeTop = screen.frame.maxY - screen.safeAreaInsets.top
            #expect(window.frame.origin == screen.frame.origin)
            #expect(window.frame.width == screen.frame.width)
            #expect(window.frame.maxY <= safeTop)
            #expect(safeTop - window.frame.maxY < 1)
            #expect(window.contentView?.bounds.size == window.frame.size)
            #expect(window.childWindows?.map(\.frame) == [screen.frame])
            #expect(window.titlebarAppearsTransparent)
            #expect(window.standardWindowButton(.closeButton)?.isHidden == true)
            #expect(window.canBecomeKey)
            #expect(window.frameAutosaveName.isEmpty)
        }
        presentation.leaveSurvey()
        #expect(window.childWindows?.isEmpty != false)
        #expect(window.frame == original)
        #expect(window.styleMask == style)
        #expect(window.frameAutosaveName == name)
        #expect(NSApp.presentationOptions == options)
    }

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
