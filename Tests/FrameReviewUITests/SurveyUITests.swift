import AppKit
import XCTest

@MainActor
final class SurveyUITests: XCTestCase {
    func testCompareTaggedPhotosInspectAndUndoUntagAll() async throws {
        let fixture = try ReviewUIFixture(portraitFirst: true)
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        for i in 0..<4 {
            if i > 0 { app.typeKey(.rightArrow, modifierFlags: []) }
            app.typeKey("t", modifierFlags: [])
        }
        app.typeKey("n", modifierFlags: [])
        let survey = app.windows["Light Table"]
        func tagCount(_ count: Int) -> Bool {
            survey.descendants(matching: .any).matching(
                NSPredicate(format: "label BEGINSWITH %@ AND label ENDSWITH %@", "Frame_", ".jpg")).count == count
        }
        let viewer = survey.scrollViews["Photo viewer"]
        try await fixture.wait {
            tagCount(4) && NSScreen.screens.contains {
                survey.frame.width == $0.frame.width && survey.frame.height == $0.frame.height - $0.safeAreaInsets.top
            }
        }
        XCTAssertFalse(survey.toolbars.firstMatch.isHittable)
        XCTAssertFalse(survey.staticTexts["4 tagged"].exists)
        XCTAssertFalse(survey.textViews["Caption"].exists)
        let photo = survey.descendants(matching: .any).matching(
            NSPredicate(format: "label == %@", ReviewUIFixture.filename(2))).firstMatch
        try await fixture.wait { photo.exists }
        let screenshot = XCTAttachment(screenshot: survey.screenshot())
        screenshot.name = "Mixed portrait and landscape Light Table"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        let moveToTrash = app.menuItems["Move to Trash"]
        photo.rightClick()
        try await fixture.wait { moveToTrash.exists && moveToTrash.isEnabled }
        app.typeKey(.escape, modifierFlags: [])
        try await fixture.wait { !moveToTrash.exists }

        XCUIElement.perform(withKeyModifiers: .control) { photo.click() }
        try await fixture.wait { moveToTrash.exists && moveToTrash.isEnabled }
        app.typeKey(.escape, modifierFlags: [])
        try await fixture.wait { !moveToTrash.exists }
        photo.doubleClick()
        try await fixture.wait { viewer.exists }
        app.typeKey(.escape, modifierFlags: [])
        try await fixture.wait { photo.exists && !viewer.exists }
        app.typeKey("=", modifierFlags: .command)
        try await fixture.wait { viewer.exists }
        app.typeKey("-", modifierFlags: .command)
        try await fixture.wait { photo.exists && !viewer.exists }
        app.typeKey("/", modifierFlags: [])
        try await fixture.wait { tagCount(3) }
        app.typeKey("u", modifierFlags: [.command, .shift])
        try await fixture.wait { tagCount(0) }
        app.typeKey("z", modifierFlags: .command)
        try await fixture.wait { tagCount(3) }
    }
}
