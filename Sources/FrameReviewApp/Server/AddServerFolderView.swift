import FrameReviewCore
import SwiftUI

/// Browse over a short-lived connection. The active review keeps its folder,
/// selection and writer lock until the photographer actually adds a shortcut.
struct AddServerFolderView: View {
    let workspace: Workspace
    let open: (ServerFolder) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var accounts = SlugProfile.accounts()
    @State private var selected = ""
    @State private var host = ""
    @State private var user = ""
    @State private var hostKey = ""
    @State private var name = ""
    @State private var path = ""
    @State private var browser: ServerFolderBrowser?
    @State private var request: Request?
    @State private var verified: ServerFolder?
    @State private var children = [String]()
    @State private var photoCount = 0
    @State private var problem: String?
    @State private var preparing = false

    private struct Request: Equatable {
        let id = UUID()
        let profile: SlugProfile
        let path: [String]
        var accepting = false
    }

    private var account: SlugProfile? { accounts.first { $0.id == selected } }
    private var exists: Bool {
        guard let verified else { return false }
        return workspace.serverFolders.items.contains {
            $0.profileID == verified.profileID && $0.peer == verified.peer && $0.path == verified.path
                && ($0.root == nil || $0.root == verified.root)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Add Server Folder").font(.title2.bold())
            Picker("Server", selection: $selected) {
                ForEach(accounts) { profile in
                    Text("\(profile.displayName)  ·  \(profile.user)").tag(profile.id)
                }
                if !accounts.isEmpty { Divider() }
                Text("New Slug Server…").tag("")
            }
            .disabled(preparing)
            .accessibilityIdentifier("server-folder-account")
            if let account {
                folderPicker(account)
            } else {
                pairing
            }
            if let problem {
                Text(problem).foregroundStyle(.red).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                if account != nil {
                    Button(exists ? "Open Folder" : "Add Folder", action: add)
                        .keyboardShortcut(.defaultAction)
                        .disabled(verified == nil || request != nil)
                        .accessibilityIdentifier("server-folder-add")
                }
            }
        }
        .padding(20)
        .frame(width: 480)
        .onAppear {
            let previous = workspace.serverReview?.location?.profileID
            selected = accounts.first { $0.profileID == previous }?.id ?? accounts.first?.id ?? ""
        }
        .onDisappear { closeBrowser() }
        .onChange(of: selected) { _, _ in
            closeBrowser()
            request = nil
            verified = nil
            name = ""
            problem = nil
            path = ""
            if let account { browse(account, []) }
        }
        .task(id: request?.id) {
            if let request { await check(request) }
        }
    }

    @ViewBuilder
    private var pairing: some View {
        Text("Enter the Slug Server address, SSH account and public host key supplied by the server administrator.")
            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        Grid(alignment: .leading, verticalSpacing: 9) {
            GridRow { Text("Server"); TextField("Host name or IP address", text: $host) }
            GridRow { Text("Account"); TextField("SSH user", text: $user) }
            GridRow { Text("Host key"); TextField("ssh-ed25519 …", text: $hostKey) }
        }
        HStack {
            Button("Create Client Key", action: pair)
                .keyboardShortcut(.defaultAction)
                .disabled(preparing || host.isEmpty || user.isEmpty || hostKey.isEmpty)
            if preparing { ProgressView().controlSize(.small) }
        }
        Text("Only enter a verified public host key. The private client key stays on this Mac.")
            .font(.callout).foregroundStyle(.secondary)
    }

