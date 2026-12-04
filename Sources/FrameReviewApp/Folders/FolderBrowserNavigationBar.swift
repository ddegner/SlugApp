import SwiftUI

struct FolderPathComponent: Identifiable, Equatable {
    let url: URL
    let title: String

    var id: String { url.path }

    static func ancestors(of folder: URL) -> [Self] {
        var location = folder.standardizedFileURL
        var components: [Self] = []
        while true {
            components.append(Self(url: location, title: location.path == "/" ? "/" : location.lastPathComponent))
            guard location.path != "/" else { break }
            let parent = location.deletingLastPathComponent()
            guard parent.path != location.path else { break }
            location = parent
        }
        return components.reversed()
    }
}

/// Folder navigation is window chrome; the review's Tab cycle remains metadata and photos.
struct FolderBrowserNavigationBar: View {
    let workspace: Workspace
    let window: ReviewWindow
    @Environment(\.colorScheme) private var colorScheme
    @State private var showsProblem = false

    private var currentFolder: URL? {
        workspace.browser.current?.reference.url ?? workspace.activeTab?.lease.url
            ?? (workspace.browser.error == nil ? nil : workspace.browser.lastLocation?.reference.url)
    }

    private var interactionBlocked: Bool { workspace.hasReviewModal || workspace.isQuitting }

    private var currentFolderUnavailable: Bool {
        if let tab = workspace.activeTab {
            return !tab.canReviewPhotos || workspace.folderReconnectProblems[tab.lease.url.path] != nil
        }
        return workspace.browser.current == nil && workspace.browser.error != nil && workspace.browser.lastLocation != nil
    }

    private var problem: String? {
        workspace.browser.error ?? workspace.activeTab.flatMap {
            workspace.folderReconnectProblems[$0.lease.url.path] ?? $0.scanError
                ?? ($0.isDriveDisconnected ? "Drive disconnected." : nil)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                HStack(spacing: 2) {
                    historyButton(.folderBack, symbol: "chevron.left", enabled: workspace.browser.backDestination != nil) {
                        workspace.navigateFolderBack()
                    }
                    historyButton(.folderForward, symbol: "chevron.right", enabled: workspace.browser.forwardDestination != nil) {
                        workspace.navigateFolderForward()
                    }
                }
                if let folder = currentFolder {
                    path(for: folder)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text("Choose a folder")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if workspace.browser.requestID != nil {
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
            .buttonStyle(.borderless)
            .controlSize(.small)
            .font(.callout)
            .padding(.horizontal, 8)
            .frame(height: 34)
            .background(ReviewTheme.background(ReviewTheme.sidebar, in: colorScheme, light: .bar))
            Divider()
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Folder Navigation")
        .accessibilityIdentifier("folder-browser-navigation")
    }

    private func historyButton(
        _ command: ShortcutCommand, symbol: String, enabled: Bool, action: @escaping () -> Void
    ) -> some View {
        Button(command.title, systemImage: symbol, action: action)
            .labelStyle(.iconOnly)
            .frame(width: 26, height: 26)
            .contentShape(Rectangle())
            .focusable(false)
            .disabled(interactionBlocked || !enabled)
            .help(workspace.shortcutHelp(command.title, for: command))
            .accessibilityIdentifier(command == .folderBack ? "folder-navigation-back" : "folder-navigation-forward")
    }

    private func path(for folder: URL) -> some View {
        let components = FolderPathComponent.ancestors(of: folder)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) {
                ForEach(components) { component in
                    if component.id != components.first?.id { separator }
                    componentView(component, current: folder)
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            HStack(spacing: 4) {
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
                Text(verbatim: folder.lastPathComponent.isEmpty ? "/" : folder.lastPathComponent)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(folder.path)
                    .accessibilityLabel("Current folder")
                    .accessibilityValue(folder.path)
            }
        }
        .disabled(interactionBlocked)
        .help(folder.path)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Folder Path")
        .accessibilityValue(folder.path)
        .accessibilityIdentifier("review-folder-path")
        .contextMenu {
            Button("Copy Full Folder Path") { ReviewPasteboard.copy(folder.path) }
        }
    }

    @ViewBuilder
    private func componentView(_ component: FolderPathComponent, current folder: URL) -> some View {
        if component.url.standardizedFileURL == folder.standardizedFileURL {
            Text(verbatim: component.title)
                .accessibilityLabel("Current folder")
                .accessibilityValue(component.url.path)
        } else {
            Button { navigate(to: component.url) } label: {
                Text(verbatim: component.title)
            }
            .focusable(false)
            .accessibilityLabel(Text(verbatim: "Open \(component.title)"))
            .accessibilityValue(component.url.path)
            .accessibilityIdentifier("folder-navigation-ancestor-\(component.url.path)")
        }
    }

    private var separator: some View {
        Image(systemName: "chevron.right")
            .font(.caption2)
            .foregroundStyle(.tertiary)
            .accessibilityHidden(true)
    }

    private func navigate(to url: URL) {
        guard !interactionBlocked else { return }
        workspace.navigateFolderAncestor(url, from: window)
    }
}
