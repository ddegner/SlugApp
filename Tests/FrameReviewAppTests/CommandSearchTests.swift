import AppKit
import Testing
@testable import FrameReviewApp

struct CommandSearchTests {
    @Test func serverTrashCommandsUseTheirDisplayedNames() {
        for (command, title) in [(ShortcutCommand.moveToTrash, "Move to Server Trash"),
                                 (.trashFolder, "Move Folder to Server Trash")] {
            func find(_ text: String, remote: Bool) -> [CommandSearch.Result] {
                CommandSearch.results(for: text, among: ShortcutCommand.allCases,
                                      bindings: ShortcutPreset.builtIns[0].bindings, remote: remote)
            }
            let match = find(title, remote: true).first
            #expect(match?.command == command)
            #expect(match?.title == title)
            #expect(find("Trash", remote: true).contains { $0.command == command })
            #expect(find(command.title, remote: false).first?.title == command.title)
        }
    }

    @Test func controlSearchTeachesTheLocationAndKeepsTheCommandFirst() {
        let options = CommandSearch.OptionIndex(creatorFields: ["Credit", "Caption Writer", "Credit"])
        func lookup(_ query: String) -> [CommandSearch.Result] {
            CommandSearch.results(for: query, among: ShortcutCommand.allCases,
                                  bindings: ShortcutPreset.builtIns[0].bindings, options: options)
        }
        for (query, expected) in [("auto advance", CommandOption.advance), ("xmp sidecar", .xmp),
                                  ("reopen last folder", .reopenLastFolder), ("startup", .reopenLastFolder),
                                  ("look up missing location data", .autoLocation), ("natural earth", .autoLocation),
                                  ("offline city data", .cities), ("overture maps", .cities), ("add country", .cities),
                                  ("geoapify", .online), ("look up missing cities online", .online),
                                  ("geoapify api", .geoKey), ("reverse geocoding api", .geoKey),
                                  ("photo GPS on ingest", .autoLocation), ("use my location", .cities),
                                  ("caption writer", .creator("Caption Writer")),
                                  ("shortcut set", .shortcutSet), ("files to copy", .components),
                                  ("photo orientation", .orientation), ("errors only", .errors),
                                  ("add destination", .addDestination), ("incremental ingest", .incremental)] {
            let first = lookup(query).first
            #expect(first?.choice == .option(expected), "\(query) led to \(first?.menuPath ?? "no match")")
            #expect(first?.showsShortcut == false)
        }
        #expect(lookup("show details").first?.command == .toggleDetails)
        #expect(lookup("ingest").first?.choice == nil)
        #expect(lookup("ingest").first?.command == .ingest)
        #expect(lookup("Open Ingest on card insertion").map(\.command) == [.reviewSettings])
        #expect(lookup("copy").first?.command == .copyToClipboard)
        #expect(lookup("ingest folder name").contains { $0.menuPath == "Ingest → Naming Options → Folder Name" })
        #expect(lookup("credit").filter { $0.menuPath == "Settings → Creator Details → Credit" }.count == 1)
        #expect(lookup("metadata write xmp").contains { $0.menuPath == "Settings → Metadata → Save changes to → Sidecar" })
        #expect(lookup("show file events").first?.menuPath == "Log → Log Options → Show File Events")
        #expect(lookup("").allSatisfy { $0.choice == nil })
        #expect(lookup("zzyyqqnosuchcommand").isEmpty)
        #expect(Set(CommandOption.all.map(\.path)).count == CommandOption.all.count)
    }

    @Test @MainActor func settingsOpensTheCurrentPaneWithoutAFolderOrCustomBinding() throws {
        let workspace = testWorkspace()
        let matches = CommandSearch.results(for: "settings", among: ShortcutCommand.allCases,
                                            bindings: [:], preferred: [.reviewSettings], options: .init())
        let first = try #require(matches.first)
        #expect(first.command == .settings)
        #expect(first.title == "Settings")
        #expect(first.menuPath == "Slug: → Settings…")
        #expect(first.command.scope == .application)
        #expect(!ShortcutCommand.configurableCommands.contains(.settings))
        #expect(search("⌘,").first?.command == .settings)
        #expect(search("preferences").first?.command == .settings)
        #expect(matches.contains { $0.command == .reviewSettings && $0.choice == nil })

        var opened = false
        workspace.presentSettings = { opened = true }
        workspace.settingsPane = .locationData
        let action = workspace.paletteAction(first, surfaceMode: .grid)
        try #require(action.isEnabled)
        action.perform()
        #expect(opened && workspace.settingsPane == .locationData)
    }

