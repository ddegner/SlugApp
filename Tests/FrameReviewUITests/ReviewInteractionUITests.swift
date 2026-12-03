import AppKit
import XCTest

@MainActor
final class ReviewInteractionUITests: XCTestCase {
    func testMetadataTabOrderAndHidingAnotherPaneKeepFieldFocus() async throws {
        let fixture = try ReviewUIFixture(showsFolders: true)
        defer { fixture.stop() }
        try await fixture.start()
        fixture.app.typeKey("i", modifierFlags: [])
        let caption = fixture.preview.textViews["Caption"]
        XCTAssertTrue(caption.waitForExistence(timeout: 5))
        caption.typeText("Tab order")
        fixture.app.typeKey(.tab, modifierFlags: [])
        let headline = fixture.preview.textViews["Headline"]
        try await fixture.wait { headline.exists && headline.debugDescription.contains("Keyboard Focused") }
        headline.typeText("Headline")
        fixture.app.typeKey(.tab, modifierFlags: [])
        let keywords = fixture.preview.descendants(matching: .any).matching(NSPredicate(
            format: "label == %@ AND (elementType == %d OR elementType == %d)", "Keywords",
            XCUIElement.ElementType.textView.rawValue, XCUIElement.ElementType.textField.rawValue)).firstMatch
        try await fixture.wait { keywords.exists && keywords.debugDescription.contains("Keyboard Focused") }
        fixture.app.typeKey(.tab, modifierFlags: [])
        // The default displayed model has three fields; Tab wraps to Caption.
        try await fixture.wait { caption.debugDescription.contains("Keyboard Focused") }
        fixture.app.typeKey(.tab, modifierFlags: .shift)
        try await fixture.wait { keywords.debugDescription.contains("Keyboard Focused") }
        fixture.app.typeKey("i", modifierFlags: [.command, .shift])
        try await fixture.wait { keywords.debugDescription.contains("Keyboard Focused") }
        fixture.app.typeKey("i", modifierFlags: .command)
        fixture.app.typeKey(.rightArrow, modifierFlags: [])
        try await fixture.expectPhoto(2)
    }

