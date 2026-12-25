import SwiftUI

struct IngestDestinationSection: View {
    let workspace: Workspace
    let draft: IngestDraft
    let focus: FocusState<IngestFocus?>.Binding
    let highlightedField: IngestStartField?
    let revealChoice: (String) -> Void

    private struct PendingFolder: Identifiable {
        let lease: FolderLease
        var id: String { lease.url.path }
    }

    @State private var cursorID: String?
    @State private var pending: PendingFolder?
    @State private var name = ""

    var body: some View {
        let choices = workspace.saved.ingestDestinations
        IngestChoiceList(section: .destinations, focus: focus, choices: choices, cursorID: $cursorID,
                         highlightedField: highlightedField, revealChoice: revealChoice, add: chooseFolder,
                         toggle: { workspace.toggleIngestDestination($0.id, in: draft) }, reorder: move) { choice, isCursor, toggle in
            let primary = draft.ingestOptions.primaryPath == choice.id
            let backup = draft.ingestOptions.backupPath == choice.id
            let disconnected = primary && draft.primary == nil || backup && draft.backup == nil
            IngestChoiceRow(path: choice.id, name: choice.name, symbol: "folder", detail: nil,
                            checked: primary || backup, isCursor: isCursor, toggle: toggle) {
                Button {
                    remove(choice)
                } label: {
                    Image(systemName: "minus")
                        .foregroundStyle(.secondary)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .focusable(true)
                .accessibilityLabel("Remove \(choice.name) from Destinations")
                .help("Remove from Destinations")
            } feedback: {
                if disconnected {
                    Button("Reconnect…") { workspace.reconnectIngestDestination(choice, in: draft) }
                        .buttonStyle(.link)
                        .focusable(true)
                        .accessibilityLabel("Reconnect \(choice.name)")
                        .help(choice.id)
                } else if let warning = draft.ingestDestinationWarning,
                          primary && warning.field == .primaryDestination || backup && warning.field == .backupDestination {
                    IngestWarningLabel(message: warning.message)
                }
            }
            .accessibilityActions {
                if let index = choices.firstIndex(where: { $0.id == choice.id }) {
                    if index > 0 {
                        Button("Move Up") { move([choice.id], before: choices[index - 1].id) }
                    }
                    if index + 1 < choices.count {
                        Button("Move Down") { move([choice.id], before: choices.dropFirst(index + 2).first?.id) }
                    }
                }
            }
        }
        .onChange(of: draft.ingestStartFeedback?.id, initial: true) {
            switch draft.ingestStartFeedback?.field {
            case .primaryDestination: cursorID = draft.ingestOptions.primaryPath
            case .backupDestination: cursorID = draft.ingestOptions.backupPath
            default: break
            }
        }
        .sheet(item: $pending, onDismiss: { focus.wrappedValue = .destinations }) { folder in
            VStack(alignment: .leading, spacing: 12) {
                Text("Add Destination").font(.headline)
                Text(verbatim: folder.id)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .help(folder.id)
                TextField("Destination Name", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                HStack {
                    Spacer()
                    Button("Cancel") { pending = nil }
                        .keyboardShortcut(.cancelAction)
                    Button("Add") {
                        workspace.addIngestDestination(folder.lease, name: name, to: draft)
                        cursorID = folder.id
                        pending = nil
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(20)
            .frame(width: 390)
        }
    }

    private func chooseFolder() {
        workspace.pickFolder("Choose an APFS destination folder", transferDraft: draft) { url in
            let folder = PendingFolder(lease: FolderLease(url))
            if workspace.reuseIngestDestination(folder.lease, in: draft) {
                cursorID = folder.id
                focus.wrappedValue = .destinations
                return
            }
            name = IngestDestination.suggestedName(for: folder.lease.url)
            pending = folder
        }
    }

    private func move(_ ids: [String], before target: String?) {
        workspace.moveIngestDestinations(ids, before: target, in: draft)
        cursorID = ids.first
        focus.wrappedValue = .destinations
    }

    private func remove(_ choice: IngestDestination) {
        let choices = workspace.saved.ingestDestinations
        guard let index = choices.firstIndex(where: { $0.id == choice.id }) else { return }
        workspace.removeIngestDestination(choice.id, from: draft)
        cursorID = choices.dropFirst(index + 1).first?.id ?? choices.prefix(index).last?.id
        focus.wrappedValue = .destinations
    }
}
