import SwiftUI

struct FolderPathComponent: Identifiable, Equatable {
    let url: URL
    let title: String

    var id: String { url.path }

    static func ancestors(of folder: URL, serverName: String? = nil) -> [Self] {
        var location = folder.isFileURL ? folder.standardizedFileURL : folder
        var components: [Self] = []
        while true {
            let parent = location.deletingLastPathComponent()
            if parent.path == "/", let serverName, location.scheme == "slug" {
                components.append(Self(url: location, title: serverName))
                break
            }
            components.append(Self(url: location, title: location.path == "/" ? "/" : location.lastPathComponent))
            guard location.path != "/" else { break }
            guard parent.path != "/", parent.path != location.path else { break }
            location = parent
        }
        return components.reversed()
    }
}

/// Folder navigation is window chrome; the review's Tab cycle remains metadata and photos.
struct FolderBrowserNavigationBar: View {
    let workspace: Workspace
    let window: ReviewWindow
    let customizeStatusBar: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @State private var showsProblem = false

    private var currentFolder: URL? {
        if let server = workspace.serverReview { return server.tab.lease.url }
        return workspace.activeIngestGridURL ?? workspace.browser.current?.reference.url ?? workspace.activeTab?.lease.url
            ?? (workspace.browser.error == nil ? nil : workspace.browser.lastLocation?.reference.url)
    }

    private var interactionBlocked: Bool { workspace.hasReviewModal || workspace.isQuitting }

    private var currentFolderUnavailable: Bool {
        if workspace.serverReview != nil { return false } // Reconnect belongs to ServerUnavailableView.
        if let tab = workspace.activeTab {
            return !tab.canReviewPhotos || workspace.folderReconnectProblems[tab.lease.url.path] != nil
        }
        return workspace.browser.current == nil && workspace.browser.error != nil && workspace.browser.lastLocation != nil
    }

    private var problem: String? {
        if workspace.serverReview != nil { return nil }
        return workspace.browser.error ?? workspace.activeTab.flatMap {
            workspace.folderReconnectProblems[$0.lease.url.path] ?? $0.scanError
                ?? ($0.isDriveDisconnected ? "Drive disconnected." : nil)
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            if let folder = currentFolder {
                HStack(spacing: 8) {
                    path(for: folder)
                    if let tab = workspace.activeTab, !tab.isRemote, tab.canReviewPhotos, !tab.canWrite,
                       tab.lease.url.standardizedFileURL.path == folder.standardizedFileURL.path {
                        Label("Browse only", systemImage: "lock")
                            .fixedSize()
                            .layoutPriority(1)
                            .help("Saving file edits requires a writable local APFS volume.")
                            .accessibilityIdentifier("folder-navigation-browse-only")
                    }
                }
            }
            if workspace.serverReview == nil, workspace.browser.requestID != nil {
                ProgressView()
                    .controlSize(.mini)
                    .frame(width: 14, height: 14)
                    .accessibilityLabel("Opening folder")
            }
            if let problem {
                Button("Folder navigation issue", systemImage: "exclamationmark.triangle") {
                    showsProblem.toggle()
                }
                .labelStyle(.iconOnly)
                .foregroundStyle(.secondary)
                .focusable(false)
                .help(problem)
                .accessibilityIdentifier("folder-navigation-problem")
                .popover(isPresented: $showsProblem) {
                    Text(verbatim: problem)
                        .textSelection(.enabled)
                        .frame(idealWidth: 320, maxWidth: 420, alignment: .leading)
                        .padding(12)
                }
            }
            if currentFolderUnavailable {
                Button("Reconnect…", action: workspace.reconnectCurrentBrowserFolder)
                    .focusable(false)
                    .disabled(interactionBlocked)
                    .accessibilityLabel("Reconnect Current Folder")
                    .accessibilityIdentifier("folder-navigation-reconnect")
            }
        }
        .font(.caption)
        .foregroundStyle(ReviewTheme.secondaryText(in: colorScheme))
        .buttonStyle(.borderless)
        .controlSize(.small)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Folder Navigation")
        .accessibilityIdentifier("folder-browser-navigation")
    }