    @ViewBuilder
    private func folderPicker(_ account: SlugProfile) -> some View {
        HStack {
            Button("Parent Folder", systemImage: "arrow.up", action: { browse(account, Array((verified?.path ?? []).dropLast())) })
                .labelStyle(.iconOnly).disabled(verified?.path.isEmpty != false)
            TextField("Folder inside the share, or /", text: Binding(get: { path }, set: {
                path = $0
                verified = nil
                problem = nil
                request = nil
            }))
            .accessibilityLabel("Server folder")
            .onSubmit { checkPath(account) }
            Button("Browse") { checkPath(account) }
                .disabled(request != nil)
        }
        if request != nil {
            ProgressView("Opening folder…").frame(maxWidth: .infinity, minHeight: 120)
        } else if let verified {
            let photos = photoCount == 1 ? "1 photo" : "\(photoCount) photos"
            let folders = children.count == 1 ? "1 subfolder" : "\(children.count) subfolders"
            Text("\(photos) · \(folders)").font(.callout).foregroundStyle(.secondary)
            if !children.isEmpty {
                List(children, id: \.self) { child in
                    Button {
                        browse(account, verified.path + [child])
                    } label: {
                        HStack {
                            Label(child, systemImage: "folder")
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(.secondary).accessibilityHidden(true)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .frame(height: 152)
            }
            if !exists {
                LabeledContent("Sidebar name") {
                    TextField(verified.name, text: $name).accessibilityLabel("Sidebar name")
                }
            }
        } else if problem != nil {
            Text("For a new connection, ask the administrator to authorize this Mac’s public key for the restricted Slug Server command. Then click Browse.")
                .font(.callout).foregroundStyle(.secondary)
            Button("Copy Client Public Key") {
                do { ReviewPasteboard.copy(try account.publicKey()) }
                catch { problem = error.localizedDescription }
            }
        }
    }

    private func pair() {
        preparing = true
        problem = nil
        Task {
            defer { preparing = false }
            do {
                let profile = try await SlugProfile.prepare(host: host.trimmingCharacters(in: .whitespacesAndNewlines),
                    user: user.trimmingCharacters(in: .whitespacesAndNewlines), hostKey: hostKey.trimmingCharacters(in: .whitespacesAndNewlines))
                accounts = SlugProfile.accounts()
                selected = profile.id
            } catch { problem = error.localizedDescription }
        }
    }

    private func checkPath(_ account: SlugProfile) {
        do { browse(account, try ServerFolder.components(path)) }
        catch { problem = error.localizedDescription }
    }

    private func browse(_ account: SlugProfile, _ components: [String]) {
        path = ServerFolder.pathText(components)
        verified = nil
        problem = nil
        name = ""
        request = Request(profile: account, path: components)
    }

    private func closeBrowser() {
        guard let browser else { return }
        self.browser = nil
        Task { await browser.client.disconnect() }
    }

    private func check(_ requested: Request) async {
        let profile = requested.profile
        let current = browser ?? ServerFolderBrowser(client: SlugClient(media: workspace.media, profileID: profile.profileID))
        browser = current
        do {
            let (root, folder) = try await current.list(requested.path, peer: profile.namespace)
            guard !Task.isCancelled, request?.id == requested.id else { return }
            if requested.accepting {
                guard verified?.root == root else { throw RemoteError("The server identity changed.") }
                browser = nil
                await current.client.disconnect()
                guard !Task.isCancelled, request?.id == requested.id else { return }
                let shortcut = ServerFolder(profile: profile, root: root, path: folder.path, name: name)
                open(try workspace.serverFolders.add(shortcut))
            } else {
                children = folder.children
                photoCount = folder.photos.count
                verified = ServerFolder(profile: profile, root: root, path: folder.path)
            }
        } catch {
            guard !Task.isCancelled, request?.id == requested.id else { return }
            closeBrowser()
            verified = nil
            problem = error.localizedDescription
        }
        request = nil
    }

    private func add() {
        guard let account, let verified, account.namespace == verified.peer else { return }
        request = Request(profile: account, path: verified.path, accepting: true)
    }
}

/// One sheet and one account. Never change the active review's issued photo IDs.
@MainActor
final class ServerFolderBrowser {
    let client: any ServerSession
    private var root: String?

    init(client: any ServerSession) { self.client = client }

    func list(_ path: [String], peer: String) async throws -> (String, RemoteFolder) {
        if root == nil { root = try await client.connect().root }
        guard let root, await client.peerID == peer else { throw RemoteError("The server identity changed.") }
        try Task.checkCancellation()
        let folder = try await client.list(path)
        guard folder.path == path else { throw RemoteError("The server returned a different folder.") }
        return (root, folder)
    }
}