    @Test @MainActor func optionLinksNavigateWithoutEditingSettingsOrReplacingIngestDraft() throws {
        let workspace = testWorkspace()
        var opened = false
        workspace.presentSettings = { opened = true }
        let mode = workspace.preferences.metadataWriteMode
        let action = workspace.optionAction(.raw, in: .preview)
        try #require(action.isEnabled)
        action.perform()
        #expect(opened && workspace.settingsPane == .metadata)
        #expect(workspace.commandGuide.request?.option == .raw)
        #expect(workspace.commandGuide.request?.origin == .preview)
        #expect(workspace.preferences.metadataWriteMode == mode)
        #expect(!workspace.optionAction(.components, in: .grid).isEnabled)
        #expect(!workspace.optionAction(.filename, in: .grid).isEnabled)
        #expect(!workspace.optionAction(.details(.metadata), in: .grid).isEnabled)
        workspace.beginIngest()
        let draft = try #require(workspace.ingestDraft)
        draft.ingestOptions.slug = "keep this draft"
        let before = draft.ingestOptions
        let reopen = workspace.optionAction(.incremental, in: .grid)
        try #require(reopen.isEnabled)
        reopen.perform()
        #expect(workspace.ingestDraft === draft)
        #expect(draft.ingestOptions == before)
        #expect(workspace.commandGuide.request?.option == .incremental)
        #expect(!workspace.runningTransfer)
    }

    @Test(arguments: [
        ("select all", ShortcutCommand.selectAllPhotos), ("deselect all", .deselectPhotos),
        ("select focused photo", .toggleFocusedSelection), ("toggle selection", .toggleFocusedSelection),
        ("color class red", .colorRed), ("hidden fields", .editFieldLayout), ("edit layout", .editFieldLayout),
        ("undo", .undoReview), ("redo", .redoReview), ("up one folder", .openParentFolder),
        ("edit shortcuts", .shortcutSettings), ("Photoshop", .exportPhotos), ("FTP", .exportPhotos),
        ("download card", .ingest), ("import from card", .ingest),
        ("forget server", .addServerFolder), ("pair server", .addServerFolder), ("ssh port", .addServerFolder),
        ("offload card", .ingest), ("download memory card", .ingest),
        ("loupe", .showPreview), ("rescan", .recheckFolder), ("hide sidebars", .togglePanels),
        ("details drawer", .toggleDetails), ("folders drawer", .toggleFolders),
        ("show details", .toggleDetails), ("hide details", .toggleDetails),
        ("show folders", .toggleFolders), ("hide folders", .toggleFolders),
        ("check focus", .zoomToEye), ("check sharpness", .zoomToEye),
        ("pick", .tag), ("show picks", .showTagged), ("only picks", .showTagged),
        ("show my picks", .showTagged), ("show keepers", .showTagged),
        ("compare picks", .survey), ("compare keepers", .survey), ("compare tagged", .survey),
        ("compare two photos", .compareHorizontally), ("sync pan", .linkZoom),
        ("duplicate folder", .duplicateFolder), ("trash folder", .trashFolder), ("rename folder", .renameFolder),
        ("get info", .folderInfo), ("copy path", .copyFolderPath), ("reveal current folder", .openFolderInFinder),
        ("newest photo", .jumpToNewest), ("metadata settings", .metadataSettings),
        ("review settings", .reviewSettings), ("location data settings", .locationSettings),
        ("rate five", .rate5), ("show five stars", .filterRating5), ("sort by stars", .sortRating),
        ("find 5 stars", .filterRating5), ("clear stars", .rate0), ("show unrated", .filterUnrated),
        ("set red", .colorRed), ("show red", .filterRed), ("sort by color", .sortColor),
        ("stationery pad", .batchTemplate), ("caption a batch", .batchTemplate),
        ("caption multiple photos", .batchTemplate), ("add caption", .focusCaption),
        ("paste IPTC", .pasteMetadata), ("export selection", .exportPhotos),
        ("export selected photos", .exportPhotos), ("copy originals", .copyPhotos),
        ("open export window", .exportPhotos), ("primary export", .exportPrimaryDestination),
        ("export 1", .exportPrimaryDestination), ("secondary export", .exportSecondaryDestination),
        ("plugins", .customizeExportPlugins), ("export plugins", .customizeExportPlugins),
        ("plugin source", .customizeExportPlugins), ("ai", .customizeExportPlugins),
        ("open photos", .openFolder), ("incremental ingest", .ingest), ("byline", .setCreatorDetails),
        ("include subfolders", .includeSubfolders), ("hide panels", .togglePanels), ("filmstrip left", .filmstripLeft),
        ("compare stacked", .compareVertically), ("single photo", .singlePhoto), ("light table columns", .lightTableColumns),
        ("print keyboard shortcuts", .printKeyboardShortcuts), ("print shortcuts", .printKeyboardShortcuts),
        ("print cheat sheet", .printKeyboardShortcuts), ("shortcut pdf", .printKeyboardShortcuts),
        ("keyboard shortcuts", .showShortcutHelp), ("print", .printPhotos), ("⌘P", .printPhotos),
        ("enter creator details", .setCreatorDetails), ("set creator details", .setCreatorDetails),
        ("clear filters", .clearFilters), ("reset filters", .clearFilters), ("show all photos", .clearFilters),
    ]) func taskPhrasesFindTheIntendedCommand(query: String, command: ShortcutCommand) {
        #expect(search(query).first?.command == command)
    }

