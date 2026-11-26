import Foundation
import FrameReviewCore
import Testing
@testable import FrameReviewApp

@MainActor
struct CaptionTemplateLibraryTests {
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
        let workspace = Workspace(supportDirectory: support)
        let current = CaptionTemplate(caption: "Current desk template")
        workspace.saved.template = current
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
        #expect(workspace.saved.namedCaptionTemplates.count == 2)
        #expect(throws: CaptionTemplateLibraryError.duplicateName) {
            try workspace.renameNamedCaptionTemplate(replaced.id, to: "morning desk")
        }
        let renamed = try workspace.renameNamedCaptionTemplate(replaced.id, to: "Night Desk")
        #expect(renamed.id == afternoon.id)
        #expect(workspace.saved.captionTemplateName(id: afternoon.id) == "Night Desk")
        #expect(workspace.saved.namedCaptionTemplates.map(\.name) == ["Morning Desk", "Night Desk"])
        let save = try #require(workspace.flushPendingSaves())
        #expect(await save.value)

        let reopened = Workspace(supportDirectory: support)
        #expect(try reopened.saved.resolveCaptionTemplate(id: nil) == current)
        #expect(try reopened.saved.resolveCaptionTemplate(id: morning.id) == second)
        let reused = try reopened.saved.resolveCaptionTemplate(id: afternoon.id)
        #expect(reused == replacement)
        #expect(reused.xmpPatch.dateCreatedSource == .today)
        #expect(reused.keywords == [decomposedKeyword, "Cambridge, MA"])
        #expect(reused.keywords.first.map { Array($0.utf8) } == Array(decomposedKeyword.utf8))

        try reopened.deleteNamedCaptionTemplate(afternoon.id)
        #expect(reopened.saved.captionTemplateName(id: afternoon.id) == "Unavailable Template")
        #expect(throws: CaptionTemplateLibraryError.missing) {
            try reopened.saved.resolveCaptionTemplate(id: afternoon.id)
        }
        #expect(try reopened.saved.resolveCaptionTemplate(id: nil) == current)
        #expect(try reopened.saved.resolveCaptionTemplate(id: morning.id) == second)
        let deletion = try #require(reopened.flushPendingSaves())
        #expect(await deletion.value)
        #expect(Workspace(supportDirectory: support).saved.namedCaptionTemplates.map(\.id) == [morning.id])
    }

    @Test func blankNamesAndEmptyTemplatesDoNotCreateEntries() throws {
        let support = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: support) }
        let workspace = Workspace(supportDirectory: support)
        #expect(throws: CaptionTemplateLibraryError.invalidName) {
            try workspace.saveNamedCaptionTemplate(CaptionTemplate(caption: "Caption"), named: " \n ")
        }
        #expect(throws: CaptionTemplateLibraryError.invalidName) {
            try workspace.saveNamedCaptionTemplate(CaptionTemplate(caption: "Caption"), named: "Desk\nName")
        }
        #expect(throws: CaptionTemplateLibraryError.emptyTemplate) {
            try workspace.saveNamedCaptionTemplate(CaptionTemplate(), named: "Desk")
        }
        #expect(workspace.saved.namedCaptionTemplates.isEmpty)
        #expect(workspace.writeTask == nil)
    }

    @Test func namedTemplateKeepsValuesWhenEveryFieldIsUnchecked() async throws {
        let support = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: support) }
        let workspace = Workspace(supportDirectory: support)
        let field = MetadataTemplateField.iptc(.contactAddress)
        var template = CaptionTemplate()
        template.editExtendedValue(.text("123 Sample Street"), for: .contactAddress)
        template.setApplied(false, for: field)
        let named = try workspace.saveNamedCaptionTemplate(template, named: "Desk Contact")
        let save = try #require(workspace.flushPendingSaves())
        #expect(await save.value)

        let reopened = Workspace(supportDirectory: support)
        var saved = try reopened.saved.resolveCaptionTemplate(id: named.id)
        #expect(saved.appliedFields.isEmpty)
        #expect(saved.iptcValue(for: .contactAddress) == .text("123 Sample Street"))
        saved.setApplied(true, for: field)
        #expect(saved.xmpPatch.iptc[.contactAddress] == .set(.text("123 Sample Street")))
    }
}
