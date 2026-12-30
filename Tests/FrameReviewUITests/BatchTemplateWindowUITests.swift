import XCTest

@MainActor
final class BatchTemplateWindowUITests: XCTestCase {
    private func openTemplate(in app: XCUIApplication) {
        app.menuBars.menuBarItems["Metadata"].click()
        app.menuItems["Batch Template…"].click()
    }

    private func openBlankTemplate(in fixture: ReviewUIFixture) async throws {
        openTemplate(in: fixture.app)
        let picker = fixture.app.windows["review"].menuButtons["Template"]
        try await fixture.wait { picker.isHittable }
        picker.click()
        fixture.app.menuItems["Blank Template"].click()
        try await fixture.wait { picker.value as? String == "Blank Template" }
    }

    private func expandExtended(in window: XCUIElement) {
        let heading = window.disclosureTriangles["extended-metadata"]
        heading.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5))
            .withOffset(CGVector(dx: 26, dy: 0)).click()
    }

    private func reveal(_ field: XCUIElement, in window: XCUIElement) {
        let panel = window.scrollViews.containing(.textField, identifier: "Caption").firstMatch
        for _ in 0..<8 {
            let bounds = panel.frame.insetBy(dx: 0, dy: 12)
            let center = CGPoint(x: field.frame.midX, y: field.frame.midY)
            if bounds.contains(center), field.isHittable { return }
            panel.scroll(byDeltaX: 0, deltaY: center.y < bounds.minY ? 140 : -140)
        }
    }

    func testFreelanceClientIsReadyInBatchTemplateAndIngest() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false, selectFirstPhoto: false)
        let app = fixture.app
        let batch = app.windows["review"]
        let ingest = app.windows["ingest"]
        let caption = "{city:UC}, {state:UC} - {iptcmonthname:UC} {day0}: ShortDescription on {iptcmonthname} {day0}, {iptcyear4} in {city}, {state}. LongDescriptionForAllPhotos. ( {credit} )"
        func verify(_ window: XCUIElement, applyPrefix: String) async throws {
            try await fixture.wait { window.textFields["Caption"].exists }
            XCTAssertEqual(window.textFields["Caption"].value as? String, caption)
            XCTAssertFalse(window.checkBoxes[applyPrefix + "Credit"].exists)
            XCTAssertFalse(window.checkBoxes[applyPrefix + "Sublocation"].exists)
            try await fixture.wait { window.disclosureTriangles["extended-metadata"].exists }
            expandExtended(in: window)
            try await fixture.wait { window.textFields["Source"].exists && window.textFields["Credit"].exists }
            XCTAssertTrue(window.checkBoxes[applyPrefix + "Credit"].exists)
            XCTAssertEqual(window.textFields["Source"].value as? String, "{credit}")
            for field in ["Headline", "Caption", "Keywords", "City", "State/Province", "Country", "Source", "Date Created"] {
                XCTAssertEqual(String(describing: window.checkBoxes[applyPrefix + field].value ?? ""), "1", field)
            }
            XCTAssertFalse(window.disclosureTriangles["Creator Details"].exists)
            XCTAssertFalse(window.buttons["Edit Creator Details…"].exists)
        }

        openTemplate(in: app)
        try await verify(batch, applyPrefix: "include-metadata-Apply ")
        XCTAssertEqual(batch.menuButtons["Template"].value as? String, "Freelance Client")
        capture(batch, "Freelance Client in Batch Template")
        XCTAssertFalse(app.windows["batch-template"].exists)
        app.typeKey("g", modifierFlags: .command)
        try await verify(ingest, applyPrefix: "Apply ")
        capture(ingest, "Freelance Client in Ingest")
        let credit = ingest.textFields["Credit"]
        try await fixture.wait { credit.exists && ingest.textFields["Caption Writer"].exists }
        XCTAssertFalse(ingest.sheets.firstMatch.exists)
        XCTAssertFalse(ingest.buttons["Save Details"].exists)
        reveal(credit, in: ingest)
        credit.click()
        credit.typeText("One job")
        capture(ingest, "Creator Details in Ingest")
        ingest.buttons["Cancel"].click()
        try await fixture.wait { !ingest.exists }
        app.typeKey("g", modifierFlags: .command)
        try await fixture.wait { ingest.disclosureTriangles["extended-metadata"].exists }
        try await fixture.wait { credit.exists }
        XCTAssertEqual(credit.value as? String, "")
    }

    func testFreelanceClientUsesCreatorDetailsForOneBatchOnly() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        openTemplate(in: fixture.app)
        let batch = fixture.app.windows["review"]
        let disclosure = batch.disclosureTriangles["extended-metadata"]
        try await fixture.wait { disclosure.isHittable }
        expandExtended(in: batch)
        let credit = batch.textFields["Credit"]
        let writer = batch.textFields["Caption Writer"]
        try await fixture.wait { credit.exists && writer.exists }
        reveal(credit, in: batch)
        XCTAssertFalse(batch.sheets.firstMatch.exists)
        XCTAssertFalse(batch.buttons["Save Details"].exists)
        credit.click()
        credit.typeText("J. Smith")
        reveal(writer, in: batch)
        writer.click()
        writer.typeText("JS")
        capture(batch, "Creator Details in Batch Template")
        let apply = batch.buttons["Apply to 1 Photo"]
        apply.click()
        let sidecar = fixture.sidecar(for: 1)
        try await fixture.wait { FileManager.default.fileExists(atPath: sidecar.path) && apply.isEnabled }
        let xml = try String(contentsOf: sidecar, encoding: .utf8)
        XCTAssertTrue(xml.contains("( J. Smith )"))
        XCTAssertTrue(xml.contains("JS"))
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
        let window = app.windows["review"]
        try await openBlankTemplate(in: fixture)
        let city = window.textFields["City"]
        try await fixture.wait { city.isHittable }
        let globe = window.checkBoxes["City from GPS"]
        let checkbox = window.checkBoxes["Apply City"]
        let apply = window.buttons["Apply to 1 Photo"]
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
        try await fixture.wait { !checked(globe) && checked(checkbox) && apply.isEnabled }
        app.typeKey(.return, modifierFlags: [])
        let sidecar = fixture.sidecar(for: 1)
        XCTAssertTrue(apply.isEnabled)
        globe.click()
        try await fixture.wait { checked(globe) && city.value as? String == "" }
        capture(window, "City from GPS")
        globe.click()
        try await fixture.wait { city.value as? String == "Cambridge" && checked(checkbox) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path))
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
        try await fixture.wait { FileManager.default.fileExists(atPath: sidecar.path) && apply.isEnabled }
        XCTAssertFalse(window.staticTexts["Applied"].exists)
        let xml = try XMLDocument(contentsOf: sidecar)
        let cities = try xml.nodes(forXPath: "//*[local-name()='City'] | //@*[local-name()='City']")
        XCTAssertTrue(cities.contains { $0.stringValue == "Boston" })
        XCTAssertFalse(cities.contains { $0.stringValue == "Cambridge" })
    }

    func testDeleteSavedTemplateFromIngestCanUndoAndRedoWithoutAsking() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        app.typeKey("g", modifierFlags: .command)
        let ingest = app.windows["ingest"]
        let picker = ingest.popUpButtons["Template"]
        try await fixture.wait { picker.isHittable }
        picker.click()
        app.menuItems["Save as Template…"].click()
        let name = app.textFields["Template Name"]
        try await fixture.wait { name.isHittable }
        name.click()
        name.typeText("Sports desk")
        app.buttons["Save"].click()
        try await fixture.wait { picker.value as? String == "Sports desk" }
        picker.click()
        let delete = app.menuItems["Delete Template"]
        delete.hover()
        let item = delete.menuItems["Sports desk"]
        try await fixture.wait { item.isHittable }
        item.click()
        try await fixture.wait { picker.value as? String == "Choose Template…" }
        XCTAssertFalse(ingest.sheets.firstMatch.exists)
        app.typeKey("z", modifierFlags: .command)
        try await fixture.wait { picker.value as? String == "Sports desk" }
        app.typeKey("z", modifierFlags: [.command, .shift])
        try await fixture.wait { picker.value as? String == "Choose Template…" }
    }

    func testDeleteSavedTemplateFromDetailsKeepsTheDraftAndSupportsUndo() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        let window = app.windows["review"]
        try await openBlankTemplate(in: fixture)
        let picker = window.menuButtons["Template"]
        let caption = window.textFields["Caption"]
        caption.click()
        caption.typeText("Evening edition")
        picker.click()
        app.menuItems["Save As…"].click()
        let name = app.textFields["Template Name"]
        try await fixture.wait { name.isHittable }
        name.click()
        name.typeText("Evening")
        app.buttons["Save"].click()
        try await fixture.wait { picker.value as? String == "Evening" }
        picker.click()
        let delete = app.menuItems["Delete Template"]
        delete.hover()
        let item = delete.menuItems["Evening"]
        try await fixture.wait { item.isHittable }
        item.click()
        XCTAssertFalse(window.sheets.firstMatch.exists)
        XCTAssertEqual(caption.value as? String, "Evening edition")
        picker.click()
        XCTAssertFalse(delete.exists)
        app.typeKey(.escape, modifierFlags: [])
        app.typeKey("z", modifierFlags: .command)
        picker.click()
        try await fixture.wait { delete.exists }
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertEqual(caption.value as? String, "Evening edition")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.sidecar(for: 1).path))
    }

    func testLoadOverEditedTemplateUsesUndoAndRedoWithoutAsking() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        let window = app.windows["review"]
        try await openBlankTemplate(in: fixture)
        let picker = window.menuButtons["Template"]
        let caption = window.textFields["Caption"]
        caption.click()
        caption.typeText("Unfinished caption")
        try await fixture.wait { picker.value as? String == "Blank Template, edited" }
        picker.click()
        app.menuItems["Freelance Client"].click()
        try await fixture.wait { picker.value as? String == "Freelance Client" }
        XCTAssertFalse(window.sheets.firstMatch.exists)
        app.typeKey("z", modifierFlags: .command)
        try await fixture.wait { caption.value as? String == "Unfinished caption" }
        XCTAssertEqual(picker.value as? String, "Blank Template, edited")
        app.typeKey("z", modifierFlags: [.command, .shift])
        try await fixture.wait { picker.value as? String == "Freelance Client" }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.sidecar(for: 1).path))
    }

    func testSelectionFollowsContactSheetAndKeepsDraftAfterApply() async throws {
        let fixture = try ReviewUIFixture(folderName: "Boston 10K")
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        let contact = app.windows["review"]
        let window = contact
        let images = (1...32).map { fixture.root.appending(path: ReviewUIFixture.filename($0)) }
        let originals = try images.map { try Data(contentsOf: $0) }
        try await openBlankTemplate(in: fixture)
        let applyOne = window.buttons["Apply to 1 Photo"]
        try await fixture.wait { applyOne.exists }
        XCTAssertFalse(contact.sheets.firstMatch.exists)
        XCTAssertFalse(applyOne.isEnabled)
        let caption = window.textFields["Caption"]
        caption.click()
        let value = "A runner crosses the finish line in Boston."
        caption.typeText(value)
        try await fixture.wait { applyOne.isEnabled }
        let first = fixture.gridPhoto(named: ReviewUIFixture.filename(1))
        first.click()
        app.typeKey("a", modifierFlags: .command)
        let applyAll = window.buttons["Apply to 32 Photos"]
        try await fixture.wait { applyAll.exists }
        openTemplate(in: app)
        try await fixture.wait { applyAll.isHittable }
        XCTAssertEqual(app.windows.matching(identifier: "batch-template").count, 0)
        XCTAssertEqual(caption.value as? String, value)
        capture(window, "Batch Template")
        applyAll.click()
        let sidecars = images.map { $0.appendingPathExtension("xmp") }
        try await fixture.wait(timeout: .seconds(20)) {
            applyAll.isEnabled && sidecars.allSatisfy { FileManager.default.fileExists(atPath: $0.path) }
        }
        XCTAssertFalse(window.staticTexts["Applied"].exists)
        for (image, original) in zip(images, originals) {
            let sidecar = image.appendingPathExtension("xmp")
            let document = try XMLDocument(contentsOf: sidecar)
            let nodes = try document.nodes(forXPath: "//*[local-name()='description']/*[local-name()='Alt']/*[local-name()='li']")
            XCTAssertEqual(nodes.first?.stringValue, value)
            XCTAssertEqual(try Data(contentsOf: image), original)
        }
        XCTAssertEqual(caption.value as? String, value)
        window.menuButtons["Template"].click()
        app.menuItems["None (Selected Photos)"].click()
        try await fixture.wait { window.textViews["selection-caption"].exists }
        XCTAssertEqual(window.menuButtons["Template"].value as? String, "None")
        window.menuButtons["Template"].click()
        app.menuItems["Resume Blank Template"].click()
        try await fixture.wait { caption.isHittable }
        XCTAssertEqual(caption.value as? String, value)
        XCTAssertTrue(contact.exists)
        window.buttons["Revert"].click()
    }

    func testPreviewCanOpenAndReopenACleanTemplate() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start()
        let app = fixture.app
        let window = fixture.preview
        openTemplate(in: app)
        let caption = window.textFields["Caption"]
        try await fixture.wait { caption.isHittable }
        XCTAssertFalse(fixture.preview.sheets.firstMatch.exists)
        let starter = try XCTUnwrap(caption.value as? String)
        XCTAssertTrue(starter.contains("ShortDescription"))
        caption.click()
        caption.typeText("Discard this draft")
        window.buttons["Revert"].click()
        window.menuButtons["Template"].click()
        app.menuItems["None (Selected Photos)"].click()
        try await fixture.wait { !window.menuButtons["Template"].exists }
        openTemplate(in: app)
        try await fixture.wait { caption.isHittable }
        XCTAssertEqual(caption.value as? String, starter)
        XCTAssertTrue(window.buttons["Apply to 1 Photo"].isEnabled)
        XCTAssertTrue(fixture.preview.exists)
    }

    func testArrangeAndSaveBatchFields() async throws {
        let fixture = try ReviewUIFixture(folderName: "Boston 10K")
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        let window = app.windows["review"]
        try await openBlankTemplate(in: fixture)
        let caption = window.textFields["Caption"]
        let headline = window.textFields["Headline"]
        let title = window.textFields["Title"]
        let credit = window.textFields["Credit"]
        let edit = window.buttons["Choose fields for Metadata"]
        let sheet = window.sheets.firstMatch
        try await fixture.wait { caption.isHittable && edit.exists }
        caption.click()
        caption.typeText("Runners cross the finish line in Boston.")
        app.typeKey(.tab, modifierFlags: [])
        try await fixture.wait { headline.debugDescription.contains("Keyboard Focused") }
        headline.typeText("Boston 10K")
        edit.click()
        try await fixture.wait { sheet.buttons["Done"].exists }
        XCTAssertTrue(sheet.menuButtons["Copy Layout From…"].exists)
        try await moveField("Headline", before: "Caption", in: sheet, fixture: fixture)
        sheet.buttons["Add Field to Default"].click()
        let search = sheet.textFields["Search hidden fields"]
        search.click()
        search.typeText("Title")
        sheet.buttons["Add Title to Default"].click()
        capture(window, "Batch editing fields")
        sheet.buttons["Done"].click()
        try await fixture.wait { title.exists && !sheet.exists }
        XCTAssertEqual(headline.value as? String, "Boston 10K")
        XCTAssertEqual(caption.value as? String, "Runners cross the finish line in Boston.")
        headline.click()
        app.typeKey(.tab, modifierFlags: [])
        try await fixture.wait { caption.debugDescription.contains("Keyboard Focused") }
        app.typeKey(.tab, modifierFlags: .shift)
        try await fixture.wait { headline.debugDescription.contains("Keyboard Focused") }
        reveal(title, in: window)
        title.click()
        title.typeText("Omit this title")
        XCTAssertEqual(title.value as? String, "Omit this title")
        edit.click()
        let hide = sheet.buttons["Hide Title"]
        try await fixture.wait { hide.exists }
        XCTAssertFalse(sheet.popUpButtons["Placement of Title"].exists)
        hide.click()
        try await fixture.wait { !hide.exists }
        sheet.buttons["Done"].click()
        let review = window.descendants(matching: .any)["review-hidden-metadata"]
        try await fixture.wait { !title.exists && review.exists }
        XCTAssertFalse(window.buttons["Apply to 1 Photo"].isEnabled)
        review.click()
        window.buttons["Omit Title"].click()
        try await fixture.wait { !review.exists }
        expandExtended(in: window)
        try await fixture.wait { credit.exists }
        reveal(credit, in: window)
        credit.click()
        credit.typeText("David Degner")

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
        try await fixture.wait { !window.buttons["Apply to 1 Photo"].isEnabled }
        let picker = window.menuButtons["Template"]
        picker.click()
        // Rename and Delete also have a submenu entry for the same saved template.
        picker.children(matching: .menu).firstMatch.children(matching: .menuItem)["Race coverage"].click()
        try await fixture.wait { credit.exists && window.buttons["Apply to 1 Photo"].isEnabled }
        XCTAssertFalse(title.exists)
        XCTAssertEqual(credit.value as? String, "David Degner")
        capture(window, "Batch fields")
        window.buttons["Apply to 1 Photo"].click()
        let sidecar = fixture.sidecar(for: 1)
        try await fixture.wait { FileManager.default.fileExists(atPath: sidecar.path) && window.buttons["Apply to 1 Photo"].isEnabled }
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
        let file = app.menuBars.menuBarItems.matching(identifier: "File")
        XCTAssertEqual(file.count, 1)
        app.typeKey("g", modifierFlags: .command)
        let ingest = app.windows["ingest"]
        let pencil = ingest.buttons["Edit Metadata Fields"]
        try await fixture.wait { pencil.isHittable }
        pencil.click()
        let sheet = ingest.sheets.firstMatch
        try await fixture.wait { sheet.buttons["Done"].exists }
        try await moveField("Headline", before: "Caption", in: sheet, fixture: fixture)
        sheet.buttons["Done"].click()
        try await fixture.wait { !sheet.exists }
        let headline = ingest.textFields["Headline"].frame
        let caption = ingest.textFields["Caption"].frame
        XCTAssertTrue(headline.minX < caption.minX || headline.minY < caption.minY)
    }

    private func moveField(_ field: String, before other: String, in window: XCUIElement, fixture: ReviewUIFixture) async throws {
        func handle(_ name: String) -> XCUIElement {
            window.staticTexts["reorder-metadata-" + name]
        }
        let start = handle(field)
        let target = handle(other)
        try await fixture.wait { start.exists && target.exists }
        fixture.app.activate()
        let from = start.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.5))
        let to = target.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.2))
        from.click(forDuration: 0.3, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.35)
        try await fixture.wait { start.frame.midY < target.frame.midY }
    }

    private func capture(_ window: XCUIElement, _ name: String) {
        let attachment = XCTAttachment(screenshot: window.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
