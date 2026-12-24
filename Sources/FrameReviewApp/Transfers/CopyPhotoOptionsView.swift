import SwiftUI

struct CopyPhotoOptionsView: View {
    let workspace: Workspace
    @Bindable var draft: CopyDraft
    let templates: TransferTemplateChoices<CopyPhotoOptions>
    @FocusState private var enteringPath: Bool

    private var options: Binding<CopyPhotoOptions> {
        Binding(get: { draft.copyOptions }, set: { workspace.setCopyPhotoOptions($0, for: draft) })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            pathRow
            HStack(spacing: 9) {
                Image(systemName: "arrow.turn.down.right").foregroundStyle(.secondary).frame(width: 25)
                TransferNameField(title: "Folder Name", pattern: options.subfolderPattern, templates: templates,
                                  templateName: title, choose: { template in
                    draft.enteredCopyPath = nil
                    enteringPath = false
                    workspace.setCopyPhotoOptions(template, for: draft, retryDestination: true)
                })
                .commandOption(.copyName)
                .contextMenu {
                    if let saved = workspace.saved.copyPhotoPresets?.first(where: { draft.copyTemplate($0.options) == draft.copyOptions }) {
                        Button("Delete Template", role: .destructive) { workspace.deleteCopyPhotoPreset(saved) }
                    }
                }
            }
            if draft.copyOptions.subfolderPattern.contains("{slug}") {
                LabeledContent("Slug") {
                    TextField("Slug", text: options.slug).labelsHidden().autocorrectionDisabled()
                }
            }
            Picker("Files to copy", selection: options.components) {
                Text("All").tag(CopyPhotoComponents.both)
                Text("Developed Image").tag(CopyPhotoComponents.developedOnly)
                Text("JPEG").tag(CopyPhotoComponents.jpegOnly)
                Text("RAW").tag(CopyPhotoComponents.rawOnly)
            }
            .labelsHidden().pickerStyle(.segmented)
            .accessibilityLabel("Files to copy")
            .commandOption(.components)
            if draft.copyOptions.components != .both {
                let count = draft.matchingCopyCaptures.count
                if count > 0 && count < draft.copyCaptures.count {
                    Text("Copying \(count) of \(draft.copyCaptures.count) photos")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            Toggle("Open in new Contact Sheet", isOn: Binding(
                get: { draft.copyOptions.completion == .open },
                set: { options.completion.wrappedValue = $0 ? .open : .none }
            ))
            .toggleStyle(.checkbox)
            .commandOption(.openCopy)
        }
        .onChange(of: enteringPath) { _, focused in
            if !focused, let path = draft.enteredCopyPath { workspace.setCopyParent(path, for: draft) }
        }
    }

    private func title(_ template: CopyPhotoOptions) -> String {
        if let preset = workspace.saved.copyPhotoPresets?.first(where: { draft.copyTemplate($0.options) == template }) {
            return preset.name
        }
        return template.subfolderPattern
    }

    private var parentMenuTitle: LocalizedStringKey {
        if draft.copyNeedsDestinationReconnect { return "Reconnect…" }
        return draft.copyOptions.destination.usesFolderPicker || draft.enteredCopyPath != nil ? "Choose…" : "Current Folder"
    }

    private var pathRow: some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "folder.fill").foregroundStyle(.cyan).accessibilityHidden(true)
                TextField("Parent folder", text: $draft.copyParentPath)
                    .textFieldStyle(.plain)
                    .truncationMode(.middle)
                    .autocorrectionDisabled()
                    .focused($enteringPath)
                    .commandOption(.copyParent)
                    .onSubmit {
                        if let path = draft.enteredCopyPath { workspace.setCopyParent(path, for: draft) }
                        if draft.enteredCopyPath == nil { enteringPath = false }
                    }
                    .submitScope()
                    .help(draft.copyParentPath)
            }
            .frame(maxWidth: .infinity, minHeight: 34)
            .padding(.horizontal, 10)
            .transferField()
            Menu(parentMenuTitle) {
                Button("Current Folder") { workspace.setCopyParent(nil, for: draft) }
                    .disabled(!draft.canCopyToSource)
                Divider()
                ForEach(workspace.access.recent.prefix(5), id: \.path) { reference in
                    Button(reference.path) { workspace.setCopyParent(reference.path, for: draft) }
                }
                Divider()
                Button("Enter Path…") { enteringPath = true }
                Button(draft.copyNeedsDestinationReconnect ? "Reconnect Folder…" : "Other Folder…") {
                    workspace.chooseCopyPhotoFolder(draft)
                }
            }
            .fixedSize()
            .accessibilityLabel("Choose parent folder")
        }
    }
}
