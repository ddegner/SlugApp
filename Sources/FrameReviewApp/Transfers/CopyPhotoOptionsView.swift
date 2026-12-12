import SwiftUI

struct CopyPhotoOptionsView: View {
    let workspace: Workspace
    @Bindable var draft: CopyDraft
    let templates: TransferTemplateChoices<CopyPhotoOptions>
    @FocusState private var enteringPath: Bool

    private var options: Binding<CopyPhotoOptions> {
        Binding(get: { draft.copyOptions }, set: { workspace.setCopyPhotoOptions($0, for: draft) })
    }

    private var patterns: [String] {
        var choices = ["Edit", "Selects", "{slug}", "{date}_{slug}"]
        for preset in workspace.saved.copyPhotoPresets ?? [] {
            let pattern = preset.options.copyOnly.subfolderPattern
            if !choices.contains(pattern) { choices.append(pattern) }
        }
        return choices
    }

    var body: some View {
        let parentPath = draft.copyParentPath
        VStack(alignment: .leading, spacing: 11) {
            TransferTemplatePicker(
                action: "copy", symbol: "folder.fill", detail: parentPath.isEmpty ? "Choose Folder…" : parentPath,
                result: folderName(draft.copyOptions), expanded: $draft.optionsExpanded,
                templates: templates, title: title
            ) { template in
                draft.enteredCopyPath = nil
                workspace.setCopyPhotoOptions(template, for: draft, retryDestination: true)
                if draft.copyDestinationRoot == nil || draft.copyIssue != nil { draft.optionsExpanded = true }
            }
            .contextMenu {
                if let saved = workspace.saved.copyPhotoPresets?.first(where: { draft.copyTemplate($0.options) == draft.copyOptions }) {
                    Button("Delete Template", role: .destructive) { workspace.deleteCopyPhotoPreset(saved) }
                }
            }
            if draft.optionsExpanded {
                pathRow
                HStack(spacing: 9) {
                    Image(systemName: "arrow.turn.down.right")
                        .foregroundStyle(.secondary).frame(width: 25, alignment: .trailing)
                        .accessibilityHidden(true)
                    TransferNameField(title: "Folder Name", pattern: options.subfolderPattern, choices: patterns)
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
        }
        .onChange(of: draft.optionsExpanded) { _, expanded in
            if !expanded { submitPath() }
        }
        .onChange(of: enteringPath) { _, focused in
            if !focused { submitPath() }
        }
    }

    private func folderName(_ template: CopyPhotoOptions) -> String {
        (try? draft.folderName(for: template)) ?? template.subfolderPattern
    }

    private func title(_ template: CopyPhotoOptions) -> String {
        let parent = template.destination.usesFolderPicker
            ? template.chosenFolderPath ?? "Choose Folder…" : draft.source?.url.path ?? "Current Folder"
        return (parent == "/" ? "/" : parent + "/") + folderName(template)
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
