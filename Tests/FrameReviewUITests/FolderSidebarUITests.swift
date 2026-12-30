import XCTest

@MainActor
final class FolderSidebarUITests: XCTestCase {
    func testStarterFavoriteAccessAndChildChoice() async throws {
        let fixture = try ReviewUIFixture(folderName: "Shoot")
        defer { fixture.stop() }
        let home = fixture.root.deletingLastPathComponent()
        let delivery = "Delivery-\(UUID().uuidString.prefix(6))"
        let assignment = "Assignment-\(UUID().uuidString.prefix(6))"
        for path in ["Desktop/\(delivery)", "Documents/\(assignment)"] {
            try FileManager.default.createDirectory(at: home.appending(path: path), withIntermediateDirectories: true)
        }
        let app = fixture.app
        app.launchEnvironment["FRAME_REVIEW_UI_FAVORITES_HOME"] = home.path
        app.launchEnvironment["SLUG_UI_RELAUNCH"] = "YES"
        try await fixture.start(openPreview: false, selectFirstPhoto: false)
        let contact = app.windows["review"]
        let sidebar = contact.outlines["folderSidebar"]
        let panel = app.windows["open-panel"]
        let confirm = panel.buttons["OKButton"]
        func row(_ name: String) -> XCUIElement {
            sidebar.descendants(matching: .any).matching(NSPredicate(format: "label == %@ OR value ENDSWITH %@", name, "/" + name)).firstMatch
        }
        let desktop = row("Desktop")
        let documents = row("Documents")
        try await fixture.wait { desktop.exists && documents.exists }
        func disclose(_ favorite: XCUIElement) throws {
            let y = favorite.frame.midY
            let triangle = try XCTUnwrap(sidebar.disclosureTriangles.allElementsBoundByIndex.first { abs($0.frame.midY - y) < 8 })
            triangle.click()
        }
        func clickName(_ favorite: XCUIElement) {
            // The outline can combine the label and its menu into one accessibility element.
            sidebar.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0))
                .withOffset(CGVector(dx: 0, dy: favorite.frame.midY - sidebar.frame.minY)).click()
        }
        func item(_ name: String) -> XCUIElement {
            panel.descendants(matching: .any).matching(NSPredicate(format: "value == %@ OR label == %@", name, name)).firstMatch
        }

        try disclose(desktop)
        try await fixture.wait { confirm.exists && item(delivery).exists }
        XCTAssertEqual(confirm.title, "Allow Access")
        panel.buttons["CancelButton"].click()
        try await fixture.wait { !panel.exists && desktop.exists }
        XCTAssertFalse(row(delivery).exists)
        XCTAssertEqual(contact.title, "Shoot")

        try disclose(desktop)
        try await fixture.wait { confirm.exists && item(delivery).exists }
        confirm.click()
        try await fixture.wait { !panel.exists && row(delivery).exists }
        XCTAssertEqual(contact.title, "Shoot")
        try disclose(desktop)
        try await fixture.wait { !row(delivery).exists }
        try disclose(desktop)
        try await fixture.wait { row(delivery).exists && !panel.exists }
        clickName(desktop)
        try await fixture.wait { contact.title == "Desktop" && !panel.exists }

        try disclose(documents)
        let child = item(assignment)
        try await fixture.wait { child.exists && child.isHittable }
        child.click()
        try await fixture.wait { confirm.isHittable }
        confirm.click()
        try await fixture.wait { !panel.exists && contact.title == assignment }
        try await fixture.wait { row(assignment).exists && documents.exists }

        // The child is a separate location. Its grant cannot reveal the parent or its siblings.
        clickName(documents)
        try await fixture.wait { confirm.exists && item(assignment).exists }
        XCTAssertEqual(confirm.title, "Allow Access")
        panel.buttons["CancelButton"].click()
        try await fixture.wait { !panel.exists && contact.title == assignment }
        clickName(documents)
        try await fixture.wait { confirm.exists && item(assignment).exists }
        confirm.click()
        try await fixture.wait { !panel.exists && contact.title == "Documents" }

        // A fresh process gets no Finder open event or new grant. Exercise the Favorites
        // themselves, even when copies of both locations also appear under Folders.
        app.typeKey("q", modifierFlags: .command)
        try await fixture.wait { app.state == .notRunning }
        app.launchEnvironment.removeValue(forKey: "SLUG_UI_RELAUNCH")
        try fixture.launch()
        let search = app.textFields["commandPaletteSearch"].firstMatch
        try await fixture.wait { search.isHittable }
        app.typeKey(.escape, modifierFlags: [])
        try await fixture.wait { !search.exists && row("Shoot").exists }
        let folders = sidebar.buttons["folders-add-open"]
        folders.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5))
            .withOffset(CGVector(dx: -40, dy: 0)).click()
        try await fixture.wait { !row("Shoot").exists && row(delivery).exists && documents.exists }
        XCTAssertFalse(panel.exists)
        XCTAssertFalse(row(assignment).exists)

        try disclose(documents)
        try await fixture.wait { row(assignment).exists && !panel.exists }
        clickName(desktop)
        try await fixture.wait { contact.title == "Desktop" && !panel.exists }
        clickName(documents)
        try await fixture.wait { contact.title == "Documents" && !panel.exists }
    }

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
