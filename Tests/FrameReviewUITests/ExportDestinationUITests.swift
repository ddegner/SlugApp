import XCTest

@MainActor
final class ExportDestinationUITests: XCTestCase {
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
        try await fixture.wait { photoshop.exists && catalog.exists }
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
        app.typeKey("e", modifierFlags: .command)
        try await fixture.wait { window.exists && photoshop.isSelected }
        app.typeKey(.downArrow, modifierFlags: [])
        try await fixture.wait { catalog.isSelected }
        app.typeKey(.return, modifierFlags: [])
        try await fixture.wait { !window.exists && app.buttons["Create Catalog"].exists }
        app.typeKey(.escape, modifierFlags: [])
        try await fixture.wait { !app.buttons["Create Catalog"].exists }
    }
}
