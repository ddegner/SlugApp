import Foundation
import PDFKit
import Testing
@testable import FrameReviewApp

@MainActor
struct ShortcutGuidePDFTests {
    private typealias Card = (text: String, exports: [String])

    private func read(_ url: URL, named name: String) throws -> Card {
        let data = try Data(contentsOf: url)
        Attachment.record(data, named: "\(name).pdf")
        let document = try #require(PDFDocument(data: data))
        #expect(document.pageCount == 1)
        let page = try #require(document.page(at: 0))
        #expect(page.bounds(for: .mediaBox) == CGRect(x: 0, y: 0, width: 612, height: 792))
        // PDFKit sometimes extracts keycaps as a separate column. Read each printed
        // row by its expected position so a shifted or missing key also fails the test.
        func text(_ bounds: CGRect) -> String {
            page.selection(for: bounds)?.string?.filter { !$0.isWhitespace } ?? ""
        }
        let header = text(CGRect(x: 46, y: 675, width: 520, height: 54))
        let footer = text(CGRect(x: 46, y: 48, width: 520, height: 22))
        let baselines = [620, 597, 574, 518, 495, 472, 449, 426, 370, 347, 324, 301, 245, 222, 199, 176, 120, 97]
        let columns = [46, 313].map { x in
            baselines.map { y in text(CGRect(x: x, y: y - 7, width: 255, height: 21)) }
        }
        let rows = columns.flatMap { $0 }.filter { !$0.isEmpty }
        #expect(rows.count == 36)
        return (([header] + rows + [footer]).joined(separator: "\n"), columns.flatMap { $0.suffix(2) })
    }

    private func card(_ workspace: Workspace, named name: String) throws -> Card {
        let url = try workspace.makeShortcutGuide()
        defer { try? FileManager.default.removeItem(at: url) }
        return try read(url, named: name)
    }

    @Test func everyBuiltInUsesItsOwnKeysAndDefaultExportOrder() throws {
        let workspace = testWorkspace()
        let items = ExportDestinations.load(from: workspace.saved).items
        for preset in ShortcutPreset.builtIns {
            try workspace.shortcutLibrary.selectPreset(preset.id)
            let pdf = try card(workspace, named: preset.id)
            let text = pdf.text
            #expect(text.contains("Shortcutset·" + preset.name.filter { !$0.isWhitespace }))
            #expect(text.contains("⌘KFindanycommand"))
            #expect(text.contains("TabNextfield"))
            #expect(text.contains("⌘YCopyphotostoafolder"))
            #expect(text.contains("EOpenExport"))
            #expect(text.contains("notsetBatchtemplate"))
            for (command, label) in [(ShortcutCommand.rename, "Renameselection"), (.showPreview, "Preview"),
                                     (.zoomToEye, "Zoomtoeye"), (.showSelected, "Showselected")] {
                let key = preset.bindings[command]?.displayLabel ?? "notset"
                #expect(text.contains(key + label), "\(preset.name) \(label)")
            }
            for (index, item) in items.prefix(4).enumerated() {
                let key = ExportDestinationSlot(rawValue: index).flatMap { preset.bindings[$0.command] }?.displayLabel
                let name = item.name.filter { !$0.isWhitespace }
                #expect(pdf.exports[index] == (key ?? "notset") + name, "\(preset.name) row \(index + 1)")
            }
            if preset.id == "lightroom-classic" {
                #expect(text.contains("6,etc.Setcolor·⌘0clears"))
                #expect(!text.contains("6–⌘8"))
            } else if preset.id == "photoshop" {
                #expect(text.contains("⌃⌘1–⌃⌘8Setcolor·⌃⌘0clears"))
            } else if preset.id == "photo-mechanic" {
                #expect(text.contains("⌃1–⌃5Setstars·⌃0clears"))
            } else {
                #expect(text.contains("1–5Setstars·0clears"))
            }
        }
    }

    @Test func editsAndClearsRegenerateWithoutChangingTheFirstDocument() throws {
        let workspace = testWorkspace()
        let library = workspace.shortcutLibrary
        let source = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "output/shortcuts/Slug-Photo-Review.shortcuts.json")
        let imported = try library.importPreset(Data(contentsOf: source))
        #expect(try card(workspace, named: "before-activation").text.contains("⌘RRenameselection"))
        try library.selectPreset(imported.id)
        let original = try workspace.makeShortcutGuide()
        defer { try? FileManager.default.removeItem(at: original) }
        let originalBytes = try Data(contentsOf: original)
        let first = try read(original, named: "photo-review").text
        #expect(first.contains("⌘RRenameselection"))
        #expect(first.contains("⇧ZZoomtoeye"))
        #expect(first.contains("⌥1–⌥8Setcolor·⌥0clears"))

