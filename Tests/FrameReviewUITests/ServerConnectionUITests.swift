import AppKit
import XCTest

@MainActor
final class ServerConnectionUITests: XCTestCase {
    func testPastedInvitationShowsThePinnedAddressAndCanReturnToManualEntry() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        let app = fixture.app
        let clipboard = NSPasteboard(name: .init("SlugServerInvitation-" + UUID().uuidString))
        defer { clipboard.releaseGlobally() }
        app.launchEnvironment["FRAME_REVIEW_UI_PASTEBOARD"] = clipboard.name.rawValue
        let key = Data([0,0,0,11] + Array("ssh-ed25519".utf8) + [0,0,0,32] + [UInt8](repeating: 7, count: 32))
            .base64EncodedString()
        let line = "slug-server-v1 2001:db8::42 2222 editor ssh-ed25519 \(key) \(UUID().uuidString):42"
        clipboard.clearContents()
        XCTAssertTrue(clipboard.setString(line, forType: .string))
        try await fixture.start(openPreview: false)
        app.buttons["folders-add-remote"].click()
        let create = app.buttons["Create Client Key"]
        try await fixture.wait { create.exists && !create.isEnabled }
        app.buttons["Paste Server Details"].click()
        try await fixture.wait { create.isEnabled && app.buttons["Enter Manually"].exists }
        XCTAssertTrue(app.staticTexts["2001:db8::42"].firstMatch.exists)
        XCTAssertTrue(app.staticTexts["2222"].firstMatch.exists)
        XCTAssertTrue(app.staticTexts["editor"].firstMatch.exists)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "value CONTAINS %@", "SHA256:")).firstMatch.exists)
        app.buttons["Enter Manually"].click()
        try await fixture.wait { !create.isEnabled && !app.buttons["Enter Manually"].exists }
        app.buttons["Cancel"].click()
        try await fixture.wait { fixture.gridPhoto(1).exists }
    }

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
