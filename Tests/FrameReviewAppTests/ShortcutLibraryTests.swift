import AppKit
import Foundation
import Testing
@testable import FrameReviewApp

@MainActor
struct ShortcutLibraryTests {
    @Test func builtInsKeepTheAgreedBindingsAndRoundTripWithoutConflicts() throws {
        try withLibrary { library, _ in
            let presets = library.presets
            #expect(presets.map(\.name) == ["Frame Review Default", "Photo Mechanic", "Lightroom Classic", "Capture One", "Photoshop"])
            #expect(ShortcutCommand.allCases.allSatisfy { !$0.title.isEmpty && $0.menuPath.hasSuffix($0.title) })

            let standard = presets[0].bindings
            #expect(standard[.ingest] == chord("g", .command))
            #expect(standard[.copyPhotos] == chord("y", .command))
            #expect(standard[.showPreview] == chord("r", .command))
            #expect(standard[.recheckFolder] == chord("/", .command))
            #expect(standard[.compareHorizontally] == chord("h"))
            #expect(standard[.compareVertically] == chord("v"))
            #expect(standard[.toggleTag] == chord("t"))
            #expect(standard[.zoomIn] == chord("+", .command))
            #expect(standard[.zoomOut] == chord("-", .command))
            #expect(standard[.tag] == nil)

            let photoMechanic = presets[1].bindings
            #expect(photoMechanic[.rename] == chord("m"))
            #expect(photoMechanic[.rate3] == chord("3", .control))
            #expect(photoMechanic[.tag] == chord("+", .command))
            #expect(photoMechanic[.zoomIn] == chord("+"))
            #expect(photoMechanic[.pinReference] == chord("g"))

            let lightroom = presets[2].bindings
            #expect(lightroom[.showPreview] == chord("e"))
            #expect(lightroom[.colorRed] == chord("6"))
            #expect(lightroom[.exportPhotos] == chord("e", [.command, .shift]))
            #expect(lightroom[.rename] == chord("f2"))
            #expect(lightroom[.showSelected] == nil)
            #expect(lightroom[.zoomToEye] == nil)

            let captureOne = presets[3].bindings
            #expect(captureOne[.actualSize] == chord("."))
            #expect(captureOne[.deselectPhotos] == chord("a", [.command, .shift]))
            #expect(captureOne[.exportPhotos] == chord("d", [.command, .shift]))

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

    @Test func disjointScopesCanReuseKeysAndExplicitReassignmentClearsAllOverlaps() throws {
        try withLibrary { library, _ in
            let original = library.activePreset
            let custom = try library.duplicatePreset(original.id, name: "Desk")
            let bare = chord("b")
            try library.setBinding(bare, for: .editCustomSorts, in: custom.id)
            try library.setBinding(bare, for: .pinReference, in: custom.id)
            try library.selectPreset(custom.id)
            #expect(library.command(for: bare, scope: .contactSheet) == .editCustomSorts)
            #expect(library.command(for: bare, scope: .preview) == .pinReference)
            #expect(library.command(for: bare, scope: .application) == nil)
            #expect(library.conflicts(for: bare, command: .toggleTag, in: custom.id) == [.pinReference, .editCustomSorts])

            let before = library.activePreset
            #expect(throws: ShortcutLibraryError.conflict("B", [.pinReference, .editCustomSorts])) {
                try library.setBinding(bare, for: .toggleTag, in: custom.id)
            }
            #expect(library.activePreset == before)
            try library.setBinding(bare, for: .toggleTag, in: custom.id, replacingConflict: true)
            #expect(library.binding(for: .editCustomSorts) == nil)
            #expect(library.binding(for: .pinReference) == nil)
            #expect(library.command(for: bare, scope: .contactSheet) == .toggleTag)
            #expect(library.command(for: bare, scope: .preview) == .toggleTag)

            let modified = chord("b", .command)
            try library.setBinding(modified, for: .findByFilename, in: custom.id)
            #expect(library.conflicts(for: modified, command: .saveMetadata, in: custom.id) == [.findByFilename])
            #expect(throws: ShortcutLibraryError.requiresCommandOrControl(.saveMetadata)) {
                try library.setBinding(bare, for: .saveMetadata, in: custom.id)
            }
            #expect(throws: ShortcutLibraryError.reservedShortcut("⌘Q")) {
                try library.setBinding(chord("q", .command), for: .toggleTag, in: custom.id)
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
            try library.setBinding(chord("space"), for: .showPreview, in: custom.id)
            try library.renamePreset(custom.id, name: "Inspection 2")
            try library.selectPreset(custom.id)

            let reopened = ShortcutLibrary(fileURL: url)
            #expect(reopened.activePresetID == custom.id)
            #expect(reopened.activePreset.name == "Inspection 2")
            #expect(reopened.binding(for: .actualSize) == nil)
            #expect(reopened.binding(for: .showPreview) == chord("space"))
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
            incomplete["commands"] = Array(records.dropLast())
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
            #expect(throws: ShortcutLibraryError.conflict("T", [.toggleTag])) {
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

    private func withLibrary(_ run: (ShortcutLibrary, URL) throws -> Void) throws {
        let parent = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: parent) }
        let file = parent.appending(path: "KeyboardShortcuts.json")
        try run(ShortcutLibrary(fileURL: file), file)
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
