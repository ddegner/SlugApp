import SwiftUI
import Testing
@testable import FrameReviewApp

@MainActor
struct TransferTemplateTests {
    @Test func renameChecksTheExactTemplateAndUpdatesByPrefix() {
        let draft = RenameDraft()
        let saved = [RenameTemplate(prefix: "Desk_", number: "007")]
        let original = TransferTemplateChoices(draft, saved: saved)
        #expect(original.selectedIndex == 1) // The default follows the saved template.
        #expect(original.saveTitle == nil)

        draft.renameTemplate = saved[0]
        let selected = TransferTemplateChoices(draft, saved: saved)
        #expect(selected.selectedIndex == 0)
        #expect(selected.saveTitle == nil)

        draft.renameNumber = "008"
        let changed = TransferTemplateChoices(draft, saved: saved)
        #expect(changed.selectedIndex == nil)
        #expect(changed.saveTitle == "Update Template")

        draft.prefix = "News_"
        #expect(TransferTemplateChoices(draft, saved: saved).saveTitle == "Save Template")
    }

    @Test func copyChecksTheRestoredOptionsAndUpdatesByDestination() {
        let draft = CopyDraft()
        let options = CopyPhotoOptions(chosenFolderPath: "/Photos", subfolderPattern: "Edit", filenamePattern: "legacy")
        let saved = [CopyPhotoPreset(name: "Edit", options: options)]
        draft.copyOptions = options.copyOnly
        let selected = TransferTemplateChoices(draft, saved: saved)
        #expect(selected.selectedIndex == 0)
        #expect(selected.saveTitle == nil)

        draft.copyOptions.components = .jpegOnly
        let changed = TransferTemplateChoices(draft, saved: saved)
        #expect(changed.selectedIndex == nil)
        #expect(changed.saveTitle == "Update Template")

        draft.copyOptions.chosenFolderPath = "/Archive"
        #expect(TransferTemplateChoices(draft, saved: saved).saveTitle == "Save Template")
    }
}
