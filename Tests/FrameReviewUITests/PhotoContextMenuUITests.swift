import AppKit
import XCTest

@MainActor
final class PhotoContextMenuUITests: XCTestCase {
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

    func testBatchTrashConfirmationFromTheContactSheetAndPreview() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        let contact = app.windows["review"]
        let secondName = ReviewUIFixture.filename(2)
        let second = contact.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", secondName)).firstMatch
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

        app.typeKey("r", modifierFlags: .command)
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
        let trash = try manager.url(for: .trashDirectory, in: .userDomainMask, appropriateFor: image, create: false)
        let trashed = [image, sidecar].map { trash.appendingPathComponent($0.lastPathComponent) }
        defer {
            for file in trashed where manager.fileExists(atPath: file.path) { try? manager.removeItem(at: file) }
        }

        try await fixture.start(openPreview: false)
        let app = fixture.app
        let photo = app.windows["review"].buttons.matching(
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
    }
}
