import AppKit
import Foundation
import Testing
@testable import FrameReviewApp

@MainActor
struct ShortcutLibraryTests {
    @Test func downloadablePhotoReviewSetUsesTheFourDestinationKeys() throws {
        let url = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "output/shortcuts/Slug-Photo-Review.shortcuts.json")
        try withLibrary { library, _ in
            let preset = try library.importPreset(Data(contentsOf: url))
            let standard = ShortcutPreset.builtIns[0].bindings
            #expect(preset.bindings[.embedTIFF] == nil)
            #expect(preset.bindings[.openSlugServer] == nil)
            #expect(preset.bindings[.addServerFolder] == nil)
            #expect(preset.bindings[.copyOnServer] == nil)
            #expect(preset.bindings[.moveServerFolder] == nil)
            #expect(preset.bindings[.duplicateFolder] == nil)
            #expect(preset.bindings[.jumpToNewest] == nil)
            for command in ExportDestinationSlot.allCases.map(\.command) + [.exportPhotos, .copyPhotos] {
                #expect(preset.bindings[command] == standard[command])
            }
        }
    }

    @Test func builtInsKeepTheAgreedBindingsAndRoundTripWithoutConflicts() throws {
        try withLibrary { library, url in
            let presets = library.presets
            #expect(presets.map(\.name) == ["Slug: Default", "Classic Culling", "Lightroom Classic", "Capture One", "Photoshop"])
            #expect(presets[1].id == "photo-mechanic")
            #expect(ShortcutCommand.allCases.allSatisfy { !$0.title.isEmpty && $0.menuPath.contains(" → ") })

            let standard = presets[0].bindings
            #expect(standard[.ingest] == chord("g", .command))
            #expect(standard[.copyPhotos] == chord("y", .command))
            for preset in presets {
                let slots: [(ShortcutCommand, ShortcutChord)] = [
                    (.exportPrimaryDestination, chord("e", .shift)), (.exportSecondaryDestination, chord("e", .command)),
                    (.exportThirdDestination, chord("e", [.command, .shift])), (.exportFourthDestination, chord("e", [.command, .control])),
                ]
                try library.selectPreset(preset.id)
                #expect(ShortcutCommand.matching(chord("space"), in: .contactSheet, bindings: library.activePreset.bindings) == .toggleFocusedSelection)
                #expect(ShortcutCommand.matching(chord("space"), in: .preview, bindings: library.activePreset.bindings) == .toggleFocusedSelection)
                #expect(ExportDestinationSlot.allCases.map(\.command) == slots.map { $0.0 })
                for (command, shortcut) in [(.exportPhotos, chord("e"))] + slots {
                    #expect(preset.bindings[command] == shortcut)
                    #expect(ShortcutCommand.matching(shortcut, in: .contactSheet, bindings: library.activePreset.bindings) == command)
                    #expect(ShortcutCommand.matching(shortcut, in: .preview, bindings: library.activePreset.bindings) == command)
                    #expect(ShortcutCommand.matching(shortcut, in: .metadata, bindings: library.activePreset.bindings) == nil)
                }
            }
            try library.selectPreset(ShortcutPreset.defaultID)
            #expect(standard[.zoomToEye] == chord("e", [.command, .option]))
            #expect(ShortcutCommand(rawValue: "openInEditor") == nil)
            #expect(standard[.showPreview] == chord("r"))
            #expect(standard[.showContactSheet] == chord("g"))
            #expect(ShortcutCommand.matching(chord("r", .command), in: .contactSheet, bindings: library.activePreset.bindings) == .rename)
            #expect(ShortcutCommand.matching(chord("1", [.option, .command]), in: .preview, bindings: library.activePreset.bindings) == nil)
            #expect(presets.allSatisfy { $0.bindings[.findCommands] == chord("k", .command) })
            #expect(standard[.recheckFolder] == chord("/", .command))
            #expect(standard[.survey] == chord("n"))
            #expect(standard[.surveyOnSecondDisplay] == chord("n", .shift))
            #expect(ShortcutCommand.lightTableRows.menuPath == "View → Light Table Layout → Rows")
            #expect(ShortcutCommand.lightTableColumns.menuPath == "View → Light Table Layout → Columns")
            #expect(ShortcutCommand.selectAllPhotos.menuPath == "Edit → Select All")
            #expect(ShortcutCommand.copyToClipboard.menuPath == "Edit → Copy")
            #expect(ShortcutCommand.openParentFolder.menuPath == "File → Open Parent Folder")
            #expect(ShortcutCommand.systemPreview.menuPath == "File → Open in macOS Preview")
            #expect(ShortcutCommand.filterRating5.menuPath == "View → Filter Photos → Stars → " + ShortcutCommand.filterRating5.title)
            #expect(ShortcutCommand.rate5.menuPath == "Review → Set Rating → " + ShortcutCommand.rate5.title)
            #expect(ShortcutCommand.colorRed.menuPath == "Review → Set Color Label → Red")
            #expect(ShortcutCommand.embedNEF.menuPath == "Metadata → Embed Saved Metadata → " + ShortcutCommand.embedNEF.title)
            #expect(ShortcutCommand.toggleFilmstrip.menuPath(title: "Hide Filmstrip") == "View → Hide Filmstrip")
            #expect(ShortcutCommand.metadataSettings.menuPath == "Settings → Metadata")
            #expect(ShortcutCommand.survey.menuPath == "View → Light Table")
            #expect(ShortcutCommand.surveyOnSecondDisplay.menuPath == "View → Light Table on Second Display")
            #expect(ShortcutCommand.removeFromSurvey.title == "Remove from Light Table")
            #expect(standard[.removeFromSurvey] == chord("/"))
            #expect(standard[.untagAll] == chord("u", [.command, .shift]))
            #expect(standard[.compareHorizontally] == chord("h"))
            #expect(standard[.compareVertically] == chord("v"))
            #expect(standard[.toggleTag] == chord("t"))
            #expect(standard[.zoomIn] == chord("+", .command))
            #expect(standard[.zoomOut] == chord("-", .command))
            #expect(standard[.toggleDetails] == chord("i", .command))
            #expect(standard[.toggleFolders] == chord("i", [.command, .shift]))
            #expect(standard[.rename] == chord("r", .command))
            #expect(presets.allSatisfy { $0.bindings[.batchTemplate] == nil })
            #expect(ShortcutCommand.configurableCommands.contains(.toggleTag))
            #expect(!ShortcutCommand.configurableCommands.contains(.tag))
            #expect(!ShortcutCommand.configurableCommands.contains(.untag))
            #expect(standard[.tag] == nil)
            #expect(standard[.focusCaption] == chord("i"))
            #expect(standard[.copyMetadata] == chord("c", [.shift, .command]))
            #expect(standard[.pasteMetadata] == chord("v", [.shift, .command]))
            #expect(standard[.saveAndNext] == chord("]", .command))
            #expect(standard[.saveAndPrevious] == chord("[", .command))

            let photoMechanic = presets[1].bindings
            #expect(photoMechanic[.rename] == chord("m"))
            #expect(photoMechanic[.rate3] == chord("3", .control))
            #expect(photoMechanic[.tag] == chord("+", .command))
            #expect(photoMechanic[.zoomIn] == chord("+"))
            #expect(photoMechanic[.pinReference] == chord("g"))
            #expect(photoMechanic[.showContactSheet] == chord("1", [.option, .command]))
            #expect(photoMechanic[.showPreview] == chord("r", .command))

            let lightroom = presets[2].bindings
            #expect(lightroom[.showContactSheet] == chord("g"))
            #expect(lightroom[.showPreview] == chord("r"))
            #expect(lightroom[.colorRed] == chord("6"))
            #expect(lightroom[.ingest] == chord("i", [.command, .shift]))
            #expect(lightroom[.toggleFolders] == chord("m", [.command, .shift]))
            #expect(lightroom[.rename] == chord("f2"))
            #expect(lightroom[.showSelected] == nil)
            #expect(lightroom[.zoomToEye] == nil)

            let captureOne = presets[3].bindings
            #expect(captureOne[.showPreview] == chord("g"))
            #expect(captureOne[.showContactSheet] == chord("1", [.option, .command]))
            #expect(captureOne[.actualSize] == chord("."))
            #expect(captureOne[.deselectPhotos] == chord("a", [.command, .shift]))

            let photoshop = presets[4].bindings
            #expect(photoshop[.fit] == chord("0", .command))
            #expect(photoshop[.actualSize] == chord("1", .command))
            #expect(photoshop[.colorRed] == chord("1", [.command, .control]))
            #expect(photoshop[.filterRed] == chord("f1", [.command, .control]))

            for preset in presets {
                let decoded = try library.importPreset(library.exportPreset(preset.id))
                #expect(decoded.bindings == preset.bindings)
                #expect(decoded.basePresetID == preset.id)
                #expect(!decoded.isBuiltIn)
                #expect(decoded.id != preset.id)
            }
            #expect(library.activePresetID == ShortcutPreset.defaultID)
            let custom = try library.duplicatePreset("lightroom-classic", name: "My shortcuts")
            #expect(throws: ShortcutLibraryError.reservedShortcut("⌘M")) {
                try library.setBinding(chord("m", .command), for: .toggleTag, in: custom.id)
            }
            try library.setBinding(chord("m", .command), for: .rename, in: custom.id)
            try library.selectPreset(custom.id)
            #expect(ShortcutLibrary(fileURL: url).binding(for: .rename) == chord("m", .command))
        }
    }

    @Test func exportShortcutsRespectTextEntryAndSavedCustomBindings() throws {
        try withLibrary { library, url in
            let edit = chord("e")
            #expect(ShortcutCommand.matching(edit, in: .contactSheet, bindings: library.activePreset.bindings) == .exportPhotos)
            #expect(ShortcutCommand.matching(edit, in: .preview, bindings: library.activePreset.bindings) == .exportPhotos)
            #expect(ShortcutCommand.matching(edit, in: .metadata, bindings: library.activePreset.bindings) == nil)
            let original = library.activePreset
            try library.changeActiveBinding(edit, for: .showPreview, in: original.id, replacing: [.exportPhotos])
            let saved = ShortcutLibrary(fileURL: url)
            #expect(ShortcutCommand.matching(edit, in: .preview, bindings: saved.activePreset.bindings) == .showPreview)
            #expect(saved.binding(for: .exportPhotos) == nil)
            #expect(saved.binding(for: .exportPrimaryDestination) == chord("e", .shift))
            #expect(saved.binding(for: .exportSecondaryDestination) == chord("e", .command))
            #expect(saved.binding(for: .exportThirdDestination) == chord("e", [.command, .shift]))
            #expect(saved.binding(for: .exportFourthDestination) == chord("e", [.command, .control]))
        }
    }

    @Test func customizingTheActiveBuiltInCreatesAndActivatesOnePersistedCopy() throws {
        try withLibrary { library, url in
            let builtIn = library.activePreset
            let conflict = chord("r")
            #expect(throws: ShortcutLibraryError.conflict(ShortcutConflict(chord: conflict, commands: [.showPreview]))) {
                try library.changeActiveBinding(conflict, for: .showLog, in: builtIn.id)
            }
            #expect(library.presets == ShortcutPreset.builtIns)
            #expect(!FileManager.default.fileExists(atPath: url.path))

            try library.changeActiveBinding(conflict, for: .showLog, in: builtIn.id, replacing: [.showPreview])
            let persisted = ShortcutLibrary(fileURL: url)
            #expect(library.presets.count == ShortcutPreset.builtIns.count + 1)
            #expect(persisted.activePreset == library.activePreset)
            #expect(persisted.activePreset.basePresetID == builtIn.id)
            #expect(persisted.binding(for: .showLog) == conflict)
            #expect(persisted.binding(for: .showPreview) == nil)
            #expect(persisted.presets.first == builtIn)
            #expect(throws: ShortcutLibraryError.activeSetChanged) {
                try library.changeActiveBinding(conflict, for: .recheckFolder, in: builtIn.id)
            }

            let active = library.activePreset
            try library.changeActiveBinding(chord("b", [.command, .option]), for: .showLog, in: active.id)
            #expect(ShortcutLibrary(fileURL: url).activePresetID == active.id)
            #expect(library.presets.count == ShortcutPreset.builtIns.count + 1)
        }
    }

    @Test func resetSetIsAvailableOnlyForChangedBindings() throws {
        try withLibrary { library, _ in
            let base = try #require(library.presets.first { $0.id == "capture-one" })
            #expect(!base.canReset)
            let copy = try library.duplicatePreset(base.id, name: "Studio")
            try library.selectPreset(copy.id)
            #expect(!library.activePreset.canReset)
            try library.setBinding(nil, for: .openFolder, in: copy.id)
            #expect(library.activePreset.canReset)
            try library.resetPreset(copy.id)
            #expect(!library.activePreset.canReset)
        }
    }

    @Test func resettingAShortcutRequiresApprovalForItsCurrentOwner() throws {
        try withLibrary { library, url in
            let custom = try library.duplicatePreset(library.activePresetID, name: "Desk")
            try library.selectPreset(custom.id)
            let shortcut = chord("r")
            let currentPreview = chord("b", [.option, .command])
            try library.setBinding(currentPreview, for: .showPreview, in: custom.id)
            try library.setBinding(shortcut, for: .showLog, in: custom.id)

            let firstConflict = ShortcutConflict(chord: shortcut, commands: [.showLog])
            #expect(throws: ShortcutLibraryError.conflict(firstConflict)) {
                try library.resetBinding(for: .showPreview, in: custom.id)
            }
            try library.setBinding(shortcut, for: .recheckFolder, in: custom.id, replacing: [.showLog])
            let currentConflict = ShortcutConflict(chord: shortcut, commands: [.recheckFolder])
            #expect(throws: ShortcutLibraryError.conflict(currentConflict)) {
                try library.resetBinding(for: .showPreview, in: custom.id, replacing: firstConflict.commands)
            }
            #expect(library.binding(for: .showPreview) == currentPreview)
            #expect(library.binding(for: .recheckFolder) == shortcut)

            try library.resetBinding(for: .showPreview, in: custom.id, replacing: currentConflict.commands)
            let reopened = ShortcutLibrary(fileURL: url)
            #expect(reopened.binding(for: .showPreview) == shortcut)
            #expect(reopened.binding(for: .recheckFolder) == nil)
        }
    }

    @Test func existingSetsCanKeepSeparateGridAndPreviewUsesOfAComparisonKey() throws {
        try withLibrary { library, url in
            let data = try library.exportPreset("photoshop")
            var document = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let entries = try #require(document["commands"] as? [[String: Any]])
            document["commands"] = replacing(.editCustomSorts, in: entries, key: "h", modifiers: [])
            let custom = try library.importPreset(JSONSerialization.data(withJSONObject: document))
            try library.selectPreset(custom.id)
            let reopened = ShortcutLibrary(fileURL: url)
            #expect(reopened.loadError == nil)
            #expect(reopened.binding(for: .showPreview) == chord("r", .command))
            #expect(reopened.binding(for: .showContactSheet) == chord("1", [.option, .command]))
            #expect(ShortcutCommand.matching(chord("h"), in: .contactSheet, bindings: reopened.activePreset.bindings) == .editCustomSorts)
            #expect(ShortcutCommand.matching(chord("h"), in: .preview, bindings: reopened.activePreset.bindings) == .compareHorizontally)
            #expect(ShortcutCommand.matching(chord("v"), in: .contactSheet, bindings: reopened.activePreset.bindings) == .compareVertically)
            let grid = ReviewKeyContext(surface: .grid, bindings: reopened.activePreset.bindings)
            #expect(ReviewKeyRouter.route(.init(chord: chord("h")), in: grid) == .intent(.command(.editCustomSorts)))
            #expect(try reopened.bindingConflict(for: chord("v"), command: .editCustomSorts, in: custom.id)?.commands == [.compareVertically])
            try reopened.setBinding(nil, for: .editCustomSorts, in: custom.id)
            #expect(ShortcutCommand.matching(chord("h"), in: .contactSheet, bindings: reopened.activePreset.bindings) == .compareHorizontally)
        }
    }

    @Test func existingSetsKeepASeparatePreviewKeyWhenSpaceTogglesOnTheSheet() throws {
        try withLibrary { library, url in
            let data = try library.exportPreset(ShortcutPreset.defaultID)
            var document = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let entries = try #require(document["commands"] as? [[String: Any]])
            document["commands"] = replacing(.toggleFit, in: entries, key: "space", modifiers: [])
            let custom = try library.importPreset(JSONSerialization.data(withJSONObject: document))
            try library.selectPreset(custom.id)
            let reopened = ShortcutLibrary(fileURL: url)
            #expect(reopened.loadError == nil)
            #expect(ShortcutCommand.matching(chord("space"), in: .contactSheet, bindings: reopened.activePreset.bindings) == .toggleFocusedSelection)
            #expect(ShortcutCommand.matching(chord("space"), in: .preview, bindings: reopened.activePreset.bindings) == .toggleFit)
        }
    }

    @Test func existingShortcutSetsInheritFindCommandsOnlyWhenItsChordIsFree() throws {
        try withLibrary { library, url in
            let data = try library.exportPreset(ShortcutPreset.defaultID)
            var document = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            let entries = try #require(document["commands"] as? [[String: Any]])
            let oldEntries = entries.filter { $0["command"] as? String != ShortcutCommand.findCommands.rawValue }

            document["commands"] = oldEntries
            let inherited = try library.importPreset(JSONSerialization.data(withJSONObject: document))
            #expect(inherited.bindings[.findCommands] == chord("k", .command))

            document["commands"] = replacing(.reverseSort, in: oldEntries, key: "k", modifiers: ["command"])
            let occupied = try library.importPreset(JSONSerialization.data(withJSONObject: document))
            #expect(occupied.bindings[.reverseSort] == chord("k", .command))
            #expect(occupied.bindings[.findCommands] == nil)

            try library.setBinding(nil, for: .findCommands, in: inherited.id)
            try library.selectPreset(inherited.id)
            #expect(ShortcutLibrary(fileURL: url).binding(for: .findCommands) == nil)
        }
    }

    @Test func legacyExportRowsShiftWithoutOverwritingCustomKeys() throws {
        try withLibrary { library, url in
            let data = try library.exportPreset(ShortcutPreset.defaultID)
            var document = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let entries = try #require(document["commands"] as? [[String: Any]])
            var old = entries.filter { $0["command"] as? String != "exportPrimaryDestination" }
            old = replacing(.exportSecondaryDestination, in: old, key: "e", modifiers: ["shift"])
            old = replacing(.exportThirdDestination, in: old, key: "e", modifiers: ["command"])
            old = replacing(.exportFourthDestination, in: old, key: "e", modifiers: ["shift", "command"])
            document["commands"] = old
            let imported = try library.importPreset(JSONSerialization.data(withJSONObject: document))
            #expect(imported.bindings == ShortcutPreset.builtIns[0].bindings)
            try library.selectPreset(imported.id)
            #expect(ShortcutLibrary(fileURL: url).activePreset == imported)

            document["commands"] = replacing(.zoomToEye, in: old, key: "e", modifiers: ["control", "command"])
            let occupied = try library.importPreset(JSONSerialization.data(withJSONObject: document))
            #expect(occupied.bindings[.zoomToEye] == chord("e", [.control, .command]))
            #expect(occupied.bindings[.exportFourthDestination] == chord("e", [.shift, .command]))
            #expect(occupied.bindings[.exportPrimaryDestination] == nil)
        }
    }

    @Test func existingShortcutSetsInheritSecondaryExportOnlyWhenItsChordIsFree() throws {
        try withLibrary { library, url in
            let data = try library.exportPreset(ShortcutPreset.defaultID)
            var document = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let entries = try #require(document["commands"] as? [[String: Any]])
            let secondary = ShortcutCommand.exportSecondaryDestination
            let oldEntries = entries.filter { $0["command"] as? String != secondary.rawValue }
            let shortcut = chord("e", .command)

            document["commands"] = oldEntries
            let inherited = try library.importPreset(JSONSerialization.data(withJSONObject: document))
            #expect(inherited.bindings[secondary] == shortcut)

            document["commands"] = replacing(.zoomToEye, in: oldEntries, key: "e", modifiers: ["command"])
            let occupied = try library.importPreset(JSONSerialization.data(withJSONObject: document))
            try library.selectPreset(occupied.id)
            let reopened = ShortcutLibrary(fileURL: url)
            #expect(reopened.loadError == nil)
            #expect(reopened.binding(for: .zoomToEye) == shortcut)
            #expect(reopened.binding(for: secondary) == nil)

            try library.setBinding(nil, for: secondary, in: inherited.id)
            try library.selectPreset(inherited.id)
            #expect(ShortcutLibrary(fileURL: url).binding(for: secondary) == nil)
        }
    }

    @Test func retiredEditorCommandsDoNotInvalidateSavedShortcutsOrOverrideCustomExports() throws {
        try withLibrary { library, url in
            let data = try library.exportPreset(ShortcutPreset.defaultID)
            var document = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let entries = try #require(document["commands"] as? [[String: Any]])
            let additions = ["exportPrimaryDestination", "exportThirdDestination", "exportFourthDestination"]
            var old = entries.filter { !additions.contains($0["command"] as? String ?? "") }
            old = replacing(.exportPhotos, in: old, key: "e", modifiers: ["command"])
            old = replacing(.exportSecondaryDestination, in: old, key: "e", modifiers: ["command", "shift"])
            old.append(["command": "openInEditor", "binding": ["key": "e", "modifiers": [String]()]])
            old.append(["command": "openCaptureOne", "binding": NSNull()])
            document["commands"] = old
            let imported = try library.importPreset(JSONSerialization.data(withJSONObject: document))
            try library.selectPreset(imported.id)
            let saved = ShortcutLibrary(fileURL: url)
            #expect(saved.loadError == nil)
            #expect(saved.binding(for: .exportPhotos) == chord("e", .command))
            #expect(saved.binding(for: .exportPrimaryDestination) == chord("e", .shift))
            #expect(saved.binding(for: .exportSecondaryDestination) == chord("e", [.command, .shift]))
            #expect(saved.binding(for: .exportThirdDestination) == nil)
            #expect(saved.binding(for: .exportFourthDestination) == chord("e", [.command, .control]))
            let current = String(decoding: try saved.exportPreset(imported.id), as: UTF8.self)
            #expect(!current.contains("openInEditor") && !current.contains("openCaptureOne"))
        }
    }

    @Test func eventsNormalizeShiftedPlusKeypadAndSpecialKeys() throws {
        let plus = try event("+", flags: [.command, .shift], keyCode: 24)
        let keypadPlus = try event("+", flags: [.command, .numericPad], keyCode: 69)
        let equals = try event("=", flags: .command, keyCode: 24)
        let keypadEnter = try event("\u{3}", flags: [.command, .numericPad], keyCode: 76)
        let right = try event("\u{F703}", flags: .numericPad, keyCode: 124)
        let f9 = try event("\u{F70C}", flags: [.command, .control, .function], keyCode: 101)
        let shiftedF4 = try event("\u{F707}", flags: [.command, .shift, .function], keyCode: 122)

        #expect(ShortcutChord(event: plus) == chord("+", .command))
        #expect(ShortcutChord(event: keypadPlus) == chord("+", .command))
        #expect(ShortcutChord(event: equals) == chord("=", .command))
        #expect(chord("=", [.command, .shift]) == chord("+", .command))
        #expect(ShortcutChord(event: keypadEnter) == chord("return", .command))
        #expect(ShortcutChord(event: right) == chord("rightArrow"))
        #expect(ShortcutChord(event: f9) == chord("f9", [.command, .control]))
        #expect(ShortcutChord(event: shiftedF4) == chord("f4", [.command, .shift]))
        #expect(chord("f9", [.command, .control]).displayLabel == "⌃⌘F9")
        #expect(chord("+", .command).keyEquivalent == "+")
        #expect(chord("return", .command).keyEquivalent == "\r")
    }

    @Test func metadataBindingsDistinguishImageReviewFromTheTextEditor() throws {
        try withLibrary { library, _ in
            let caption = chord("i")
            let save = chord("s", .command)
            let previous = chord("[", .command)
            let next = chord("]", .command)
            let copy = chord("c", [.shift, .command])
            let paste = chord("v", [.shift, .command])
            for scope in [ShortcutScope.contactSheet, .preview] {
                #expect(ShortcutCommand.matching(caption, in: scope, bindings: library.activePreset.bindings) == .focusCaption)
                #expect(ShortcutCommand.matching(copy, in: scope, bindings: library.activePreset.bindings) == .copyMetadata)
                #expect(ShortcutCommand.matching(paste, in: scope, bindings: library.activePreset.bindings) == .pasteMetadata)
                #expect(ShortcutCommand.matching(save, in: scope, bindings: library.activePreset.bindings) == .saveMetadata)
                #expect(ShortcutCommand.matching(previous, in: scope, bindings: library.activePreset.bindings) == .saveAndPrevious)
                #expect(ShortcutCommand.matching(next, in: scope, bindings: library.activePreset.bindings) == .saveAndNext)
            }
            #expect(ShortcutCommand.matching(caption, in: .metadata, bindings: library.activePreset.bindings) == nil)
            #expect(ShortcutCommand.matching(copy, in: .metadata, bindings: library.activePreset.bindings) == .copyMetadata)
            #expect(ShortcutCommand.matching(paste, in: .metadata, bindings: library.activePreset.bindings) == .pasteMetadata)
            #expect(ShortcutCommand.matching(save, in: .metadata, bindings: library.activePreset.bindings) == .saveMetadata)
            #expect(ShortcutCommand.matching(previous, in: .metadata, bindings: library.activePreset.bindings) == .saveAndPrevious)
            #expect(ShortcutCommand.matching(next, in: .metadata, bindings: library.activePreset.bindings) == .saveAndNext)
            #expect(ShortcutCommand.matching(chord("c", .command), in: .metadata, bindings: library.activePreset.bindings) == nil)
            #expect(ShortcutCommand.matching(chord("v", .command), in: .metadata, bindings: library.activePreset.bindings) == nil)
            #expect(ShortcutCommand.matching(chord("leftArrow", .command), in: .metadata, bindings: library.activePreset.bindings) == nil)
            #expect(!ShortcutCommand.copyMetadata.usesNativeShortcut(copy))
            #expect(!ShortcutCommand.pasteMetadata.usesNativeShortcut(paste))
            #expect(!ShortcutCommand.saveMetadata.usesNativeShortcut(save))
            #expect(!ShortcutCommand.saveAndPrevious.usesNativeShortcut(previous))
            #expect(!ShortcutCommand.saveAndNext.usesNativeShortcut(next))

            let custom = try library.duplicatePreset(library.activePresetID, name: "Metadata")
            let customPrevious = chord("[", [.control, .command])
            try library.setBinding(customPrevious, for: .saveAndPrevious, in: custom.id)
            try library.selectPreset(custom.id)
            #expect(ShortcutCommand.matching(customPrevious, in: .metadata, bindings: library.activePreset.bindings) == .saveAndPrevious)
            #expect(ShortcutCommand.matching(customPrevious, in: .contactSheet, bindings: library.activePreset.bindings) == .saveAndPrevious)
            #expect(ShortcutCommand.matching(customPrevious, in: .preview, bindings: library.activePreset.bindings) == .saveAndPrevious)
            #expect(ShortcutCommand.matching(previous, in: .metadata, bindings: library.activePreset.bindings) == nil)
        }
    }

    @Test func earlierSetsOpenWithTheNewCommandsUnassigned() throws {
        try withLibrary { library, url in
            let preset = try library.duplicatePreset(library.activePresetID, name: "Field")
            try library.selectPreset(preset.id)
            try library.setBinding(nil, for: .saveMetadata, in: preset.id)
            try library.setBinding(.windowMinimize, for: .rename, in: preset.id)
            let expected = library.activePreset
            var stored = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            var sets = try #require(stored["customPresets"] as? [[String: Any]])
            var set = try #require(sets.first?["set"] as? [String: Any])
            let commands = try #require(set["commands"] as? [[String: Any]])
            let additions: Set<ShortcutCommand> = [
                .copyToClipboard, .systemPreview, .importPairedJPEG, .lightTableRows, .lightTableColumns, .resetLightTable,
                .setCreatorDetails, .printKeyboardShortcuts, .customizeExportPlugins
            ]
            let names = Set(additions.map(\.rawValue))
            set["commands"] = commands.filter { !names.contains($0["command"] as? String ?? "") }
            sets[0]["set"] = set
            stored["customPresets"] = sets
            try JSONSerialization.data(withJSONObject: stored).write(to: url)

            let reopened = ShortcutLibrary(fileURL: url)
            #expect(reopened.loadError == nil)
            #expect(reopened.activePreset == expected)
            #expect(reopened.binding(for: .rename) == .windowMinimize)
            #expect(additions.allSatisfy { reopened.binding(for: $0) == nil })
            let exported = try reopened.exportPreset(preset.id)
            let roundTrip = try #require(JSONSerialization.jsonObject(with: exported) as? [String: Any])
            #expect((roundTrip["commands"] as? [[String: Any]])?.count == ShortcutCommand.allCases.count)
        }
    }

    @Test(arguments: [false, true])
    func legacySetsGainSpaceUnlessItIsAlreadyAssigned(_ assigned: Bool) throws {
        try withLibrary { library, _ in
            let preset = try library.duplicatePreset(library.activePresetID, name: "Older")
            if assigned {
                try library.setBinding(chord("space"), for: .showPreview, in: preset.id, replacing: [.toggleFocusedSelection])
            }
            let data = try library.exportPreset(preset.id)
            var legacy = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let records = try #require(legacy["commands"] as? [[String: Any]])
            legacy["commands"] = records.filter { $0["command"] as? String != "toggleFocusedSelection" }
            let imported = try library.importPreset(JSONSerialization.data(withJSONObject: legacy))
            #expect(imported.bindings[.toggleFocusedSelection] == (assigned ? nil : chord("space")))
            #expect(imported.bindings[.showPreview] == chord(assigned ? "space" : "r"))
        }
    }

    @Test func legacyPresetAddsOnlyNonconflictingMetadataDefaults() throws {
        try withLibrary { library, url in
            let data = try library.exportPreset(ShortcutPreset.defaultID)
            var legacy = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let records = try #require(legacy["commands"] as? [[String: Any]])
            let additions: Set<String> = ["focusCaption", "copyMetadata", "pasteMetadata", "saveAndPrevious", "moveToTrash"]
            let old = records.filter { !additions.contains($0["command"] as? String ?? "") }
            let reassigned = replacing(.findByFilename, in: old, key: "c", modifiers: ["shift", "command"])
            legacy["name"] = "Prior keyboard set"
            legacy["commands"] = reassigned.map {
                $0["command"] as? String == "saveMetadata" ? ["command": "saveMetadata", "binding": NSNull()] : $0
            }

            let imported = try library.importPreset(JSONSerialization.data(withJSONObject: legacy))
            #expect(imported.bindings[.findByFilename] == chord("c", [.shift, .command]))
            #expect(imported.bindings[.saveMetadata] == nil)
            #expect(imported.bindings[.copyMetadata] == nil)
            #expect(imported.bindings[.pasteMetadata] == chord("v", [.shift, .command]))
            #expect(imported.bindings[.focusCaption] == chord("i"))
            #expect(imported.bindings[.moveToTrash] == chord("delete", .command))

            let store: [String: Any] = [
                "schemaVersion": 1, "activePresetID": imported.id,
                "customPresets": [["id": imported.id, "set": legacy]],
            ]
            try JSONSerialization.data(withJSONObject: store).write(to: url)
            let reopened = ShortcutLibrary(fileURL: url)
            #expect(reopened.loadError == nil)
            #expect(reopened.activePreset == imported)
        }
    }

    @Test func legacySetsGainSurveyCommandsWithoutReplacingCustomKeys() throws {
        try withLibrary { library, _ in
            let data = try library.exportPreset(ShortcutPreset.defaultID)
            var legacy = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let records = try #require(legacy["commands"] as? [[String: Any]])
            let added = ["survey", "surveyOnSecondDisplay", "untagAll", "removeFromSurvey"]
            let old = records.filter { !added.contains($0["command"] as? String ?? "") }
            legacy["name"] = "Before Survey"
            legacy["commands"] = replacing(.toggleTag, in: old, key: "n", modifiers: [])
            let imported = try library.importPreset(JSONSerialization.data(withJSONObject: legacy))
            #expect(imported.bindings[.toggleTag] == chord("n"))
            #expect(imported.bindings[.survey] == nil)
            #expect(imported.bindings[.surveyOnSecondDisplay] == chord("n", .shift))
            #expect(imported.bindings[.untagAll] == chord("u", [.command, .shift]))
            #expect(imported.bindings[.removeFromSurvey] == chord("/"))
        }
    }

    @Test func metadataEditorRoutingUsesOnlyTheRegisteredWindowAndEditor() throws {
        try withLibrary { _, url in
            let workspace = testWorkspace(supportDirectory: url.deletingLastPathComponent())
            let grid = NSWindow()
            let preview = NSWindow()
            workspace.windowRouter.register(grid, as: .contactSheet)
            workspace.windowRouter.register(preview, as: .preview)
            let gridEditor = UUID()
            let previewEditor = UUID()
            var gridInvocations = 0
            var previewInvocations = 0
            let surfaces = workspace.reviewShortcutSurfaces
            surfaces.update(window: .contactSheet, owner: gridEditor, actions: [
                .copyMetadata: ReviewCommandAction(isEnabled: true) { gridInvocations += 1 },
            ], acceptsTextEditingShortcuts: true)
            surfaces.update(window: .preview, owner: previewEditor, actions: [
                .copyMetadata: ReviewCommandAction(isEnabled: true) { previewInvocations += 1 },
            ], acceptsTextEditingShortcuts: true)

            let copy = try event("C", flags: [.shift, .command], keyCode: 8)
            let copyText = try event("c", flags: .command, keyCode: 8)
            #expect(!workspace.handleMetadataEditorShortcut(copy, in: grid, role: .preview, owner: previewEditor))
            #expect(!workspace.handleMetadataEditorShortcut(copy, in: grid, role: .contactSheet, owner: UUID()))
            #expect(!workspace.handleMetadataEditorShortcut(copyText, in: grid, role: .contactSheet, owner: gridEditor))
            #expect(workspace.handleMetadataEditorShortcut(copy, in: grid, role: .contactSheet, owner: gridEditor))
            #expect(gridInvocations == 1)
            #expect(previewInvocations == 0)
            #expect(workspace.handleMetadataEditorShortcut(copy, in: preview, role: .preview, owner: previewEditor))
            #expect(previewInvocations == 1)

            workspace.folderRenameInProgress = true
            #expect(!workspace.handleMetadataEditorShortcut(copy, in: preview, role: .preview, owner: previewEditor))
            workspace.folderRenameInProgress = false
            let replacement = UUID()
            surfaces.update(window: .preview, owner: replacement, actions: [
                .copyMetadata: ReviewCommandAction(isEnabled: true) { previewInvocations += 1 },
            ], acceptsTextEditingShortcuts: true)
            surfaces.remove(window: .preview, owner: previewEditor)
            #expect(!workspace.handleMetadataEditorShortcut(copy, in: preview, role: .preview, owner: previewEditor))
            #expect(workspace.handleMetadataEditorShortcut(copy, in: preview, role: .preview, owner: replacement))
            surfaces.remove(window: .preview, owner: replacement)
            #expect(!workspace.handleMetadataEditorShortcut(copy, in: preview, role: .preview, owner: replacement))
            #expect(previewInvocations == 2)
        }
    }

    @Test func metadataAdvanceShortcutYieldsUntilCompositionIsCommitted() throws {
        try withLibrary { _, url in
            let workspace = testWorkspace(supportDirectory: url.deletingLastPathComponent())
            let window = NSWindow()
            let editor = NSTextView(frame: .zero)
            window.contentView = editor
            workspace.windowRouter.register(window, as: .contactSheet)
            try #require(window.makeFirstResponder(editor))
            let owner = UUID()
            var advances = 0
            workspace.reviewShortcutSurfaces.update(window: .contactSheet, owner: owner, actions: [
                .saveAndNext: ReviewCommandAction(isEnabled: true) { advances += 1 },
                .saveAndPrevious: ReviewCommandAction(isEnabled: true) { advances -= 1 },
            ], acceptsTextEditingShortcuts: true)

            let enter = try event("\r", flags: [], keyCode: 36)
            let saveAndNext = try event("]", flags: .command, keyCode: 30)
            let saveAndPrevious = try event("[", flags: .command, keyCode: 33)
            editor.setMarkedText("にほんご", selectedRange: NSRange(location: 4, length: 0),
                                 replacementRange: NSRange(location: NSNotFound, length: 0))
            try #require(editor.hasMarkedText())
            #expect(!workspace.handleMetadataEditorShortcut(enter, in: window, role: .contactSheet, owner: owner))
            #expect(!workspace.handleMetadataEditorShortcut(saveAndNext, in: window, role: .contactSheet, owner: owner))
            #expect(!workspace.handleMetadataEditorShortcut(saveAndPrevious, in: window, role: .contactSheet, owner: owner))
            #expect(advances == 0)

            editor.insertText("日本語", replacementRange: NSRange(location: NSNotFound, length: 0))
            try #require(!editor.hasMarkedText() && editor.string == "日本語")
            #expect(workspace.handleMetadataEditorShortcut(saveAndNext, in: window, role: .contactSheet, owner: owner))
            #expect(advances == 1)
            #expect(workspace.handleMetadataEditorShortcut(saveAndPrevious, in: window, role: .contactSheet, owner: owner))
            #expect(advances == 0)
        }
    }

    @Test func disjointScopesCanReuseKeysAndExplicitReassignmentClearsAllOverlaps() throws {
        try withLibrary { library, _ in
            let original = library.activePreset
            let custom = try library.duplicatePreset(original.id, name: "Desk")
            let bare = chord("b")
            try library.setBinding(bare, for: .editCustomSorts, in: custom.id)
            try library.selectPreset(custom.id)
            #expect(ShortcutCommand.matching(bare, in: .preview, bindings: library.activePreset.bindings) == .editCustomSorts)
            try library.setBinding(bare, for: .pinReference, in: custom.id)
            #expect(ShortcutCommand.matching(bare, in: .contactSheet, bindings: library.activePreset.bindings) == .editCustomSorts)
            #expect(ShortcutCommand.matching(bare, in: .preview, bindings: library.activePreset.bindings) == .pinReference)
            #expect(ShortcutCommand.matching(bare, in: .application, bindings: library.activePreset.bindings) == nil)
            let conflict = ShortcutConflict(chord: bare, commands: [.pinReference, .editCustomSorts])
            #expect(try library.bindingConflict(for: bare, command: .toggleTag, in: custom.id) == conflict)

            let before = library.activePreset
            #expect(throws: ShortcutLibraryError.conflict(conflict)) {
                try library.setBinding(bare, for: .toggleTag, in: custom.id, replacing: [.pinReference])
            }
            #expect(library.activePreset == before)
            try library.setBinding(bare, for: .toggleTag, in: custom.id, replacing: conflict.commands)
            #expect(library.binding(for: .editCustomSorts) == nil)
            #expect(library.binding(for: .pinReference) == nil)
            #expect(ShortcutCommand.matching(bare, in: .contactSheet, bindings: library.activePreset.bindings) == .toggleTag)
            #expect(ShortcutCommand.matching(bare, in: .preview, bindings: library.activePreset.bindings) == .toggleTag)

            let modified = chord("b", .command)
            try library.setBinding(modified, for: .findByFilename, in: custom.id)
            #expect(try library.bindingConflict(for: modified, command: .saveMetadata, in: custom.id)?.commands == [.findByFilename])
            #expect(throws: ShortcutLibraryError.requiresCommandOrControl(.saveMetadata)) {
                try library.setBinding(bare, for: .saveMetadata, in: custom.id)
            }
            #expect(throws: ShortcutLibraryError.reservedShortcut("⌘Q")) {
                try library.setBinding(chord("q", .command), for: .toggleTag, in: custom.id)
            }
            #expect(throws: ShortcutLibraryError.reservedShortcut("⌘M")) {
                try library.bindingConflict(for: .windowMinimize, command: .toggleTag, in: custom.id)
            }
            #expect(throws: ShortcutLibraryError.reservedShortcut("⌃B")) {
                try library.setBinding(chord("b", .control), for: .saveMetadata, in: custom.id)
            }
        }
    }

    @Test func settingsPreserveClearedBindingsAndRecoveryBaseAcrossRelaunchAndImport() throws {
        try withLibrary { library, url in
            let photoshop = try #require(library.presets.last)
            let custom = try library.duplicatePreset(photoshop.id, name: "  Inspection  ")
            #expect(custom.name == "Inspection")
            #expect(throws: ShortcutLibraryError.readOnlyPreset) {
                try library.setBinding(nil, for: .fit, in: photoshop.id)
            }
            try library.setBinding(nil, for: .actualSize, in: custom.id)
            try library.setBinding(chord("space"), for: .showPreview, in: custom.id, replacing: [.toggleFocusedSelection])
            try library.renamePreset(custom.id, name: "Inspection 2")
            try library.selectPreset(custom.id)

            let reopened = ShortcutLibrary(fileURL: url)
            #expect(reopened.activePresetID == custom.id)
            #expect(reopened.activePreset.name == "Inspection 2")
            #expect(reopened.binding(for: .actualSize) == nil)
            #expect(reopened.binding(for: .showPreview) == chord("space"))
            #expect(reopened.binding(for: .toggleFocusedSelection) == nil)
            #expect(reopened.binding(for: .fit) == chord("0", .command))

            let data = try reopened.exportPreset(custom.id)
            let document = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let records = try #require(document["commands"] as? [[String: Any]])
            #expect(records.count == ShortcutCommand.allCases.count)
            let cleared = try #require(records.first { $0["command"] as? String == "actualSize" })
            #expect(cleared["binding"] is NSNull)

            let imported = try reopened.importPreset(data)
            #expect(imported.name == "Inspection 2 (2)")
            #expect(imported.bindings == reopened.activePreset.bindings)
            #expect(reopened.activePresetID == custom.id)
            try reopened.resetBinding(for: .actualSize, in: imported.id)
            try reopened.selectPreset(imported.id)
            #expect(reopened.binding(for: .actualSize) == chord("1", .command))
            try reopened.resetPreset(imported.id)
            #expect(reopened.activePreset.bindings == photoshop.bindings)
            try reopened.deletePreset(imported.id)
            #expect(reopened.activePresetID == ShortcutPreset.defaultID)
            #expect(ShortcutLibrary(fileURL: url).presets.contains(where: { $0.id == custom.id }))
        }
    }

    @Test func malformedConflictingAndUnsupportedImportsDoNotMutateTheLibrary() throws {
        try withLibrary { library, url in
            try library.selectPreset("capture-one")
            let stored = try Data(contentsOf: url)
            let data = try library.exportPreset(ShortcutPreset.defaultID)
            let document = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let records = try #require(document["commands"] as? [[String: Any]])
            let cleared = try #require(records.first { $0["command"] as? String == "tag" })

            var unsupported = document
            unsupported["schemaVersion"] = 999
            #expect(throws: ShortcutLibraryError.unsupportedFile) {
                try library.importPreset(JSONSerialization.data(withJSONObject: unsupported))
            }

            var incomplete = document
            incomplete["commands"] = records.filter { $0["command"] as? String != "showShortcutHelp" }
            #expect(throws: ShortcutLibraryError.incompleteSet) {
                try library.importPreset(JSONSerialization.data(withJSONObject: incomplete))
            }

            incomplete["commands"] = records.filter { $0["command"] as? String != "jumpToNewest" }
            #expect(throws: ShortcutLibraryError.incompleteSet) {
                try library.importPreset(JSONSerialization.data(withJSONObject: incomplete))
            }

            var repeated = document
            repeated["commands"] = records + [cleared]
            #expect(throws: ShortcutLibraryError.duplicateCommand(.tag)) {
                try library.importPreset(JSONSerialization.data(withJSONObject: repeated))
            }

            var conflicting = document
            conflicting["commands"] = replacing(.tag, in: records, key: "t", modifiers: [])
            #expect(throws: ShortcutLibraryError.conflict(ShortcutConflict(chord: chord("t"), commands: [.toggleTag]))) {
                try library.importPreset(JSONSerialization.data(withJSONObject: conflicting))
            }

            var invalidModifiers = document
            invalidModifiers["commands"] = replacing(.tag, in: records, key: "t", modifiers: ["command", "command"])
            #expect(throws: ShortcutLibraryError.unsupportedFile) {
                try library.importPreset(JSONSerialization.data(withJSONObject: invalidModifiers))
            }
            #expect(library.presets == ShortcutPreset.builtIns)
            #expect(library.activePresetID == "capture-one")
            #expect(try Data(contentsOf: url) == stored)
        }
    }

    @Test func unusableStorageDoesNotPublishEditsOrOverwriteDamagedLibrary() throws {
        try withLibrary { library, url in
            let custom = try library.duplicatePreset(library.activePresetID, name: "Before")
            let before = library.presets
            try FileManager.default.removeItem(at: url)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            #expect(throws: (any Error).self) {
                try library.renamePreset(custom.id, name: "After")
            }
            #expect(library.presets == before)

            try FileManager.default.removeItem(at: url)
            let damaged = Data("not a shortcut library".utf8)
            try damaged.write(to: url)
            let recovered = ShortcutLibrary(fileURL: url)
            #expect(recovered.activePresetID == ShortcutPreset.defaultID)
            #expect(recovered.loadError != nil)
            #expect(throws: ShortcutLibraryError.damagedLibrary) {
                try recovered.duplicatePreset(ShortcutPreset.defaultID, name: "Preserve")
            }
            #expect(try Data(contentsOf: url) == damaged)
        }
    }

    @Test func shortcutFileDialogsValidateSizeRegularFileSanitizedNameAndPreDialogSnapshot() async throws {
        try await withLibraryAsync { library, libraryURL in
            let root = libraryURL.deletingLastPathComponent()
            let directory = root.appending(path: "NotAFile", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            #expect(throws: ShortcutSetFile.FileError.invalidFile) {
                _ = try ShortcutSetFile.read(from: directory)
            }

            let oversized = root.appending(path: "Oversized.shortcuts.json")
            try Data(repeating: 0x20, count: ShortcutSetFile.maximumBytes + 1).write(to: oversized)
            #expect(throws: ShortcutSetFile.FileError.tooLarge) {
                _ = try ShortcutSetFile.read(from: oversized)
            }

            let exactLimit = root.appending(path: "ExactLimit.shortcuts.json")
            let exactData = Data(repeating: 0x20, count: ShortcutSetFile.maximumBytes)
            try exactData.write(to: exactLimit)
            #expect(try ShortcutSetFile.read(from: exactLimit) == exactData)

            #expect(ShortcutSetFile.suggestedFilename(for: "Studio / Day: 1") == "Studio - Day- 1.shortcuts.json")

            let custom = try library.duplicatePreset(ShortcutPreset.defaultID, name: "Desk / Edit: A")
            try library.setBinding(chord("k", [.command, .option]), for: .reverseSort, in: custom.id)
            try library.selectPreset(custom.id)

            var dialogs = ShortcutSettingsFileDialogs()
            try dialogs.beginExport(for: library.activePreset, in: library)
            #expect(dialogs.isActive)
            #expect(dialogs.showsExportPanel)
            let snapshot = try #require(dialogs.pendingExport)
            #expect(snapshot.presetName == "Desk / Edit: A")
            #expect(snapshot.filename == "Desk - Edit- A.shortcuts.json")

            // Panel ownership blocks concurrent import while export is active.
            dialogs.beginImport()
            #expect(!dialogs.showsImportPanel)

            // Mutating or switching the active preset after opening export does not alter the snapshot.
            try library.setBinding(nil, for: .reverseSort, in: custom.id)
            try library.selectPreset("capture-one")
            #expect(dialogs.pendingExport?.document.data == snapshot.document.data)
            #expect(dialogs.pendingExport?.presetName == "Desk / Edit: A")

            let exportedFile = root.appending(path: snapshot.filename)
            try snapshot.document.data.write(to: exportedFile, options: .atomic)

            // Cancel and userCancelled errors clear state without reporting an error.
            dialogs.cancelExport()
            #expect(!dialogs.isActive)
            try dialogs.beginExport(for: library.activePreset, in: library)
            #expect(dialogs.finishExport(.failure(CocoaError(.userCancelled))) == nil)
            #expect(!dialogs.isActive)

            try dialogs.beginExport(for: library.activePreset, in: library)
            let failedExport = dialogs.finishExport(.failure(CocoaError(.fileWriteNoPermission)))
            #expect(failedExport?.isError == true)
            #expect(!dialogs.isActive)

            try dialogs.beginExport(for: library.activePreset, in: library)
            let succeededExport = dialogs.finishExport(.success(exportedFile))
            #expect(succeededExport == .init(message: "Exported Capture One.", isError: false))
            #expect(!dialogs.isActive)

            // Import reads asynchronously off-main, selects the imported preset, and keeps activePresetID unchanged.
            let activeBeforeImport = library.activePresetID
            let readBytes = try await Task.detached(priority: .userInitiated) {
                try ShortcutSetFile.read(from: exportedFile)
            }.value
            #expect(readBytes == snapshot.document.data)
            let imported = try ShortcutSettingsFileDialogs.applyImportedData(readBytes, to: library)
            #expect(library.activePresetID == activeBeforeImport)
            #expect(imported.selectedPresetID != activeBeforeImport)
            let importedPreset = try #require(library.presets.first { $0.id == imported.selectedPresetID })
            #expect(importedPreset.bindings[.reverseSort] == chord("k", [.command, .option]))
            #expect(!imported.outcome.isError)
            #expect(imported.outcome.message.contains("Choose Use Set to activate it."))
            #expect(ShortcutSettingsFileDialogs.importFailureOutcome(CocoaError(.userCancelled)) == nil)
            #expect(ShortcutSettingsFileDialogs.importFailureOutcome(CocoaError(.fileReadNoPermission))?.isError == true)
        }
    }

    private func withLibrary(_ run: (ShortcutLibrary, URL) throws -> Void) throws {
        let parent = testTemporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: parent) }
        let file = parent.appending(path: "KeyboardShortcuts.json")
        try run(ShortcutLibrary(fileURL: file), file)
    }

    private func withLibraryAsync(_ run: (ShortcutLibrary, URL) async throws -> Void) async throws {
        let parent = testTemporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: parent) }
        let file = parent.appending(path: "KeyboardShortcuts.json")
        try await run(ShortcutLibrary(fileURL: file), file)
    }

    private func chord(_ key: String, _ modifiers: ShortcutModifiers = []) -> ShortcutChord {
        ShortcutChord(key: key, modifiers: modifiers)
    }

    private func event(_ characters: String, flags: NSEvent.ModifierFlags, keyCode: UInt16) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                      windowNumber: 0, context: nil, characters: characters,
                                      charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode))
    }

    private func replacing(_ command: ShortcutCommand, in records: [[String: Any]],
                           key: String, modifiers: [String]) -> [[String: Any]] {
        records.map { record in
            guard record["command"] as? String == command.rawValue else { return record }
            return ["command": command.rawValue, "binding": ["key": key, "modifiers": modifiers]]
        }
    }
}
