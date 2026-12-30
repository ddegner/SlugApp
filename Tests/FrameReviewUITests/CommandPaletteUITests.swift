import AppKit
import XCTest

@MainActor
final class CommandPaletteUITests: XCTestCase {
    func testQuitFromStartupWithSearchFocused() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        let app = fixture.app
        app.launch()
        let search = app.textFields["commandPaletteSearch"].firstMatch
        try await fixture.wait { search.isHittable }
        XCTAssertFalse(app.sheets.firstMatch.exists)
        app.typeText("Log")
        try await fixture.wait { self.result("showLog", in: app).exists }
        app.typeKey("q", modifierFlags: .command)
        try await fixture.wait { app.state == .notRunning }
    }

    func testQuitFromFindCommandsInBothReviewWindows() async throws {
        for preview in [false, true] {
            let fixture = try ReviewUIFixture()
            defer { fixture.stop() }
            try await fixture.start(openPreview: preview)
            let app = fixture.app
            _ = try await openPalette(in: fixture)
            app.typeText("Log")
            try await fixture.wait { self.result("showLog", in: app).exists }
            let window = preview ? fixture.preview : app.windows["review"]
            XCTAssertTrue(window.textFields["commandPaletteSearch"].exists)
            XCTAssertFalse(app.sheets.firstMatch.exists)
            app.typeKey("q", modifierFlags: .command)
            try await fixture.wait { app.state == .notRunning }
        }
    }

    func testMenuQuitRemainsAvailableWhileSearching() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        _ = try await openPalette(in: fixture)
        app.typeText("Log")
        try await fixture.wait { self.result("showLog", in: app).isSelected }
        app.menuBars.menuBarItems["Slug:"].click()
        let quit = app.menuItems["Quit Slug:"]
        try await fixture.wait { quit.isEnabled }
        quit.click()
        try await fixture.wait { app.state == .notRunning }
    }

    func testQuitFromSearchStillAsksAboutPendingBatchEdits() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        let review = app.windows["review"]
        app.typeKey(.rightArrow, modifierFlags: .shift)
        try await fixture.wait { fixture.gridPhoto(1).isSelected && fixture.gridPhoto(2).isSelected }
        app.typeKey("i", modifierFlags: [])
        let caption = review.textViews["selection-caption"]
        try await fixture.wait { caption.isHittable }
        caption.click()
        app.typeText("Batch caption")
        try await fixture.wait { review.buttons["Apply"].isEnabled }
        let search = try await openPalette(in: fixture)
        app.typeText("Log")
        try await fixture.wait { search.value as? String == "Log" }
        app.typeKey("q", modifierFlags: .command)
        let decision = review.sheets.firstMatch
        try await fixture.wait { !search.exists && decision.buttons["Apply to 2 Photos"].exists && decision.buttons["Discard"].exists }
        XCTAssertFalse(app.windows["Log"].exists)
        decision.buttons["Discard"].click()
        try await fixture.wait { app.state == .notRunning }
        for index in 1...2 { XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.sidecar(for: index).path)) }
    }

    func testSearchTypingAndEscapeLeaveThePhotosAlone() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        let first = fixture.gridPhoto(1)
        let before = first.value as? String
        let search = try await openPalette(in: fixture)
        app.typeText("t5 r")
        try await fixture.wait { search.value as? String == "t5 r" }
        app.typeKey("a", modifierFlags: .command)
        app.typeText("Log")
        try await fixture.wait { search.value as? String == "Log" }
        app.typeKey("z", modifierFlags: .command)
        try await fixture.wait { search.value as? String != "Log" }
        app.typeKey(.escape, modifierFlags: [])
        try await fixture.wait { !search.exists }
        XCTAssertEqual(first.value as? String, before)
        XCTAssertTrue(first.isSelected)
        XCTAssertFalse(fixture.gridPhoto(2).isSelected)
        app.typeKey(.rightArrow, modifierFlags: [])
        app.typeKey(.return, modifierFlags: [])
        try await fixture.expectPhoto(2)
    }

    func testFirstOutsideClickFocusesPhotoAndKeepsSelection() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        let first = fixture.gridPhoto(1)
        let second = fixture.gridPhoto(2)
        app.typeKey(.rightArrow, modifierFlags: .shift)
        try await fixture.wait { first.isSelected && second.isSelected }
        app.typeKey(.rightArrow, modifierFlags: [])
        let search = try await openPalette(in: fixture)
        app.typeText("Export Photos")
        try await fixture.wait { self.result("exportPhotos", in: app).isSelected }
        let panel = palette(in: app).frame
        let target = try XCTUnwrap((4...32).first { index in
            let tile = fixture.gridPhoto(index)
            return tile.exists && !tile.frame.intersects(panel) && tile.isHittable
        })
        fixture.gridPhoto(target).click()
        try await fixture.wait { !search.exists }
        XCTAssertFalse(app.windows["export"].exists)
        XCTAssertTrue(first.isSelected && second.isSelected)
        XCTAssertFalse(fixture.gridPhoto(3).isSelected)
        XCTAssertFalse(fixture.gridPhoto(target).isSelected)
        app.typeKey(.return, modifierFlags: [])
        try await fixture.expectPhoto(target)
    }

    func testFirstToolbarClickClosesSearchAndChangesTheFilterOnce() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        fixture.app.launchArguments += ["-NSToolbar Configuration frame-review.contact-sheet", "{}"]
        try await fixture.start(openPreview: false)
        let app = fixture.app
        let untagged = app.windows["review"].toolbars.buttons["Show Untagged"].firstMatch
        try await fixture.wait { untagged.isHittable && !untagged.isSelected }
        let search = try await openPalette(in: fixture)
        app.typeText("Log")
        try await fixture.wait { self.result("showLog", in: app).exists }
        untagged.click()
        try await fixture.wait { !search.exists && untagged.isSelected }
        XCTAssertFalse(app.windows["Log"].exists)
        XCTAssertTrue(fixture.gridPhoto(1).isSelected)
    }

    func testDismissRestoresInsertionPointInCaption() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start()
        let app = fixture.app
        app.typeKey("i", modifierFlags: [])
        let caption = fixture.preview.textViews["Caption"]
        try await fixture.wait { caption.exists && caption.debugDescription.contains("Keyboard Focused") }
        app.typeText("AC")
        app.typeKey(.leftArrow, modifierFlags: [])
        let search = try await openPalette(in: fixture)
        app.typeText("Log")
        try await fixture.wait { search.value as? String == "Log" }
        app.typeKey("k", modifierFlags: .command)
        try await fixture.wait { !search.exists && caption.debugDescription.contains("Keyboard Focused") }
        app.typeText("B")
        try await fixture.wait { caption.value as? String == "ABC" }
    }

    func testSwitchingReviewWindowsDismissesSearchWithoutStealingFocus() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start()
        let app = fixture.app
        let search = try await openPalette(in: fixture)
        app.typeText("Log")
        try await fixture.wait { search.value as? String == "Log" }
        app.typeKey("`", modifierFlags: .command)
        try await fixture.wait { !search.exists && fixture.preview.exists }
        XCTAssertFalse(app.windows["Log"].exists)
        _ = try await openPalette(in: fixture)
        try await fixture.wait { app.windows["review"].textFields["commandPaletteSearch"].isHittable }
        XCTAssertTrue(fixture.gridPhoto(1).isSelected)
    }

    func testChoosingAnotherCommandDismissesSearch() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        let search = try await openPalette(in: fixture)
        app.typeText("Preview")
        app.typeKey("j", modifierFlags: .command)
        try await fixture.wait { app.windows["Log"].exists && !search.exists }
        XCTAssertFalse(fixture.preview.exists)
    }

    func testLaunchShowsOpenFolderAndIngestAndShortcutTogglesPalette() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        let app = fixture.app
        app.launch()

        let search = app.textFields["commandPaletteSearch"].firstMatch
        let setup = result("setCreatorDetails", in: app)
        let guide = result("printKeyboardShortcuts", in: app)
        let openFolder = result("openFolder", in: app)
        let ingest = result("ingest", in: app)
        let close = app.buttons["Close Find Commands"].firstMatch
        try await fixture.wait { search.isHittable && openFolder.isHittable && ingest.isHittable }
        XCTAssertEqual(search.placeholderValue, "Welcome to Slug:. What’s first?")
        XCTAssertTrue(setup.isHittable)
        XCTAssertTrue(guide.isHittable)
        XCTAssertTrue(setup.label.hasPrefix("Enter Creator Details"))
        XCTAssertTrue(guide.label.hasPrefix("Print keyboard shortcuts"))
        XCTAssertLessThan(setup.frame.minY, guide.frame.minY)
        XCTAssertLessThan(guide.frame.minY, openFolder.frame.minY)
        XCTAssertLessThan(openFolder.frame.minY, ingest.frame.minY)
        XCTAssertEqual(close.value as? String, "⌘K")
        XCTAssertGreaterThan(close.frame.minX, search.frame.midX)
        capturePalette(in: app, named: "Launch Suggestions")

        app.typeKey("k", modifierFlags: .command)
        try await fixture.wait { !search.exists }
        _ = try await openPalette(in: fixture)
        try await fixture.wait { guide.isHittable }
        XCTAssertFalse(setup.exists)
        XCTAssertEqual(search.placeholderValue, "Photos in a folder? Open Folder… (⌘O)")
        capturePalette(in: app, named: "Next Opening")
        app.typeText("Log")
        try await fixture.wait { self.result("showLog", in: app).exists }
        app.buttons["Clear Search"].click()
        try await fixture.wait { guide.isHittable }
        XCTAssertEqual(search.placeholderValue, "Photos in a folder? Open Folder… (⌘O)")
        app.typeKey("k", modifierFlags: .command)
        try await fixture.wait { !search.exists }

        _ = try await openPalette(in: fixture)
        try await fixture.wait { self.result("showShortcutHelp", in: app).isHittable }
        XCTAssertFalse(guide.exists)
        XCTAssertEqual(search.placeholderValue, "Tip: Drag and drop to reorder almost anything.")
        app.typeText("print shortcuts")
        try await fixture.wait { guide.isHittable }
        app.buttons["Clear Search"].click()
        try await fixture.wait { !guide.exists && openFolder.isHittable }
        close.click()
        try await fixture.wait { !search.exists }
    }

    func testOpeningShortcutGuideInPreviewStopsSuggestionsButKeepsSearch() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        let app = fixture.app
        app.launch()
        let preview = XCUIApplication(bundleIdentifier: "com.apple.Preview")
        let cards = preview.windows.matching(NSPredicate(format: "title BEGINSWITH %@", "Slug-Keyboard-Shortcuts-"))
        let existing = preview.state == .notRunning ? [] : cards.allElementsBoundByIndex.map(\.title)
        func newCard(excluding titles: [String]) async throws -> XCUIElement {
            let window = cards.matching(NSPredicate(format: "NOT (title IN %@)", titles)).firstMatch
            try await fixture.wait { preview.state == .runningForeground && window.exists }
            let title = window.title
            let card = preview.windows.matching(NSPredicate(format: "title == %@", title)).firstMatch
            let capture = XCTAttachment(screenshot: card.screenshot())
            capture.name = title
            capture.lifetime = .keepAlways
            add(capture)
            return card
        }
        let guide = result("printKeyboardShortcuts", in: app)
        try await fixture.wait { guide.isHittable }
        app.typeKey(.downArrow, modifierFlags: [])
        try await fixture.wait { guide.isSelected }
        app.typeKey(.return, modifierFlags: [])
        let first = try await newCard(excluding: existing)
        defer { if first.exists { first.buttons[XCUIIdentifierCloseWindow].firstMatch.click() } }
        XCTAssertFalse(app.textFields["commandPaletteSearch"].exists)
        app.activate()
        let search = try await openPalette(in: fixture)
        try await fixture.wait { self.result("showShortcutHelp", in: app).isHittable }
        XCTAssertFalse(guide.exists)
        app.typeText("print shortcuts")
        try await fixture.wait { guide.isHittable }

        app.buttons["Clear Search"].click()
        app.typeText("Open Folder")
        let open = result("openFolder", in: app)
        try await editShortcut(for: open, in: fixture)
        app.typeKey("b", modifierFlags: [.option, .command])
        let save = app.buttons["commandPaletteSaveShortcut"]
        try await fixture.wait { save.isEnabled }
        save.click()
        try await fixture.wait { search.exists && open.label.contains("⌥⌘B") }
        app.typeKey(.escape, modifierFlags: [])
        try await fixture.wait { !search.exists }
        app.menuBars.menuBarItems["Help"].click()
        app.menuItems["Print keyboard shortcuts"].click()
        let second = try await newCard(excluding: existing + [first.title])
        defer { if second.exists { second.buttons[XCUIIdentifierCloseWindow].firstMatch.click() } }
        XCTAssertTrue(first.exists)
        XCTAssertNotEqual(first.title, second.title)
    }

    func testLaunchSetupOpensCreatorDetailsAndStopsAfterSaving() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        let app = fixture.app
        app.launchEnvironment["SLUG_UI_RELAUNCH"] = "YES"
        app.launch()
        let setup = result("setCreatorDetails", in: app)
        try await fixture.wait { setup.isHittable }
        app.typeKey(.return, modifierFlags: [])
        let credit = app.textFields["Credit"].firstMatch
        let writer = app.textFields["Caption Writer"].firstMatch
        let save = app.buttons["Save Details"].firstMatch
        try await fixture.wait { credit.isHittable && writer.isHittable }
        credit.click()
        credit.typeText("J. Smith")
        try await fixture.wait { save.isEnabled }
        save.click()
        try await fixture.wait { !save.isEnabled }
        app.typeKey("w", modifierFlags: .command)
        try await fixture.wait { !credit.exists }
        app.terminate()
        app.launch()
        let open = result("openFolder", in: app)
        let ingest = result("ingest", in: app)
        try await fixture.wait { open.isHittable && ingest.isHittable }
        XCTAssertFalse(setup.exists)
        XCTAssertEqual(app.textFields["commandPaletteSearch"].firstMatch.placeholderValue, "Photos in a folder? Open Folder… (⌘O)")
        XCTAssertTrue(result("printKeyboardShortcuts", in: app).isHittable)
        XCTAssertLessThan(open.frame.minY, ingest.frame.minY)
        capturePalette(in: app, named: "Launch After Saving Creator Details")
        app.terminate()
        app.launchEnvironment.removeValue(forKey: "SLUG_UI_RELAUNCH")
        app.launch()
        try await fixture.wait { open.isHittable && ingest.isHittable }
        XCTAssertFalse(result("printKeyboardShortcuts", in: app).exists)
    }

    func testPaletteOpensInfoForCurrentFolderAndReturnsToItsSelection() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        let search = try await openPalette(in: fixture)
        app.typeText("get folder info")
        try await fixture.wait { self.result("folderInfo", in: app).exists }
        app.typeKey(.return, modifierFlags: [])
        let done = app.buttons["Done"].firstMatch
        try await fixture.wait { !search.exists && done.isHittable }
        let path = NSPredicate(format: "value == %@ OR label == %@", fixture.root.path, fixture.root.path)
        XCTAssertTrue(app.staticTexts.matching(path).firstMatch.exists)
        app.typeKey(.return, modifierFlags: [])
        let first = fixture.gridPhoto(1)
        try await fixture.wait { !done.exists && first.isHittable }
        XCTAssertTrue((first.value as? String)?.hasPrefix("Selected,") == true)
    }

    func testLookUpAndRunPreviewThenCancelBackToThePhoto() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app

        let search = try await openPalette(in: fixture)
        let panel = palette(in: app)
        try await fixture.wait { panel.exists }
        let initialHeight = panel.frame.height
        app.typeText("Loupe View")
        let preview = result("showPreview", in: app)
        try await fixture.wait { preview.exists && panel.frame.height < initialHeight - 50 }
        XCTAssertTrue(preview.label.contains("Preview"))
        XCTAssertFalse(preview.label.contains("Loupe View"))
        XCTAssertFalse(preview.label.contains("Window →"))
        XCTAssertTrue(preview.label.hasSuffix(", R"))
        let path = app.staticTexts["commandPaletteLocation"]
        XCTAssertEqual(path.value as? String ?? path.label, "Window → Preview")
        capturePalette(in: app, named: "Compact Loupe View")

        app.typeKey(.return, modifierFlags: [])
        try await fixture.wait { !search.exists && fixture.preview.exists }
        try await fixture.expectPhoto(1)

        let previewSearch = try await openPalette(in: fixture)
        app.typeText("Get Photos From Camera")
        try await fixture.wait { self.result("ingest", in: app).exists }
        app.typeKey(.escape, modifierFlags: [])
        try await fixture.wait { !previewSearch.exists && fixture.preview.exists }
        XCTAssertFalse(app.windows["Ingest"].exists)
        app.typeKey(.rightArrow, modifierFlags: [])
        try await fixture.expectPhoto(2)
    }

    func testToolbarSuggestionsFollowTheWindowAndDistinguishRatingFromFiltering() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        // AppKit stores toolbar customizations outside the fixture’s per-session defaults.
        fixture.app.launchArguments += ["-NSToolbar Configuration frame-review.contact-sheet", "{}"]
        try await fixture.start(openPreview: false)
        let app = fixture.app
        let commands = app.toolbars.buttons["Find Commands"].firstMatch
        try await fixture.wait { commands.exists && commands.isHittable && commands.isEnabled }
        XCTAssertFalse(app.toolbars.buttons["Find"].firstMatch.exists)
        XCTAssertFalse(app.toolbars.buttons["Ingest"].firstMatch.exists)
        XCTAssertFalse(app.toolbars.buttons["Export Photos"].firstMatch.exists)
        commands.click()
        let search = app.textFields["commandPaletteSearch"].firstMatch
        let preview = result("showPreview", in: app)
        try await fixture.wait { search.exists && preview.exists && self.result("focusCaption", in: app).exists }
        XCTAssertTrue(result("survey", in: app).exists)
        XCTAssertTrue(result("printKeyboardShortcuts", in: app).exists)
        XCTAssertFalse(result("moveToTrash", in: app).exists)
        capturePalette(in: app, named: "Contact Sheet Suggestions")
        commands.click()
        try await fixture.wait { !search.exists }
        commands.click()
        try await fixture.wait { search.isHittable }
        app.typeText("5 stars")
        let setter = result("rate5", in: app)
        let filter = result("filterRating5", in: app)
        try await fixture.wait { setter.exists && filter.exists }
        XCTAssertTrue(setter.label.contains("Set 5 Stars"))
        XCTAssertTrue(filter.label.contains("Toggle 5-Star Filter"))
        XCTAssertLessThan(setter.frame.minY, filter.frame.minY)
        capturePalette(in: app, named: "Rating and Filter")
        app.buttons["Clear Search"].click()
        try await fixture.wait { preview.exists && preview.isHittable }
        preview.click()
        try await fixture.wait { !search.exists && fixture.preview.exists }
        try await fixture.expectPhoto(1)

        let previewCommands = fixture.preview.toolbars.buttons["Find Commands"].firstMatch
        try await fixture.wait { previewCommands.exists && previewCommands.isHittable && previewCommands.isEnabled }
        previewCommands.click()
        try await fixture.wait { search.exists && self.result("toggleFit", in: app).exists }
        XCTAssertFalse(preview.exists)
        capturePalette(in: app, named: "Preview Suggestions")
        app.typeText("check focus")
        try await fixture.wait { self.result("zoomToEye", in: app).exists }
        app.typeKey(.escape, modifierFlags: [])
        try await fixture.wait { !search.exists }
    }

    func testCommandBarOpensHiddenIngestNamingOptionsAndFocusesFileNames() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        let search = try await openPalette(in: fixture)
        search.typeText("file names")
        let names = result("control-Ingest → Naming Options → File Names", in: app)
        try await fixture.wait { names.exists && names.isHittable }
        names.click()
        let ingest = app.windows["ingest"]
        let field = ingest.textFields["File Names"].firstMatch
        try await fixture.wait { field.exists && field.isHittable }
        app.typeKey("a", modifierFlags: .command)
        app.typeText("Pilot")
        try await fixture.wait { field.value as? String == "Pilot" }
        XCTAssertTrue(ingest.buttons["Start"].exists)
    }

    func testCardInsertionPreferenceIsOnlyInReviewSettings() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        let ingest = app.windows["ingest"]
        let title = "Open Ingest when a memory card is connected"
        app.typeKey("g", modifierFlags: .command)
        try await fixture.wait { ingest.checkBoxes["Incremental Ingest"].exists }
        for name in ["Open Ingest on card insertion", title] {
            let label = NSPredicate(format: "label == %@ OR title == %@ OR value == %@", name, name, name)
            XCTAssertFalse(ingest.descendants(matching: .any).matching(label).firstMatch.exists, name)
        }
        ingest.buttons["Cancel"].click()
        try await fixture.wait { !ingest.exists }

        let search = try await openPalette(in: fixture)
        search.typeText("card insertion")
        let setting = result("control-Settings → Review → Ingest → " + title, in: app)
        try await fixture.wait { setting.isHittable }
        setting.click()
        // The grouped Settings form exposes the label and switch as siblings.
        let row = app.groups.containing(NSPredicate(format: "value == %@", title))
        let toggle = row.children(matching: .switch).firstMatch
        try await fixture.wait { toggle.isHittable }
        XCTAssertFalse(ingest.exists)
        XCTAssertEqual(toggle.value as? Int, 0)
        toggle.click()
        try await fixture.wait { toggle.value as? Int == 1 }
    }

    func testSettingsReopensTheLastPaneAndEscapeKeepsThePhotoSelected() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        let window = app.windows.containing(.button, identifier: "Keyboard Shortcuts").firstMatch
        let metadata = window.toolbars.buttons["Metadata"].firstMatch
        let sidecar = window.checkBoxes["metadataWriteXMPSidecar"]

        app.typeKey(",", modifierFlags: .command)
        try await fixture.wait { metadata.isHittable }
        metadata.click()
        try await fixture.wait { sidecar.isHittable }
        app.typeKey(.escape, modifierFlags: [])
        try await fixture.wait { !window.exists }

        let search = try await openPalette(in: fixture)
        search.typeText("settings")
        let settings = result("settings", in: app)
        try await fixture.wait { settings.isHittable && settings.isSelected }
        XCTAssertEqual(settings.label, "Settings, ⌘,")
        app.typeKey(.return, modifierFlags: [])
        try await fixture.wait { !search.exists && sidecar.isHittable }
        app.typeKey(.escape, modifierFlags: [])
        try await fixture.wait { !window.exists }
        XCTAssertTrue(fixture.gridPhoto(1).isSelected)
    }

    func testCommandBarShowsMetadataPathAndOpensSettingsWithoutToggling() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        _ = try await openPalette(in: fixture)
        app.typeText("xmp sidecar")
        let path = app.staticTexts["commandPaletteLocation"]
        try await fixture.wait {
            path.exists && (path.value as? String ?? path.label) == "Settings → Metadata → Save changes to → Sidecar"
        }
        app.typeKey(.return, modifierFlags: [])
        let sidecar = app.checkBoxes["metadataWriteXMPSidecar"]
        try await fixture.wait { sidecar.exists && sidecar.isHittable }
        XCTAssertEqual(sidecar.value as? Int, 1)
    }

    func testCommandBarRevealsGeoapifyKeyWithoutEnablingOnlineLookup() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        let search = try await openPalette(in: fixture)
        search.typeText("geoapify api")
        let option = result("control-Settings → Location Data → Geoapify API key for reverse geocoding", in: app)
        try await fixture.wait { option.isHittable }
        option.click()
        let field = app.secureTextFields["locationAPIKey"]
        try await fixture.wait { field.isHittable && field.isEnabled }
        XCTAssertEqual(app.descendants(matching: .any)["locationOnline"].firstMatch.value as? Int, 0)
        XCTAssertTrue(app.buttons["Save Key"].exists)
        XCTAssertFalse(app.buttons["Enable"].exists)
    }

    func testCommandSearchOffersFeatureAndBugActionsOnlyWithoutMatches() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app

        let search = try await openPalette(in: fixture)
        let feature = app.buttons["commandPaletteFeature"]
        let bug = app.buttons["commandPaletteReportBug"]
        XCTAssertFalse(feature.exists || bug.exists)

        app.typeText("zzzzzzzzzz")
        try await fixture.wait { feature.isHittable && bug.isHittable }
        XCTAssertEqual(feature.label, "Suggest Feature")
        XCTAssertEqual(bug.label, "Report Bug")
        XCTAssertLessThan(feature.frame.minY, bug.frame.minY)
        XCTAssertFalse(feature.isSelected || bug.isSelected)
        app.typeKey(.return, modifierFlags: [])
        try await fixture.wait { search.isHittable && feature.isHittable && bug.isHittable }
        XCTAssertEqual(search.value as? String, "zzzzzzzzzz")
        app.typeKey(.downArrow, modifierFlags: [])
        try await fixture.wait { bug.isSelected }
        app.typeKey(.upArrow, modifierFlags: [])
        try await fixture.wait { feature.isSelected }

        app.buttons["Clear Search"].click()
        try await fixture.wait { search.exists && !feature.exists && !bug.exists }
        app.typeText("Loupe View")
        try await fixture.wait { self.result("showPreview", in: app).isHittable }
        XCTAssertFalse(feature.exists || bug.exists)
    }

    func testReportBugCopiesOnlyOnRequestAndReturnsToTheSameSearch() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        let app = fixture.app
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        app.launchEnvironment["FRAME_REVIEW_UI_PASTEBOARD"] = clipboard.name.rawValue
        XCTAssertTrue(clipboard.setString("Keep this", forType: .string))
        try await fixture.start(openPreview: false)

        // Put a real destination path in the Log without touching the clipboard.
        app.typeKey("y", modifierFlags: .command)
        let copy = app.windows["Copy Photos"]
        let folder = copy.textFields["Folder Name"]
        try await fixture.wait { folder.exists }
        app.typeKey("2", modifierFlags: .command)
        try await fixture.wait { (folder.value as? String)?.contains("Selects") == true }
        app.typeKey(.return, modifierFlags: [])
        let destination = fixture.root.appending(path: "Selects").appending(path: ReviewUIFixture.filename(1))
        try await fixture.wait { !copy.exists && FileManager.default.fileExists(atPath: destination.path) }

        let search = try await openPalette(in: fixture)
        let bug = app.buttons["commandPaletteReportBug"]
        let errors = app.buttons["bugReportCopyErrors"]
        let full = app.buttons["bugReportCopyFull"]
        let github = app.buttons["bugReportOpenIssue"]
        let feedback = app.staticTexts["bugReportFeedback"]
        app.typeText("report bug")
        try await fixture.wait { bug.isHittable }
        app.typeKey(.downArrow, modifierFlags: [])
        try await fixture.wait { bug.isSelected }
        app.typeKey(.return, modifierFlags: [])
        try await fixture.wait { errors.isHittable && full.isHittable && github.isHittable }
        XCTAssertEqual(clipboard.string(forType: .string), "Keep this")
        errors.click()
        try await fixture.wait { feedback.exists && (feedback.value as? String ?? feedback.label) == "No errors in the log." }
        XCTAssertEqual(clipboard.string(forType: .string), "Keep this")

        full.click()
        try await fixture.wait { clipboard.string(forType: .string)?.contains("Frame Review Job Log") == true }
        let report = try XCTUnwrap(clipboard.string(forType: .string))
        XCTAssertFalse(report.contains("report bug"))
        XCTAssertTrue(report.contains("[path]"))
        XCTAssertFalse(report.contains(fixture.root.lastPathComponent))
        XCTAssertTrue(github.isEnabled)
        app.typeKey(.escape, modifierFlags: [])
        try await fixture.wait { search.isHittable && bug.isHittable && !github.exists }
        XCTAssertEqual(search.value as? String, "report bug")
        XCTAssertFalse(bug.isSelected)
        bug.click()
        try await fixture.wait { github.isHittable && errors.isHittable && full.isHittable }
        XCTAssertEqual(clipboard.string(forType: .string), report)
    }

    func testRightClickChangesTheShortcutAndRunsWithTheNewKey() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app

        let search = try await openPalette(in: fixture)
        app.typeText("Loupe View")
        let preview = result("showPreview", in: app)
        try await editShortcut(for: preview, in: fixture)
        XCTAssertFalse(fixture.preview.exists)

        let record = app.buttons["commandPaletteRecordShortcut"]
        let save = app.buttons["commandPaletteSaveShortcut"]
        try await fixture.wait { record.exists && save.exists }
        XCTAssertFalse(save.isEnabled)
        app.typeKey("b", modifierFlags: [.option, .command])
        try await fixture.wait { save.isEnabled && record.label.contains("⌥⌘B") }
        save.click()
        try await fixture.wait { search.exists && preview.label.contains("⌥⌘B") }

        app.typeKey(.escape, modifierFlags: [])
        try await fixture.wait { !search.exists }
        app.typeKey("b", modifierFlags: [.option, .command])
        try await fixture.wait { fixture.preview.exists }
        try await fixture.expectPhoto(1)
    }

    func testConflictNamesTheCurrentCommandAndCanBeCancelledOrReplaced() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        let search = try await openPalette(in: fixture)
        app.typeText("Loupe View")
        let preview = result("showPreview", in: app)
        let replace = app.buttons["commandPaletteSaveShortcut"]
        let conflict = app.staticTexts["commandPaletteShortcutConflict"]

        try await editShortcut(for: preview, in: fixture)
        app.typeKey("j", modifierFlags: .command)
        try await fixture.wait { conflict.exists && replace.isEnabled }
        XCTAssertEqual(conflict.value as? String, "⌘J is assigned to Window → Log.")
        XCTAssertEqual(replace.label, "Replace Shortcut")
        app.typeKey(.return, modifierFlags: [])
        XCTAssertFalse(search.exists)
        app.buttons["Cancel"].click()
        try await fixture.wait { search.exists && preview.label.hasSuffix(", R") }
        app.buttons["Clear Search"].click()
        app.typeText("Log")
        let log = result("showLog", in: app)
        try await fixture.wait { log.exists && log.label.contains("⌘J") }

        app.buttons["Clear Search"].click()
        app.typeText("Loupe View")
        try await editShortcut(for: preview, in: fixture)
        app.typeKey("j", modifierFlags: .command)
        try await fixture.wait { conflict.exists && replace.isEnabled }
        replace.click()
        try await fixture.wait { search.exists && preview.label.contains("⌘J") }
        app.buttons["Clear Search"].click()
        app.typeText("Log")
        try await fixture.wait { log.exists && log.label.contains("Unassigned") }

        app.typeKey(.escape, modifierFlags: [])
        try await fixture.wait { !search.exists }
        app.typeKey("j", modifierFlags: .command)
        try await fixture.wait { fixture.preview.exists }
        try await fixture.expectPhoto(1)
    }

    func testResettingAnOccupiedShortcutOffersReplacementInSettings() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        let paletteSearch = try await openPalette(in: fixture)
        app.typeText("Log")
        let log = result("showLog", in: app)
        try await editShortcut(for: log, in: fixture)
        app.typeKey("r", modifierFlags: [])
        let paletteReplace = app.buttons["commandPaletteSaveShortcut"]
        try await fixture.wait { paletteReplace.exists && paletteReplace.label == "Replace Shortcut" }
        paletteReplace.click()
        try await fixture.wait { paletteSearch.exists && log.label.hasSuffix(", R") }
        app.typeKey(.escape, modifierFlags: [])
        try await fixture.wait { !paletteSearch.exists }

        app.typeKey(",", modifierFlags: .command)
        let shortcuts = app.windows.descendants(matching: .any)["Keyboard Shortcuts"].firstMatch
        try await fixture.wait { shortcuts.exists && shortcuts.isHittable }
        shortcuts.click()
        let search = app.textFields["Search keyboard shortcuts"]
        try await fixture.wait { search.exists && search.isHittable }
        search.click()
        app.typeText("Loupe View")
        let preview = app.buttons["Record Shortcut for Preview"]
        try await fixture.wait { preview.exists && preview.isHittable }
        XCTAssertEqual(preview.value as? String, "Unassigned")
        preview.click()
        try await fixture.wait { app.buttons["Recording Preview"].exists }
        app.typeKey("r", modifierFlags: [])

        let replace = app.buttons["Replace Shortcut"].firstMatch
        let message = "R is assigned to Window → Log."
        let conflict = app.staticTexts.matching(NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", message, message)).firstMatch
        try await fixture.wait { conflict.exists && replace.exists && replace.isEnabled }
        XCTAssertTrue((conflict.value as? String ?? conflict.label).contains("Move the shortcut to “Preview”?"))
        app.buttons["Cancel"].firstMatch.click()
        try await fixture.wait { !replace.exists && preview.value as? String == "Unassigned" }

        let manage = app.menuButtons["Manage Shortcut for Preview"].firstMatch
        try await fixture.wait { manage.exists && manage.isHittable }
        manage.click()
        app.menuItems["Reset Shortcut"].click()
        try await fixture.wait { conflict.exists && replace.exists && replace.isEnabled }
        replace.click()
        try await fixture.wait { preview.value as? String == "R" }
        search.click()
        app.typeKey("a", modifierFlags: .command)
        app.typeText("Log")
        let logShortcut = app.buttons["Record Shortcut for Log"]
        try await fixture.wait { logShortcut.exists && logShortcut.value as? String == "Unassigned" }
    }

    func testArrowAndReturnChooseThePickFilterWithoutTaggingAnotherPhoto() async throws {
        let fixture = try ReviewUIFixture()
        defer { fixture.stop() }
        try await fixture.start(openPreview: false)
        let app = fixture.app
        let first = fixture.gridPhoto(1)
        let second = fixture.gridPhoto(2)
        app.typeKey("t", modifierFlags: [])
        try await fixture.wait { (first.value as? String)?.contains(", Tagged,") == true }
        second.click()

        let search = try await openPalette(in: fixture)
        app.typeText("pick")
        try await fixture.wait { self.result("tag", in: app).exists && self.result("showTagged", in: app).exists }
        app.typeKey(.downArrow, modifierFlags: [])
        capturePalette(in: app, named: "Choosing Show Tagged")
        app.typeKey(.return, modifierFlags: [])
        try await fixture.wait { !search.exists && first.exists && !second.exists }
    }

    private func palette(in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "commandPalette").firstMatch
    }

    private func capturePalette(in app: XCUIApplication, named name: String) {
        let screenshot = XCTAttachment(screenshot: palette(in: app).screenshot())
        screenshot.name = name
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    private func openPalette(in fixture: ReviewUIFixture) async throws -> XCUIElement {
        fixture.app.typeKey("k", modifierFlags: .command)
        let search = fixture.app.textFields["commandPaletteSearch"].firstMatch
        try await fixture.wait { search.exists && search.isHittable }
        return search
    }

    private func result(_ command: String, in app: XCUIApplication) -> XCUIElement {
        app.buttons["commandPaletteResult.\(command)"].firstMatch
    }

    private func editShortcut(for row: XCUIElement, in fixture: ReviewUIFixture) async throws {
        try await fixture.wait { row.exists && row.isHittable }
        row.rightClick()
        let change = fixture.app.menuItems["Change Keyboard Shortcut…"]
        try await fixture.wait { change.exists && change.isEnabled }
        change.click()
        try await fixture.wait { fixture.app.buttons["commandPaletteRecordShortcut"].exists }
    }
}
