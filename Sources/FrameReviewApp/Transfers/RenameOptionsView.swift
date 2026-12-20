import SwiftUI

struct RenameOptionsView: View {
    let workspace: Workspace
    @Bindable var draft: RenameDraft
    let templates: TransferTemplateChoices<RenameTemplate>

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            TransferNameField(title: "Filename", pattern: $draft.renamePattern, templates: templates,
                              templateName: { $0.pattern }, choose: { draft.renameTemplate = $0 }, filename: true)
                .commandOption(.filename)
                .contextMenu {
                    if workspace.saved.renameTemplates?.contains(draft.renameTemplate) == true {
                        Button("Delete Template", role: .destructive) {
                            workspace.saved.renameTemplates?.removeAll { $0 == draft.renameTemplate }
                            workspace.saveWorkspace()
                        }
                    }
                }
            HStack(spacing: 12) {
                if draft.renamePattern.contains("{slug}") {
                    LabeledContent("Slug") {
                        TextField("Slug", text: $draft.renameSlug).labelsHidden().autocorrectionDisabled()
                    }
                }
                if draft.renamePattern.contains("{sequence}") {
                    LabeledContent("Sequence") {
                        TextField("Sequence", text: $draft.renameNumber)
                            .labelsHidden().monospacedDigit().frame(width: 86)
                    }
                    .fixedSize()
                }
            }
            .textFieldStyle(.roundedBorder)
        }
        .onChange(of: draft.renameTemplate) { draft.error = nil }
        .onChange(of: draft.renameSlug) { draft.error = nil }
    }
}
