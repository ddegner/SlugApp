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
        XCTAssertEqual(order.value as? String, "XMP Sidecar → Developed Image → RAW (Default)")
        XCTAssertTrue(checked(sidecar) && checked(developed) && !checked(raw))

        order.click()
        let developedFirst = app.menuItems["Developed Image → RAW → XMP Sidecar"]
        try await fixture.wait { developedFirst.exists }
        developedFirst.click()
        try await fixture.wait { order.value as? String == "Developed Image → RAW → XMP Sidecar" }
        XCTAssertTrue(checked(sidecar) && checked(developed) && !checked(raw))

        raw.click()
        sidecar.click()
        developed.click()
        try await fixture.wait { checked(raw) && !checked(sidecar) && !checked(developed) && !raw.isEnabled }
        XCTAssertEqual(order.value as? String, "Developed Image → RAW → XMP Sidecar")
    }
}
