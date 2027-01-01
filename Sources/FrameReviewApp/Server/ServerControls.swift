import FrameReviewCore
import SwiftUI

/// Commands belong to the remote folder, never to a second grid toolbar.
struct ServerFolderActions: View {
    @Bindable var server: ServerReview
    let mode: ReviewMode

    var body: some View {
        Divider()
        let download = server.downloadAction(in: mode)
        Button(download.title ?? "Download", systemImage: ShortcutCommand.downloadSymbol, action: download.perform)
            .disabled(!download.isEnabled)
            .accessibilityIdentifier("slug-download")
        let copy = server.copyAction(in: mode)
        Button(ShortcutCommand.copyOnServer.title, systemImage: "server.rack", action: copy.perform)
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
                        Text(verbatim: edit.name).fontWeight(.medium)
                        Text(edit.text).textSelection(.enabled)
                        if server.canReview(edit) {
                            Button("Review Changes") { server.reviewUnfinishedEdit(edit) }
                        }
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

/// Recovery stays available from the warning even when Details is hidden.
struct ServerEditRecovery: View {
    let server: ServerReview

    var body: some View {
        ServerUnfinishedEdits(server: server)
        if !server.writable {
            Button("Retry Write Access") { server.retryWriting() }.disabled(!server.canNavigate)
        }
        if server.message != nil {
            Button(server.unresolved == nil ? "Dismiss" : "Acknowledge") { server.acknowledge() }
        }
        if server.dirty && server.draftBlocked {
            Text(server.draftText).textSelection(.enabled)
        }
        if server.dirty && (server.draftTargets.count <= 1 && !server.draft.isPaste || server.draftBlocked) {
            HStack {
                Button("Discard") { server.discardDraft() }
                Button("Apply Draft") { server.applyMetadata() }.disabled(!server.canApplyDraft)
            }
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