    private func path(for folder: URL) -> some View {
        let components = FolderPathComponent.ancestors(of: folder, serverName: folder.isFileURL ? nil : workspace.serverName)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) {
                ForEach(components) { component in
                    if component.id != components.first?.id { separator }
                    componentView(component, current: folder)
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            HStack(spacing: 4) {
                if components.count > 1 {
                    Menu("Ancestor folders", systemImage: "ellipsis") {
                        ForEach(components.dropLast()) { component in
                            Button(component.title) { navigate(to: component.url) }
                                .help(component.url.path)
                        }
                    }
                    .labelStyle(.iconOnly)
                    .menuIndicator(.hidden)
                    .focusable(false)
                    .help(folder.path)
                    .accessibilityIdentifier("folder-navigation-ancestors")
                    separator
                }
                if let current = components.last { componentView(current, current: folder) }
            }
        }
        .disabled(interactionBlocked)
        .help(folder.path)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Folder Path")
        .accessibilityValue(folder.path)
        .accessibilityIdentifier("review-folder-path")
    }

    private func componentView(_ component: FolderPathComponent, current folder: URL) -> some View {
        let isCurrent = component.id == (folder.isFileURL ? folder.standardizedFileURL.path : folder.path)
        return Group {
            if isCurrent {
                Text(verbatim: component.title)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .accessibilityLabel("Current folder")
                    .accessibilityValue(component.url.path)
                    .accessibilityIdentifier("folder-navigation-current")
            } else {
                Button { navigate(to: component.url) } label: { Text(verbatim: component.title) }
                    .focusable(false)
                    .accessibilityLabel(Text(verbatim: "Open \(component.title)"))
                    .accessibilityValue(component.url.path)
                    .accessibilityIdentifier("folder-navigation-ancestor-\(component.url.path)")
            }
        }
        .help(component.url.path)
        .contentShape(Rectangle())
        .contextMenu { componentMenu(component, isCurrent: isCurrent) }
    }

    @ViewBuilder
    private func componentMenu(_ component: FolderPathComponent, isCurrent: Bool) -> some View {
        if component.url.isFileURL {
            FolderContextMenu(workspace: workspace, window: window, location: location(for: component),
                              open: isCurrent ? nil : { navigate(to: component.url) },
                              unavailable: isCurrent && currentFolderUnavailable)
            Divider()
            Button(ShortcutCommand.copyFolderPath.title) { ReviewPasteboard.copy(component.url.path) }
        } else if let server = workspace.serverReview, component.url.scheme == "slug" {
            let path = server.sharedPath(for: component.url)
            ServerSubfoldersToggle(server: server, path: path)
            let info = server.infoAction(for: path, in: window)
            Button("Get Info", action: info.perform).disabled(!info.isEnabled)
            Button(ShortcutCommand.copyFolderPath.title, action: ServerFolder.copyPathAction(path).perform)
            ServerFolderEditMenu(server: server, source: path, window: window)
        }
        Button("Customize Status Bar…", action: customizeStatusBar)
            .disabled(interactionBlocked)
    }

    private func location(for component: FolderPathComponent) -> FolderBrowserLocation {
        let known = workspace.browser.current ?? workspace.browser.lastLocation
        let grant = known?.authorization.flatMap { reference in
            component.url.pathComponents.starts(with: reference.url.pathComponents) ? reference : nil
        } ?? workspace.sidebarRoots.root(containing: component.url)?.reference
        let reference = [known?.reference, grant].compactMap { $0 }.first { $0.path == component.id }
            ?? FolderReference(path: component.id, bookmark: nil)
        return FolderBrowserLocation(reference: reference, authorization: grant)
    }

    private var separator: some View {
        Image(systemName: "chevron.right")
            .font(.caption2)
            .foregroundStyle(.tertiary)
            .accessibilityHidden(true)
    }

    private func navigate(to url: URL) {
        guard !interactionBlocked else { return }
        if url.scheme == "slug" {
            if let server = workspace.serverReview {
                server.open(server.sharedPath(for: url))
            }
        } else {
            workspace.navigateFolderAncestor(url, from: window)
        }
    }
}

struct ServerSubfoldersToggle: View {
    let server: ServerReview
    let path: [String]

    var body: some View {
        let action = server.subfolderAction(for: path)
        Toggle(ShortcutCommand.includeSubfolders.title, isOn: Binding(
            get: { action.isChecked },
            set: { if $0 != action.isChecked { action.perform() } }
        )).disabled(!action.isEnabled)
    }
}
