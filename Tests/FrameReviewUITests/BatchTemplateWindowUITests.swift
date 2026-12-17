import XCTest

@MainActor
final class BatchTemplateWindowUITests: XCTestCase {
    private func openTemplate(in app: XCUIApplication) {
        app.menuBars.menuBarItems["Metadata"].click()
        app.menuItems["Batch Template…"].click()
    }

    private func openBlankTemplate(in fixture: ReviewUIFixture) async throws {
        openTemplate(in: fixture.app)
        let picker = fixture.app.windows["batch-template"].menuButtons["Template"]
        try await fixture.wait { picker.isHittable }
        picker.click()
        fixture.app.menuItems["Blank Template"].click()
        try await fixture.wait { picker.value as? String == "Blank Template" }
    }

    private func expandCreatorDetails(in window: XCUIElement) {
        // The accessibility frame includes the heading. Click the native disclosure arrow.
        window.disclosureTriangles["Creator Details"].coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5))
            .withOffset(CGVector(dx: 26, dy: 0)).click()
    }

    func testFreelanceClientIsReadyInBatchTemplateAndIngest() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        let batch = app.windows["batch-template"]
        let ingest = app.windows["ingest"]
        let caption = "{city:UC}, {state:UC} - {iptcmonthname:UC} {day0}: ShortDescription on {iptcmonthname} {day0}, {iptcyear4} in {city}, {state}. LongDescriptionForAllPhotos. ( {credit} )"
        func verify(_ window: XCUIElement) async throws {
            try await fixture.wait { window.textFields["Caption"].exists }
            XCTAssertEqual(window.textFields["Caption"].value as? String, caption)
            XCTAssertEqual(window.textFields["Source"].value as? String, "{credit}")
            var previous: CGRect?
            for field in ["Headline", "Caption", "Keywords", "City", "State/Province", "Country", "Source", "Date Created"] {
                let check = window.checkBoxes["Apply \(field)"]
                XCTAssertEqual(String(describing: check.value ?? ""), "1", field)
                XCTAssertTrue(check.isHittable, field)
                let frame = check.frame
                if let previous {
                    XCTAssertTrue(frame.minY > previous.minY + 8 ||
                                  (abs(frame.minY - previous.minY) <= 8 && frame.minX > previous.minX), field)
                }
                previous = frame
            }
            for field in ["Credit", "Caption Writer", "Sublocation"] {
                XCTAssertFalse(window.checkBoxes["Apply \(field)"].exists, field)
            }
            XCTAssertTrue(window.disclosureTriangles["Creator Details"].isHittable)
            XCTAssertFalse(window.buttons["Edit Creator Details…"].exists)
        }

        openTemplate(in: app)
        try await verify(batch)
        XCTAssertEqual(batch.menuButtons["Template"].value as? String, "Freelance Client")
        capture(batch, "Freelance Client in Batch Template")
        batch.buttons["Close"].click()
        try await fixture.wait { !batch.exists }
        app.typeKey("g", modifierFlags: .command)
        try await verify(ingest)
        let onMount = ingest.checkBoxes["Open Ingest on card insertion"]
        XCTAssertEqual(String(describing: onMount.value ?? ""), "0")
        capture(ingest, "Freelance Client in Ingest")
        expandCreatorDetails(in: ingest)
        let credit = ingest.textFields["Credit"]
        try await fixture.wait { credit.exists && ingest.textFields["Caption Writer"].exists }
        XCTAssertFalse(ingest.sheets.firstMatch.exists)
        XCTAssertFalse(ingest.buttons["Save Details"].exists)
        credit.click()
        credit.typeText("One job")
        capture(ingest, "Creator Details in Ingest")
        ingest.buttons["Cancel"].click()
        try await fixture.wait { !ingest.exists }
        app.typeKey("g", modifierFlags: .command)
        try await fixture.wait { ingest.disclosureTriangles["Creator Details"].isHittable }
        expandCreatorDetails(in: ingest)
        try await fixture.wait { credit.exists }
        XCTAssertEqual(credit.value as? String, "")
    }

    func testFreelanceClientUsesCreatorDetailsForOneBatchOnly() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        openTemplate(in: fixture.app)
        let batch = fixture.app.windows["batch-template"]
        let disclosure = batch.disclosureTriangles["Creator Details"]
        try await fixture.wait { disclosure.isHittable }
        expandCreatorDetails(in: batch)
        let credit = batch.textFields["Credit"]
        let writer = batch.textFields["Caption Writer"]
        try await fixture.wait {
            credit.isHittable && writer.isHittable && writer.frame.maxY < batch.buttons["Apply to 1 Frame"].frame.minY - 40
        }
        XCTAssertFalse(batch.sheets.firstMatch.exists)
        XCTAssertFalse(batch.buttons["Save Details"].exists)
        credit.click()
        credit.typeText("J. Smith")
        writer.click()
        writer.typeText("JS")
        capture(batch, "Creator Details in Batch Template")
        let apply = batch.buttons["Apply to 1 Frame"]
        apply.click()
        let sidecar = fixture.root.appending(path: "Frame_000001.xmp")
        try await fixture.wait { FileManager.default.fileExists(atPath: sidecar.path) && apply.isEnabled }
        let xml = try String(contentsOf: sidecar, encoding: .utf8)
        XCTAssertTrue(xml.contains("( J. Smith )"))
        XCTAssertTrue(xml.contains("JS"))
        try await fixture.wait { disclosure.isHittable && !credit.exists }
        expandCreatorDetails(in: batch)
        try await fixture.wait { credit.exists && writer.exists }
        XCTAssertEqual(credit.value as? String, "")
        XCTAssertEqual(writer.value as? String, "")
        XCTAssertEqual(batch.menuButtons["Template"].value as? String, "Freelance Client")
    }

    func testLocationGlobeAndCheckboxInBatchTemplate() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        let window = app.windows["batch-template"]
        try await openBlankTemplate(in: fixture)
        let edit = window.buttons["Edit Metadata Fields"]
        try await fixture.wait { edit.isHittable }
        edit.click()
        window.buttons["Add Field"].firstMatch.click()
        let search = app.textFields["Search metadata fields"]
        try await fixture.wait { search.isHittable }
        search.click()
        search.typeText("City")
        app.buttons["City"].click()
        let city = window.textFields["City"]
        try await fixture.wait { city.isHittable }
        window.buttons["Finish Editing Fields"].click()
        let globe = window.checkBoxes["City from GPS"]
        let checkbox = window.checkBoxes["Apply City"]
        let apply = window.buttons["Apply to 1 Frame"]
        func checked(_ element: XCUIElement) -> Bool { String(describing: element.value ?? "") == "1" }
        try await fixture.wait { globe.isHittable && checkbox.isHittable }
        XCTAssertFalse(checked(checkbox))
        XCTAssertFalse(checked(globe))
        checkbox.click()
        try await fixture.wait { checked(globe) && checked(checkbox) && apply.isEnabled }
        checkbox.click()
        try await fixture.wait { !checked(globe) && !apply.isEnabled }
        checkbox.click()
        try await fixture.wait { checked(globe) }
        city.click()
        city.typeText("Cambridge")
        try await fixture.wait { !checked(globe) && checked(checkbox) }
        globe.click()
        try await fixture.wait { checked(globe) && city.value as? String == "" }
        capture(window, "City from GPS")
        globe.click()
        try await fixture.wait { city.value as? String == "Cambridge" && checked(checkbox) }
        city.click()
        app.typeKey("a", modifierFlags: .command)
        app.typeKey(.delete, modifierFlags: [])
        try await fixture.wait { !checked(checkbox) && !checked(globe) && !apply.isEnabled }
        window.staticTexts["City"].rightClick()
        app.menuItems["Clear"].click()
        try await fixture.wait { checked(checkbox) && !checked(globe) && apply.isEnabled }
        checkbox.click()
        try await fixture.wait { !apply.isEnabled }
        checkbox.click()
        try await fixture.wait { checked(globe) && apply.isEnabled }
        city.click()
        city.typeText("Boston")
        apply.click()
        let sidecar = fixture.root.appending(path: "Frame_000001.xmp")
        try await fixture.wait { FileManager.default.fileExists(atPath: sidecar.path) && window.buttons["Apply to 1 Frame"].isEnabled }
        XCTAssertFalse(window.staticTexts["Applied"].exists)
        let xml = try XMLDocument(contentsOf: sidecar)
        let cities = try xml.nodes(forXPath: "//*[local-name()='City'] | //@*[local-name()='City']")
        XCTAssertTrue(cities.contains { $0.stringValue == "Boston" })
        XCTAssertFalse(cities.contains { $0.stringValue == "Cambridge" })
    }

    func testSelectionFollowsContactSheetAndKeepsDraftAfterApply() async throws {
        let fixture = try ReviewUIFixture(folderName: "Boston 10K")
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        let contact = app.windows["review"]
        let window = app.windows["Batch Template"]
        let images = (1...32).map { fixture.root.appending(path: ReviewUIFixture.filename($0)) }
        let originals = try images.map { try Data(contentsOf: $0) }
        try await openBlankTemplate(in: fixture)
        let applyOne = window.buttons["Apply to 1 Frame"]
        try await fixture.wait { applyOne.exists }
        XCTAssertFalse(contact.sheets.firstMatch.exists)
        XCTAssertFalse(applyOne.isEnabled)
        let caption = window.textFields["Caption"]
        caption.click()
        let value = "A runner crosses the finish line in Boston."
        caption.typeText(value)
        try await fixture.wait { applyOne.isEnabled }
        let first = contact.descendants(matching: .any).matching(
            NSPredicate(format: "label BEGINSWITH %@", ReviewUIFixture.filename(1))).firstMatch
        first.click()
        app.typeKey("a", modifierFlags: .command)
        let applyAll = window.buttons["Apply to 32 Frames"]
        try await fixture.wait { applyAll.exists }
        openTemplate(in: app)
        try await fixture.wait { applyAll.isHittable }
        XCTAssertEqual(app.windows.matching(identifier: "batch-template").count, 1)
        XCTAssertEqual(caption.value as? String, value)
        capture(window, "Batch Template")
        applyAll.click()
        let sidecars = images.map { $0.deletingPathExtension().appendingPathExtension("xmp") }
        try await fixture.wait(timeout: .seconds(20)) {
            applyAll.isEnabled && sidecars.allSatisfy { FileManager.default.fileExists(atPath: $0.path) }
        }
        XCTAssertFalse(window.staticTexts["Applied"].exists)
        for (image, original) in zip(images, originals) {
            let sidecar = image.deletingPathExtension().appendingPathExtension("xmp")
            let document = try XMLDocument(contentsOf: sidecar)
            let nodes = try document.nodes(forXPath: "//*[local-name()='description']/*[local-name()='Alt']/*[local-name()='li']")
            XCTAssertEqual(nodes.first?.stringValue, value)
            XCTAssertEqual(try Data(contentsOf: image), original)
        }
        XCTAssertEqual(caption.value as? String, value)
        app.typeKey("w", modifierFlags: .command)
        try await fixture.wait { app.buttons["Keep Editing"].exists }
        app.buttons["Keep Editing"].click()
        try await fixture.wait { caption.isHittable }
        XCTAssertEqual(caption.value as? String, value)
        window.buttons["Close"].click()
        app.buttons["Discard Changes"].click()
        try await fixture.wait { !window.exists }
        XCTAssertTrue(contact.exists)
    }

    func testPreviewCanOpenAndReopenACleanTemplate() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start()
        let app = fixture.app
        let window = app.windows["batch-template"]
        openTemplate(in: app)
        let caption = window.textFields["Caption"]
        try await fixture.wait { caption.isHittable }
        XCTAssertFalse(fixture.preview.sheets.firstMatch.exists)
        let starter = try XCTUnwrap(caption.value as? String)
        XCTAssertTrue(starter.contains("ShortDescription"))
        caption.click()
        caption.typeText("Discard this draft")
        app.typeKey("w", modifierFlags: .command)
        app.buttons["Discard Changes"].click()
        try await fixture.wait { !window.exists }
        openTemplate(in: app)
        try await fixture.wait { caption.isHittable }
        XCTAssertEqual(caption.value as? String, starter)
        XCTAssertTrue(window.buttons["Apply to 1 Frame"].isEnabled)
        app.typeKey(.escape, modifierFlags: [])
        try await fixture.wait { !window.exists }
        XCTAssertTrue(fixture.preview.exists)
    }

    func testArrangeAndSaveBatchFields() async throws {
        let fixture = try ReviewUIFixture(folderName: "Boston 10K")
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        let window = app.windows["batch-template"]
        try await openBlankTemplate(in: fixture)
        let caption = window.textFields["Caption"]
        let headline = window.textFields["Headline"]
        let title = window.textFields["Title"]
        let credit = window.textFields["Credit"]
        let edit = window.buttons["Edit Metadata Fields"]
        let done = window.buttons["Finish Editing Fields"]
        try await fixture.wait { caption.isHittable && edit.exists }
        XCTAssertLessThan(caption.frame.minX, headline.frame.minX)
        caption.click()
        caption.typeText("Runners cross the finish line in Boston.")
        app.typeKey(.tab, modifierFlags: [])
        try await fixture.wait { headline.debugDescription.contains("Keyboard Focused") }
        headline.typeText("Boston 10K")
        title.click()
        title.typeText("Omit this title")
        edit.click()
        try await fixture.wait { done.exists && window.buttons["Remove Title"].isHittable }
        XCTAssertFalse(window.sheets.firstMatch.exists)
        window.buttons["Remove Title"].click()
        try await fixture.wait { !title.exists }
        window.buttons["Add Field"].click()
        let search = app.textFields["Search metadata fields"]
        try await fixture.wait { search.exists }
        search.click()
        search.typeText("Credit")
        app.buttons["Credit"].click()
        try await fixture.wait { credit.isHittable }
        credit.click()
        credit.typeText("David Degner")

        try await moveField("Headline", before: "Caption", in: window, fixture: fixture)
        capture(window, "Batch editing fields")
        done.click()
        try await fixture.wait { !window.buttons["Add Field"].exists && edit.exists }
        XCTAssertEqual(headline.value as? String, "Boston 10K")
        XCTAssertEqual(caption.value as? String, "Runners cross the finish line in Boston.")
        XCTAssertEqual(credit.value as? String, "David Degner")
        headline.click()
        app.typeKey(.tab, modifierFlags: [])
        try await fixture.wait { caption.debugDescription.contains("Keyboard Focused") }
        app.typeKey(.tab, modifierFlags: .shift)
        try await fixture.wait { headline.debugDescription.contains("Keyboard Focused") }

        window.menuButtons["Template"].click()
        app.menuItems["Save As…"].click()
        let name = app.textFields["Template Name"]
        try await fixture.wait { name.isHittable }
        name.click()
        name.typeText("Race coverage")
        app.buttons["Save"].click()
        try await fixture.wait { !name.exists }
        window.menuButtons["Template"].click()
        app.menuItems["Blank Template"].click()
        try await fixture.wait { !window.buttons["Apply to 1 Frame"].isEnabled }
        let picker = window.menuButtons["Template"]
        picker.click()
        // Rename and Delete also have a submenu entry for the same saved template.
        picker.children(matching: .menu).firstMatch.children(matching: .menuItem)["Race coverage"].click()
        try await fixture.wait { credit.exists && headline.frame.minX < caption.frame.minX }
        XCTAssertFalse(title.exists)
        XCTAssertEqual(credit.value as? String, "David Degner")
        capture(window, "Batch fields")
        window.buttons["Apply to 1 Frame"].click()
        let sidecar = fixture.root.appending(path: "Frame_000001.xmp")
        try await fixture.wait { FileManager.default.fileExists(atPath: sidecar.path) && window.buttons["Apply to 1 Frame"].isEnabled }
        XCTAssertFalse(window.staticTexts["Applied"].exists)
        let xml = try String(contentsOf: sidecar, encoding: .utf8)
        XCTAssertTrue(xml.contains("Runners cross the finish line in Boston."))
        XCTAssertTrue(xml.contains("Boston 10K"))
        XCTAssertTrue(xml.contains("David Degner"))
        XCTAssertFalse(xml.contains("Omit this title"))
    }

    func testIngestReordersTheSameFields() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        app.typeKey("g", modifierFlags: .command)
        let ingest = app.windows["ingest"]
        let pencil = ingest.buttons["Edit Metadata Fields"]
        try await fixture.wait { pencil.isHittable }
        pencil.click()
        XCTAssertLessThan(ingest.textFields["Headline"].frame.minX, ingest.textFields["Caption"].frame.minX)
        try await moveField("Caption", before: "Headline", in: ingest, fixture: fixture)
        ingest.buttons["Finish Editing Fields"].click()
        try await fixture.wait { pencil.exists }
        XCTAssertLessThan(ingest.textFields["Caption"].frame.minX, ingest.textFields["Headline"].frame.minX)
    }

    private func moveField(_ field: String, before other: String, in window: XCUIElement, fixture: ReviewUIFixture) async throws {
        func handle(_ name: String) -> XCUIElement {
            window.descendants(matching: .any).matching(
                NSPredicate(format: "label == %@", "Reorder " + name)).firstMatch
        }
        let start = handle(field)
        let target = handle(other)
        try await fixture.wait { start.exists && target.exists }
        fixture.app.activate()
        start.hover()
        start.click(forDuration: 0.25, thenDragTo: target, withVelocity: .slow, thenHoldForDuration: 0.35)
        try await fixture.wait { window.textFields[field].frame.minX < window.textFields[other].frame.minX }
    }

    private func capture(_ window: XCUIElement, _ name: String) {
        let attachment = XCTAttachment(screenshot: window.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
