import XCTest

@MainActor
final class ServerConnectionUITests: XCTestCase {
    func testMissingProfileLeavesLocalPhotosUsable() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        app.menuBars.menuBarItems["File"].click()
        app.menuItems["Open Slug Server…"].click()
        try await fixture.wait { app.staticTexts["Add Server Folder"].exists }
        XCTAssertFalse(app.windows["Slug Server"].exists)
        XCTAssertFalse(app.buttons["Download Selected…"].exists)
        app.buttons["Cancel"].click()
        try await fixture.wait { app.buttons["folders-add-remote"].exists }
        app.buttons["folders-add-remote"].click()
        try await fixture.wait { app.buttons["Create Client Key"].exists }
        app.buttons["Cancel"].click()
        try await fixture.wait { fixture.gridPhoto(1).exists }
    }
}
