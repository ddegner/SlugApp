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

    func testKeyboardPickerAndCatalogHandoff() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        let window = app.windows["Export"]
        app.typeKey("e", modifierFlags: .command)
        try await fixture.wait { window.exists }
        let photoshop = window.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Photoshop")).firstMatch
        let catalog = window.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Capture One")).firstMatch
        try await fixture.wait { photoshop.isSelected && catalog.exists }
        let snapshot = XCTAttachment(screenshot: window.screenshot())
        snapshot.name = "Destinations"
        snapshot.lifetime = .keepAlways
        add(snapshot)
        app.typeKey(.downArrow, modifierFlags: [])
        try await fixture.wait { catalog.isSelected }
        app.typeKey(.upArrow, modifierFlags: [])
        try await fixture.wait { photoshop.isSelected }
        app.typeKey(.escape, modifierFlags: [])
        try await fixture.wait { !window.exists }
        app.typeKey("e", modifierFlags: [.command, .shift])
        try await fixture.wait { window.exists && catalog.isSelected }
        app.typeKey("e", modifierFlags: .command)
        try await fixture.wait { photoshop.isSelected }
        app.typeKey("e", modifierFlags: [.command, .shift])
        try await fixture.wait { catalog.isSelected }

        window.menuButtons["export-options"].click()
        app.menuItems["Move Destination Up"].click()
        try await fixture.wait { catalog.frame.minY < photoshop.frame.minY && catalog.isSelected }
        app.typeKey(.escape, modifierFlags: [])
        try await fixture.wait { !window.exists }

        app.typeKey("r", modifierFlags: [])
        try await fixture.wait { fixture.preview.exists }
        app.typeKey("e", modifierFlags: [.command, .shift])
        try await fixture.wait { window.exists && photoshop.isSelected }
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
