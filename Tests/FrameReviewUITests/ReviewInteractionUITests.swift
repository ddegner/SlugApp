import AppKit
import XCTest

@MainActor
final class ReviewInteractionUITests: XCTestCase {
    func testPreviewMarksFollowThePresentedPhotoAndEscapeRestoresTheGrid() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        let app = fixture.app
        try await fixture.start(openPreview: false, selectFirstPhoto: false)
        let first = fixture.gridPhoto(1)
        first.doubleClick()
        try await fixture.expectPhoto(1)
        let preview = fixture.preview
        let disclosure = preview.disclosureTriangles["Marks"]
        try await fixture.wait { disclosure.exists }
        disclosure.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5))
            .withOffset(CGVector(dx: 26, dy: 0)).click()
        let stars = preview.buttons.matching(NSPredicate(format: "label == %@", "3 stars")).firstMatch
        let color = preview.buttons.matching(NSPredicate(format: "label == %@", "Color label")).firstMatch
        try await fixture.wait { stars.exists && color.exists && stars.isEnabled && color.isEnabled }
        app.typeKey("i", modifierFlags: [])
        let caption = preview.textViews["Caption"]
        try await fixture.wait { caption.exists && caption.debugDescription.contains("Keyboard Focused") }
        app.typeKey(.escape, modifierFlags: [])
        app.typeKey(.rightArrow, modifierFlags: [])
        try await fixture.expectPhoto(2)
        try await fixture.wait { stars.isEnabled && color.isEnabled }
        app.typeKey(.escape, modifierFlags: [])
        try await fixture.wait { !preview.exists && first.isHittable }
        XCTAssertFalse(first.isSelected)
        first.doubleClick()
        try await fixture.expectPhoto(1)
        try await fixture.wait { stars.isEnabled && color.isEnabled }
        app.typeKey("i", modifierFlags: .command)
        let overlay = preview.descendants(matching: .any)["preview-marks-rating"]
        try await fixture.wait { overlay.exists && stars.exists && stars.isEnabled }
        if NSApplication.shared.isFullKeyboardAccessEnabled {
            // Follow the native key loop from the photo through Tag and Color.
            for _ in 0..<3 { app.typeKey(.tab, modifierFlags: .option) }
            let firstStar = preview.buttons.matching(NSPredicate(format: "label == %@", "1 star")).firstMatch
            try await fixture.wait { firstStar.exists && firstStar.debugDescription.contains("Keyboard Focused") }
        }
        app.typeKey(.escape, modifierFlags: [])
        try await fixture.wait { !preview.exists && first.isHittable }
        XCTAssertFalse(first.isSelected)
    }

    func testViewKeysOpenBothComparisonsFromTheContactSheetAndKeepThePair() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        let reference = fixture.preview.scrollViews["Reference photo viewer"]
        let candidate = fixture.preview.scrollViews["Candidate photo viewer"]

        for key in ["h", "v"] {
            app.typeKey(key, modifierFlags: [])
            try await fixture.wait {
                guard reference.exists, candidate.exists else { return false }
                return key == "h" ? reference.frame.maxX <= candidate.frame.minX
                                  : reference.frame.maxY <= candidate.frame.minY
            }
            try await fixture.expectPhoto(2)
            app.typeKey("g", modifierFlags: [])
            try await fixture.wait { app.windows.firstMatch.identifier == "review" }
            XCTAssertTrue(reference.exists)
            app.typeKey("r", modifierFlags: [])
            try await fixture.wait { candidate.isHittable && reference.isHittable }
            try await fixture.expectPhoto(2)
            app.typeKey("o", modifierFlags: [])
            try await fixture.wait { fixture.preview.scrollViews["Photo viewer"].exists && !reference.exists }
            app.typeKey(.escape, modifierFlags: [])
            try await fixture.wait { !fixture.preview.exists }
        }
    }

    func testViewLettersStayInFindAndCaption() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        app.typeKey("f", modifierFlags: .command)
        let find = app.searchFields["filenameFilter"]
        try await fixture.wait { find.exists }
        find.typeText("rghveE")
        try await fixture.wait { find.value as? String == "rghveE" }
        XCTAssertFalse(fixture.preview.exists)
        app.typeKey(.escape, modifierFlags: [])
        try await fixture.wait { !find.exists }
        app.typeKey("r", modifierFlags: [])
        try await fixture.expectPhoto(1)
        app.typeKey("i", modifierFlags: [])
        let caption = fixture.preview.textViews["Caption"]
        try await fixture.wait { caption.exists && caption.debugDescription.contains("Keyboard Focused") }
        caption.typeText("rghveE")
        try await fixture.wait { caption.value as? String == "rghveE" }
        XCTAssertFalse(fixture.preview.scrollViews["Reference photo viewer"].exists)
    }

    func testJobLogCopiesTheFullReportFromItsToolbar() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        let clipboard = NSPasteboard(name: .init("FrameReviewLogTest-" + UUID().uuidString))
        defer { clipboard.releaseGlobally() }
        fixture.app.launchEnvironment["FRAME_REVIEW_UI_PASTEBOARD"] = clipboard.name.rawValue
        try await fixture.start(openPreview: false)

        let firstPhoto = fixture.gridPhoto(1)
        fixture.app.typeKey("t", modifierFlags: [])
        try await fixture.wait { (firstPhoto.value as? String)?.contains(", Tagged,") == true }
        fixture.app.typeKey("z", modifierFlags: .command)
        try await fixture.wait { (firstPhoto.value as? String)?.contains(", Untagged,") == true }
        fixture.app.typeKey("j", modifierFlags: .command)

        let log = fixture.app.windows["Log"]
        let copy = log.buttons["jobLogCopyFull"]
        try await fixture.wait { copy.exists && copy.isHittable }
        try await fixture.wait { log.staticTexts["Undid"].exists }
        copy.click()
        try await fixture.wait { clipboard.string(forType: .string) != nil }
        let report = try XCTUnwrap(clipboard.string(forType: .string))
        let lines = report.split(separator: "\n")
        let header = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(lines.first).utf8)) as? [String: Any])
        XCTAssertEqual(header["type"] as? String, "Frame Review Job Log")
        let events = try lines.dropFirst().map { try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        XCTAssertTrue(events.contains { $0?["step"] as? String == "Undo" })
        XCTAssertTrue(events.contains { $0?["step"] as? String == "Undid" })
    }

    func testJobLogExpandsTheFilesOfAVerifiedCopy() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        let name = ReviewUIFixture.filename(1)
        let expected = fixture.root.appending(path: "Selects").appending(path: name)

        app.typeKey("y", modifierFlags: .command)
        let copy = app.windows["Copy Photos"]
        let options = copy.textFields["Folder Name"]
        try await fixture.wait { options.exists }
        app.typeKey("2", modifierFlags: .command)
        try await fixture.wait { (options.value as? String)?.contains("Selects") == true }
        app.typeKey(.return, modifierFlags: [])
        try await fixture.wait { !copy.exists && FileManager.default.fileExists(atPath: expected.path) }

        app.typeKey("j", modifierFlags: .command)
        let log = app.windows["Log"]
        try await fixture.wait { log.exists && log.buttons["jobLogCopyFull"].exists }
        let activity = log.staticTexts.matching(NSPredicate(format: "value == %@", "Copy Photos · Done")).firstMatch
        do {
            try await fixture.wait { activity.exists && activity.isHittable }
        } catch {
            add(XCTAttachment(string: log.debugDescription))
            throw error
        }
        activity.click()
        let files = log.buttons["jobLogTransferFiles"]
        try await fixture.wait { files.exists && files.isHittable }
        let completed = log.descendants(matching: .any).matching(NSPredicate(
            format: "value CONTAINS %@ OR label CONTAINS %@", name, name)).firstMatch
        XCTAssertFalse(completed.exists)
        files.click()
        do {
            try await fixture.wait { files.value as? String == "Expanded" && completed.exists }
        } catch {
            add(XCTAttachment(string: log.debugDescription))
            throw error
        }
    }

    func testSidebarContextMenuOpensTheClickedFolder() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        let child = fixture.root.appending(path: "Child", directoryHint: .isDirectory)
        let photo = fixture.root.appending(path: ReviewUIFixture.filename(1))
        try FileManager.default.copyItem(at: photo, to: child.appending(path: "Child Photo.jpg"))
        try await fixture.start(openPreview: false)

        let app = fixture.app
        let contact = app.windows["review"]
        let sidebar = contact.outlines["folderSidebar"]
        let rootDisclosure = sidebar.disclosureTriangles.firstMatch
        let rootRow = sidebar.staticTexts[fixture.root.lastPathComponent]
        let childRow = sidebar.buttons[child.lastPathComponent]
        let childPhoto = fixture.gridPhoto(named: "Child Photo.jpg")
        try await fixture.wait { rootDisclosure.exists && rootDisclosure.isHittable }
        rootDisclosure.click()
        try await fixture.wait { childRow.exists && childRow.isHittable }

        childRow.rightClick()
        let open = app.menuItems["Open in Slug:"]
        try await fixture.wait { open.exists && open.isEnabled }
        XCTAssertEqual(contact.title, fixture.root.lastPathComponent)
        open.click()
        try await fixture.wait { contact.title == child.lastPathComponent && childPhoto.exists }

        XCUIElement.perform(withKeyModifiers: .control) { rootRow.click() }
        try await fixture.wait { open.exists && open.isEnabled }
        open.click()
        try await fixture.wait { contact.title == fixture.root.lastPathComponent && !childPhoto.exists }
    }

    func testSidebarContextMenuOpensTheClickedFolderInFinder() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        let folderName = "FrameReview Finder " + UUID().uuidString
        let folder = fixture.root.appending(path: folderName, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let window = XCUIApplication(bundleIdentifier: "com.apple.finder").windows[folderName]
        defer { if window.exists { window.buttons[XCUIIdentifierCloseWindow].firstMatch.click() } }
        try await fixture.start(openPreview: false)

        let app = fixture.app
        let contact = app.windows["review"]
        let sidebar = contact.outlines["folderSidebar"]
        let rootDisclosure = sidebar.disclosureTriangles.firstMatch
        try await fixture.wait { rootDisclosure.exists && rootDisclosure.isHittable }
        rootDisclosure.click()
        let row = sidebar.buttons[folderName]
        try await fixture.wait { row.exists && row.isHittable }
        row.rightClick()
        let open = app.menuItems["Open in Finder"]
        try await fixture.wait { open.exists && open.isEnabled }
        open.click()

        try await fixture.wait { window.exists }
        XCTAssertEqual(contact.title, fixture.root.lastPathComponent)
    }

    func testFolderActionsFromTheSidebarAndStatusBar() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        let files = FileManager.default
        let child = fixture.root.appending(path: "Child", directoryHint: .isDirectory)
        let name = "Renamed " + UUID().uuidString
        let renamed = fixture.root.appending(path: name, directoryHint: .isDirectory)
        let copy = fixture.root.appending(path: "Child copy", directoryHint: .isDirectory)
        let photo = "Child Photo.jpg"
        try files.copyItem(at: fixture.root.appending(path: ReviewUIFixture.filename(1)), to: child.appending(path: photo))
        let trash = try files.url(for: .trashDirectory, in: .userDomainMask, appropriateFor: child, create: false)
            .appending(path: name, directoryHint: .isDirectory)
        try await fixture.start(openPreview: false)
        let app = fixture.app
        let contact = app.windows["review"]
        let sidebar = contact.outlines["folderSidebar"]
        let rootDisclosure = sidebar.disclosureTriangles.firstMatch
        let row = sidebar.buttons[child.lastPathComponent]
        try await fixture.wait { rootDisclosure.exists && rootDisclosure.isHittable }
        rootDisclosure.click()
        try await fixture.wait { row.exists && row.isHittable }

        row.rightClick()
        let duplicate = app.menuItems["Duplicate"]
        try await fixture.wait { duplicate.exists && duplicate.isEnabled }
        duplicate.click()
        try await fixture.wait { files.fileExists(atPath: copy.appending(path: photo).path) }
        XCTAssertEqual(contact.title, fixture.root.lastPathComponent)

        row.click()
        let current = contact.staticTexts["folder-navigation-current"]
        try await fixture.wait { contact.title == child.lastPathComponent && current.exists && current.isHittable }
        let breadcrumb = current.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        breadcrumb.rightClick()
        let info = app.menuItems["Get Info"]
        try await fixture.wait { info.exists && info.isEnabled }
        info.click()
        let done = app.buttons["Done"]
        try await fixture.wait { done.exists && done.isHittable }
        done.click()

        breadcrumb.rightClick()
        let rename = app.menuItems["Rename"]
        try await fixture.wait { rename.exists && rename.isEnabled }
        rename.click()
        let field = app.textFields["folderRenameName"]
        try await fixture.wait { field.exists && field.isHittable }
        field.click()
        app.typeKey("a", modifierFlags: .command)
        field.typeText(name)
        contact.sheets.firstMatch.buttons["Rename"].click()
        try await fixture.wait { contact.title == name && files.fileExists(atPath: renamed.appending(path: photo).path) }
        XCTAssertFalse(files.fileExists(atPath: child.path))

        breadcrumb.rightClick()
        let move = contact.menuItems["trash"]
        try await fixture.wait { move.exists && move.isEnabled }
        move.click()
        try await fixture.wait { !files.fileExists(atPath: renamed.path) && files.fileExists(atPath: trash.appending(path: photo).path) }
        XCTAssertFalse(app.buttons["Move to Trash"].exists)
        try await fixture.wait { !current.exists && !sidebar.buttons[name].exists }
        XCTAssertTrue(files.fileExists(atPath: copy.appending(path: photo).path))

        app.typeKey("z", modifierFlags: .command)
        try await fixture.wait {
            files.fileExists(atPath: renamed.appending(path: photo).path) && !files.fileExists(atPath: trash.path)
        }
        XCTAssertTrue(files.fileExists(atPath: copy.appending(path: photo).path))
    }

    func testFinderFileDropUsesTheOpenFolderAndRespectsOption() async throws {
        let folder = ReviewUIFixture.scratchDirectory.appending(path: "Slug-Finder-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Assignment-\(UUID()).txt")
        try Data("Finder file contents".utf8).write(to: file)
        try await checkFinderDrop(file, acrossVolumes: false)
    }

    func testFinderFileDropAcrossVolumesRespectsCommand() async throws {
        guard let path = ProcessInfo.processInfo.environment["FRAME_REVIEW_UI_FINDER_FILE"] else {
            throw XCTSkip("Run run-ui-tests.sh with TEST_RUNNER_FRAME_REVIEW_TEST_BACKUP_VOLUME for a cross-volume drag.")
        }
        try await checkFinderDrop(URL(filePath: path), acrossVolumes: true)
    }

    private func checkFinderDrop(_ file: URL, acrossVolumes: Bool) async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        let manager = FileManager.default
        let output = fixture.root.appending(path: file.lastPathComponent)
        let bytes = try Data(contentsOf: file)
        XCTAssertEqual(bytes, Data("Finder file contents".utf8))
        try await fixture.start(openPreview: false)
        let grid = fixture.app.scrollViews["contact-sheet-scroll"]
        let finder = XCUIApplication(bundleIdentifier: "com.apple.finder")
        let window = finder.windows[file.deletingLastPathComponent().lastPathComponent]
        defer { if window.exists { window.buttons[XCUIIdentifierCloseWindow].firstMatch.click() } }
        NSWorkspace.shared.activateFileViewerSelecting([file])
        try await fixture.wait { window.exists }
        let item = window.descendants(matching: .any).matching(
            NSPredicate(format: "value BEGINSWITH %@ OR title BEGINSWITH %@ OR label BEGINSWITH %@",
                        file.deletingPathExtension().lastPathComponent, file.deletingPathExtension().lastPathComponent,
                        file.deletingPathExtension().lastPathComponent)).firstMatch
        let targets = [0.9, 0.1, 0.5].flatMap { x in [0.75, 0.32].map { y in
            grid.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y))
        } }
        for copy in [true, false] {
            finder.activate()
            try await fixture.wait { item.exists && item.isHittable }
            // Activating Finder can bring other Finder windows in front of the grid.
            let windows = finder.windows.allElementsBoundByIndex.map { $0.frame.insetBy(dx: -10, dy: -10) }
            let point = try XCTUnwrap(targets.first { target in
                let location = target.screenPoint
                return !windows.contains { $0.contains(location) }
            }, "Finder covers the drop targets on the Contact Sheet")
            let modifiers: XCUIElement.KeyModifierFlags = acrossVolumes ? (copy ? [] : .command) : (copy ? .option : [])
            XCUIElement.perform(withKeyModifiers: modifiers) {
                item.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.5))
                    .click(forDuration: 0.28, thenDragTo: point, withVelocity: .slow, thenHoldForDuration: 0.3)
            }
            try await fixture.wait { manager.fileExists(atPath: output.path) }
            XCTAssertEqual(try Data(contentsOf: output), bytes)
            if !copy { try await fixture.wait { !manager.fileExists(atPath: file.path) } }
            XCTAssertEqual(manager.fileExists(atPath: file.path), copy)
            fixture.app.activate()
            fixture.app.typeKey("z", modifierFlags: .command)
            try await fixture.wait { manager.fileExists(atPath: file.path) && !manager.fileExists(atPath: output.path) }
            XCTAssertEqual(try Data(contentsOf: file), bytes)
        }
    }

    func testCancelOpenFolderPreservesTheSelectedPhoto() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        let contact = app.windows["review"]
        let first = fixture.gridPhoto(1)
        app.typeKey("o", modifierFlags: .command)
        let choose = app.buttons["Open Folder"].firstMatch
        try await fixture.wait { choose.exists }
        app.typeKey(.escape, modifierFlags: [])
        try await fixture.wait { !choose.exists && first.isHittable }
        XCTAssertEqual(contact.title, fixture.root.lastPathComponent)
        XCTAssertTrue((first.value as? String)?.hasPrefix("Selected,") == true)
    }

    func testContactSheetDragsMoveAndOptionCopyPhotosToSidebarFolder() async throws {
        try await exercisePhotoDrag(openThroughWelcome: true)
    }

    func testDragToExpandedSubfolderMovesOrCopiesThePair() async throws {
        try await exercisePhotoDrag(openThroughWelcome: false)
    }

    private func exercisePhotoDrag(openThroughWelcome: Bool) async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        let destination = fixture.root.appending(path: "Child", directoryHint: .isDirectory)
        let stems = [2, 3].map { String(ReviewUIFixture.filename($0).dropLast(4)) }
        let sidecar = Data("""
            <x:xmpmeta xmlns:x="adobe:ns:meta/">
                <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
                    <rdf:Description rdf:about=""/>
                </rdf:RDF>
            </x:xmpmeta>
            """.utf8)
        for stem in stems {
            try sidecar.write(to: fixture.root.appending(path: stem + ".xmp"))
        }

        let app = fixture.app
        let contact = app.windows["review"]
        let sidebar = contact.outlines["folderSidebar"]
        if openThroughWelcome {
            app.launch()
            try await fixture.wait { app.textFields["commandPaletteSearch"].exists }
            func openFolder(_ folder: URL) async throws {
                app.typeKey("o", modifierFlags: .command)
                let choose = app.buttons["Open Folder"].firstMatch
                try await fixture.wait { choose.exists }
                app.typeKey("g", modifierFlags: [.command, .shift])
                app.typeKey("a", modifierFlags: .command)
                app.typeText(folder.path)
                app.typeKey(.return, modifierFlags: [])
                try await fixture.wait { choose.isEnabled }
                choose.click()
                try await fixture.wait { contact.title == folder.lastPathComponent && !app.textFields["commandPaletteSearch"].exists }
            }

            try await openFolder(destination)
            try await openFolder(fixture.root)
            if !sidebar.exists { app.typeKey("i", modifierFlags: [.command, .shift]) }
        } else {
            try await fixture.start(openPreview: false, selectFirstPhoto: false)
            let disclosure = sidebar.disclosureTriangles.firstMatch
            try await fixture.wait { disclosure.isHittable }
            disclosure.click()
        }
        let folder = sidebar.buttons[destination.lastPathComponent]
        try await fixture.wait { folder.exists && folder.isHittable }

        for (stem, copy) in zip(stems, [false, true]) {
            let photo = fixture.gridPhoto(named: stem + ".jpg")
            try await fixture.wait { photo.exists && photo.isHittable }
            let names = [stem + ".jpg", stem + ".xmp"]
            let originals = names.map { fixture.root.appending(path: $0) }
            let transferred = names.map { destination.appending(path: $0) }
            let contents = try originals.map { try Data(contentsOf: $0) }
            let from = photo.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
            let to = folder.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            XCUIElement.perform(withKeyModifiers: copy ? .option : []) {
                from.click(forDuration: 0.25, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.4)
            }

            try await fixture.wait {
                transferred.allSatisfy { FileManager.default.fileExists(atPath: $0.path) } &&
                    (copy || originals.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
            }
            XCTAssertEqual(try transferred.map { try Data(contentsOf: $0) }, contents)
            if copy {
                XCTAssertEqual(try originals.map { try Data(contentsOf: $0) }, contents)
            }
        }
    }

    private func chooseIngestFolder(_ url: URL, in fixture: ReviewUIFixture, destinationName: String? = nil) async throws {
        let app = fixture.app
        let ingest = app.windows["ingest"]
        ingest.buttons[destinationName == nil ? "Add Folder…" : "Add Destination…"].click()
        let choose = ingest.sheets.buttons[destinationName == nil ? "Add" : "Choose Folder"].firstMatch
        try await fixture.wait(timeout: .seconds(20)) { choose.exists }
        app.typeKey("g", modifierFlags: [.command, .shift])
        app.typeKey("a", modifierFlags: .command)
        app.typeText(url.path)
        app.typeKey(.return, modifierFlags: [])
        try await fixture.wait { choose.isEnabled }
        choose.click()
        try await fixture.wait { !choose.exists }
        if let destinationName {
            let field = ingest.sheets.textFields.firstMatch
            try await fixture.wait { field.exists }
            let volume = try XCTUnwrap(url.resourceValues(forKeys: [.volumeNameKey]).volumeName)
            XCTAssertEqual(field.value as? String, "\(volume) — \(url.lastPathComponent)")
            field.click()
            app.typeKey("a", modifierFlags: .command)
            field.typeText(destinationName)
            try await fixture.wait { field.value as? String == destinationName }
            app.typeKey(.return, modifierFlags: [])
            try await fixture.wait { !field.exists }
        }
    }

    private func hasCheckState(_ checkbox: XCUIElement, checked: Bool) -> Bool {
        checkbox.exists && String(describing: checkbox.value ?? "") == (checked ? "1" : "0")
    }

    func testIngestLocationGlobesKeepManualValuesAndOnlyToggleTheirOwnField() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        app.typeKey("g", modifierFlags: .command)
        let ingest = app.windows["ingest"]
        try await fixture.wait { ingest.exists }
        let city = ingest.textFields["City"]
        let globe = ingest.checkBoxes["City from GPS"]
        let checkbox = ingest.checkBoxes["Apply City"]
        for title in ["City", "State/Province", "Country"] {
            XCTAssertTrue(ingest.checkBoxes["\(title) from GPS"].exists)
        }
        city.click()
        city.typeText("Boston")
        try await fixture.wait { self.hasCheckState(checkbox, checked: true) }
        XCTAssertTrue(hasCheckState(globe, checked: false))
        globe.click()
        try await fixture.wait { city.value as? String == "" }
        XCTAssertTrue(hasCheckState(globe, checked: true))
        XCTAssertTrue(hasCheckState(checkbox, checked: true))
        globe.click()
        try await fixture.wait { city.value as? String == "Boston" }
        XCTAssertTrue(hasCheckState(globe, checked: false))
        checkbox.click()
        try await fixture.wait { self.hasCheckState(checkbox, checked: false) }
        XCTAssertEqual(city.value as? String, "Boston")
        XCTAssertTrue(hasCheckState(ingest.checkBoxes["Apply State/Province"], checked: true))
        XCTAssertTrue(hasCheckState(ingest.checkBoxes["Apply Country"], checked: true))
    }

    func testIngestDestinationDragKeepsChecksAndMinusOnlyRemovesTheEntry() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        let app = fixture.app
        let ingest = app.windows["ingest"]
        let first = fixture.root.appending(path: "Working", directoryHint: .isDirectory)
        let second = fixture.root.appending(path: "Second", directoryHint: .isDirectory)
        for folder in [first, second] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        try await fixture.start(openPreview: false)
        app.typeKey("g", modifierFlags: .command)
        try await fixture.wait { ingest.exists }
        try await chooseIngestFolder(first, in: fixture, destinationName: "Studio")
        try await chooseIngestFolder(second, in: fixture, destinationName: "Archive")
        let studio = ingest.checkBoxes["Studio"]
        let archive = ingest.checkBoxes["Archive"]
        try await fixture.wait { self.hasCheckState(studio, checked: true) && self.hasCheckState(archive, checked: true) }
        XCTAssertLessThan(studio.frame.minY, archive.frame.minY)
        let checked = XCTAttachment(screenshot: ingest.screenshot())
        checked.name = "Checked destinations"
        checked.lifetime = .keepAlways
        add(checked)
        let from = archive.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.5))
        let to = studio.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.1))
        from.click(forDuration: 0.25, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.35)
        try await fixture.wait { archive.frame.minY < studio.frame.minY }
        XCTAssertTrue(hasCheckState(archive, checked: true))
        XCTAssertTrue(hasCheckState(studio, checked: true))
        ingest.buttons["Cancel"].click()
        try await fixture.wait { !ingest.exists }
        app.typeKey("g", modifierFlags: .command)
        try await fixture.wait { self.hasCheckState(archive, checked: false) && self.hasCheckState(studio, checked: false) }
        XCTAssertLessThan(archive.frame.minY, studio.frame.minY)
        app.typeKey(.tab, modifierFlags: [])
        app.typeKey(.downArrow, modifierFlags: [])
        app.typeKey(" ", modifierFlags: [])
        try await fixture.wait { self.hasCheckState(studio, checked: true) }
        XCTAssertTrue(hasCheckState(archive, checked: false))
        app.typeKey(.tab, modifierFlags: [])
        app.typeText("Assignment")
        try await fixture.wait { (ingest.textFields.firstMatch.value as? String) == "Assignment" }
        app.typeKey(.tab, modifierFlags: .shift)
        app.typeKey(.upArrow, modifierFlags: [])
        let snapshot = XCTAttachment(screenshot: ingest.screenshot())
        snapshot.name = "Ingest destination order"
        snapshot.lifetime = .keepAlways
        add(snapshot)
        ingest.buttons["Remove Archive from Destinations"].click()
        try await fixture.wait { self.hasCheckState(studio, checked: true) && !archive.exists }
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
    }

    func testStopAndContinueIngestInBothActivityPopovers() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        let source = fixture.root.appending(path: "Card", directoryHint: .isDirectory)
        let output = fixture.root.appending(path: "Working", directoryHint: .isDirectory)
        for folder in [source, output] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false) }
        let names = (1...32).map(ReviewUIFixture.filename)
        for name in names { try FileManager.default.copyItem(at: fixture.root.appending(path: name), to: source.appending(path: name)) }
        let app = fixture.app
        app.launchEnvironment["FRAME_REVIEW_UI_PACED_INGEST"] = "YES"
        try await fixture.start(openPreview: false)
        app.typeKey("g", modifierFlags: .command)
        let ingest = app.windows["ingest"]
        try await fixture.wait { ingest.exists }
        try await chooseIngestFolder(source, in: fixture)
        try await chooseIngestFolder(output, in: fixture, destinationName: "Working")
        ingest.textFields.firstMatch.click()
        ingest.textFields.firstMatch.typeText("Assignment")
        try await startIngest(in: fixture)
        func copies() -> [URL] {
            let files = FileManager.default.enumerator(at: output, includingPropertiesForKeys: nil)
            return files?.compactMap { $0 as? URL }.filter { $0.pathExtension.lowercased() == "jpg" } ?? []
        }
        let stop = app.buttons["reviewFooterStopJob"].firstMatch
        let resume = app.buttons["reviewFooterContinueIngest"].firstMatch
        let contact = app.windows["review"]
        try await fixture.wait(timeout: .seconds(15)) { !ingest.exists && !copies().isEmpty }
        contact.buttons["reviewFooterActivity"].click()
        try await fixture.wait { stop.exists && stop.isEnabled }
        stop.click()
        try await fixture.wait { resume.exists && resume.isEnabled }
        XCTAssertFalse(stop.exists)
        let kept = copies()
        XCTAssertLessThan(kept.count, names.count)
        resume.click()
        try await fixture.wait { stop.exists && stop.isEnabled && copies().count > kept.count }
        app.typeKey(.escape, modifierFlags: [])
        let name = try XCTUnwrap(kept.first?.lastPathComponent)
        let photo = fixture.gridPhoto(named: name)
        try await fixture.wait { photo.exists && photo.isHittable }
        photo.click()
        app.typeKey("r", modifierFlags: [])
        let preview = app.windows.containing(.scrollView, identifier: "Photo viewer").firstMatch
        try await fixture.wait { preview.exists }
        preview.buttons["reviewFooterActivity"].click()
        try await fixture.wait { stop.exists && stop.isEnabled }
        stop.click()
        try await fixture.wait { resume.exists && resume.isEnabled }
        resume.click()
        try await fixture.wait(timeout: .seconds(30)) { copies().count == names.count && !stop.exists && !resume.exists }
        XCTAssertTrue(Set(kept).isSubset(of: Set(copies())))
    }

    private func startIngest(in fixture: ReviewUIFixture) async throws {
        let start = fixture.app.windows["ingest"].buttons["Start"]
        try await fixture.wait { start.isHittable && start.isEnabled }
        start.click()
    }

    func testIncrementalIngestSkipsACompletedCaptureAtANewDestination() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        let source = fixture.root.appending(path: "Ingest Source", directoryHint: .isDirectory)
        let first = fixture.root.appending(path: "First Ingest Output", directoryHint: .isDirectory)
        let second = fixture.root.appending(path: "Second Ingest Output", directoryHint: .isDirectory)
        for folder in [source, first, second] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let image = fixture.root.appending(path: ReviewUIFixture.filename(1))
        try FileManager.default.copyItem(at: image, to: source.appending(path: "Original.jpg"))
        try await fixture.start(openPreview: false)

        let app = fixture.app
        let ingest = app.windows["ingest"]
        func openIngest() async throws {
            app.typeKey("g", modifierFlags: .command)
            try await fixture.wait { ingest.exists }
        }
        func copies(in folder: URL) throws -> [URL] {
            let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil))
            return enumerator.compactMap { $0 as? URL }.filter { $0.pathExtension.lowercased() == "jpg" }
        }

        try await openIngest()
        try await chooseIngestFolder(source, in: fixture)
        try await chooseIngestFolder(first, in: fixture, destinationName: "Working")
        ingest.textFields.firstMatch.click()
        ingest.textFields.firstMatch.typeText("Workflow")
        try await startIngest(in: fixture)
        let commands = app.windows["review"].toolbars.buttons["Find Commands"].firstMatch
        try await fixture.wait(timeout: .seconds(15)) {
            (try? copies(in: first).count) == 1 && !ingest.exists && commands.isEnabled
        }
        let published = try XCTUnwrap(try copies(in: first).first)
        XCTAssertEqual(try Data(contentsOf: published), try Data(contentsOf: image))

        try await openIngest()
        try await chooseIngestFolder(source, in: fixture)
        let working = ingest.checkBoxes["Working"]
        try await fixture.wait { self.hasCheckState(working, checked: true) }
        working.click()
        try await fixture.wait { self.hasCheckState(working, checked: false) }
        let check = working.coordinate(withNormalizedOffset: CGVector(dx: 0.03, dy: 0.5))
        check.click()
        try await fixture.wait { self.hasCheckState(working, checked: true) }
        let title = working.coordinate(withNormalizedOffset: CGVector(dx: 0.32, dy: 0.5))
        title.click()
        try await fixture.wait { self.hasCheckState(working, checked: false) }
        try await chooseIngestFolder(second, in: fixture, destinationName: "Other")
        try await fixture.wait { self.hasCheckState(ingest.checkBoxes["Other"], checked: true) }
        XCTAssertEqual(String(describing: ingest.checkBoxes["Incremental Ingest"].value ?? ""), "1")
        try await startIngest(in: fixture)
        try await fixture.wait(timeout: .seconds(15)) {
            ingest.staticTexts["No new photos to ingest. 1 already ingested."].exists
        }
        XCTAssertTrue(try copies(in: second).isEmpty)
        XCTAssertEqual(try Data(contentsOf: published), try Data(contentsOf: image))
    }

    func testSidebarReflowsAndFieldTitlesReorderInEverySection() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start()
        let preview = fixture.preview
        let caption = preview.textViews["Caption"]
        XCTAssertFalse(caption.exists)
        fixture.app.typeKey("i", modifierFlags: [])
        XCTAssertTrue(caption.waitForExistence(timeout: 5))
        caption.click()
        let divider = preview.descendants(matching: .any).matching(
            NSPredicate(format: "label == %@", "Details divider")).firstMatch
        let dividerStart = divider.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        dividerStart.click(forDuration: 0.25, thenDragTo: dividerStart.withOffset(CGVector(dx: -380, dy: 0)),
                           withVelocity: .slow, thenHoldForDuration: 0.35)
        let headline = preview.textViews["Headline"]
        try await fixture.wait { headline.frame.minX > caption.frame.maxX }
        XCTAssertTrue(caption.debugDescription.contains("Keyboard Focused"))

        func title(_ name: String) -> XCUIElement { preview.staticTexts["inspector-field-title-" + name] }
        func toggleSection(_ name: String) {
            // The accessibility frame includes the heading. Target the native chevron.
            let leading = preview.disclosureTriangles[name].coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5))
            leading.withOffset(CGVector(dx: 26, dy: 0)).click()
        }
        func move(_ name: String, before target: String) {
            let start = title(name).coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.5))
            let destination = title(target).coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.05))
            start.click(forDuration: 0.25, thenDragTo: destination, withVelocity: .slow, thenHoldForDuration: 0.35)
        }
        move("Headline", before: "Caption")
        try await fixture.wait { title("Headline").frame.minX < title("Caption").frame.minX }
        XCTAssertFalse(preview.textFields["Credit"].exists)
        toggleSection("Extended Metadata")
        try await fixture.wait { title("Credit").exists && title("City").exists }
        move("Credit", before: "City")
        try await fixture.wait { title("Credit").frame.minY < title("Country").frame.minY }
        fixture.app.typeKey("c", modifierFlags: [.command, .shift])
        fixture.app.menuBars.menuBarItems["Metadata"].click()
        try await fixture.wait { fixture.app.menuItems["Paste Metadata"].isEnabled }
        fixture.app.typeKey(.escape, modifierFlags: [])
        fixture.app.typeKey("v", modifierFlags: [.command, .shift])
        try await fixture.wait { preview.buttons["Discard"].exists && title("Credit").exists }
        XCTAssertTrue(preview.buttons["Choose fields for Metadata"].exists)
        XCTAssertLessThan(title("Caption").frame.minX, title("Headline").frame.minX)
        XCTAssertFalse(title("XMP Label").exists)
        XCTAssertFalse(title("City").exists)
        move("Headline", before: "Caption")
        try await fixture.wait { title("Headline").frame.minX < title("Caption").frame.minX }
        preview.buttons["Discard"].click()
        try await fixture.wait { caption.exists && title("Credit").exists }
        XCTAssertLessThan(title("Headline").frame.minX, title("Caption").frame.minX)
        XCTAssertLessThan(title("Credit").frame.minY, title("Country").frame.minY)
        toggleSection("Extended Metadata")
        try await fixture.wait { !preview.textFields["Credit"].exists }
        toggleSection("Photo Info")
        try await fixture.wait { title("ISO").exists && title("Aperture").exists }
        move("ISO", before: "Aperture")
        try await fixture.wait { title("ISO").frame.minY < title("Aperture").frame.minY }
    }

    func testOpeningAFolderByReturnOrClickMovesFocusToTheGrid() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        let child = fixture.root.appending(path: "Child")
        for index in 1...2 {
            try FileManager.default.copyItem(at: fixture.root.appending(path: ReviewUIFixture.filename(index)),
                                             to: child.appending(path: "Select_\(index).jpg"))
        }
        try await fixture.start(openPreview: false, selectFirstPhoto: false)
        let contact = fixture.app.windows["review"]
        let folders = contact.outlines["folderSidebar"]
        try await fixture.wait { folders.exists && folders.debugDescription.contains("Keyboard Focused") }
        fixture.app.typeKey(.rightArrow, modifierFlags: [])
        try await fixture.wait { folders.buttons["Child"].exists }
        fixture.app.typeKey(.downArrow, modifierFlags: [])
        XCTAssertEqual(contact.title, fixture.root.lastPathComponent)
        XCTAssertTrue(folders.debugDescription.contains("Keyboard Focused"))
        fixture.app.typeKey(.return, modifierFlags: [])
        let second = fixture.gridPhoto(named: "Select_2.jpg")
        try await fixture.wait { contact.title == "Child" && second.exists }
        try await fixture.moveInGrid(.rightArrow, to: second)
        fixture.app.typeKey(.tab, modifierFlags: .shift)
        try await fixture.wait { folders.debugDescription.contains("Keyboard Focused") }
        fixture.app.typeKey(.upArrow, modifierFlags: [])
        XCTAssertEqual(contact.title, "Child")
        folders.buttons[fixture.root.lastPathComponent].click()
        let rootSecond = fixture.gridPhoto(2)
        try await fixture.wait { contact.title == fixture.root.lastPathComponent && rootSecond.exists }
        try await fixture.moveInGrid(.rightArrow, to: rootSecond)
    }

    func testContactSheetTabCyclesThroughFoldersPhotosAndMetadata() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false, selectFirstPhoto: false)
        let contact = fixture.app.windows["review"]
        // A narrow Contact Sheet hides Folders when Details opens. This test needs both.
        if contact.frame.width < 860 {
            let growLeft = contact.frame.minX > 260
            let edge = contact.coordinate(withNormalizedOffset: CGVector(dx: growLeft ? 0 : 1, dy: 0.75))
            edge.click(forDuration: 0.25, thenDragTo: edge.withOffset(CGVector(dx: growLeft ? -260 : 260, dy: 0)))
        }
        let folders = contact.outlines["folderSidebar"]
        try await fixture.wait { folders.exists && folders.debugDescription.contains("Keyboard Focused") }
        fixture.app.typeKey(.tab, modifierFlags: [])
        fixture.app.typeKey("i", modifierFlags: .command)
        let metadata = contact.disclosureTriangles["Metadata"]
        try await fixture.wait { metadata.isHittable }
        metadata.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5))
            .withOffset(CGVector(dx: 26, dy: 0)).click()
        fixture.app.typeKey(.tab, modifierFlags: [])
        let caption = contact.textViews["Caption"]
        try await fixture.wait { caption.exists && caption.debugDescription.contains("Keyboard Focused") }
        fixture.app.typeKey(.tab, modifierFlags: [])
        let headline = contact.textViews["Headline"]
        try await fixture.wait { headline.debugDescription.contains("Keyboard Focused") }
        fixture.app.typeKey(.tab, modifierFlags: [])
        let keywords = contact.descendants(matching: .any).matching(NSPredicate(
            format: "label == %@ AND (elementType == %d OR elementType == %d)", "Keywords",
            XCUIElement.ElementType.textView.rawValue, XCUIElement.ElementType.textField.rawValue)).firstMatch
        try await fixture.wait { keywords.debugDescription.contains("Keyboard Focused") }
        fixture.app.typeKey(.tab, modifierFlags: [])
        try await fixture.wait { folders.debugDescription.contains("Keyboard Focused") }
        fixture.app.typeKey(.tab, modifierFlags: [])
        let first = fixture.gridPhoto(1)
        let second = fixture.gridPhoto(2)
        try await fixture.moveInGrid(.rightArrow, to: second)
        try await fixture.moveInGrid(.leftArrow, to: first)
        fixture.app.typeKey(.tab, modifierFlags: .shift)
        try await fixture.wait { folders.debugDescription.contains("Keyboard Focused") }
        fixture.app.typeKey(.tab, modifierFlags: .shift)
        try await fixture.wait { keywords.debugDescription.contains("Keyboard Focused") }
        fixture.app.typeKey(.tab, modifierFlags: .shift)
        try await fixture.wait { headline.debugDescription.contains("Keyboard Focused") }
        fixture.app.typeKey(.tab, modifierFlags: .shift)
        try await fixture.wait { caption.debugDescription.contains("Keyboard Focused") }
        fixture.app.typeKey(.tab, modifierFlags: .shift)
        fixture.app.typeKey("i", modifierFlags: [.command, .shift])
        fixture.app.typeKey(.tab, modifierFlags: .shift)
        try await fixture.wait { keywords.debugDescription.contains("Keyboard Focused") }
        fixture.app.typeKey(.tab, modifierFlags: [])
        fixture.app.typeKey("i", modifierFlags: .command)
        let tabModifiers: [XCUIElement.KeyModifierFlags] = [[], .shift, []]
        for modifiers in tabModifiers {
            fixture.app.typeKey(.tab, modifierFlags: modifiers)
            try await fixture.moveInGrid(.rightArrow, to: second)
            try await fixture.moveInGrid(.leftArrow, to: first)
        }
    }

    func testDefaultBracketShortcutsSaveBothWaysAndKeepTheSameFieldFocused() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start()
        fixture.app.typeKey("i", modifierFlags: [])
        fixture.app.typeKey(.tab, modifierFlags: [])
        let headline = fixture.preview.textViews["Headline"]
        try await fixture.wait { headline.exists && headline.debugDescription.contains("Keyboard Focused") }
        headline.typeText("First headline")
        fixture.app.typeKey(.leftArrow, modifierFlags: .command)
        headline.typeText("Start ")
        fixture.app.typeKey(.rightArrow, modifierFlags: .command)
        headline.typeText(" end")
        XCTAssertEqual(headline.value as? String, "Start First headline end")
        try await fixture.expectPhoto(1)

        fixture.app.typeKey("]", modifierFlags: .command)
        try await fixture.expectPhoto(2)
        try await fixture.wait { headline.exists && headline.debugDescription.contains("Keyboard Focused") }
        XCTAssertEqual(headline.value as? String, "")
        headline.typeText("Second headline")
        fixture.app.typeKey("[", modifierFlags: .command)
        try await fixture.expectPhoto(1)
        try await fixture.wait {
            headline.debugDescription.contains("Keyboard Focused")
                && headline.value as? String == "Start First headline end"
        }
        XCTAssertEqual(try savedMetadata("headline", for: 1, in: fixture), "Start First headline end")
        XCTAssertEqual(try savedMetadata("headline", for: 2, in: fixture), "Second headline")
    }

    func testCaptionUsesSelectionUntilInspection() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        let sheet = app.windows["review"]
        let caption = sheet.textViews["Caption"]
        func editing(_ index: Int) -> Bool {
            let details = "Details for \(ReviewUIFixture.filename(index))"
            return sheet.descendants(matching: .any).matching(NSPredicate(format: "label == %@", details)).firstMatch.exists
                && caption.exists && caption.debugDescription.contains("Keyboard Focused")
        }

        app.typeKey(.rightArrow, modifierFlags: [])
        app.typeKey(.rightArrow, modifierFlags: [])
        app.typeKey("i", modifierFlags: [])
        try await fixture.wait { editing(1) }
        XCTAssertFalse(sheet.staticTexts["metadata-editing-target"].exists)
        caption.typeText("Chosen photo")
        app.typeKey("]", modifierFlags: .command)
        try await fixture.wait { editing(2) && fixture.gridPhoto(2).isSelected }
        XCTAssertFalse(fixture.gridPhoto(1).isSelected)
        try await fixture.wait { (try? self.savedMetadata("description", for: 1, in: fixture)) == "Chosen photo" }
        app.typeKey(.escape, modifierFlags: [])
        app.typeKey(.rightArrow, modifierFlags: [])
        app.typeKey(.return, modifierFlags: [])
        try await fixture.expectPhoto(3)
        app.typeKey("i", modifierFlags: [])
        let inspected = fixture.preview.textViews["Caption"]
        try await fixture.wait { inspected.exists && inspected.debugDescription.contains("Keyboard Focused") }
        XCTAssertFalse(fixture.preview.staticTexts["metadata-editing-target"].exists)
        inspected.typeText("Inspected photo")
        app.typeKey("s", modifierFlags: .command)
        try await fixture.wait { (try? self.savedMetadata("description", for: 3, in: fixture)) == "Inspected photo" }
        XCTAssertTrue(fixture.gridPhoto(2).isSelected)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.sidecar(for: 2).path))
    }

    func testDefaultMetadataClipboardShortcutsPasteToPhotoAndSelection() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start()
        fixture.app.typeKey("i", modifierFlags: [])
        let caption = fixture.preview.textViews["Caption"]
        XCTAssertTrue(caption.waitForExistence(timeout: 5))
        caption.typeText("Copied photo caption")
        fixture.app.typeKey("c", modifierFlags: [.command, .shift])
        fixture.app.typeKey("]", modifierFlags: .command)
        try await fixture.expectPhoto(2)
        try await fixture.wait { caption.exists && caption.debugDescription.contains("Keyboard Focused") }
        fixture.app.menuBars.menuBarItems["Metadata"].click()
        try await fixture.wait { fixture.app.menuItems["Paste Metadata"].isEnabled }
        fixture.app.typeKey(.escape, modifierFlags: [])
        fixture.app.typeKey("v", modifierFlags: [.command, .shift])
        let apply = fixture.preview.buttons["Apply"]
        let includeCaption = fixture.preview.checkBoxes["include-metadata-Caption"]
        try await fixture.wait { apply.exists && includeCaption.exists }
        XCTAssertFalse(apply.isEnabled)
        for title in ["Check All", "Check Populated Fields", "Uncheck All"] {
            XCTAssertTrue(fixture.preview.buttons[title].exists)
        }
        assertNoMarksInMetadataEditor(fixture.preview)
        XCTAssertFalse(fixture.preview.staticTexts["metadata-editing-target"].exists)
        XCTAssertFalse(fixture.preview.staticTexts["Replace Metadata"].exists)
        let staged = fixture.preview.textViews["selection-caption"]
        XCTAssertEqual(staged.value as? String, "Copied photo caption")
        includeCaption.click()
        try await fixture.wait { apply.isEnabled }
        let panel = fixture.preview.descendants(matching: .any).matching(identifier: "editorial-metadata-editor").firstMatch
        let screenshot = XCTAttachment(screenshot: panel.exists ? panel.screenshot() : fixture.preview.screenshot())
        screenshot.name = "Paste with only Caption checked"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        staged.click()
        fixture.app.typeKey("a", modifierFlags: .command)
        staged.typeText("Temporary change")
        XCTAssertEqual(staged.value as? String, "Temporary change")
        fixture.app.typeKey(.return, modifierFlags: [])
        staged.typeText("Second line")
        XCTAssertEqual(staged.value as? String, "Temporary change\nSecond line")
        XCTAssertTrue(apply.isEnabled)
        fixture.preview.buttons["Discard"].click()
        try await fixture.wait { !apply.exists && caption.exists }
        XCTAssertEqual(caption.value as? String, "")
        fixture.app.typeKey("v", modifierFlags: [.command, .shift])
        try await fixture.wait { includeCaption.exists && !apply.isEnabled }
        includeCaption.click()
        try await fixture.wait { apply.isEnabled && staged.value as? String == "Copied photo caption" }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.sidecar(for: 2).path))
        fixture.app.typeKey(.return, modifierFlags: [])
        try await fixture.wait { (try? self.savedMetadata("description", for: 2, in: fixture)) == "Copied photo caption" }

        fixture.app.typeKey("g", modifierFlags: [])
        let grid = fixture.app.scrollViews["contact-sheet-scroll"]
        XCTAssertTrue(grid.waitForExistence(timeout: 5))
        let second = fixture.gridPhoto(2)
        second.click()
        fixture.app.typeKey("d", modifierFlags: .command)
        fixture.app.typeKey(.rightArrow, modifierFlags: .shift)
        fixture.app.typeKey("v", modifierFlags: [.command, .shift])
        let review = fixture.app.windows["review"]
        let batchApply = review.buttons["Apply"]
        try await fixture.wait { review.buttons["Apply"].isEnabled && review.checkBoxes["include-metadata-Caption"].exists }
        XCTAssertFalse(review.buttons["Apply to 2 Photos"].exists)
        XCTAssertTrue(review.buttons["Check Populated Fields"].exists)
        let count = review.staticTexts["metadata-editing-target"]
        XCTAssertTrue(count.value as? String == "2 selected photos" || count.label == "2 selected photos")
        assertNoMarksInMetadataEditor(review)
        fixture.app.menuBars.menuBarItems["Review"].click()
        fixture.app.menuItems["Next Photo"].click()
        let decision = review.sheets.firstMatch
        XCTAssertFalse(decision.exists)
        XCTAssertTrue(review.buttons["Apply"].isEnabled)
        fixture.app.menuBars.menuBarItems["Window"].click()
        fixture.app.menuItems["Preview"].firstMatch.click()
        try await fixture.wait {
            decision.buttons["Apply to 2 Photos"].exists && decision.buttons["Discard"].exists
        }
        XCTAssertEqual(decision.buttons.count, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.sidecar(for: 3).path))
        fixture.app.typeKey(.return, modifierFlags: [])
        try await fixture.wait {
            !decision.exists && !batchApply.isEnabled
                && (try? self.savedMetadata("description", for: 2, in: fixture)) == "Copied photo caption"
                && (try? self.savedMetadata("description", for: 3, in: fixture)) == "Copied photo caption"
        }
        try await fixture.expectPhoto(4)
        fixture.preview.buttons[XCUIIdentifierCloseWindow].click()
        try await fixture.wait { !fixture.preview.exists && batchApply.exists }
        // The same editor stays open on the selection with the photos' own values.
        let headline = review.textViews["selection-headline"]
        let checkHeadline = review.checkBoxes["include-metadata-Headline"]
        try await fixture.wait {
            headline.exists && batchApply.exists && !batchApply.isEnabled
                && review.textViews["selection-caption"].value as? String == "Copied photo caption"
        }
        assertNoMarksInMetadataEditor(review)
        headline.click()
        headline.typeText("For both photos")
        try await fixture.wait { batchApply.isEnabled && checkHeadline.exists && checkHeadline.isEnabled }
        let selectionPanel = review.descendants(matching: .any).matching(identifier: "editorial-metadata-editor").firstMatch
        let batchScreenshot = XCTAttachment(screenshot: selectionPanel.screenshot())
        batchScreenshot.name = "Batch with Headline checked automatically"
        batchScreenshot.lifetime = .keepAlways
        add(batchScreenshot)
        checkHeadline.click()
        try await fixture.wait { !batchApply.isEnabled && headline.value as? String == "For both photos" }
        checkHeadline.click()
        try await fixture.wait { batchApply.isEnabled }
        batchApply.click()
        try await fixture.wait {
            (try? self.savedMetadata("headline", for: 2, in: fixture)) == "For both photos"
                && (try? self.savedMetadata("headline", for: 3, in: fixture)) == "For both photos"
        }
        try await fixture.wait { !batchApply.isEnabled && headline.value as? String == "For both photos" }
        let fourth = fixture.gridPhoto(4)
        fourth.click()
        XCTAssertTrue(batchApply.exists && second.isSelected && !fourth.isSelected)
        fixture.app.typeKey("d", modifierFlags: .command)
        try await fixture.wait { !batchApply.exists && !review.textViews["selection-caption"].exists }
        // The I shortcut in Preview temporarily revealed its own Caption editor.
        // Reveal it here as well if the contact sheet started with Metadata collapsed.
        if !review.textViews["Caption"].exists { fixture.app.typeKey("i", modifierFlags: []) }
        try await fixture.wait { review.textViews["Caption"].exists }
        fixture.app.typeKey("v", modifierFlags: [.command, .shift])
        fixture.app.typeKey("s", modifierFlags: .command)
        try await fixture.wait { (try? self.savedMetadata("description", for: 4, in: fixture)) == "Copied photo caption" }
        XCTAssertNil(try savedMetadata("headline", for: 4, in: fixture))

        try await fixture.wait { !review.buttons["Apply"].exists && review.textViews["Caption"].exists }
        fixture.app.typeKey("v", modifierFlags: [.command, .shift])
        try await fixture.wait { review.buttons["Check All"].exists }
        review.buttons["Check All"].click()
        let status = review.buttons["reviewFooterWarning"]
        try await fixture.wait { review.buttons["Uncheck All"].exists && status.exists && status.label.contains("Will clear") }
        XCTAssertFalse(review.staticTexts["Will clear"].firstMatch.exists)
        XCTAssertTrue(review.checkBoxes["include-metadata-Credit"].exists)
        XCTAssertTrue(review.checkBoxes["include-metadata-Copyright"].exists)
        review.buttons["Check Populated Fields"].click()
        try await fixture.wait {
            review.buttons["Apply"].isEnabled && (!status.exists || !status.label.contains("Will clear"))
        }
        XCTAssertEqual(review.checkBoxes["include-metadata-Caption"].value as? Int, 1)
        XCTAssertEqual(review.checkBoxes["include-metadata-Credit"].value as? Int, 0)
        review.buttons["Uncheck All"].click()
        try await fixture.wait { !review.buttons["Apply"].isEnabled }
        let edited = review.textViews["selection-caption"]
        edited.click()
        fixture.app.typeKey("a", modifierFlags: .command)
        edited.typeText("Edited for this photo")
        try await fixture.wait { review.buttons["Apply"].isEnabled }
        review.buttons["Apply"].click()
        try await fixture.wait { (try? self.savedMetadata("description", for: 4, in: fixture)) == "Edited for this photo" }
    }

    private func assertNoMarksInMetadataEditor(_ window: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(window.staticTexts["Marks"].exists, file: file, line: line)
        XCTAssertFalse(window.disclosureTriangles["Marks"].exists, file: file, line: line)
        XCTAssertFalse(window.descendants(matching: .any).matching(identifier: "inspector-selection-marks").firstMatch.exists,
                       file: file, line: line)
    }

    private func savedMetadata(_ field: String, for index: Int, in fixture: ReviewUIFixture) throws -> String? {
        let document = try XMLDocument(contentsOf: fixture.sidecar(for: index))
        let propertyName = field == "headline" ? "Headline" : field
        let path = field == "description"
            ? "//*[local-name()='description']/*[local-name()='Alt']/*[local-name()='li']"
            : "//*[local-name()='\(propertyName)'] | //@*[local-name()='\(propertyName)']"
        let nodes = try document.nodes(forXPath: path)
        return nodes.first?.stringValue
    }

    func testMetadataTabOrderAndHidingAnotherPaneKeepFieldFocus() async throws {
        let fixture = try ReviewUIFixture(showsFolders: true)
        defer { fixture.stop() }
        try await fixture.start()
        let folders = fixture.preview.outlines["folderSidebar"]
        try await fixture.wait { folders.exists && folders.debugDescription.contains("Keyboard Focused") }
        fixture.app.typeKey(.tab, modifierFlags: [])
        fixture.app.typeKey("i", modifierFlags: [])
        let caption = fixture.preview.textViews["Caption"]
        try await fixture.wait { caption.exists && caption.debugDescription.contains("Keyboard Focused") }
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
        try await fixture.wait { folders.debugDescription.contains("Keyboard Focused") }
        fixture.app.typeKey(.tab, modifierFlags: [])
        fixture.app.typeKey(.rightArrow, modifierFlags: [])
        try await fixture.expectPhoto(2)
        fixture.app.typeKey(.leftArrow, modifierFlags: [])
        try await fixture.expectPhoto(1)
        fixture.app.typeKey(.tab, modifierFlags: [])
        try await fixture.wait { caption.debugDescription.contains("Keyboard Focused") }
        fixture.app.typeKey(.tab, modifierFlags: .shift)
        fixture.app.typeKey(.rightArrow, modifierFlags: [])
        try await fixture.expectPhoto(2)
        fixture.app.typeKey(.leftArrow, modifierFlags: [])
        try await fixture.expectPhoto(1)
        fixture.app.typeKey(.tab, modifierFlags: .shift)
        try await fixture.wait { folders.debugDescription.contains("Keyboard Focused") }
        fixture.app.typeKey(.tab, modifierFlags: .shift)
        try await fixture.wait { keywords.debugDescription.contains("Keyboard Focused") }
        fixture.app.typeKey("i", modifierFlags: [.command, .shift])
        try await fixture.wait { keywords.debugDescription.contains("Keyboard Focused") }
        fixture.app.typeKey("i", modifierFlags: .command)
        fixture.app.typeKey(.rightArrow, modifierFlags: [])
        try await fixture.expectPhoto(2)
    }

    func testSavedCaptionUndoAndRedoInPreview() async throws {
        try await verifyCaptionUndoAndRedo(openPreview: true)
    }

    func testSavedCaptionUndoAndRedoInContactSheet() async throws {
        try await verifyCaptionUndoAndRedo(openPreview: false)
    }

    private func verifyCaptionUndoAndRedo(openPreview: Bool) async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: openPreview)
        fixture.app.typeKey("i", modifierFlags: [])
        let window = openPreview ? fixture.preview : fixture.app.windows.firstMatch
        let caption = window.textViews["Caption"]
        let status = window.staticTexts["reviewFooterStatusMessage"]
        let jpeg = fixture.root.appending(path: ReviewUIFixture.filename(1))
        let sidecar = fixture.sidecar(for: 1)
        let originalImage = try Data(contentsOf: jpeg)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path))

        func captionIsFocused() -> Bool {
            caption.exists && caption.debugDescription.contains("Keyboard Focused")
        }
        func statusMatches(_ text: String) -> Bool {
            status.exists && (status.label == text || status.value as? String == text)
        }
        try await fixture.wait { captionIsFocused() }
        caption.typeText("P")
        XCTAssertEqual(caption.value as? String, "P")
        fixture.app.typeKey("s", modifierFlags: .command)
        try await fixture.wait {
            guard let document = try? XMLDocument(contentsOf: sidecar),
                  let values = try? document.nodes(forXPath: "//*[local-name()='description']/*[local-name()='Alt']/*[local-name()='li']")
            else { return false }
            return values.first?.stringValue == "P" && captionIsFocused()
        }
        let savedBytes = try Data(contentsOf: sidecar)

        fixture.app.typeKey("z", modifierFlags: .command)
        try await fixture.wait {
            !FileManager.default.fileExists(atPath: sidecar.path)
                && captionIsFocused()
                && (caption.value as? String ?? "").isEmpty
                && statusMatches("Undid caption edit")
        }

        fixture.app.typeKey("z", modifierFlags: [.command, .shift])
        try await fixture.wait {
            (try? Data(contentsOf: sidecar)) == savedBytes
                && captionIsFocused()
                && caption.value as? String == "P"
                && statusMatches("Redid caption edit")
        }
        XCTAssertEqual(try Data(contentsOf: jpeg), originalImage)
    }

    func testTwentyCaptionSavesHaveExactReadbackAndKeepFieldFocus() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start()
        fixture.app.typeKey("i", modifierFlags: [])
        let caption = fixture.preview.textViews["Caption"]
        XCTAssertTrue(caption.waitForExistence(timeout: 5))
        let sidecar = fixture.sidecar(for: 1)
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

    func testContactSheetFilenameDoubleClickAndDownArrow() async throws {
        try await checkInlineFilenameEditing(inPreview: false)
    }

    func testPreviewFilmstripFilenameDoubleClickAndFinishModes() async throws {
        try await checkInlineFilenameEditing(inPreview: true)
    }

    private func checkInlineFilenameEditing(inPreview: Bool) async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: inPreview)
        let window = inPreview ? fixture.preview : fixture.app.windows["review"]
        func tile(_ index: Int) -> XCUIElement {
            inPreview ? fixture.filmstripPhoto(index) : fixture.gridPhoto(index)
        }
        let first = tile(1)
        let other = tile(2)
        let original = fixture.root.appending(path: ReviewUIFixture.filename(1))
        let editor = window.textFields["Filename"]
        let newStem = "Frame_Renamed"
        let renamed = fixture.root.appending(path: newStem).appendingPathExtension(original.pathExtension)
        func filenameBadge() -> XCUICoordinate {
            first.coordinate(withNormalizedOffset: .init(dx: 0, dy: 1)).withOffset(.init(dx: 20, dy: -11))
        }

        try await fixture.wait { first.isHittable && other.isHittable }
        let center = first.frame.midX
        filenameBadge().click()
        XCTAssertFalse(editor.exists)
        if inPreview {
            other.click()
            try await fixture.expectPhoto(2)
        } else {
            try await fixture.wait { first.isSelected }
            let below = try XCTUnwrap((2...32).lazy.map { fixture.gridPhoto($0) }.first { next in
                next.exists && next.frame.midY > first.frame.midY && abs(next.frame.midX - center) < 2
            })
            try await fixture.moveInGrid(.downArrow, to: below)
            XCTAssertTrue(first.isSelected)
        }

        enum Finish { case escape, blur, submit }
        for finish in [Finish.escape, .blur, .submit] {
            try await fixture.wait { first.isHittable }
            if inPreview {
                // Wait for the filmstrip to center on the current photo before clicking.
                let current = finish == .blur ? first : other
                try await fixture.wait { abs(current.frame.midX - center) <= 1 }
            }
            filenameBadge().doubleClick()
            try await fixture.wait { editor.exists && editor.value as? String == original.lastPathComponent }
            // Send keys to the app without clicking the editor. This only produces the
            // expected filename if it already has focus and selected exactly the stem.
            fixture.app.typeText(newStem)
            try await fixture.wait { editor.exists && editor.value as? String == renamed.lastPathComponent }
            switch finish {
            case .escape: fixture.app.typeKey(.escape, modifierFlags: [])
            case .blur: other.click()
            case .submit: fixture.app.typeKey(.return, modifierFlags: [])
            }
            try await fixture.wait { !editor.exists }
            if finish == .submit {
                try await fixture.wait { FileManager.default.fileExists(atPath: renamed.path) }
                XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
            } else {
                XCTAssertTrue(FileManager.default.fileExists(atPath: original.path))
                XCTAssertFalse(FileManager.default.fileExists(atPath: renamed.path))
            }
        }
    }

    func testFinderOpenWithAPhotoInANewFolder() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try fixture.launch()
        let app = fixture.app
        let filename = ReviewUIFixture.filename(4)
        let original = fixture.root.appending(path: filename)
        let before = try Data(contentsOf: original)
        let item = fixture.gridPhoto(named: filename)
        try await fixture.openWith([original])
        let grant = app.buttons["Open"].firstMatch
        try await fixture.wait { item.exists || grant.exists }
        if !item.exists {
            let prompt = app.staticTexts.matching(NSPredicate(format: "value CONTAINS %@", fixture.root.lastPathComponent)).firstMatch
            try await fixture.wait { prompt.exists && grant.isEnabled }
            grant.click()
        }
        try await fixture.wait { item.exists && item.isSelected }
        XCTAssertFalse(app.textFields["commandPaletteSearch"].firstMatch.exists)
        XCTAssertEqual(try Data(contentsOf: original), before)
    }

    func testOpeningFilesAndBrowsingFilmstripLeavesFinderSelectionAvailableToCopy() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        let app = fixture.app
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        app.launchEnvironment["FRAME_REVIEW_UI_PASTEBOARD"] = clipboard.name.rawValue
        try await fixture.start(openPreview: false)
        let urls = [2, 4].map { fixture.root.appending(path: ReviewUIFixture.filename($0)) }
        try await fixture.openWith(urls)
        let chosen = urls.map { fixture.gridPhoto(named: $0.lastPathComponent) }
        try await fixture.wait { chosen.allSatisfy { $0.exists && $0.isSelected } }
        app.typeKey("r", modifierFlags: [])
        try await fixture.expectPhoto(2)
        let center = fixture.filmstripPhoto(2).frame.midX
        for (index, modifier) in [(3, XCUIElement.KeyModifierFlags.command), (5, .shift)] {
            let item = fixture.filmstripPhoto(index)
            try await fixture.wait { item.isHittable }
            XCUIElement.perform(withKeyModifiers: modifier) { item.click() }
            try await fixture.expectPhoto(index)
            try await fixture.wait { abs(item.frame.midX - center) <= 1 }
        }
        app.typeKey("a", modifierFlags: .command)
        app.typeKey("d", modifierFlags: .command)
        app.typeKey("c", modifierFlags: .command)
        try await fixture.wait { clipboard.string(forType: .string) == ReviewUIFixture.filename(5) }
        app.typeKey(.escape, modifierFlags: [])
        try await fixture.wait { !fixture.preview.exists && chosen.allSatisfy { $0.isSelected } }
        app.typeKey("c", modifierFlags: .command)
        try await fixture.wait { clipboard.string(forType: .string) == urls.map(\.lastPathComponent).joined(separator: "\n") }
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
            let tile = fixture.filmstripPhoto(current)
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
        try await fixture.wait { outline.debugDescription.contains("Keyboard Focused") }
        fixture.app.typeKey(.tab, modifierFlags: [])
        fixture.app.typeKey(.rightArrow, modifierFlags: [])
        try await fixture.expectPhoto(2)
        fixture.app.typeKey(.leftArrow, modifierFlags: [])
        try await fixture.expectPhoto(1)
        fixture.app.typeKey(.tab, modifierFlags: .shift)
        try await fixture.wait { outline.debugDescription.contains("Keyboard Focused") }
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
