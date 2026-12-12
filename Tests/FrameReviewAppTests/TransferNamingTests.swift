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
        #expect(throws: (any Error).self) { try rename.recipe(on: instant, in: zone, slug: "Desk") }
        #expect(throws: (any Error).self) { try ingest.folderComponents(on: instant) }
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