    @Test func exactCommandPrecedesMatchingExportDestinations() {
        let items = [ExportDestination(name: "Photoshop", target: .editor(.photoshop)),
                     ExportDestination(name: "PhotoShelter", target: .website("https://example.com/"))]
        func matches(_ text: String) -> [CommandSearch.Result] {
            CommandSearch.results(for: text, among: ShortcutCommand.allCases, bindings: [:], destinations: items)
        }
        let results = matches("Export Photos")
        #expect(results.first?.command == .exportPhotos)
        #expect(results.first?.choice == nil)
        #expect(results.compactMap(\.destinationID) == items.map(\.id))
        #expect(matches("Photoshop").first?.destinationID == items[0].id)
        #expect(matches("PhotoShelter").first?.destinationID == items[1].id)
    }

    @Test func destinationsMatchNamesApplicationsAndProtocolsWithoutReusingRowIDs() {
        let items = [ExportDestination(name: "Sports Desk", target: .editor(.photoshop)),
                     ExportDestination(name: "Sports Wire", target: .sftp)]
        #expect(CommandSearch.destinations(for: "sports", in: items).map(\.rowID) == items.map { $0.id.uuidString })
        #expect(CommandSearch.destinations(for: "sports", in: items).map(\.command) == [.exportPrimaryDestination, .exportSecondaryDestination])
        #expect(CommandSearch.destinations(for: "Photoshop", in: items).first?.destinationID == items[0].id)
        #expect(CommandSearch.destinations(for: "FTP", in: items).first?.destinationID == items[1].id)
        #expect(!search("select all").contains { $0.command == .deselectPhotos })
    }

