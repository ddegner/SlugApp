import AppKit
import XCTest

@MainActor
final class PhotoContextMenuUITests: XCTestCase {
    func testStatusBarFiltersShareToolbarStateAndCustomizePerWindow() async throws {
        let fixture = try ReviewUIFixture(folderName: "Portraits")
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        let sheet = app.windows["review"]
        func bar(in window: XCUIElement) -> XCUIElement {
            window.descendants(matching: .any).matching(identifier: "review-status-bar").firstMatch
        }
        let footer = bar(in: sheet)
        let tagged = footer.buttons["Show Tagged"].firstMatch
        let two = footer.buttons["2 Stars"].firstMatch
        let blue = footer.buttons["Blue"].firstMatch
        let toolbar = sheet.toolbars.buttons
        try await fixture.wait { footer.exists && toolbar["2 Stars"].firstMatch.isHittable }
        XCTAssertFalse(two.exists)
        footer.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.5)).rightClick()
        let show = app.menuItems["Show All Filters"]
        try await fixture.wait { show.exists && show.isEnabled }
        show.click()
        try await fixture.wait { tagged.isHittable && two.isHittable && blue.isHittable }
        two.click()
        try await fixture.wait { !two.isSelected && !toolbar["2 Stars"].firstMatch.isSelected }
        toolbar["Blue"].firstMatch.click()
        try await fixture.wait { !blue.isSelected }
        tagged.click()
        try await fixture.wait { tagged.isSelected && !fixture.gridPhoto(1).exists }
        tagged.click()
        try await fixture.wait { fixture.gridPhoto(1).exists && !tagged.isSelected }
        let barImage = XCTAttachment(screenshot: footer.screenshot())
        barImage.name = "Slug Status Bar"
        barImage.lifetime = .keepAlways
        add(barImage)

        app.menuBars.menuBarItems["View"].click()
        let customize = app.menuBars.menuItems["Customize Status Bar…"]
        try await fixture.wait { customize.exists && customize.isEnabled }
        customize.click()
        let rating = app.checkBoxes["Rating Filter"].firstMatch
        let restore = app.buttons["Restore Defaults"].firstMatch
        try await fixture.wait { rating.isHittable && restore.isEnabled }
        let editor = app.descendants(matching: .any).matching(identifier: "review-status-bar-editor").firstMatch
        let popover = app.popovers.firstMatch
        let editorImage = XCTAttachment(screenshot: (popover.exists ? popover : editor).screenshot())
        editorImage.name = "Slug Status Bar Editor"
        editorImage.lifetime = .keepAlways
        add(editorImage)
        let progress = app.checkBoxes["Progress"].firstMatch
        let handle = editor.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0))
            .withOffset(CGVector(dx: 0, dy: rating.frame.midY - editor.frame.minY))
        let top = editor.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0))
            .withOffset(CGVector(dx: 0, dy: progress.frame.minY - editor.frame.minY))
        handle.click(forDuration: 0.25, thenDragTo: top, withVelocity: .slow, thenHoldForDuration: 0.25)
        try await fixture.wait { rating.frame.midY < progress.frame.midY && two.frame.maxX < tagged.frame.minX }
        rating.click()
        try await fixture.wait { !two.exists && tagged.exists && blue.exists }
        app.buttons["Done"].firstMatch.click()
        try await fixture.wait { !rating.exists }
        XCTAssertFalse(toolbar["2 Stars"].firstMatch.isSelected)
        app.typeKey("r", modifierFlags: [])
        try await fixture.expectPhoto(1)
        let preview = bar(in: fixture.preview)
        try await fixture.wait { preview.exists }
        XCTAssertFalse(preview.buttons["Show Tagged"].firstMatch.exists)
        XCTAssertFalse(preview.buttons["Blue"].firstMatch.exists)
        app.typeKey(.escape, modifierFlags: [])
        try await fixture.wait { !fixture.preview.exists && blue.isHittable }
        sheet.staticTexts["folder-navigation-current"].firstMatch.rightClick()
        let edit = app.menuItems["Customize Status Bar…"].firstMatch
        try await fixture.wait { edit.exists && edit.isEnabled }
        edit.click()
        try await fixture.wait { restore.isHittable }
        restore.click()
        try await fixture.wait { !restore.isEnabled && !tagged.exists && !blue.exists }
        app.typeKey(.escape, modifierFlags: [])
        try await fixture.wait { !rating.exists }
        XCTAssertFalse(toolbar["Blue"].firstMatch.isSelected)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.sidecar(for: 1).path))
    }

    func testToolbarFilterClicksToggleIsolateAndRestore() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let contactSheet = fixture.app.windows["review"]
        let buttons = contactSheet.toolbars.buttons
        let tagged = buttons["Show Tagged"].firstMatch
        let untagged = buttons["Show Untagged"].firstMatch
        let two = buttons["2 Stars"].firstMatch
        let unrated = buttons["Unrated"].firstMatch
        let blue = buttons["Blue"].firstMatch
        let red = buttons["Red"].firstMatch
        let photo = fixture.gridPhoto(1)
        try await fixture.wait { tagged.isHittable && untagged.isHittable &&
            two.isEnabled && blue.isEnabled && photo.exists }
        XCTAssertFalse(buttons["Show Selected"].firstMatch.exists)

        // The fixture contains only untagged, unrated photos with no color.
        tagged.click()
        try await fixture.wait { tagged.isSelected && !photo.exists }
        untagged.click()
        try await fixture.wait { untagged.isSelected && !tagged.isSelected && photo.exists }
        untagged.click()
        try await fixture.wait { !untagged.isSelected && !tagged.isSelected && photo.exists }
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

    func testTrashUsesGroupInContactSheetAndOnlyDisplayedPhotoInPreview() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        let second = fixture.gridPhoto(2)
        try await fixture.wait { second.exists && second.isHittable }
        XCUIElement.perform(withKeyModifiers: .command) { second.click() }

        let trash = app.menuItems["Move 2 Photos to Trash"]
        let confirm = app.buttons["Move to Trash"]
        second.rightClick()
        try await fixture.wait { trash.exists && trash.isEnabled }
        app.typeKey(.escape, modifierFlags: [])
        try await fixture.wait { !trash.exists }

        XCUIElement.perform(withKeyModifiers: .control) { second.click() }
        try await fixture.wait { trash.exists && trash.isEnabled }
        app.typeKey(.escape, modifierFlags: [])
        app.typeKey("r", modifierFlags: [])
        let viewer = fixture.preview.scrollViews["Photo viewer"]
        try await fixture.wait { viewer.exists && viewer.isHittable }
        try await fixture.expectPhoto(2)
        let selected = (1...2).map { fixture.root.appending(path: ReviewUIFixture.filename($0)) }
        let original = try selected.map { try Data(contentsOf: $0) }
        viewer.rightClick()
        let single = fixture.preview.menuItems["Move to Trash"]
        try await fixture.wait { single.exists && single.isEnabled }
        XCTAssertFalse(trash.exists)
        single.click()
        try await fixture.wait { !FileManager.default.fileExists(atPath: selected[1].path) }
        XCTAssertEqual(try Data(contentsOf: selected[0]), original[0])
        XCTAssertFalse(confirm.exists)
        app.typeKey("z", modifierFlags: .command)
        try await fixture.wait { selected.allSatisfy { FileManager.default.fileExists(atPath: $0.path) } }
        XCTAssertEqual(try selected.map { try Data(contentsOf: $0) }, original)
    }

    func testDeleteMovesASelectedPhotoAndItsSidecarToTrash() async throws {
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
        let photo = fixture.gridPhoto(named: image.lastPathComponent)
        try await fixture.wait { photo.exists && photo.isHittable }
        try await fixture.selectOnly(photo)
        app.typeKey(.delete, modifierFlags: .command)
        XCTAssertFalse(app.buttons["Move to Trash"].exists)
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
