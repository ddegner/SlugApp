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
                    workspace.setCopyPhotoOptions(template, for: draft, retryDestination: true)
                })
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
                Text("JPG").tag(CopyPhotoComponents.jpegOnly)
                Text("RAW").tag(CopyPhotoComponents.rawOnly)
            }
            .labelsHidden().pickerStyle(.segmented)
            .accessibilityLabel("Files to copy")
            Toggle("Open in new Contact Sheet", isOn: Binding(
                get: { draft.copyOptions.completion == .open },
                set: { options.completion.wrappedValue = $0 ? .open : .none }
            ))
            .toggleStyle(.checkbox)
        }
        .onChange(of: enteringPath) { _, focused in
            if !focused { submitPath() }
        }
    }

    private func title(_ template: CopyPhotoOptions) -> String {
        if let preset = workspace.saved.copyPhotoPresets?.first(where: { draft.copyTemplate($0.options) == template }) {
            return preset.name
        }
        return template.subfolderPattern
    }

    private var pathRow: some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "folder.fill").foregroundStyle(.cyan).accessibilityHidden(true)
                if !draft.copyOptions.destination.usesFolderPicker && draft.enteredCopyPath == nil {
                    Button { editPath() } label: {
                        HStack {
                            Text("Current Folder").fixedSize()
                            Spacer(minLength: 4)
                            Text(verbatim: draft.source?.url.lastPathComponent ?? "")
                                .foregroundStyle(.secondary).font(.callout)
                                .lineLimit(1).truncationMode(.middle)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Edit the parent path · \(draft.copyParentPath)")
                } else {
                    TextField("Parent folder", text: $draft.copyParentPath)
                    .textFieldStyle(.plain)
                    .autocorrectionDisabled()
                    .focused($enteringPath)
                    .onSubmit { submitPath() }
                    .submitScope()
                }
            }
            .frame(maxWidth: .infinity, minHeight: 34)
            .padding(.horizontal, 10)
            .transferField()
            Menu(draft.copyNeedsDestinationReconnect ? "Reconnect…" : "Choose…") {
                Button("Current Folder") { workspace.setCopyParent(nil, for: draft) }
                    .disabled(!draft.canCopyToSource)
                Divider()
                ForEach(workspace.access.recent.prefix(5), id: \.path) { reference in
                    Button(reference.path) { workspace.setCopyParent(reference.path, for: draft) }
                }
                Divider()
                Button("Enter Path…") { editPath() }
                Button(draft.copyNeedsDestinationReconnect ? "Reconnect Folder…" : "Other Folder…") {
                    workspace.chooseCopyPhotoFolder(draft)
                }
            }
            .fixedSize()
            .accessibilityLabel("Choose parent folder")
        }
    }

    private func editPath() {
        draft.enteredCopyPath = draft.copyParentPath
        enteringPath = true
    }

    private func submitPath() {
        guard let path = draft.enteredCopyPath else { return }
        workspace.setCopyParent(path, for: draft)
        if draft.enteredCopyPath == nil { enteringPath = false }
    }
}