    @Test @MainActor func savedChoicesUseTheMenuTargetsAndRejectAChangedPreset() throws {
        let root = testTemporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = testWorkspace(supportDirectory: root.appending(path: ".support"))
        let tab = ReviewTab(lease: FolderLease(root))
        workspace.folderTabs.append(tab)
        workspace.folderTabs.activate(tab.id)
        tab.isLoading = false
        let sorts = workspace.saved.reviewSortPresets
        let matches = CommandSearch.savedChoices(for: "sort by lens", sorts: sorts, recents: [])
        let match = try #require(matches.first)
        #expect(matches.count == 1)
        #expect(match.title == "Sort by Lens")
        #expect(!match.showsShortcut)
        workspace.paletteAction(match, surfaceMode: .grid).perform()
        #expect(tab.sort == .custom && tab.customSortSlot == sorts.first { $0.name == "Lens" }?.slot)
        var replacement = sorts
        let index = try #require(sorts.firstIndex { $0.name == "Lens" })
        replacement[index].name = "Other"
        try workspace.saveCustomSorts(replacement)
        #expect(!workspace.paletteAction(match, surfaceMode: .grid).isEnabled)
        let references = ["/One/Card", "/Two/Card"].map { FolderReference(path: $0, bookmark: nil) }
        let recent = CommandSearch.savedChoices(for: "open recent", sorts: [], recents: references)
        #expect(recent.map(\.title) == ["Open Recent → /One/Card", "Open Recent → /Two/Card"])
        #expect(recent.first?.menuPath == "File → Open Recent → /One/Card")
        #expect(Set(recent.map(\.rowID)).count == 2)
        #expect(CommandSearch.savedChoices(for: "card", sorts: [], recents: references).isEmpty)
        let stale = try #require(recent.first)
        #expect(!workspace.paletteAction(stale, surfaceMode: .grid).isEnabled)
        workspace.cancelCustomSort(in: tab)
    }

    @Test @MainActor func folderChecksAreLazyAndSettingsUseTheirOwnPanes() {
        let workspace = testWorkspace()
        var requested = 0
        let action = workspace.folderAction(.duplicateFolder, url: URL(filePath: "/"), in: .contactSheet, unavailable: false) {
            requested += 1
            return FolderBrowserLocation(reference: FolderReference(path: "/", bookmark: nil))
        }
        action.perform()
        #expect(!action.isEnabled && requested == 0)
        var opened: [WorkspaceSettingsPane] = []
        workspace.presentSettings = { [weak workspace] in
            if let workspace { opened.append(workspace.settingsPane) }
        }
        for command in [ShortcutCommand.reviewSettings, .metadataSettings, .locationSettings, .shortcutSettings, .setCreatorDetails] {
            workspace.reviewCommandAction(command, surfaceMode: .grid).perform()
        }
        #expect(opened == [.review, .metadata, .locationData, .shortcuts, .creatorDefaults])
    }

    @Test func gestureResultsTeachTheInteractionAndOpenTheSharedReference() {
        let matches = CommandSearch.instructions(for: "pinch")
        #expect(matches.count == 2)
        #expect(Set(matches.map(\.rowID)).count == matches.count)
        #expect(matches.allSatisfy { $0.command == .showShortcutHelp && $0.instruction != nil })
        #expect(CommandSearch.instructions(for: "reorder fields").count == 1)
        #expect(CommandSearch.instructions(for: "").isEmpty)
        for query in ["escape deselect", "tag nothing selected", "folder shelf", "rename filmstrip", "option skip",
                      "color filter", "templates", "drag finder"] {
            #expect(!CommandSearch.instructions(for: query).isEmpty)
        }
        #expect(search("⌘z").first?.command == .undoReview)
        #expect(search("⇧⌘z").first?.command == .redoReview)
    }

    @Test func ratingAndColorFamiliesKeepChangesSeparateFromFilters() {
        for index in 1...5 {
            let setter = ShortcutCommand.ratingCommands[index]
            let filter = ShortcutCommand.filterRatingCommands[index + 1]
            let stars = index == 1 ? "1 Star" : "\(index) Stars"
            #expect(search(stars).prefix(2).map(\.command) == [setter, filter])
            #expect(search("rate \(index)").first?.command == setter)
            #expect(search("show \(stars)").first?.command == filter)
            #expect(setter.searchVocabulary.title == "Set \(stars)")
            #expect(filter.searchVocabulary.title == "Toggle \(index)-Star Filter")
        }
        for (setter, filter) in zip(ShortcutCommand.colorCommands.dropFirst(), ShortcutCommand.filterColorCommands.dropFirst(2)) {
            let color = setter.title
            #expect(search("set \(color)").first?.command == setter)
            #expect(search("filter \(color)").first?.command == filter)
            #expect(setter.searchVocabulary.title == "Set \(color) Label")
            #expect(filter.searchVocabulary.title == "Toggle \(color) Filter")
        }
        #expect(search("set amber").first?.command == .colorYellow)
        #expect(search("show violet").first?.command == .filterPurple)
        #expect(search("5").first?.command == .rate5)
        #expect(search("⇧⌘F5").first?.command == .filterRating5)
        #expect(search("red").prefix(2).map(\.command) == [.colorRed, .filterRed])
    }

