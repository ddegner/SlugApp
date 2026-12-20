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
        let pattern = window.textFields["Folder Name"]
        let open = window.checkBoxes["Open in new Contact Sheet"]
        try await fixture.wait { pattern.isHittable && open.isHittable }
        XCTAssertEqual(open.value as? Int, 1)
        XCTAssertTrue(window.buttons["Copy"].isEnabled)
        XCTAssertFalse(window.buttons["Review Plan"].exists)
        capture(window, "Copy")
        app.typeKey("2", modifierFlags: .command)
        try await fixture.wait { pattern.value as? String == "Selects" }
        app.typeKey(.return, modifierFlags: [])
        let folder = fixture.root.appending(path: "Selects")
        let copy = folder.appending(path: name)
        try await fixture.wait { !window.exists && FileManager.default.fileExists(atPath: copy.path) }
        XCTAssertEqual(try Data(contentsOf: copy), bytes)
        XCTAssertEqual(try Data(contentsOf: original), bytes)
        // Completion keeps the current folder, its selection and the collapsed
        // sidebar intact. Explore the destination only on an explicit click.
        let review = app.windows["review"]
        let sidebar = review.outlines["folderSidebar"]
        let disclosure = sidebar.disclosureTriangles.firstMatch
        try await fixture.wait { disclosure.isHittable }
        XCTAssertEqual(review.title, fixture.root.lastPathComponent)
        let first = review.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch
        XCTAssertTrue((first.value as? String)?.hasPrefix("Selected,") == true)
        disclosure.click()
        let selects = sidebar.buttons["Selects"]
        try await fixture.wait { selects.isHittable }
        XCTAssertEqual(review.title, fixture.root.lastPathComponent)
        selects.click()
        try await fixture.wait { review.title == "Selects" && first.exists }
    }

    func testReturnInUnchangedParentDoesNotStartCopy() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        app.typeKey("y", modifierFlags: .command)
        let window = app.windows["Copy Photos"]
        let path = window.textFields["Parent folder"]
        try await fixture.wait { path.isHittable }
        window.menuButtons["Choose parent folder"].click()
        app.menuItems["Enter Path…"].click()
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(path.isHittable)
        XCTAssertTrue(window.buttons["Copy"].isEnabled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appending(path: "Edit").path))

        path.click()
        path.typeKey("a", modifierFlags: .command)
        path.typeText("relative")
        path.typeKey(.return, modifierFlags: [])
        XCTAssertFalse(window.buttons["Copy"].isEnabled)
        path.typeKey("a", modifierFlags: .command)
        path.typeText(fixture.root.appending(path: "Child").path)
        path.typeKey(.return, modifierFlags: [])
        try await fixture.wait { window.buttons["Copy"].isEnabled }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appending(path: "Child/Edit").path))
    }

    func testCopyWithTypedParentAndSavedFolderPattern() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        app.typeKey("y", modifierFlags: .command)
        let window = app.windows["Copy Photos"]
        let path = window.textFields["Parent folder"]
        try await fixture.wait { path.isHittable }
        path.click()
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
        app.typeKey(.escape, modifierFlags: [])
        try await fixture.wait { !window.exists }
        app.typeKey("y", modifierFlags: .command)
        try await fixture.wait { folder.exists }
        app.typeKey("1", modifierFlags: .command)
        try await fixture.wait { folder.value as? String == "{date}_{slug}" && slug.value as? String == "Story" }
        XCTAssertEqual(path.value as? String, expectedParent)
        app.typeKey(.return, modifierFlags: [])
        let file = ReviewUIFixture.filename(1)
        let parent = fixture.root.appending(path: "Child")
        func copiedItem() -> URL? {
            let contents = try? FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)
            return contents?.first { $0.lastPathComponent.hasSuffix("_Story") }?.appending(path: file)
        }
        try await fixture.wait { copiedItem().map { FileManager.default.fileExists(atPath: $0.path) } == true }
        let output = try XCTUnwrap(copiedItem())
        XCTAssertEqual(try Data(contentsOf: output), try Data(contentsOf: fixture.root.appending(path: file)))
    }

    func testRenameInsertsSequenceAnywhereAndCommitsWithReturn() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        app.typeKey("a", modifierFlags: .command)
        app.typeKey("r", modifierFlags: .command)
        let pattern = app.textFields["Filename"]
        let number = app.textFields["Sequence"]
        try await fixture.wait { pattern.isHittable && number.isHittable }
        pattern.click()
        pattern.typeKey("a", modifierFlags: .command)
        pattern.typeText("Story_")
        try await fixture.wait { !number.exists }
        app.menuButtons["Insert variable"].click()
        app.menuItems["Sequence"].click()
        try await fixture.wait { number.isHittable }
        pattern.click()
        pattern.typeKey(.rightArrow, modifierFlags: .command)
        pattern.typeText("_Edit")
        XCTAssertEqual(pattern.value as? String, "Story_{sequence}_Edit")
        number.click()
        number.typeKey("a", modifierFlags: .command)
        number.typeText("007")
        XCTAssertFalse(app.buttons["Review Plan"].exists)
        capture(app.sheets.firstMatch, "Rename")
        let originals = try (1...32).map { try Data(contentsOf: fixture.root.appending(path: ReviewUIFixture.filename($0))) }
        app.typeKey(.return, modifierFlags: [])
        try await fixture.wait { FileManager.default.fileExists(atPath: fixture.root.appending(path: "Story_038_Edit.jpg").path) }
        for (index, originalBytes) in originals.enumerated() {
            let target = fixture.root.appending(path: String(format: "Story_%03d_Edit.jpg", index + 7))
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
