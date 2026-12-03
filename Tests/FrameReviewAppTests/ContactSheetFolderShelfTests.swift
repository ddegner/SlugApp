import AppKit
import Testing
@testable import FrameReviewApp

struct ContactSheetFolderShelfTests {
    @Test(arguments: [ContactSheetFolderShelfStyle.strip, .cards])
    func directPullOpensAndReverseScrollCloses(_ style: ContactSheetFolderShelfStyle) {
        var pull = ContactSheetFolderPull(style: style)
        #expect(pull.scroll(delta: style.pullDistance, isAtTop: false, phase: .began, momentum: false, time: 0) == nil)
        #expect(pull.scroll(delta: style.pullDistance, isAtTop: true, phase: [], momentum: true, time: 0.1) == nil)
        #expect(!pull.isOpen)
        #expect(pull.scroll(delta: style.pullDistance / 2, isAtTop: true, phase: .began, momentum: false, time: 0.2) == nil)
        #expect(pull.scroll(delta: style.pullDistance / 2, isAtTop: true, phase: .changed, momentum: false, time: 0.3) == true)
        #expect(pull.scroll(delta: 0, isAtTop: true, phase: .ended, momentum: false, time: 0.4) == nil)
        #expect(pull.isOpen)
        #expect(pull.scroll(delta: -style.closeDistance, isAtTop: true, phase: .began, momentum: false, time: 0.5) == false)
        #expect(!pull.isOpen)
    }

    @Test func isolatedWheelNotchesDoNotAccumulate() {
        let style = ContactSheetFolderShelfStyle.strip
        var pull = ContactSheetFolderPull(style: style)
        let notch = style.pullDistance / 2
        #expect(pull.scroll(delta: notch, isAtTop: true, phase: [], momentum: false, time: 1) == nil)
        #expect(pull.scroll(delta: notch, isAtTop: true, phase: [], momentum: false, time: 2) == nil)
        #expect(pull.scroll(delta: notch, isAtTop: true, phase: [], momentum: false, time: 2.1) == true)
        #expect(pull.close() == false)
    }

    @Test func aRevealingTrackpadGestureCannotImmediatelyCloseItsOwnDrawer() {
        let style = ContactSheetFolderShelfStyle.strip
        var pull = ContactSheetFolderPull(style: style)
        #expect(pull.scroll(delta: style.pullDistance, isAtTop: true, phase: .began, momentum: false, time: 0) == true)
        #expect(pull.scroll(delta: -12, isAtTop: true, phase: .changed, momentum: false, time: 0.1) == nil)
        #expect(pull.isOpen)
        #expect(pull.scroll(delta: 0, isAtTop: true, phase: .ended, momentum: false, time: 0.2) == nil)
        #expect(pull.scroll(delta: -style.closeDistance, isAtTop: true, phase: .began, momentum: false, time: 0.3) == false)
    }
}