    @Test func contextOnlyBreaksTiesAndSearchStillFindsUnavailableCommands() {
        func matches(_ text: String) -> [ShortcutCommand] {
            CommandSearch.results(for: text, among: ShortcutCommand.allCases, bindings: ShortcutPreset.builtIns[0].bindings,
                                  preferred: [.zoomToEye, .showTagged, .survey, .toggleFit]).map(\.command)
        }
        #expect(matches("zoom").first == .zoomToEye)
        #expect(matches("zoom in").first == .zoomIn)
        #expect(matches("pick").prefix(2) == [.tag, .showTagged])
        #expect(matches("pin reference").first == .pinReference)
        #expect(matches("r").first == .showPreview)
        #expect(matches("  StÁrs  5  ").prefix(2).contains(.rate5))
        #expect(matches("culling").contains(.tag))
        #expect(matches("importing").contains(.ingest))
        #expect(matches("focus mask").isEmpty)
        #expect(matches("zzzzz").isEmpty)
    }

    @MainActor @Test func allPaletteCommandsHaveDistinctNamesAndAvailableSymbols() {
        var titles: Set<String> = []
        for command in ShortcutCommand.allCases {
            let entry = command.searchVocabulary
            #expect(titles.insert(entry.title).inserted, "\(command)")
            #expect(NSImage(systemSymbolName: entry.symbol, accessibilityDescription: nil) != nil, "\(entry.symbol)")
        }
    }

    @Test @MainActor func menuAndSearchChoicesPrioritizeOnlyAvailableContextualActions() throws {
        let suite = testDefaultsDomain("CommandUsage.\(UUID())")
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let workspace = testWorkspace(defaults: defaults)
        let original = workspace.shortcutLibrary.binding(for: .ingest)
        for _ in 0..<3 { workspace.recordCommandChoice(.ingest) }
        let reopened = testWorkspace(defaults: defaults)
        #expect(reopened.commandSuggestions(in: .grid).first == .ingest)
        #expect(reopened.shortcutLibrary.binding(for: .ingest) == original)
        var context = CommandSuggestionContext(mode: .preview)
        context.usage = [ShortcutCommand.focusCaption.rawValue: 3]
        #expect(context.suggestions { _ in true }.first == .focusCaption)
        #expect(!context.suggestions { $0 != .focusCaption }.contains(.focusCaption))
    }

    @Test func suggestionsFollowTheCurrentTask() {
        func suggestions(_ mode: ReviewMode?, multiple: Bool = false) -> [ShortcutCommand] {
            CommandSuggestionContext(mode: mode, hasMultipleSelected: multiple).suggestions { _ in true }
        }
        #expect(suggestions(nil) == [.openFolder, .ingest, .batchTemplate, .showShortcutHelp])
        #expect(suggestions(.grid) == [.showPreview, .survey, .focusCaption, .exportPhotos])
        #expect(suggestions(.grid, multiple: true) == [.batchTemplate, .exportPhotos, .copyPhotos, .showPreview])
        #expect(suggestions(.preview) == [.zoomToEye, .toggleFit, .compareHorizontally, .focusCaption])
        #expect(suggestions(.compare) == [.linkZoom, .pinReference, .singlePhoto, .showContactSheet])
        #expect(suggestions(.survey) == [.singlePhoto, .focusCaption, .exportPhotos, .showContactSheet])
    }

