import FrameReviewCore
import SwiftUI

/// Commands belong to the remote folder, never to a second grid toolbar.
struct ServerFolderActions: View {
    @Bindable var server: ServerReview

    var body: some View {
        Divider()
        let download = server.downloadAction
        Button(ShortcutCommand.downloadTitle, systemImage: ShortcutCommand.downloadSymbol, action: download.perform)
            .disabled(!download.isEnabled)
            .accessibilityIdentifier("slug-download")
        let copy = server.copyAction(in: .grid)
        Button("Copy on Server…", systemImage: "server.rack", action: copy.perform)
            .disabled(!copy.isEnabled)
            .accessibilityIdentifier("slug-copy-on-server")
        Button("Server Trash…", systemImage: "trash", action: server.showTrash)
            .disabled(!server.canShowTrash)
            .accessibilityIdentifier("slug-server-trash")
        Toggle("Include Companions", isOn: $server.includeCompanions)
        Picker(CommandOption.saveChangesTo, selection: $server.policyOverride) {
            Text("Use Metadata Settings").tag(MetadataWritePolicy?.none)
            Divider()
            ForEach(MetadataWritePolicy.allCases, id: \.self) { Text($0.title).tag(Optional($0)) }
        }
        .pickerStyle(.menu)
        .disabled(!server.canNavigate || !server.writable)
        Divider()
        if server.connected && !server.writable {
            Button("Retry Write Access") { server.retryWriting() }.disabled(!server.canNavigate)
        }
        if server.message != nil || !server.unfinishedEdits.isEmpty {
            Button("Show Save Details") { server.workspace?.showsContactSheetDetails = true }
        }
        Button(server.connected ? "Refresh" : "Reconnect") { server.open(server.path) }
            .disabled(server.busy || server.loading)
        Button("Disconnect") { server.workspace?.disconnectServer(server) }
            .disabled(server.busy)
    }
}

/// An earlier photo's failed submission never replaces the current editor.
struct ServerUnfinishedEdits: View {
    let server: ServerReview

    var body: some View {
        if !server.unfinishedEdits.isEmpty {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(server.unfinishedEdits) { edit in
                        Text("Couldn’t confirm the edit to \(edit.name)").fontWeight(.medium)
                        Text(edit.text).textSelection(.enabled)
                        Button("Discard Draft for \(edit.name)") { server.discardUnfinishedEdit(edit.id) }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
            }
            .frame(maxHeight: 140)
            .font(.callout)
        }
    }
}

/// Errors stay with the edit. Unsent text remains selectable when the target is no longer available.
struct ServerSaveNotice: View {
    let server: ServerReview

    var body: some View {
        if server.message != nil || server.draftBlocked || !server.writable || server.draft.hasInvalidKeywords {
            VStack(alignment: .leading, spacing: 6) {
                if !server.writable {
                    Text("Read-only").foregroundStyle(.secondary)
                    Button("Retry Write Access") { server.retryWriting() }.disabled(!server.canNavigate)
                }
                if let message = server.message {
                    Text(message).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    Button(server.unresolved == nil ? "Dismiss" : "Acknowledge") { server.acknowledge() }
                }
                if server.draft.hasInvalidKeywords { Text("Check keyword quotes").foregroundStyle(.orange) }
                if server.dirty && server.draftBlocked {
                    Text("The save target changed or could not be confirmed. Copy your edits before discarding this draft.")
                    Text(server.draftText).textSelection(.enabled)
                }
                if server.dirty && (server.draftTargets.count <= 1 && !server.draft.isPaste || server.draftBlocked) && server.draftSent == nil {
                    HStack {
                        Button("Discard") { server.discardDraft() }
                        Button("Apply Draft") { server.applyMetadata() }.disabled(!server.canApplyDraft)
                    }
                }
            }
            .font(.callout).controlSize(.small)
            .padding(8).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct ServerUnavailableView: View {
    let server: ServerReview

    var body: some View {
        if server.loading {
            ProgressView("Opening remote folder…")
        } else {
            ContentUnavailableView {
                Label("Slug Server disconnected", systemImage: "network.slash")
            } description: {
                Text(server.problem ?? "Reconnect to review the photographs in this folder.")
            } actions: {
                Button("Reconnect") { server.open(server.path) }
                ServerUnfinishedEdits(server: server)
                if server.dirty {
                    Text(server.draftText).textSelection(.enabled)
                    Button("Discard Draft") { server.discardDraft() }
                }
                Button("Return to local folders") { server.workspace?.leaveSlugServer() }
            }
        }
    }
}
