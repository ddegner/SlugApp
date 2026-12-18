import XCTest

@MainActor
final class ExportDestinationUITests: XCTestCase {
    func testWebsiteDestinationsPresentBrowserAction() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        let window = app.windows["Export"]
        app.typeKey("e", modifierFlags: .command)
        try await fixture.wait { window.exists }

        for name in ["Visura", "PhotoShelter"] {
            let destination = window.buttons.matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
            try await fixture.wait { destination.exists }
            destination.click()
            try await fixture.wait { destination.isSelected && window.buttons["Open Website"].isEnabled }
        }
    }

    func testSettingsEditorSheetCanBeCancelledAndReopened() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        app.typeKey(",", modifierFlags: .command)
        let settings = app.windows.containing(.button, identifier: "Choose External Editor").firstMatch
        let choose = settings.buttons["Choose External Editor"]
        try await fixture.wait { choose.isHittable }
        for _ in 0..<2 {
            choose.click()
            try await fixture.wait { settings.sheets.firstMatch.exists && app.buttons["Choose Editor"].firstMatch.exists }
            app.typeKey(.escape, modifierFlags: [])
            try await fixture.wait { !settings.sheets.firstMatch.exists && choose.isEnabled }
        }
    }

    func testKeyboardPickerAndCatalogHandoff() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        app.typeKey("e", modifierFlags: [])
        let openPhotos = app.buttons["Open Photos"].firstMatch
        try await fixture.wait { openPhotos.exists }
        app.typeKey(.escape, modifierFlags: [])
        try await fixture.wait { !openPhotos.exists }

        let window = app.windows["Export"]
        app.typeKey("e", modifierFlags: .command)
        try await fixture.wait { window.exists }
        let application = window.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND (label CONTAINS %@ OR label CONTAINS %@)",
            "export-destination-", "Photoshop", "Choose Application"
        )).firstMatch
        let catalog = window.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Capture One")).firstMatch
        try await fixture.wait { application.isSelected && catalog.exists }
        let snapshot = XCTAttachment(screenshot: window.screenshot())
        snapshot.name = "Destinations"
        snapshot.lifetime = .keepAlways
        add(snapshot)
        app.typeKey(.downArrow, modifierFlags: [])
        try await fixture.wait { catalog.isSelected }
        app.typeKey(.upArrow, modifierFlags: [])
        try await fixture.wait { application.isSelected }
        app.typeKey(.escape, modifierFlags: [])
        try await fixture.wait { !window.exists }
        app.typeKey("e", modifierFlags: [.command, .shift])
        try await fixture.wait { window.exists && catalog.isSelected }
        app.typeKey("e", modifierFlags: .command)
        try await fixture.wait { application.isSelected }
        app.typeKey("e", modifierFlags: [.command, .shift])
        try await fixture.wait { catalog.isSelected }

        window.menuButtons["export-options"].click()
        app.menuItems["Move Destination Up"].click()
        try await fixture.wait { catalog.frame.minY < application.frame.minY && catalog.isSelected }
        app.typeKey(.escape, modifierFlags: [])
        try await fixture.wait { !window.exists }

        app.typeKey("r", modifierFlags: [])
        try await fixture.wait { fixture.preview.exists }
        app.typeKey("e", modifierFlags: [.command, .shift])
        try await fixture.wait { window.exists && application.isSelected }
        app.typeKey(.escape, modifierFlags: [])
        try await fixture.wait { !window.exists }
        app.typeKey("e", modifierFlags: .command)
        try await fixture.wait { window.exists && catalog.isSelected }
        app.typeKey(.return, modifierFlags: [])
        try await fixture.wait { !window.exists && app.buttons["Create Catalog"].exists }
        app.typeKey(.escape, modifierFlags: [])
        try await fixture.wait { !app.buttons["Create Catalog"].exists }
    }
}
