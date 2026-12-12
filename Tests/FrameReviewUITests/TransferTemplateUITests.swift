import XCTest

@MainActor
final class TransferTemplateUITests: XCTestCase {
    func testCompactCopyOpensOutputAndPreservesTheOriginal() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        let name = ReviewUIFixture.filename(1)
        let original = fixture.root.appending(path: name)
        let bytes = try Data(contentsOf: original)
        app.typeKey("y", modifierFlags: .command)
        let window = app.windows["Copy Photos"]
        let disclosure = window.buttons["Show copy options"]
        let open = window.checkBoxes["Open in new Contact Sheet"]
        try await fixture.wait { disclosure.exists }
        XCTAssertFalse(open.exists)
        XCTAssertTrue(window.buttons["Copy"].isEnabled)
        XCTAssertFalse(window.buttons["Review Plan"].exists)
        capture(window, "Copy")
        disclosure.click()
        try await fixture.wait { open.isHittable }
        XCTAssertEqual(open.value as? Int, 1)
        XCTAssertFalse(window.textFields["Prefix"].exists)
        capture(window, "Copy options")
        app.typeKey("d", modifierFlags: [.command, .shift])
        try await fixture.wait { disclosure.exists && !open.exists }
        app.typeKey("2", modifierFlags: .command)
        try await fixture.wait { (disclosure.value as? String)?.contains("Selects") == true }
        app.typeKey(.return, modifierFlags: [])
        let folder = fixture.root.appending(path: "Selects")
        let copy = folder.appending(path: name)
        try await fixture.wait { !window.exists && FileManager.default.fileExists(atPath: copy.path) }
        XCTAssertEqual(try Data(contentsOf: copy), bytes)
        XCTAssertEqual(try Data(contentsOf: original), bytes)
        try await fixture.wait { app.windows["review"].descendants(matching: .any).matching(
            NSPredicate(format: "label == %@", "Selects")).firstMatch.exists }
    }

    func testCopyWithTypedParentAndSavedFolderPattern() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        app.typeKey("y", modifierFlags: .command)
        let window = app.windows["Copy Photos"]
        let disclosure = window.buttons["Show copy options"]
        try await fixture.wait { disclosure.exists }
        disclosure.click()
        let current = window.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Current Folder")).firstMatch
        try await fixture.wait { current.exists }
        current.click()
        let path = window.textFields["Parent folder"]
        try await fixture.wait { path.exists }
        path.typeKey(.rightArrow, modifierFlags: .command)
        path.typeText("/Child")
        let expectedParent = fixture.root.appending(path: "Child").standardizedFileURL.path
        XCTAssertEqual(path.value as? String, expectedParent)
        path.typeKey(.return, modifierFlags: [])
        let folder = window.textFields["Folder Name"]
        folder.click()
        folder.typeKey("a", modifierFlags: .command)
        folder.typeText("{date}_{slug}")
        let slug = window.textFields["Slug"]
        try await fixture.wait { slug.exists }
        slug.click()
        slug.typeKey("a", modifierFlags: .command)
        slug.typeText("Story")
        XCTAssertEqual(path.value as? String, expectedParent)
        XCTAssertTrue(window.buttons["Copy"].isEnabled)
        let save = window.links["Save Template"]
        try await fixture.wait { save.exists && save.isHittable }
        capture(window, "Copy template")
        save.click()
        try await fixture.wait { !save.exists }
        app.typeKey("d", modifierFlags: [.command, .shift])
        try await fixture.wait { disclosure.exists }
        let value = try XCTUnwrap(disclosure.value as? String)
        XCTAssertTrue(value.contains("Child"))
        XCTAssertTrue(value.hasSuffix("_Story"))
        app.typeKey(.escape, modifierFlags: [])
        try await fixture.wait { !window.exists }
        app.typeKey("y", modifierFlags: .command)
        try await fixture.wait { disclosure.exists }
        app.typeKey("1", modifierFlags: .command)
        try await fixture.wait { (disclosure.value as? String) == value }
        let result = try XCTUnwrap(value.components(separatedBy: ", ").last)
        app.typeKey(.return, modifierFlags: [])
        let file = ReviewUIFixture.filename(1)
        let output = fixture.root.appending(path: "Child/\(result)/\(file)")
        try await fixture.wait { FileManager.default.fileExists(atPath: output.path) }
        XCTAssertEqual(try Data(contentsOf: output), try Data(contentsOf: fixture.root.appending(path: file)))
    }

    func testRenameChangesNumberInPreviewAndRequiresReview() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        app.typeKey("a", modifierFlags: .command)
        app.typeKey("m", modifierFlags: .command)
        let disclosure = app.buttons["Show rename options"]
        try await fixture.wait { disclosure.exists }
        XCTAssertFalse(app.textFields["Start"].exists)
        capture(app.sheets.firstMatch, "Rename")
        disclosure.click()
        let prefix = app.textFields["Prefix"]
        let number = app.textFields["Start"]
        try await fixture.wait { prefix.isHittable && number.isHittable }
        prefix.click()
        prefix.typeText("Story_")
        number.click()
        number.typeKey("a", modifierFlags: .command)
        number.typeText("007")
        try await fixture.wait { (app.buttons["Hide rename options"].value as? String)?.contains("Story_007.jpg") == true }
        capture(app.sheets.firstMatch, "Rename options")
        app.buttons["Review Plan"].click()
        try await fixture.wait { app.buttons["Rename Files"].isHittable }
        let original = fixture.root.appending(path: ReviewUIFixture.filename(1))
        let renamed = fixture.root.appending(path: "Story_007.jpg")
        let bytes = try Data(contentsOf: original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: renamed.path))
        capture(app.sheets.firstMatch, "Rename review")
        let originals = try (1...32).map { try Data(contentsOf: fixture.root.appending(path: ReviewUIFixture.filename($0))) }
        app.buttons["Rename Files"].click()
        try await fixture.wait { FileManager.default.fileExists(atPath: fixture.root.appending(path: "Story_038.jpg").path) }
        XCTAssertEqual(try Data(contentsOf: renamed), bytes)
        for (index, originalBytes) in originals.enumerated() {
            let target = fixture.root.appending(path: String(format: "Story_%03d.jpg", index + 7))
            XCTAssertEqual(try Data(contentsOf: target), originalBytes)
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appending(path: ReviewUIFixture.filename(index + 1)).path))
        }
    }

    private func capture(_ element: XCUIElement, _ name: String) {
        let attachment = XCTAttachment(screenshot: element.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
