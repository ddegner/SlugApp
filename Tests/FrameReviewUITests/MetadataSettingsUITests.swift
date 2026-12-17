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
        let jpeg = app.checkBoxes["metadataEmbedJPEG"]
        try await fixture.wait { order.exists && sidecar.exists && raw.exists && jpeg.exists }
        func checked(_ box: XCUIElement) -> Bool { String(describing: box.value ?? "") == "1" }
        XCTAssertEqual(order.value as? String, "XMP Sidecar → JPEG → RAW (Default)")
        XCTAssertTrue(checked(sidecar) && checked(jpeg) && !checked(raw))

        order.click()
        let jpegFirst = app.menuItems["JPEG → RAW → XMP Sidecar"]
        try await fixture.wait { jpegFirst.exists }
        jpegFirst.click()
        try await fixture.wait { order.value as? String == "JPEG → RAW → XMP Sidecar" }
        XCTAssertTrue(checked(sidecar) && checked(jpeg) && !checked(raw))

        raw.click()
        sidecar.click()
        jpeg.click()
        try await fixture.wait { checked(raw) && !checked(sidecar) && !checked(jpeg) && !raw.isEnabled }
        XCTAssertEqual(order.value as? String, "JPEG → RAW → XMP Sidecar")
    }
}
