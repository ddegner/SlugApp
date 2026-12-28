import XCTest

@MainActor
final class MetadataSettingsUITests: XCTestCase {
    func testMetadataReadOrderAndSaveDestinationsAreIndependent() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        fixture.app.launchEnvironment.removeValue(forKey: "FRAME_REVIEW_UI_SIDECAR")
        try await fixture.start(openPreview: false)
        let app = fixture.app
        app.typeKey(",", modifierFlags: .command)
        let tab = app.windows.descendants(matching: .any)["Metadata"].firstMatch
        try await fixture.wait { tab.exists && tab.isHittable }
        tab.click()

        let order = app.windows.descendants(matching: .any)["metadataReadOrder"].firstMatch
        let sidecar = app.checkBoxes["metadataWriteXMPSidecar"]
        let raw = app.checkBoxes["metadataEmbedRAW"]
        let developed = app.checkBoxes["metadataEmbedDevelopedImage"]
        try await fixture.wait { order.exists && sidecar.exists && raw.exists && developed.exists }
        func checked(_ box: XCUIElement) -> Bool { String(describing: box.value ?? "") == "1" }
        XCTAssertEqual(order.value as? String, "Sidecar → Developed → RAW (Default)")
        XCTAssertTrue(checked(sidecar) && checked(developed) && !checked(raw))
        XCTAssertEqual([raw.label, developed.label, sidecar.label], ["RAW", "Developed", "Sidecar"])
        XCTAssertLessThan(raw.frame.midY, developed.frame.midY)
        XCTAssertLessThan(developed.frame.midY, sidecar.frame.midY)
        let warnings = app.staticTexts.matching(identifier: "metadataSettingsWarning")
        XCTAssertEqual(warnings.count, 0)
        sidecar.click()
        let align = app.buttons["metadataReadSavedFirst"]
        try await fixture.wait { warnings.count == 1 && align.isHittable }
        XCTAssertTrue(warnings.firstMatch.label.contains("Untagged") || (warnings.firstMatch.value as? String)?.contains("Untagged") == true)
        XCTAssertEqual(order.value as? String, "Sidecar → Developed → RAW (Default)")
        align.click()
        try await fixture.wait { order.value as? String == "Developed → Sidecar → RAW" }
        XCTAssertTrue(!checked(sidecar) && checked(developed) && !checked(raw))
        sidecar.click()
        try await fixture.wait { warnings.count == 0 }

        order.click()
        let developedFirst = app.menuItems["Developed → RAW → Sidecar"]
        try await fixture.wait { developedFirst.exists }
        developedFirst.click()
        try await fixture.wait { order.value as? String == "Developed → RAW → Sidecar" }
        XCTAssertTrue(checked(sidecar) && checked(developed) && !checked(raw))

        raw.click()
        sidecar.click()
        developed.click()
        try await fixture.wait { checked(raw) && !checked(sidecar) && !checked(developed) && !raw.isEnabled }
        XCTAssertEqual(order.value as? String, "Developed → RAW → Sidecar")
    }
}
