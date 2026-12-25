import XCTest

@MainActor
final class ExportDestinationUITests: XCTestCase {
    func testWebsiteDestinationsPresentBrowserAction() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        let window = app.windows["Export"]
        app.typeKey("e", modifierFlags: [])
        try await fixture.wait { window.exists }

        for name in ["Visura", "PhotoShelter"] {
            let destination = window.buttons.matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
            try await fixture.wait { destination.exists }
            destination.click()
            try await fixture.wait { destination.isSelected && window.buttons["Open Website"].isEnabled }
        }
    }

    func testExportOwnsApplicationSettings() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        app.typeKey(",", modifierFlags: .command)
        let layout = app.windows.descendants(matching: .any)["lightTableLayout"].firstMatch
        try await fixture.wait { layout.exists }
        XCTAssertFalse(app.buttons["Choose External Editor"].exists)
        XCTAssertFalse(app.windows.descendants(matching: .any)["externalEditorApp"].firstMatch.exists)
        app.typeKey("w", modifierFlags: .command)
        try await fixture.wait { !layout.exists }
        app.activate()
        app.descendants(matching: .any).matching(
            NSPredicate(format: "label BEGINSWITH %@", ReviewUIFixture.filename(1))).firstMatch.click()
        app.typeKey("e", modifierFlags: .command)
        let window = app.windows["Export"]
        try await fixture.wait { window.exists && window.buttons["Edit Destination"].isHittable }
        window.buttons["Edit Destination"].click()
        let name = app.textFields["exportDestinationName"].firstMatch
        try await fixture.wait { name.isHittable }
        name.click()
        name.typeKey("a", modifierFlags: .command)
        name.typeText("Editor eE")
        XCTAssertEqual(name.value as? String, "Editor eE")
        app.typeKey(.escape, modifierFlags: [])
        try await fixture.wait { !name.exists && window.exists }
        app.typeKey(.escape, modifierFlags: [])
        try await fixture.wait { !window.exists }
    }

    func testMissingFourthRowCannotExportToPreviouslySelectedDestination() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        let window = app.windows["Export"]
        let rows = window.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "export-destination-"))
        app.typeKey("e", modifierFlags: [.command, .control])
        try await fixture.wait { window.exists && rows.count == 6 }
        for count in (4...6).reversed() {
            window.buttons["Remove Destination"].click()
            try await fixture.wait { rows.count == count - 1 }
            XCTAssertFalse(app.buttons["Remove"].firstMatch.exists)
            app.typeKey("z", modifierFlags: .command)
            try await fixture.wait { rows.count == count && rows.element(boundBy: 3).isSelected }
            app.typeKey("z", modifierFlags: [.command, .shift])
            try await fixture.wait { rows.count == count - 1 }
        }
        app.typeKey("e", modifierFlags: .shift)
        try await fixture.wait { rows.element(boundBy: 0).isSelected }
        app.typeKey("e", modifierFlags: [.command, .control])
        try await fixture.wait { !rows.element(boundBy: 0).isSelected && !window.buttons["Export"].isEnabled }
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(window.exists)
        XCTAssertFalse(app.buttons["Create Catalog"].exists)
    }

    func testFourShortcutsSelectRowsInReviewAndOpenExport() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        let window = app.windows["Export"]
        let application = window.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND (label CONTAINS %@ OR label CONTAINS %@)",
            "export-destination-", "Photoshop", "Choose Application"
        )).firstMatch
        func row(_ name: String) -> XCUIElement {
            window.buttons.matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
        }
        let catalog = row("Capture One")
        let sftp = row("SFTP")
        let wordpress = row("WordPress")
        func select(_ flags: XCUIElement.KeyModifierFlags, _ destination: XCUIElement) async throws {
            app.typeKey("e", modifierFlags: flags)
            try await fixture.wait { window.exists && destination.isSelected }
            XCTAssertFalse(app.buttons["Create Catalog"].exists)
        }
        func close() async throws {
            app.typeKey(.escape, modifierFlags: [])
            try await fixture.wait { !window.exists }
        }
        func openPicker() async throws {
            app.typeKey("e", modifierFlags: [])
            try await fixture.wait { window.exists && window.buttons["Export"].exists }
            XCTAssertFalse(window.buttons["Export"].isEnabled)
            let rows = window.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "export-destination-"))
            XCTAssertFalse(rows.allElementsBoundByIndex.contains { $0.isSelected })
            app.typeKey(.return, modifierFlags: [])
            XCTAssertTrue(window.exists)
            XCTAssertFalse(app.buttons["Create Catalog"].exists)
        }
        try await openPicker()
        app.typeKey(.downArrow, modifierFlags: [])
        try await fixture.wait { catalog.isSelected }
        app.typeKey(.downArrow, modifierFlags: [])
        try await fixture.wait { application.isSelected }
        app.typeKey(.upArrow, modifierFlags: [])
        try await fixture.wait { catalog.isSelected }
        try await select(.command, application)
        try await select([.command, .shift], sftp)
        try await select([.command, .control], wordpress)
        try await select(.shift, catalog)
        let snapshot = XCTAttachment(screenshot: window.screenshot())
        snapshot.name = "Destinations"
        snapshot.lifetime = .keepAlways
        add(snapshot)
        try await close()
        try await select([.command, .shift], sftp)
        try await close()
        try await select([.command, .control], wordpress)
        try await close()
        try await select(.command, application)

        window.menuButtons["export-options"].click()
        app.menuItems["Move Destination Up"].click()
        try await fixture.wait { application.frame.minY < catalog.frame.minY && application.isSelected }
        try await select(.command, catalog)
        try await close()
        app.typeKey("r", modifierFlags: [])
        try await fixture.wait { fixture.preview.exists }
        try await openPicker()
        try await close()
        try await select(.shift, application)
        try await close()
        try await select(.command, catalog)
        app.typeKey(.return, modifierFlags: [])
        try await fixture.wait { !window.exists && app.buttons["Create Catalog"].exists }
        app.typeKey(.escape, modifierFlags: [])
        try await fixture.wait { !app.buttons["Create Catalog"].exists }
    }
}
