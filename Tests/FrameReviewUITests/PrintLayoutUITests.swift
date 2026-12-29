import CoreGraphics
import XCTest

@MainActor
final class PrintLayoutUITests: XCTestCase {
    func testCloseRenderedLayoutAndReopenWithOneDifferentPhoto() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        app.typeKey(.rightArrow, modifierFlags: .shift)
        let window = try await openPrint(in: fixture)
        try await fixture.wait { window.staticTexts["Page 1 of 2"].exists && window.buttons["Print…"].isEnabled }
        app.typeKey("w", modifierFlags: .command)

        let filename = ReviewUIFixture.filename(3)
        let third = fixture.gridPhoto(named: filename)
        try await fixture.wait { !window.exists && third.isHittable }
        try await fixture.selectOnly(third)
        let reopened = try await openPrint(in: fixture)
        let photo = reopened.descendants(matching: .any).matching(NSPredicate(format: "label ENDSWITH %@", filename)).firstMatch
        try await fixture.wait { photo.exists && reopened.buttons["Print…"].isEnabled }
        XCTAssertFalse(reopened.staticTexts["Print Page Number"].exists)
        app.typeKey("w", modifierFlags: .command)
        try await fixture.wait { !reopened.exists && third.isHittable }
    }

    func testSelectionAndPageTypeSettingsSurviveNativePrintCancellation() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        app.typeKey("a", modifierFlags: .command)
        let window = try await openPrint(in: fixture)
        try await fixture.wait { window.buttons["Print…"].isEnabled }
        chooseType("Contact Sheet", in: window)
        let grid = control("Print Grid", in: window)
        try await fixture.wait { grid.isHittable }
        grid.click()
        app.menuItems["1 × 2"].click()
        try await fixture.wait { window.staticTexts["Page 1 of 16"].exists }
        window.buttons["Next Page"].click()
        try await fixture.wait { window.staticTexts["Page 2 of 16"].exists }

        chooseType("Strip", in: window)
        let border = window.textFields["Print Border"]
        try await fixture.wait { border.isHittable }
        border.click()
        app.typeKey("a", modifierFlags: .command)
        border.typeText("5")
        border.typeKey(.upArrow, modifierFlags: [])
        try await fixture.wait { border.value as? String == "6" }
        chooseType("Contact Sheet", in: window)
        try await fixture.wait { window.staticTexts["Page 1 of 16"].exists }
        chooseType("Strip", in: window)
        try await fixture.wait { border.value as? String == "6" }

        let printButton = window.buttons["Print…"]
        try await fixture.wait { printButton.isEnabled }
        app.typeKey("p", modifierFlags: .command)
        let cancel = window.sheets.buttons["Cancel"].firstMatch
        try await fixture.wait { cancel.isHittable }
        cancel.click()
        try await fixture.wait { printButton.isEnabled && border.value as? String == "6" }
        XCTAssertFalse(window.staticTexts["32 photos"].exists)
    }

    func testQuitWithPrintSettingsOpenCanStayOrExitWithoutPrinting() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        let window = try await openPrint(in: fixture)
        let printButton = window.buttons["Print…"]
        try await fixture.wait { printButton.isEnabled }
        printButton.click()
        let cancel = window.sheets.buttons["Cancel"].firstMatch
        try await fixture.wait { cancel.isHittable }
        app.typeKey("q", modifierFlags: .command)
        let keepWorking = app.buttons["Keep Working"].firstMatch
        try await fixture.wait { keepWorking.isHittable }
        keepWorking.click()
        try await fixture.wait { cancel.isHittable }
        app.typeKey("q", modifierFlags: .command)
        let stop = app.buttons["Stop and Quit"].firstMatch
        try await fixture.wait { stop.isHittable }
        stop.click()
        try await fixture.wait { app.state == .notRunning }
    }

    func testNativePDFMenuSavesTheApprovedContinuousRollAndClosesLayout() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let filename = "Slug-Proof-\(UUID())"
        let destination = fixture.root.appending(path: "Child", directoryHint: .isDirectory)
        let file = destination.appending(path: "\(filename).pdf")
        defer { try? FileManager.default.removeItem(at: file) }
        let app = fixture.app
        let window = try await openPrint(in: fixture)
        chooseType("Strip", in: window)
        let format = control("Print Format", in: window)
        try await fixture.wait { format.isHittable }
        format.click()
        app.menuItems["Any Printer"].click()
        let paper = control("Print Paper", in: window)
        try await fixture.wait { paper.isHittable }
        paper.click()
        app.menuItems["110 mm Roll"].click()
        let zoom = control("Print Preview Zoom", in: window)
        try await fixture.wait { zoom.value as? String == "Fit All" }
        let printButton = window.buttons["Print…"]
        try await fixture.wait { printButton.isEnabled }
        printButton.click()
        let panel = window.sheets.firstMatch
        try await fixture.wait { panel.exists }
        let pdfButton = panel.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "PDF")).firstMatch
        try await fixture.wait { pdfButton.isHittable }
        pdfButton.click()
        let saveAsPDF = app.menuItems.matching(NSPredicate(format: "label BEGINSWITH[c] %@", "Save as PDF")).firstMatch
        if saveAsPDF.exists { saveAsPDF.click() }
        let saveName = app.textFields.matching(NSPredicate(
            format: "label BEGINSWITH[c] %@ OR identifier == %@", "Save As", "saveAsNameTextField"
        )).firstMatch
        guard saveName.waitForExistence(timeout: 5) else {
            XCTFail("The native PDF Save dialog did not open.")
            return
        }
        saveName.click()
        app.typeKey("a", modifierFlags: .command)
        saveName.typeText(filename)
        app.typeKey("g", modifierFlags: [.command, .shift])
        app.typeText(destination.path)
        app.typeKey(.return, modifierFlags: [])
        XCTAssertEqual(saveName.value as? String, filename)
        app.sheets["save-panel"].buttons["OKButton"].click()

        try await fixture.wait(timeout: .seconds(15)) { FileManager.default.fileExists(atPath: file.path) && !window.exists }
        let pdf = try XCTUnwrap(CGPDFDocument(file as CFURL), "The native Save action didn’t create the requested PDF.")
        let box = try XCTUnwrap(pdf.page(at: 1)).getBoxRect(.mediaBox)
        XCTAssertEqual(box.width, 110 * 72 / 25.4, accuracy: 0.2)
        XCTAssertEqual(box.height, (100 * 4 / CGFloat(3) + 10) * 72 / 25.4, accuracy: 0.2)

        let filename2 = ReviewUIFixture.filename(2)
        let second = fixture.gridPhoto(named: filename2)
        try await fixture.wait { second.isHittable }
        try await fixture.selectOnly(second)
        let reopened = try await openPrint(in: fixture)
        let photo = reopened.descendants(matching: .any).matching(NSPredicate(format: "label ENDSWITH %@", filename2)).firstMatch
        try await fixture.wait { photo.exists && reopened.buttons["Print…"].isEnabled }
    }

    private func openPrint(in fixture: ReviewUIFixture) async throws -> XCUIElement {
        fixture.app.typeKey("p", modifierFlags: .command)
        let window = fixture.app.windows["Print Layout"]
        try await fixture.wait { window.exists }
        return window
    }

    private func chooseType(_ title: String, in window: XCUIElement) {
        let radio = window.radioButtons[title]
        if radio.exists { radio.click() }
        else { window.buttons[title].click() }
    }

    private func control(_ identifier: String, in window: XCUIElement) -> XCUIElement {
        window.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }
}
