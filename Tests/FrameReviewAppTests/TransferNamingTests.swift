import Foundation
import FrameReviewCore
import Testing
@testable import FrameReviewApp

struct TransferNamingTests {
    private let instant = Date(timeIntervalSince1970: 0)
    private let zone = TimeZone(secondsFromGMT: -5 * 3600)!

    @Test func sameInputsPreserveSavedTemplateConventionsAcrossAllThreeWorkflows() throws {
        let pattern = "{date}_{slug}"
        let slug = "  Night Shift  "
        let copy = CopyPhotoOptions(destination: .sourceSubfolder, subfolderPattern: pattern,
                                    filenamePattern: pattern + "_{sequence}", slug: slug, sequenceStart: 7)
        let rename = RenameTemplate(prefix: pattern + "_", number: "0007")
        let ingest = IngestOptions(folderPattern: pattern + "/{sequence}", slug: slug, ingestNumber: 3,
                                   filenamePattern: copy.filenamePattern)

        let recipe = try rename.recipe(on: instant, in: zone, slug: slug)
        let folder = try #require(try copy.destinationSubfolder(on: instant, timeZone: zone))
        #expect(folder == "19691231_Night Shift")
        #expect(recipe.prefix == folder + "_")
        #expect(try ingest.folderComponents(on: instant, timeZone: zone) == ["1969-12-31_Night Shift", "003"])
        for offset in [0, 1, 9993] {
            let number = try copy.sequenceValue(at: offset)
            let stem = try ingest.outputStem(original: "IMG", on: instant, sequence: 7 + offset, timeZone: zone)
            #expect(stem == "1969-12-31_Night Shift_" + number)
            #expect(try copy.outputStem(original: "IMG", on: instant, offset: offset, timeZone: zone) == stem)
            #expect(try recipe.filename(groupOffset: offset, extension: "NEF") == folder + "_" + number + ".NEF")
        }
    }

    @Test(arguments: ["{", "}", "{unknown}", "../{slug}", "{original}", "a:b", "{slug}/../bad"])
    func invalidSingleComponentsNeverBecomePaths(_ pattern: String) {
        let copy = CopyPhotoOptions(destination: .sourceSubfolder, subfolderPattern: pattern, slug: "Desk")
        let rename = RenameTemplate(prefix: pattern, number: "01")
        let ingest = IngestOptions(folderPattern: pattern, slug: "Desk")
        #expect(throws: (any Error).self) { try copy.destinationSubfolder(on: instant) }
        if pattern == "{original}" {
            let recipe = try? rename.recipe(on: instant, in: zone, slug: "Desk")
            #expect((try? recipe?.filename(groupOffset: 0, extension: "jpg", original: "Frame")) == "Frame01.jpg")
        } else {
            #expect(throws: (any Error).self) { try rename.recipe(on: instant, in: zone, slug: "Desk") }
        }
        #expect(throws: (any Error).self) { try ingest.folderComponents(on: instant) }
    }

    @Test func fullPatternsAndLegacyTemplates() throws {
        let old = Data(#"{"prefix":"{date}_{slug}_","number":"009"}"#.utf8)
        let migrated = try JSONDecoder().decode(RenameTemplate.self, from: old)
        #expect(migrated.pattern == "{date}_{slug}_{sequence}")
        #expect(try JSONDecoder().decode(RenameTemplate.self, from: JSONEncoder().encode(migrated)) == migrated)
        for (pattern, expected) in [("{sequence}_{slug}", "010_Desk"), ("{date}_{sequence}_Final", "19691231_010_Final"),
                                    ("{original}_Print", "IMG_Print"), ("{sequence}_{sequence}", "010_010")] {
            let template = RenameTemplate(pattern: pattern, number: pattern.contains("{sequence}") ? "009" : "")
            let recipe = try template.recipe(on: instant, in: zone, slug: "Desk")
            #expect(try recipe.filename(groupOffset: 1, extension: "JPG", original: "IMG") == expected + ".JPG")
        }
    }

    @MainActor @Test func unpreparedOrAbandonedTransfersProduceNoJobs() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = testWorkspace(supportDirectory: root)
        let operations = try #require(workspace.operations)
        for draft in [IngestDraft(), CopyDraft(), RenameDraft()] as [TransferDraft] {
            workspace.transferWorkflow.draft = draft
            #expect(!draft.qualifies)
            #expect(workspace.previewTransfer(draft) == nil)
            #expect(workspace.commitTransfer(draft) == nil)
            workspace.cancelTransferDraft(draft)
            #expect(workspace.dialog == nil)
        }
        #expect(try await operations.jobs().isEmpty)
    }
}
