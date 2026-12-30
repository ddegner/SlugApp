import AppKit
import XCTest

@MainActor
final class SettingsWindowUITests: XCTestCase {
    func testReopenLastFolderAppliesOnlyOnTheNextLaunch() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        let app = fixture.app
        app.launchEnvironment.removeValue(forKey: "FRAME_REVIEW_UI_SIDECAR")
        app.launchEnvironment["SLUG_UI_RELAUNCH"] = "YES"
        try await fixture.start(openPreview: false, selectFirstPhoto: false)

        let row = app.groups.containing(NSPredicate(format: "value == %@", "Reopen the last folder on launch"))
        let toggle = row.children(matching: .switch).firstMatch
        let search = app.textFields["commandPaletteSearch"].firstMatch
        let photo = fixture.gridPhoto(1)
        for enable in [true, false] {
            app.typeKey(",", modifierFlags: .command)
            try await fixture.wait { toggle.isHittable }
            XCTAssertEqual(toggle.value as? Int, enable ? 0 : 1)
            toggle.click()
            try await fixture.wait { toggle.value as? Int == (enable ? 1 : 0) }
            app.typeKey("w", modifierFlags: .command)
            try await fixture.wait { !toggle.exists && photo.exists }
            app.typeKey("q", modifierFlags: .command)
            try await fixture.wait { app.state == .notRunning }

            if !enable { app.launchEnvironment.removeValue(forKey: "SLUG_UI_RELAUNCH") }
            try fixture.launch()
            try await fixture.wait { search.isHittable }
            app.typeKey(.escape, modifierFlags: [])
            try await fixture.wait { !search.exists }
            if enable {
                try await fixture.wait { photo.exists }
            } else {
                XCTAssertFalse(app.scrollViews["contact-sheet-scroll"].exists)
                XCTAssertFalse(app.buttons["Reconnect Current Folder"].exists)
            }
        }
    }

    func testEscapeDismissesTheFieldEditorBeforeSettings() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false, selectFirstPhoto: false)
        let app = fixture.app
        app.typeKey(",", modifierFlags: .command)
        let window = app.windows.containing(.button, identifier: "Keyboard Shortcuts").firstMatch
        let creator = window.toolbars.buttons["Creator Details"].firstMatch
        try await fixture.wait { creator.isHittable }
        creator.click()
        let edit = window.buttons["Edit Fields…"]
        try await fixture.wait { edit.isHittable }
        let credit = window.textFields["Credit"]
        let save = window.buttons["Save Details"]
        credit.click()
        credit.typeText("Studio")
        try await fixture.wait { save.isEnabled }
        edit.click()
        let sheet = window.sheets.firstMatch
        try await fixture.wait { sheet.buttons["Cancel"].isHittable }
        app.typeKey(.escape, modifierFlags: [])
        try await fixture.wait { !sheet.exists && edit.isHittable }
        XCTAssertEqual(credit.value as? String, "Studio")
        credit.click()
        app.typeKey("a", modifierFlags: .command)
        app.typeKey(.delete, modifierFlags: [])
        try await fixture.wait { !save.isEnabled }
        app.typeKey(.escape, modifierFlags: [])
        try await fixture.wait { !window.exists }
    }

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
        try await fixture.start(openPreview: false, selectFirstPhoto: false)
        app.typeKey(",", modifierFlags: .command)
        let window = app.windows.containing(.button, identifier: "Keyboard Shortcuts").firstMatch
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
            let tab = window.toolbars.buttons[name].firstMatch
            try await fixture.wait { tab.exists && tab.isHittable }
            tab.click()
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
                let heading = window.staticTexts["Default Fields"]
                let credit = window.textFields["Credit"]
                try await fixture.wait { credit.isHittable && country.isHittable && heading.exists }
                XCTAssertEqual(credit.label, "Credit")
                XCTAssertEqual(window.checkBoxes.count, 0)
                XCTAssertEqual(window.staticTexts["Credit"].frame.minX, credit.frame.minX, accuracy: 2)
                XCTAssertGreaterThan(window.textFields["Copyright"].frame.height, credit.frame.height)
                XCTAssertEqual(control.frame.midY, heading.frame.midY, accuracy: 2)
                XCTAssertGreaterThan(control.frame.midX, window.frame.maxX - 60)
                XCTAssertLessThan(control.frame.maxY, credit.frame.minY)
                XCTAssertTrue(window.buttons["Save Details"].isHittable)
                XCTAssertLessThan(country.frame.maxY, window.buttons["Save Details"].frame.minY)
                control.click()
                let sheet = window.sheets.firstMatch
                try await fixture.wait { sheet.staticTexts["Shown"].exists && sheet.buttons["Cancel"].isHittable }
                sheet.buttons["Cancel"].click()
                try await fixture.wait { !sheet.exists && control.isHittable }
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
        let tab = app.windows.toolbars.buttons["Location Data"].firstMatch
        try await fixture.wait { tab.isHittable }
        tab.click()
        let gps = app.switches["locationGPS"]
        let online = app.descendants(matching: .any)["locationOnline"].firstMatch
        let countries = app.buttons["locationCountries"]
        try await fixture.wait { gps.isHittable && countries.isHittable && online.isHittable && online.isEnabled }
        XCTAssertEqual(gps.value as? Int, 1)
        XCTAssertTrue(app.staticTexts["Fill missing place names from photo GPS on ingest"].exists)
        XCTAssertEqual(online.value as? Int, 0)
        countries.click()
        let file = app.buttons["Import File…"]
        try await fixture.wait { file.isHittable && app.buttons["From Download Link…"].isHittable }
        let picker = app.popUpButtons["locationCountry"]
        let install = app.buttons["locationInstallCountry"]
        XCTAssertTrue(app.buttons["locationUseMac"].isHittable)
        XCTAssertTrue(picker.isHittable)
        let placeholder = picker.value as? String
        picker.click()
        app.typeKey(.downArrow, modifierFlags: [])
        app.typeKey(.return, modifierFlags: [])
        try await fixture.wait { install.isHittable && install.isEnabled }
        XCTAssertNotEqual(picker.value as? String, placeholder)
        XCTAssertTrue(app.staticTexts["City boundaries can take several hundred MB to download."].exists)
        let image = XCTAttachment(screenshot: app.windows.containing(.any, identifier: "locationCountry").firstMatch.screenshot())
        image.name = "Overture country selection"
        image.lifetime = .keepAlways
        add(image)
        app.buttons["Done"].click()
        try await fixture.wait { !file.exists && online.isHittable }
        online.click()
        let key = app.secureTextFields["locationAPIKey"]
        let enable = app.buttons["Enable"]
        try await fixture.wait { key.isHittable && enable.exists }
        XCTAssertEqual(key.label, "Geoapify API key for reverse geocoding")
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