    func testTwentyCaptionSavesHaveExactReadbackAndKeepFieldFocus() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start()
        fixture.app.typeKey("i", modifierFlags: [])
        let caption = fixture.preview.textViews["Caption"]
        XCTAssertTrue(caption.waitForExistence(timeout: 5))
        let sidecar = fixture.root.appending(path: "Frame_000001.xmp")
        for index in 1...20 {
            let value = "Caption save \(index) with exact readback"
            fixture.app.typeKey("a", modifierFlags: .command)
            caption.typeText(value)
            XCTAssertEqual(caption.value as? String, value)
            fixture.app.typeKey("s", modifierFlags: .command)
            try await fixture.wait {
                guard let document = try? XMLDocument(contentsOf: sidecar),
                      let nodes = try? document.nodes(forXPath: "//*[local-name()='description']/*[local-name()='Alt']/*[local-name()='li']")
                else { return false }
                return nodes.first?.stringValue == value
            }
            XCTAssertEqual(caption.value as? String, value)
            XCTAssertTrue(caption.debugDescription.contains("Keyboard Focused"), caption.debugDescription)
        }
    }

    func testFilmstripClickCannotReplayAfterNewerKeyboardNavigation() async throws {
        guard CGPreflightPostEventAccess() else {
            throw XCTSkip("Timed input injection is unavailable to this runner; run tools/qualification/FilmstripProbe.swift.")
        }
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start()
        var current = 1
        for delay in [50, 200, 700] {
            let tile = fixture.preview.descendants(matching: .any)
                .matching(NSPredicate(format: "label == %@", ReviewUIFixture.filename(current))).firstMatch
            XCTAssertTrue(tile.waitForExistence(timeout: 5))
            fixture.click(tile.frame)
            // These delays are the regression inputs, not readiness synchronization.
            try await Task.sleep(for: .milliseconds(delay))
            fixture.key(124)
            try await fixture.wait {
                fixture.deliveredInput.filter { $0["key"] == "124" && $0["type"] == "10" }.count == current
            }
            current += 1
            try await fixture.expectPhoto(current)
            let deadline = ContinuousClock.now.advanced(by: .seconds(NSEvent.doubleClickInterval + 0.15))
            while ContinuousClock.now < deadline {
                XCTAssertTrue(fixture.preview.title.hasPrefix(String(ReviewUIFixture.filename(current).dropLast(4))),
                              "Click replayed after Right at \(delay) ms")
                try await Task.sleep(for: .milliseconds(20))
            }
        }
    }

    func testEscapeLeavesMetadataAndKeepsDetailsOpen() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start()
        fixture.app.typeKey("i", modifierFlags: [])
        let caption = fixture.preview.textViews["Caption"]
        XCTAssertTrue(caption.waitForExistence(timeout: 5))
        caption.typeText("Retained after Escape")
        fixture.app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(caption.exists)
        XCTAssertEqual(caption.value as? String, "Retained after Escape")
        fixture.app.typeKey(.rightArrow, modifierFlags: [])
        try await fixture.expectPhoto(2)
    }

    func testContactSheetPullDownListsSubfoldersAndCanGoUp() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let scroll = fixture.app.scrollViews["contact-sheet-scroll"]
        XCTAssertTrue(scroll.waitForExistence(timeout: 5))
        scroll.scroll(byDeltaX: 0, deltaY: 160)
        let child = fixture.app.buttons["folder-shelf-child.Child"]
        XCTAssertTrue(child.waitForExistence(timeout: 5))
        XCTAssertTrue(fixture.app.buttons["folder-shelf-parent"].exists)
        child.click()
        try await fixture.wait { fixture.app.windows.matching(NSPredicate(format: "title == %@", "Child")).firstMatch.exists }
        fixture.app.scrollViews["contact-sheet-scroll"].scroll(byDeltaX: 0, deltaY: 160)
        let up = fixture.app.buttons["folder-shelf-parent"]
        XCTAssertTrue(up.waitForExistence(timeout: 5))
        up.click()
        try await fixture.wait { fixture.app.windows.matching(NSPredicate(format: "title == %@", fixture.root.lastPathComponent)).firstMatch.exists }
    }

    func testPortraitStaysCenteredAndFilmstripSurvivesHidingDetails() async throws {
        let fixture = try ReviewUIFixture(portraitFirst: true)
        defer { fixture.stop() }
        try await fixture.start()
        try await assertPhotoCentered(fixture)
        fixture.app.typeKey("i", modifierFlags: .command)
        let first = fixture.preview.buttons[ReviewUIFixture.filename(1)]
        try await fixture.wait { first.exists && first.isHittable }
        try await assertPhotoCentered(fixture)
        first.click()
        fixture.app.typeKey(.rightArrow, modifierFlags: [])
        try await fixture.expectPhoto(2)
    }

    private func assertPhotoCentered(_ fixture: ReviewUIFixture) async throws {
        let viewer = fixture.preview.scrollViews["Photo viewer"]
        try await fixture.wait { viewer.exists && !(viewer.value as? String ?? "").isEmpty }
        let windowFrame = fixture.preview.frame
        let viewerFrame = viewer.frame
        let screenshot = fixture.preview.screenshot().image
        let image = try XCTUnwrap(screenshot.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let scale = CGFloat(image.width) / windowFrame.width
        let row = Int((viewerFrame.midY - windowFrame.minY) * scale)
        let bytes = [UInt8](try XCTUnwrap(image.dataProvider?.data) as Data)
        let lower = max(0, Int((viewerFrame.minX - windowFrame.minX) * scale))
        let upper = min(image.width - 1, Int((viewerFrame.maxX - windowFrame.minX) * scale) - 1)
        let columns = (lower...upper).filter { column in
            let offset = row * image.bytesPerRow + column * image.bitsPerPixel / 8
            return bytes[offset..<offset + 3].max()! > 45
        }
        let left = try XCTUnwrap(columns.first), right = try XCTUnwrap(columns.last)
        XCTAssertLessThan(abs(CGFloat(left + right) / 2 - CGFloat(lower + upper) / 2), 3 * scale)
    }

    func testFolderOutlineOwnsArrowsAndLettersInPreview() async throws {
        let fixture = try ReviewUIFixture(showsFolders: true)
        defer { fixture.stop() }
        try await fixture.start()
        let outline = fixture.preview.outlines["folderSidebar"]
        XCTAssertTrue(outline.waitForExistence(timeout: 5))
        outline.staticTexts[fixture.root.lastPathComponent].click()
        fixture.app.typeKey(.rightArrow, modifierFlags: [])
        try await fixture.expectPhoto(1)
        let child = outline.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Child")).firstMatch
        XCTAssertTrue(child.waitForExistence(timeout: 3), outline.debugDescription)
        fixture.app.typeKey(.leftArrow, modifierFlags: [])
        XCTAssertFalse(child.exists)
        fixture.app.typeKey("h", modifierFlags: [])
        try await fixture.expectPhoto(1)
        XCTAssertFalse(fixture.preview.scrollViews["Reference photo viewer"].exists)
    }
}
