import AppKit
import Testing
@testable import FrameReviewApp

struct ContactSheetFolderShelfTests {
    @Test func directPullOpensAndReverseScrollCloses() {
        var pull = ContactSheetFolderPull()
        #expect(pull.scroll(delta: 80, isAtTop: false, isOpen: false, phase: .began, momentum: false, time: 0) == nil)
        #expect(pull.scroll(delta: 80, isAtTop: true, isOpen: false, phase: [], momentum: true, time: 0.1) == nil)
        #expect(pull.scroll(delta: 40, isAtTop: true, isOpen: false, phase: .began, momentum: false, time: 0.2) == nil)
        #expect(pull.scroll(delta: 40, isAtTop: true, isOpen: false, phase: .changed, momentum: false, time: 0.3) == true)
        #expect(pull.scroll(delta: 0, isAtTop: true, isOpen: true, phase: .ended, momentum: false, time: 0.4) == nil)
        #expect(pull.scroll(delta: -12, isAtTop: true, isOpen: true, phase: .began, momentum: false, time: 0.5) == false)
    }

    @Test func isolatedWheelNotchesDoNotAccumulate() {
        var pull = ContactSheetFolderPull()
        #expect(pull.scroll(delta: 40, isAtTop: true, isOpen: false, phase: [], momentum: false, time: 1) == nil)
        #expect(pull.scroll(delta: 40, isAtTop: true, isOpen: false, phase: [], momentum: false, time: 2) == nil)
        #expect(pull.scroll(delta: 40, isAtTop: true, isOpen: false, phase: [], momentum: false, time: 2.1) == true)
    }

    @Test func aRevealingTrackpadGestureCannotImmediatelyCloseItsOwnDrawer() {
        var pull = ContactSheetFolderPull()
        #expect(pull.scroll(delta: 80, isAtTop: true, isOpen: false, phase: .began, momentum: false, time: 0) == true)
        #expect(pull.scroll(delta: -12, isAtTop: true, isOpen: true, phase: .changed, momentum: false, time: 0.1) == nil)
        #expect(pull.scroll(delta: 0, isAtTop: true, isOpen: true, phase: .ended, momentum: false, time: 0.2) == nil)
        #expect(pull.scroll(delta: -12, isAtTop: true, isOpen: true, phase: .began, momentum: false, time: 0.3) == false)
    }

    @Test func externalDrawerChangesResetPullStateWithoutManualSync() {
        var pull = ContactSheetFolderPull()
        #expect(pull.scroll(delta: 80, isAtTop: true, isOpen: false, phase: .began, momentum: false, time: 0) == true)
        // Closed externally (e.g. Escape or Close button) before the gesture finishes.
        #expect(pull.scroll(delta: 40, isAtTop: true, isOpen: false, phase: .changed, momentum: false, time: 0.05) == nil)
        #expect(pull.scroll(delta: 40, isAtTop: true, isOpen: false, phase: .changed, momentum: false, time: 0.1) == true)
        // Opened externally (e.g. Accessibility) while closed: downward wheel closes immediately.
        var fromClosed = ContactSheetFolderPull()
        #expect(fromClosed.scroll(delta: 40, isAtTop: true, isOpen: false, phase: [], momentum: false, time: 0) == nil)
        #expect(fromClosed.scroll(delta: -12, isAtTop: true, isOpen: true, phase: [], momentum: false, time: 0.1) == false)
    }
}