        try library.setBinding(.init(key: "b", modifiers: [.command, .option]), for: .findCommands, in: imported.id)
        try library.setBinding(.init(key: "f18"), for: .rate3, in: imported.id)
        try library.setBinding(.init(key: "f19"), for: .rate0, in: imported.id)
        try library.setBinding(.init(key: "4", modifiers: .control), for: .colorGreen, in: imported.id)
        try library.setBinding(nil, for: .rename, in: imported.id)
        try library.setBinding(nil, for: .compareVertically, in: imported.id)
        try library.setBinding(nil, for: .colorNone, in: imported.id)
        let updated = try workspace.makeShortcutGuide()
        defer { try? FileManager.default.removeItem(at: updated) }
        let second = try read(updated, named: "edited").text
        #expect(updated != original)
        #expect(try Data(contentsOf: original) == originalBytes)
        #expect(second.contains("⌥⌘BFindanycommand"))
        #expect(second.contains("notsetRenameselection"))
        #expect(second.contains("HnotsetComparesidebyside/stacked"))
        #expect(second.contains("1,etc.Setstars·F19clears"))
        #expect(second.contains("⌥1,etc.Setcolor·Clearnotset"))
        #expect(!second.contains("⌘RRenameselection"))
        #expect(library.activePresetID == imported.id)
    }

    @Test func exportUsesSlotNamesFromSavedOrderOrOpenPickerAndNeverConnectionDetails() throws {
        let workspace = testWorkspace()
        let library = workspace.shortcutLibrary
        let copy = try library.duplicatePreset(library.activePresetID, name: "Travel")
        try library.selectPreset(copy.id)
        var keys = ["notset", "notset", "notset", "notset"]
        for index in keys.indices {
            guard let slot = ExportDestinationSlot(rawValue: index) else { continue }
            let chord = ShortcutChord(key: "f\(15 + index)")
            try library.setBinding(chord, for: slot.command, in: copy.id)
            keys[index] = chord.displayLabel
        }
        let items = ["Desk", "Archive", "Editor", "Proofs", "Fifth"].map {
            ExportDestination(name: $0, target: .website("https://example.org/private"))
        }
        workspace.saved.exportDestinations = ExportDestinations(items: items, selection: items.last?.id)
        let saved = try card(workspace, named: "saved")
        #expect(saved.exports == ["F15Desk", "F16Archive", keys[2] + "Editor", keys[3] + "Proofs"])
        #expect(!saved.text.contains("Fifth"))
        #expect(!saved.text.contains("private"))

        let draft = ExportDraft(source: FolderLease(FileManager.default.temporaryDirectory), captures: [])
        draft.destinations = ExportDestinations(items: Array(items.prefix(3)), selection: items[2].id)
        draft.destinations.reorderSelection(by: -2)
        draft.destinations.items[1].name = "Paris"
        workspace.exports.draft = draft
        try library.setBinding(nil, for: .exportSecondaryDestination, in: copy.id)
        let live = try card(workspace, named: "live")
        #expect(live.exports == ["F15Editor", "notsetParis", keys[2] + "Archive", keys[3] + "Destination4·notset"])
        #expect(!live.text.contains("Desk"))
        #expect(workspace.saved.exportDestinations?.items == items)
    }

    @Test func wideKeysLongNamesAndAnEmptySetFitTheSameCard() throws {
        let workspace = testWorkspace()
        let library = workspace.shortcutLibrary
        let longName = String(repeating: "Photo Review ", count: 15) + "Tokyo"
        let custom = try library.duplicatePreset(library.activePresetID, name: longName)
        try library.selectPreset(custom.id)
        workspace.saved.exportDestinations = ExportDestinations(items: [.init(name: longName, target: .website("https://example.org"))])
        let modifiers: ShortcutModifiers = [.command, .control, .option, .shift]
        for (command, key) in [(ShortcutCommand.findCommands, "space"), (.previousFrame, "leftArrow"),
                               (.nextFrame, "rightArrow"), (.exportPhotos, "f19"), (.exportPrimaryDestination, "f20"),
                               (.rate0, "return"), (.colorNone, "delete")] {
            try library.setBinding(.init(key: key, modifiers: modifiers), for: command, in: custom.id)
        }
        for (index, command) in ShortcutCommand.ratingCommands.dropFirst().enumerated() {
            try library.setBinding(.init(key: "f\(index + 10)", modifiers: modifiers), for: command, in: custom.id)
        }
        let wide = try card(workspace, named: "wide")
        #expect(wide.text.contains("⌃⌥⇧⌘Space"))
        #expect(wide.text.contains("⌃⌥⇧⌘←⌃⌥⇧⌘→Previous/nextphoto"))
        #expect(wide.text.contains("⌃⌥⇧⌘F10–⌃⌥⇧⌘F14Setstars·⌃⌥⇧⌘Returnclears"))
        #expect(wide.text.contains("Setcolor·⌃⌥⇧⌘Deleteclears"))
        #expect(wide.text.contains("⌃⌥⇧⌘F19OpenExport"))
        #expect(wide.exports[0].hasPrefix("⌃⌥⇧⌘F20Photo"))
        #expect(wide.exports[0].hasSuffix("Tokyo"))
        #expect(wide.exports[0].count < 40)
        #expect(wide.text.hasSuffix("Tokyo"))

        var empty = custom
        empty.bindings = [:]
        let url = try ShortcutGuidePDF(preset: empty, destinations: .init()).render()
        defer { try? FileManager.default.removeItem(at: url) }
        let blank = try read(url, named: "empty")
        #expect(blank.text.contains("notsetFindanycommand"))
        #expect(blank.text.contains("notsetSetstars·Clearnotset"))
        #expect(blank.text.contains("notsetOpenExport"))
        #expect(blank.exports.last == "notsetDestination4·notset")
        #expect(blank.text.contains("TabNextfield"))
    }
}
