import AppKit
import XCTest

@MainActor
final class SurveyUITests: XCTestCase {
    func testPlainClickMovesOnlyFocusOnTheSheetAndLightTable() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false, selectFirstPhoto: false)
        let app = fixture.app

        func checkBrowsing(_ a: XCUIElement, _ b: XCUIElement, _ c: XCUIElement) async throws {
            try await fixture.wait { a.isHittable && b.isHittable && c.isHittable }
            c.click()
            XCTAssertFalse(a.isSelected || b.isSelected || c.isSelected)
            app.typeKey(" ", modifierFlags: [])
            try await fixture.wait { c.isSelected && !a.isSelected && !b.isSelected }
            XCUIElement.perform(withKeyModifiers: .command) { a.click() }
            try await fixture.wait { a.isSelected && c.isSelected }
            c.click()
            b.click()
            XCTAssertTrue(a.isSelected && !b.isSelected && c.isSelected)
            app.typeKey(" ", modifierFlags: [])
            try await fixture.wait { a.isSelected && b.isSelected && c.isSelected }
        }

        try await checkBrowsing(fixture.gridPhoto(1), fixture.gridPhoto(2), fixture.gridPhoto(3))
        app.typeKey("t", modifierFlags: [])
        app.typeKey("d", modifierFlags: .command)
        app.typeKey("n", modifierFlags: [])
        let table = app.windows["Light Table"]
        func photo(_ index: Int) -> XCUIElement {
            table.descendants(matching: .any).matching(
                NSPredicate(format: "label == %@", ReviewUIFixture.filename(index))).firstMatch
        }
        try await checkBrowsing(photo(1), photo(2), photo(3))
    }

    func testSharedSelectionWithBothWindowsOpen() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        let grid = app.scrollViews["contact-sheet-scroll"]
        let table = app.windows["Light Table"]
        func photo(_ i: Int) -> XCUIElement {
            table.descendants(matching: .any).matching(
                NSPredicate(format: "label == %@", ReviewUIFixture.filename(i))).firstMatch
        }
        func sheetShows(_ i: Int, _ state: String) -> Bool {
            let cell = fixture.gridPhoto(i)
            return cell.exists && (cell.value as? String)?.hasPrefix(state) == true
        }
        func record(_ element: XCUIElement, _ name: String) {
            let attachment = XCTAttachment(screenshot: element.screenshot())
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }

        app.typeKey(.rightArrow, modifierFlags: .shift)
        app.typeKey(.rightArrow, modifierFlags: .shift)
        app.typeKey("t", modifierFlags: [])
        try await fixture.wait { sheetShows(1, "Selected, Tagged") && sheetShows(3, "Selected, Tagged") }
        app.typeKey("n", modifierFlags: [])
        try await fixture.wait { table.exists && grid.exists && photo(2).exists && photo(2).isSelected }
        XCUIElement.perform(withKeyModifiers: .command) { photo(2).click() }
        try await fixture.wait {
            sheetShows(2, "Unselected, Tagged") && !photo(2).isSelected && photo(1).isSelected && photo(3).isSelected
        }
        record(table, "Light Table after deselecting the middle photo")

        app.typeKey("g", modifierFlags: [])
        try await fixture.wait { fixture.gridPhoto(3).isHittable }
        record(grid, "Contact Sheet with the same two photos selected")
        XCUIElement.perform(withKeyModifiers: .command) { fixture.gridPhoto(3).click() }
        try await fixture.wait { !photo(3).isSelected && photo(1).isSelected && sheetShows(3, "Unselected, Tagged") }
        XCUIElement.perform(withKeyModifiers: .command) { fixture.gridPhoto(2).click() }
        try await fixture.wait { photo(2).isSelected }
        app.typeKey("f", modifierFlags: .command)
        let find = app.searchFields["filenameFilter"]
        try await fixture.wait { find.exists }
        find.typeText(ReviewUIFixture.filename(1))
        try await fixture.wait { !fixture.gridPhoto(2).exists && !photo(2).isSelected && photo(1).isSelected }
        app.typeKey(.escape, modifierFlags: [])
        try await fixture.wait { sheetShows(2, "Unselected, Tagged") && sheetShows(1, "Selected, Tagged") }

        XCUIElement.perform(withKeyModifiers: .command) { fixture.gridPhoto(4).click() }
        try await fixture.wait { sheetShows(4, "Selected, Untagged") }
        app.typeKey("n", modifierFlags: [])
        try await fixture.wait { photo(1).isHittable && photo(1).isSelected }
        // The first command tagged three photos. Check the actual XMP fields,
        // then ensure the rating preserves the other two files byte for byte.
        let tagged = (1...3).map { fixture.sidecar(for: $0) }
        func value(_ field: String, at url: URL) throws -> String? {
            let saved = try XMLDocument(contentsOf: url)
            return try saved.nodes(forXPath: "//*[local-name()='\(field)'] | //@*[local-name()='\(field)']").first?.stringValue
        }
        try await fixture.wait { tagged.allSatisfy { (try? value("Tagged", at: $0)) == "True" } }
        let untouched = try tagged.dropFirst().map { try Data(contentsOf: $0) }
        app.typeKey("5", modifierFlags: [])
        try await fixture.wait { sheetShows(1, "Selected, Tagged, 5 stars") }
        XCTAssertTrue(sheetShows(4, "Selected, Untagged, Unrated"))
        try await fixture.wait { (try? value("Rating", at: tagged[0])) == "5" }
        XCTAssertEqual(try value("Tagged", at: tagged[0]), "True")
        XCTAssertEqual(try tagged.dropFirst().map { try Data(contentsOf: $0) }, untouched)
        let edits = try FileManager.default.contentsOfDirectory(atPath: fixture.root.path).filter { $0.hasSuffix(".xmp") }
        XCTAssertEqual(Set(edits), Set(tagged.map(\.lastPathComponent)))
        photo(1).click()
        XCTAssertTrue(sheetShows(4, "Selected, Untagged") && sheetShows(1, "Selected, Tagged"))
        app.typeKey("/", modifierFlags: [])
        try await fixture.wait { !photo(1).exists && photo(2).exists }
        record(table, "Light Table after removing the last selected photo")
        XCTAssertFalse(photo(2).isSelected)
        XCTAssertFalse(photo(3).isSelected)
        XCTAssertTrue(sheetShows(1, "Unselected, Untagged"), String(describing: fixture.gridPhoto(1).value))
        XCTAssertTrue(sheetShows(4, "Selected, Untagged"), String(describing: fixture.gridPhoto(4).value))
    }

    func testCompareTaggedPhotosInspectAndUndoUntagAll() async throws {
        let fixture = try ReviewUIFixture(portraitFirst: true)
        defer { fixture.stop() }
        try await fixture.start(openPreview: false, selectFirstPhoto: false)
        let app = fixture.app
        for index in 1...4 {
            fixture.gridPhoto(index).click()
            app.typeKey("t", modifierFlags: [])
        }
        app.typeKey("n", modifierFlags: [])
        let survey = app.windows["Light Table"]
        func tagCount(_ count: Int) -> Bool {
            survey.descendants(matching: .any).matching(
                NSPredicate(format: "label BEGINSWITH %@ AND label ENDSWITH %@", "Frame_", ".jpg")).count == count
        }
        let viewer = survey.scrollViews["Photo viewer"]
        try await fixture.wait {
            tagCount(4) && NSScreen.screens.contains {
                survey.frame.width == $0.frame.width
                    && survey.frame.height == ($0.frame.height - $0.safeAreaInsets.top).rounded(.down)
            }
        }
        XCTAssertFalse(survey.toolbars.firstMatch.isHittable)
        XCTAssertFalse(survey.staticTexts["4 tagged"].exists)
        XCTAssertFalse(survey.textViews["Caption"].exists)
        let photo = survey.descendants(matching: .any).matching(
            NSPredicate(format: "label == %@", ReviewUIFixture.filename(2))).firstMatch
        try await fixture.wait { photo.exists }
        let screenshot = XCTAttachment(screenshot: survey.screenshot())
        screenshot.name = "Mixed portrait and landscape Light Table"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        let moveToTrash = survey.menuItems["Move to Trash"]
        photo.rightClick()
        try await fixture.wait { moveToTrash.exists && moveToTrash.isEnabled }
        app.typeKey(.escape, modifierFlags: [])
        try await fixture.wait { !moveToTrash.exists }

        XCUIElement.perform(withKeyModifiers: .control) { photo.click() }
        try await fixture.wait { moveToTrash.exists && moveToTrash.isEnabled }
        app.typeKey(.escape, modifierFlags: [])
        try await fixture.wait { !moveToTrash.exists }
        photo.doubleClick()
        try await fixture.wait { viewer.exists }
        app.typeKey(.escape, modifierFlags: [])
        try await fixture.wait { photo.exists && !viewer.exists }
        app.typeKey("=", modifierFlags: .command)
        try await fixture.wait { viewer.exists }
        app.typeKey("-", modifierFlags: .command)
        try await fixture.wait { photo.exists && !viewer.exists }
        XCTAssertFalse(photo.isSelected)
        app.typeKey(" ", modifierFlags: [])
        try await fixture.wait { photo.isSelected }
        app.typeKey("/", modifierFlags: [])
        try await fixture.wait { tagCount(3) }
        app.typeKey("u", modifierFlags: [.command, .shift])
        try await fixture.wait { tagCount(0) }
        app.typeKey("z", modifierFlags: .command)
        try await fixture.wait { tagCount(3) }
    }
}
