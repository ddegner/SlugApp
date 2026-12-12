import SwiftUI

struct RenameOptionsView: View {
    let workspace: Workspace
    @Bindable var draft: TransferDraft

    var body: some View {
        let templates = draft.renameTemplates(workspace.saved.renameTemplates ?? [])
        let examples = draft.renameExamples
        let name = draft.renameCaptures.first?.filename ?? ""
        let count = draft.renameCaptures.count
        VStack(alignment: .leading, spacing: 11) {
            TransferTemplatePicker(
                action: "rename", symbol: "pencil.line", detail: "\(count) selected · \(name)",
                result: examples.first?.destination ?? "", expanded: $draft.optionsExpanded,
                titles: templates.map { draft.example(for: $0) ?? $0.prefix + $0.number },
                selected: templates.firstIndex(of: draft.renameTemplate)
            ) { index in
                draft.renameTemplate = templates[index]
            }
            .contextMenu {
                if workspace.saved.renameTemplates?.contains(draft.renameTemplate) == true {
                    Button("Delete Template", role: .destructive) {
                        workspace.saved.renameTemplates?.removeAll { $0 == draft.renameTemplate }
                        workspace.saveWorkspace()
                    }
                }
            }
            if draft.optionsExpanded {
                HStack(spacing: 9) {
                    TransferNameField(title: "Prefix", pattern: $draft.prefix, choices: templates.map(\.prefix).filter { !$0.isEmpty })
                    TextField("Start", text: $draft.renameNumber)
                        .textFieldStyle(.plain)
                        .monospacedDigit()
                        .frame(width: 76, height: 34)
                        .padding(.horizontal, 10)
                        .transferField()
                        .help("Enter the first number with any leading zeros, such as 001.")
                }
                if draft.prefix.contains("{slug}") {
                    LabeledContent("Slug") {
                        TextField("Slug", text: $draft.renameSlug).labelsHidden().autocorrectionDisabled()
                    }
                }
                ForEach(examples.dropFirst()) { example in
                    let names = example.source.lastPathComponent + " → " + example.destination
                    Text(verbatim: names)
                        .font(.caption.monospaced()).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).help(names)
                }
            }
        }
        .onChange(of: draft.renameTemplate) { draft.error = nil }
        .onChange(of: draft.renameSlug) { draft.error = nil }
    }
}
