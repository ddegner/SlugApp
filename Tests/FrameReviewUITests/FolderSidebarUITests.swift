import XCTest

@MainActor
final class FolderSidebarUITests: XCTestCase {
    func testSectionTitlesToggleAndReorderWithoutOpeningAFolder() async throws {
        let fixture = try ReviewUIFixture(folderName: "Shoot")
        defer { fixture.stop() }
        try await fixture.start(openPreview: false, selectFirstPhoto: false)
        let contact = fixture.app.windows["review"]
        let sidebar = contact.outlines["folderSidebar"]
        let shoot = sidebar.buttons["Shoot"]
        let folders = sidebar.buttons["folders-add-open"]
        let favorites = sidebar.buttons["folders-add-favorites"]
        try await fixture.wait { shoot.exists && folders.isHittable && favorites.isHittable }

        // The title's drag surface ends just before the + button.
        func title(beside button: XCUIElement) -> XCUICoordinate {
            button.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5))
                .withOffset(CGVector(dx: -40, dy: 0))
        }

        title(beside: folders).click()
        try await fixture.wait { !shoot.exists }
        title(beside: folders).click()
        try await fixture.wait { shoot.isHittable }
        XCTAssertLessThan(folders.frame.midY, favorites.frame.midY)
        title(beside: favorites).click(forDuration: 0.25, thenDragTo: title(beside: folders))
        try await fixture.wait { favorites.frame.midY < folders.frame.midY }
        XCTAssertEqual(contact.title, "Shoot")
        XCTAssertTrue(fixture.gridPhoto(1).exists)
        XCTAssertFalse(fixture.app.windows["open-panel"].exists)
    }
}
