import AppKit
import XCTest

@MainActor
final class SettingsWindowUITests: XCTestCase {
    func testSwitchingPanesKeepsWindowWidthAndShowsControls() async throws {
        try await checkPanes(appearance: .aqua)
        try await checkPanes(appearance: .darkAqua)
    }

    private func checkPanes(appearance: NSAppearance.Name) async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        let app = fixture.app
        app.launchEnvironment.removeValue(forKey: "FRAME_REVIEW_UI_SIDECAR")
        app.launchEnvironment["FRAME_REVIEW_UI_APPEARANCE"] = appearance.rawValue
        try await fixture.start(openPreview: false)
        app.typeKey(",", modifierFlags: .command)
        let window = app.windows.containing(.any, identifier: "Keyboard Shortcuts").firstMatch
        try await fixture.wait { window.exists }
        let width = window.frame.width
        let panes = [
            ("Review", window.descendants(matching: .any)["lightTableLayout"].firstMatch),
            ("Metadata", window.checkBoxes["metadataEmbedRAW"]),
            ("Location Data", window.buttons["locationCountries"]),
            ("Creator Details", window.buttons["Edit Fields…"]),
            ("Keyboard Shortcuts", window.textFields["Search keyboard shortcuts"])
        ]

        for (name, control) in panes {
            let tab = window.descendants(matching: .any)[name].firstMatch
            try await fixture.wait { tab.exists && tab.isHittable }
            if name != "Review" { tab.click() }
            try await fixture.wait { control.exists && control.isHittable }
            XCTAssertEqual(window.frame.width, width, name)
            if name == "Location Data" {
                let state = window.staticTexts["Massachusetts, USA"]
                let city = window.staticTexts["Cambridge, Massachusetts, USA"]
                let online = window.staticTexts["If no city matches offline"]
                try await fixture.wait { state.isHittable && city.isHittable && online.isHittable }
                XCTAssertLessThan(state.frame.maxY, city.frame.minY)
                XCTAssertLessThan(city.frame.maxY, online.frame.minY)
                XCTAssertEqual(state.frame.minX, city.frame.minX, accuracy: 1)
                XCTAssertEqual(city.frame.minX, online.frame.minX, accuracy: 1)
                XCTAssertFalse(window.staticTexts["With these settings"].exists)
                XCTAssertFalse(window.buttons["Import File…"].exists)
                XCTAssertFalse(window.secureTextFields["locationAPIKey"].exists)
            }
            if name == "Creator Details" {
                let country = window.textFields["Country"]
                try await fixture.wait { country.exists && country.isHittable }
                XCTAssertEqual(window.textFields["Credit"].label, "Credit")
                XCTAssertLessThan(country.frame.maxY, control.frame.minY)
            }
            let image = XCTAttachment(screenshot: window.screenshot())
            image.name = "\(appearance == .aqua ? "Light" : "Dark")-\(name)"
            image.lifetime = .keepAlways
            add(image)
        }
    }

    func testLocationSetupIsOptionalAndCancelLeavesOnlineLookupOff() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        let app = fixture.app
        try await fixture.start(openPreview: false)
        app.typeKey(",", modifierFlags: .command)
        let tab = app.windows.descendants(matching: .any)["Location Data"].firstMatch
        try await fixture.wait { tab.isHittable }
        tab.click()
        let gps = app.switches["locationGPS"]
        let online = app.switches["locationOnline"]
        let countries = app.buttons["locationCountries"]
        try await fixture.wait { gps.isHittable && countries.isHittable && online.isHittable && online.isEnabled }
        XCTAssertEqual(gps.value as? Int, 1)
        XCTAssertEqual(online.value as? Int, 0)
        countries.click()
        let file = app.buttons["Import File…"]
        try await fixture.wait { file.isHittable && app.buttons["From Download Link…"].isHittable }
        app.buttons["Done"].click()
        try await fixture.wait { !file.exists && online.isHittable }
        online.click()
        let key = app.secureTextFields["locationAPIKey"]
        let enable = app.buttons["Enable"]
        try await fixture.wait { key.isHittable && enable.exists }
        XCTAssertTrue(app.staticTexts["Send GPS coordinates to Geoapify?"].exists)
        XCTAssertFalse(enable.isEnabled)
        XCTAssertEqual(online.value as? Int, 0)
        app.buttons["Cancel"].click()
        try await fixture.wait { !key.exists && online.isEnabled }
        XCTAssertEqual(online.value as? Int, 0)
        gps.click()
        try await fixture.wait { !online.exists && !countries.exists }
        gps.click()
        try await fixture.wait { online.isHittable && countries.isHittable }
        XCTAssertEqual(online.value as? Int, 0)
        XCTAssertFalse(file.exists || key.exists)
    }
}
