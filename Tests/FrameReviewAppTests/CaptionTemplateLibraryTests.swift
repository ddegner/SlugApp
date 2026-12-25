import Foundation
import FrameReviewCore
import Testing
@testable import FrameReviewApp

@MainActor
struct CaptionTemplateLibraryTests {
    @Test func replacingATemplateRestoresTheEntireUnfinishedDraftAndItsRevertTarget() async throws {
        let support = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: support) }
        let workspace = testWorkspace(supportDirectory: support)
        let saved = try workspace.saveNamedCaptionTemplate(CaptionTemplate(caption: "Initial"), named: "Morning")
        let editor = workspace.batchEditor
        workspace.loadBatchTemplate(saved.template, origin: .named(saved.id))
        editor.editing.draft.editTemplateText("Unfinished caption", for: .caption)
        editor.editing.draft.setTemplateFieldChecked(false, for: .common(.caption))
        editor.editing.draft.editTemplateText("Reporter", for: .credit)
        let unfinished = editor.editing.draft
        let next = CaptionTemplate(caption: "New assignment")
        workspace.loadBatchTemplate(next, origin: .detached("New.xmp"))
        #expect(editor.editing.draft.caption == "New assignment")
        #expect(workspace.reviewUndoHistory.next(.undo)?.name == "Load Template")
        workspace.runReviewHistory(.undo)
        await workspace.reviewUndoTask?.value
        #expect(editor.origin == .named(saved.id) && editor.editing.draft == unfinished && editor.editing.hasChanges)
        var copy = editor.editing
        copy.restoreSaved()
        #expect(copy.draft.caption == "Initial" && !copy.hasChanges)
        workspace.runReviewHistory(.redo)
        await workspace.reviewUndoTask?.value
        #expect(editor.origin == .detached("New.xmp") && !editor.editing.hasChanges)
        #expect(editor.editing.draft.caption == "New assignment")
        editor.editing.draft.editTemplateText("Later edit", for: .caption)
        workspace.runReviewHistory(.undo)
        await workspace.reviewUndoTask?.value
        #expect(editor.editing.draft.caption == "Later edit")
        #expect(workspace.reviewUndoHistory.next(.undo)?.name == "Load Template")
        await workspace.writeTask?.value
    }

    @Test func undoDeletedTemplatePreservesIdentityValuesAndNewerPresets() async throws {
        let support = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: support) }
        let workspace = testWorkspace(supportDirectory: support)
        let preset = try workspace.saveNamedCaptionTemplate(
            CaptionTemplate(caption: "Morning"), named: "Desk", ingestLayout: workspace.metadataLayout(for: .ingest),
            ingestReverseGeocodesGPS: true
        )
        workspace.loadBatchTemplate(preset.template, origin: .named(preset.id))
        workspace.batchEditor.editing.draft.editTemplateText("Personal edit", for: .caption)
        try workspace.deleteNamedCaptionTemplate(preset.id)
        #expect(workspace.batchEditor.origin == .detached(preset.name))
        #expect(workspace.reviewUndoHistory.next(.undo)?.name == "Delete Template")
        let other = try workspace.saveNamedCaptionTemplate(CaptionTemplate(caption: "Evening"), named: "Second")
        workspace.runReviewHistory(.undo)
        await workspace.reviewUndoTask?.value
        #expect(workspace.templateLibrary.namedPresets == [preset, other])
        #expect(workspace.batchEditor.origin == .named(preset.id))
        #expect(workspace.batchEditor.editing.draft.caption == "Personal edit")
        let flush = try #require(workspace.flushPendingSaves())
        #expect(await flush.value)
        #expect(testWorkspace(supportDirectory: support).templateLibrary.namedPresets == [preset, other])
        workspace.runReviewHistory(.redo)
        await workspace.reviewUndoTask?.value
        #expect(workspace.templateLibrary.namedPresets == [other])
        let replacement = try workspace.saveNamedCaptionTemplate(CaptionTemplate(caption: "Later"), named: "DESK")
        workspace.runReviewHistory(.undo)
        await workspace.reviewUndoTask?.value
        #expect(workspace.templateLibrary.namedPresets == [replacement, other])
        await workspace.writeTask?.value
    }

    @Test func olderWorkspaceRetainsTheCurrentTemplate() throws {
        var oldWorkspace = SavedWorkspace()
        let current = CaptionTemplate(caption: "Old desk template")
        oldWorkspace.template = current
        let bytes = try JSONEncoder().encode(oldWorkspace)
        let wire = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        #expect(wire["captionTemplates"] == nil)

        let restored = try JSONDecoder().decode(SavedWorkspace.self, from: bytes)
        #expect(restored.namedCaptionTemplates.isEmpty)
        #expect(try restored.resolveCaptionTemplate(id: nil) == current)
        #expect(restored.captionTemplateName(id: nil) == "Current Template")
    }

    @Test func namedTemplatesKeepIdentityAndExactActionsAcrossRelaunch() async throws {
        let support = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: support) }
        let workspace = testWorkspace(supportDirectory: support)
        let current = CaptionTemplate(caption: "Current desk template")
        _ = workspace.templateLibrary.saveCurrentCaptionTemplate(current)
        let first = CaptionTemplate(caption: "Original evening template")
        let second = CaptionTemplate(caption: "Separate morning template")
        let afternoon = try workspace.saveNamedCaptionTemplate(first, named: " Evening Desk ")
        let morning = try workspace.saveNamedCaptionTemplate(second, named: "Morning Desk")

        let decomposedKeyword = "Cafe\u{301}"
        let replacement = try CaptionTemplate(importing: XMPPatch(
            caption: .set("\nEvening desk copy."), captionPlacement: .append,
            keywords: .replace([decomposedKeyword, "Cambridge, MA"]),
            iptcAppends: [.licensors: .records([IPTCRecord(fields: [.licensorName: .text("Desk archive")])])],
            dateCreatedSource: .today
        ))
        let replaced = try workspace.saveNamedCaptionTemplate(replacement, named: "EVENING DESK")
        #expect(replaced.id == afternoon.id)
        #expect(workspace.templateLibrary.namedPresets.count == 2)
        #expect(throws: CaptionTemplateLibraryError.duplicateName) {
            try workspace.renameNamedCaptionTemplate(replaced.id, to: "morning desk")
        }
        let renamed = try workspace.renameNamedCaptionTemplate(replaced.id, to: "Night Desk")
        #expect(renamed.id == afternoon.id)
        #expect(workspace.templateLibrary.captionTemplateName(id: afternoon.id) == "Night Desk")
        #expect(workspace.templateLibrary.namedPresets.map(\.name) == ["Morning Desk", "Night Desk"])
        let save = try #require(workspace.flushPendingSaves())
        #expect(await save.value)

        let reopened = testWorkspace(supportDirectory: support)
        #expect(try reopened.templateLibrary.resolveCaptionTemplate(id: nil) == current)
        #expect(try reopened.templateLibrary.resolveCaptionTemplate(id: morning.id) == second)
        let reused = try reopened.templateLibrary.resolveCaptionTemplate(id: afternoon.id)
        #expect(reused == replacement)
        #expect(reused.xmpPatch.dateCreatedSource == .today)
        #expect(reused.keywords == [decomposedKeyword, "Cambridge, MA"])
        #expect(reused.keywords.first.map { Array($0.utf8) } == Array(decomposedKeyword.utf8))

        try reopened.deleteNamedCaptionTemplate(afternoon.id)
        #expect(reopened.templateLibrary.captionTemplateName(id: afternoon.id) == "Unavailable Template")
        #expect(throws: CaptionTemplateLibraryError.missing) {
            try reopened.templateLibrary.resolveCaptionTemplate(id: afternoon.id)
        }
        #expect(try reopened.templateLibrary.resolveCaptionTemplate(id: nil) == current)
        #expect(try reopened.templateLibrary.resolveCaptionTemplate(id: morning.id) == second)
        let deletion = try #require(reopened.flushPendingSaves())
        #expect(await deletion.value)
        #expect(testWorkspace(supportDirectory: support).templateLibrary.namedPresets.map(\.id) == [morning.id])
    }

    @Test func blankNamesAndEmptyTemplatesDoNotCreateEntries() throws {
        let support = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: support) }
        let workspace = testWorkspace(supportDirectory: support)
        #expect(throws: CaptionTemplateLibraryError.invalidName) {
            try workspace.saveNamedCaptionTemplate(CaptionTemplate(caption: "Caption"), named: " \n ")
        }
        #expect(throws: CaptionTemplateLibraryError.invalidName) {
            try workspace.saveNamedCaptionTemplate(CaptionTemplate(caption: "Caption"), named: "Desk\nName")
        }
        #expect(throws: CaptionTemplateLibraryError.emptyTemplate) {
            try workspace.saveNamedCaptionTemplate(CaptionTemplate(), named: "Desk")
        }
        #expect(workspace.templateLibrary.namedPresets.isEmpty)
        #expect(workspace.writeTask == nil)
    }

    @Test func namedTemplateKeepsValuesWhenEveryFieldIsUnchecked() async throws {
        let support = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: support) }
        let workspace = testWorkspace(supportDirectory: support)
        let field = MetadataTemplateField.iptc(.contactAddress)
        var template = CaptionTemplate()
        template.editExtendedValue(.text("123 Sample Street"), for: .contactAddress)
        template.setApplied(false, for: field)
        let named = try workspace.saveNamedCaptionTemplate(template, named: "Desk Contact")
        let save = try #require(workspace.flushPendingSaves())
        #expect(await save.value)

        let reopened = testWorkspace(supportDirectory: support)
        var saved = try reopened.templateLibrary.resolveCaptionTemplate(id: named.id)
        #expect(saved.appliedFields.isEmpty)
        #expect(saved.iptcValue(for: .contactAddress) == .text("123 Sample Street"))
        saved.setApplied(true, for: field)
        #expect(saved.xmpPatch.iptc[.contactAddress] == .set(.text("123 Sample Street")))
    }

    @Test func ingestLayoutsRoundTripPerPresetAndDoNotChangeAppliedFields() async throws {
        let support = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: support) }
        let workspace = testWorkspace(supportDirectory: support)
        let editorialLayout = MetadataTemplateLayout(assignment: [.common(.caption)], savedDefaults: [])
        let commercialLayout = MetadataTemplateLayout(assignment: [.iptc(.jobIdentifier)], savedDefaults: [])
        let old = try workspace.saveNamedCaptionTemplate(CaptionTemplate(caption: "Previous"), named: "Previous")
        let editorial = try workspace.saveNamedCaptionTemplate(CaptionTemplate(credit: "Editorial Desk"),
                                                               named: "Editorial", ingestLayout: editorialLayout,
                                                               ingestReverseGeocodesGPS: true)
        let commercial = try workspace.saveNamedCaptionTemplate(CaptionTemplate(), named: "Commercial",
                                                                 ingestLayout: commercialLayout,
                                                                 ingestReverseGeocodesGPS: false)

        let replacement = CaptionTemplate(credit: "Updated editorial credit")
        let editedInGeneralLibrary = try workspace.saveNamedCaptionTemplate(replacement, named: "Editorial")
        #expect(editedInGeneralLibrary.id == editorial.id)
        #expect(editedInGeneralLibrary.ingestLayout == editorialLayout)
        #expect(editedInGeneralLibrary.ingestReverseGeocodesGPS == true)
        let save = try #require(workspace.flushPendingSaves())
        #expect(await save.value)

        let reopened = testWorkspace(supportDirectory: support)
        let presets = Dictionary(uniqueKeysWithValues: reopened.templateLibrary.namedPresets.map { ($0.id, $0) })
        #expect(presets[old.id]?.ingestLayout == nil)
        #expect(presets[old.id]?.ingestReverseGeocodesGPS == nil)
        #expect(presets[editorial.id]?.ingestLayout == editorialLayout)
        #expect(presets[editorial.id]?.ingestReverseGeocodesGPS == true)
        #expect(presets[commercial.id]?.ingestLayout == commercialLayout)
        #expect(presets[commercial.id]?.ingestReverseGeocodesGPS == false)
        #expect(try reopened.templateLibrary.resolveCaptionTemplate(id: editorial.id).xmpPatch.credit == .set("Updated editorial credit"))
        #expect(try reopened.templateLibrary.resolveCaptionTemplate(id: commercial.id).xmpPatch == XMPPatch())
    }
}