    @Test @MainActor func creatorSetupLeadsOnlyAtLaunchUntilDetailsAreSaved() throws {
        let workspace = testWorkspace()
        var presented = false
        workspace.presentSettings = { presented = true }
        func startup() -> [ShortcutCommand] { workspace.commandSuggestions(in: .grid, atLaunch: true) }
        #expect(startup() == [.setCreatorDetails, .printKeyboardShortcuts, .openFolder, .ingest])
        #expect(!workspace.commandSuggestions(in: .grid).contains(.setCreatorDetails))
        let action = workspace.reviewCommandAction(.setCreatorDetails, surfaceMode: .grid)
        try #require(action.isEnabled)
        action.perform()
        #expect(presented)
        #expect(workspace.settingsPane == .creatorDefaults)
        #expect(startup().first == .setCreatorDetails)

        workspace.saveIngestCreatorDefaults(CaptionTemplate(credit: "J. Smith"), fields: [.common(.credit)])
        #expect(startup().prefix(2) == [.openFolder, .ingest])
        #expect(!startup().contains(.setCreatorDetails))
        #expect(search("creator details").first?.command == .setCreatorDetails)
        workspace.saveIngestCreatorDefaults(CaptionTemplate(), fields: [.common(.credit)])
        #expect(startup().first == .setCreatorDetails)
    }

    @Test func launchSuggestionsLeadWithFolderAndIngestAboveReviewActions() {
        var context = CommandSuggestionContext(mode: .grid, hasMultipleSelected: true)
        #expect(context.suggestions(atLaunch: true) { _ in true } == [.openFolder, .ingest, .batchTemplate, .exportPhotos])
        context.needsCreatorDetails = true
        #expect(context.suggestions(atLaunch: true) { _ in true } == [.setCreatorDetails, .openFolder, .ingest, .batchTemplate])
        context.suggestShortcutGuide = true
        #expect(context.suggestions(atLaunch: true) { _ in true } == [.setCreatorDetails, .printKeyboardShortcuts, .openFolder, .ingest])
        #expect(context.suggestions(atLaunch: true) { $0 != .printKeyboardShortcuts } == [.setCreatorDetails, .openFolder, .ingest, .batchTemplate])
        #expect(context.suggestions { _ in true } == [.batchTemplate, .exportPhotos, .copyPhotos, .printKeyboardShortcuts])
        context.suggestShortcutGuide = false
        #expect(context.suggestions { _ in true } == [.batchTemplate, .exportPhotos, .copyPhotos, .showPreview])
    }

    @Test @MainActor func shortcutGuideIsSuggestedForOnlyTwoOpeningsAcrossLaunches() throws {
        let suite = testDefaultsDomain("CommandPaletteTests.\(UUID())")
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let workspace = testWorkspace(defaults: defaults)
        #expect(workspace.commandSuggestions(in: .grid).contains(.printKeyboardShortcuts))
        let reopenedDefaults = try #require(UserDefaults(suiteName: suite))
        let reopened = testWorkspace(defaults: reopenedDefaults)
        reopened.saveIngestCreatorDefaults(CaptionTemplate(credit: "J. Smith"), fields: [.common(.credit)])
        #expect(reopened.commandSuggestions(in: .grid, atLaunch: true).prefix(3) == [.openFolder, .ingest, .printKeyboardShortcuts])
        #expect(!reopened.commandSuggestions(in: .preview).contains(.printKeyboardShortcuts))
        #expect(!workspace.commandSuggestions(in: .grid, atLaunch: true).contains(.printKeyboardShortcuts))
        #expect(search("print shortcuts").first?.command == .printKeyboardShortcuts)
        #expect(reopened.reviewCommandAction(.printKeyboardShortcuts, surfaceMode: .grid).isEnabled)
    }

    @Test @MainActor func openingTheShortcutPDFStopsSuggestionsEvenBeforeTheFirstPalette() {
        let help = testWorkspace()
        help.didOpenShortcutGuide()
        #expect(!help.commandSuggestions(in: .grid, atLaunch: true).contains(.printKeyboardShortcuts))

        let workspace = testWorkspace()
        #expect(workspace.commandSuggestions(in: .grid, atLaunch: true).contains(.printKeyboardShortcuts))
        workspace.didOpenShortcutGuide()
        #expect(!testWorkspace(defaults: workspace.defaults).commandSuggestions(in: .grid).contains(.printKeyboardShortcuts))
        #expect(workspace.reviewCommandAction(.printKeyboardShortcuts, surfaceMode: .grid).isEnabled)
    }

