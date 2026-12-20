import AppKit
import XCTest

@MainActor
final class PhotoContextMenuUITests: XCTestCase {
    func testToolbarFilterClicksToggleIsolateAndRestore() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let contactSheet = fixture.app.windows["review"]
        let buttons = contactSheet.toolbars.buttons
        let scope = buttons["View Scope Filter"].firstMatch
        let two = buttons["2 Stars"].firstMatch
        let unrated = buttons["Unrated"].firstMatch
        let blue = buttons["Blue"].firstMatch
        let red = buttons["Red"].firstMatch
        let photo = contactSheet.descendants(matching: .any).matching(
            NSPredicate(format: "label BEGINSWITH %@", ReviewUIFixture.filename(1))
        ).firstMatch
        try await fixture.wait { scope.isHittable && two.isEnabled && blue.isEnabled && photo.exists }

        // The fixture contains only untagged, unrated photos with no color.
        scope.click()
        try await fixture.wait { !photo.exists }
        scope.click()
        try await fixture.wait { photo.exists }
        two.click()
        try await fixture.wait { !two.isSelected && unrated.isSelected }
        blue.click()
        try await fixture.wait { !blue.isSelected && red.isSelected }
        XCUIElement.perform(withKeyModifiers: .command) { two.click() }
        try await fixture.wait { two.isSelected && !unrated.isSelected && !blue.isSelected && !photo.exists }
        XCUIElement.perform(withKeyModifiers: .command) { two.click() }
        try await fixture.wait { two.isSelected && unrated.isSelected && !blue.isSelected && photo.exists }
        XCUIElement.perform(withKeyModifiers: .command) { blue.click() }
        try await fixture.wait { blue.isSelected && !red.isSelected && !photo.exists }
        XCUIElement.perform(withKeyModifiers: .command) { blue.click() }
        try await fixture.wait { blue.isSelected && red.isSelected && photo.exists }
    }

    func testFilterMenusUseTheClickedStarAndSwatch() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        let buttons = app.windows["review"].toolbars.buttons
        let two = buttons["2 Stars"].firstMatch
        let blue = buttons["Blue"].firstMatch
        try await fixture.wait { two.isHittable && blue.isHittable }

        XCUIElement.perform(withKeyModifiers: .control) { two.click() }
        let onlyTwo = app.menuItems["Turn Off all but 2"]
        try await fixture.wait { onlyTwo.exists && onlyTwo.isEnabled }
        onlyTwo.click()
        let unrated = buttons["Unrated"].firstMatch
        try await fixture.wait { two.isSelected && !unrated.isSelected }

        blue.rightClick()
        let exceptBlue = app.menuItems["Turn On all but Blue"]
        try await fixture.wait { exceptBlue.exists && exceptBlue.isEnabled }
        exceptBlue.click()
        try await fixture.wait { !blue.isSelected && !unrated.isSelected }
        XCUIElement.perform(withKeyModifiers: .option) { two.click() }
        try await fixture.wait { unrated.isSelected && !blue.isSelected }
    }

    func testToolbarSortTracksTheFolderOpenedAfterLaunch() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        let toolbar = app.windows["review"].toolbars.firstMatch
        let sort = toolbar.descendants(matching: .any)
            .matching(identifier: "reviewToolbarSort").firstMatch
        try await fixture.wait { sort.exists && sort.isEnabled && sort.isHittable }
        let screenshot = XCTAttachment(screenshot: toolbar.screenshot())
        screenshot.name = "Default Contact Sheet toolbar"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        sort.click()
        let reverse = toolbar.menuItems["Reverse Order"]
        try await fixture.wait { reverse.exists && reverse.isEnabled }
        reverse.click()
        try await fixture.wait { sort.value as? String == "Filename, reversed" }
    }

    func testBatchTrashConfirmationFromTheContactSheetAndPreview() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        let contact = app.windows["review"]
        let secondName = ReviewUIFixture.filename(2)
        let second = contact.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", secondName)).firstMatch
        try await fixture.wait { second.exists && second.isHittable }
        XCUIElement.perform(withKeyModifiers: .command) { second.click() }

        let trash = app.menuItems["Move 2 Photos to Trash"]
        let confirm = app.buttons["Move to Trash"]
        let cancel = app.buttons["Cancel"]
        second.rightClick()
        try await fixture.wait { trash.exists && trash.isEnabled }
        app.typeKey(.escape, modifierFlags: [])
        try await fixture.wait { !trash.exists }

        XCUIElement.perform(withKeyModifiers: .control) { second.click() }
        try await fixture.wait { trash.exists && trash.isEnabled }
        trash.click()
        try await fixture.wait { confirm.exists && cancel.exists }
        cancel.click()

        app.typeKey("r", modifierFlags: [])
        let viewer = fixture.preview.scrollViews["Photo viewer"]
        try await fixture.wait { viewer.exists && viewer.isHittable }
        viewer.rightClick()
        try await fixture.wait { trash.exists && trash.isEnabled }
        trash.click()
        try await fixture.wait { confirm.exists && cancel.exists }
        cancel.click()
        try await fixture.wait { !confirm.exists }

        XCUIElement.perform(withKeyModifiers: .control) { viewer.click() }
        try await fixture.wait { trash.exists && trash.isEnabled }
        app.typeKey(.escape, modifierFlags: [])
        try await fixture.wait { !trash.exists }

        viewer.click()
        app.typeKey(.delete, modifierFlags: .command)
        try await fixture.wait { confirm.exists && cancel.exists }
        cancel.click()
        for index in 1...2 {
            let file = fixture.root.appending(path: ReviewUIFixture.filename(index))
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        }
    }

    func testConfirmMovesASelectedPhotoAndItsSidecarToTrash() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        let manager = FileManager.default
        let stem = "Frame_000000_TrashTest_\(UUID())"
        let image = fixture.root.appending(path: stem + ".jpg")
        let sidecar = fixture.root.appending(path: stem + ".xmp")
        try manager.copyItem(at: fixture.root.appending(path: ReviewUIFixture.filename(1)), to: image)
        try Data("""
            <x:xmpmeta xmlns:x="adobe:ns:meta/">
                <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                    <rdf:Description rdf:about=""/>
                </rdf:RDF>
            </x:xmpmeta>
            """.utf8).write(to: sidecar)
        let expected = try [image, sidecar].map { try Data(contentsOf: $0) }

        try await fixture.start(openPreview: false)
        let app = fixture.app
        let photo = app.windows["review"].descendants(matching: .any).matching(
            NSPredicate(format: "label BEGINSWITH %@", image.lastPathComponent)).firstMatch
        try await fixture.wait { photo.exists && photo.isHittable }
        photo.click()
        app.typeKey(.delete, modifierFlags: .command)
        let move = app.buttons["Move to Trash"]
        try await fixture.wait { move.exists && move.isEnabled }
        move.click()
        try await fixture.wait {
            !manager.fileExists(atPath: image.path) && !manager.fileExists(atPath: sidecar.path)
        }
        try await fixture.wait { !photo.exists }
        XCTAssertTrue(manager.fileExists(atPath: fixture.root.appending(path: ReviewUIFixture.filename(1)).path))

        app.typeKey("z", modifierFlags: .command)
        try await fixture.wait {
            manager.fileExists(atPath: image.path) && manager.fileExists(atPath: sidecar.path) && photo.exists
        }
        XCTAssertEqual(try [image, sidecar].map { try Data(contentsOf: $0) }, expected)
    }
}