    @Test func suggestionsPrioritizeRecoveryAndTagsWithoutDuplicatesOrUnavailableActions() {
        var context = CommandSuggestionContext(mode: .grid, hasTags: true, filtersHideAll: true)
        #expect(context.suggestions { _ in true } == [.clearFilters, .findByFilename, .survey, .showTagged])
        context.filtersHideAll = false
        #expect(context.suggestions { _ in true } == [.survey, .showTagged, .showPreview, .focusCaption])
        context.showingTagged = true
        #expect(context.suggestions { $0 != .showPreview } == [.survey, .focusCaption, .exportPhotos, .findByFilename])
        #expect(context.suggestions { _ in false }.isEmpty)
        let survey = CommandSuggestionContext(mode: .survey, hasTags: true, filtersHideAll: true)
        #expect(survey.suggestions { _ in true } == [.singlePhoto, .focusCaption, .exportPhotos, .showContactSheet])
        for mode in ReviewMode.allCases {
            #expect(CommandSuggestionContext(mode: mode).suggestions { [.moveToTrash, .untagAll, .rate5, .tag].contains($0) }.isEmpty)
        }
    }

    @Test(arguments: [
        ("loupe", ShortcutCommand.showPreview),
        ("lightroom loupe view", .showPreview),
        ("IPTC Stationery Pad", .batchTemplate),
        ("Set as Compare Variant", .pinReference),
        ("Survey View", .survey),
        ("Compare Tagged Photos", .survey),
        ("Get Photos From Camera", .ingest),
        ("Actual Pixels", .actualSize),
        ("Recursive", .includeSubfolders),
    ]) func photoAppTermsFindTheirEquivalent(query: String, command: ShortcutCommand) {
        let result = search(query).first
        #expect(result?.command == command)
        #expect(result?.alias != nil)
    }

    @Test func picksDistinguishMarkingFromFiltering() {
        #expect(search("pick").prefix(2).map(\.command) == [.tag, .showTagged])
        #expect(search("show picked").first?.command == .showTagged)
        #expect(search("unflag").first?.command == .untag)
        #expect(search("reject").isEmpty)
        #expect(search("focus mask").isEmpty)
        #expect(search("edit with").isEmpty)
    }

    @Test func shortcutsMatchTheSuppliedSetAndNativeTitlesStayPrimary() {
        let standard = ShortcutPreset.builtIns[0]
        let lightroom = ShortcutPreset.builtIns[2]
        #expect(search("R", in: standard).first?.command == .showPreview)
        #expect(search("G", in: standard).first?.command == .showContactSheet)
        #expect(search("cmd+r", in: standard).first?.command == .rename)
        #expect(search("cmd+r", in: ShortcutPreset.builtIns[1]).first?.command == .showPreview)
        #expect(search("cmd+r", in: lightroom).isEmpty)
        #expect(search("cmd+right arrow", in: lightroom).first?.command == .nextFrame)
        #expect(search("command+option+1", in: ShortcutPreset.builtIns[1]).first?.command == .showContactSheet)
        #expect(search("E", in: lightroom).first?.command == .exportPhotos)
        #expect(search("⇧E", in: standard).first?.command == .exportPrimaryDestination)
        #expect(search("⌘E", in: standard).first?.command == .exportSecondaryDestination)
        #expect(search("⇧⌘E", in: standard).first?.command == .exportThirdDestination)
        #expect(search("⌃⌘E", in: standard).first?.command == .exportFourthDestination)
        #expect(search("⌘/", in: standard).first?.command == .recheckFolder)
        #expect(search("Preview").first?.command == .showPreview)
        #expect(search("Preview").first?.alias == nil)
        #expect(search("Preview").first?.synonyms == ["Loupe View", "Viewer"])
        #expect(search("Viewer").first?.synonyms == ["Viewer", "Loupe View"])
    }

    private func search(_ query: String, in preset: ShortcutPreset = ShortcutPreset.builtIns[0]) -> [CommandSearch.Result] {
        CommandSearch.results(for: query, among: ShortcutCommand.allCases, bindings: preset.bindings)
    }
}

extension CommandSearchTests {
    @Test(arguments: ["pick", "flag", "collection", "duplicate folder", "reorder fields", "fix the capture time"])
    func familiarPhrasesHaveLocalResults(_ query: String) {
        let items = search(query).map { $0.command.title } + CommandSearch.instructions(for: query).compactMap(\.instruction)
        #expect(!items.isEmpty)
    }
}
