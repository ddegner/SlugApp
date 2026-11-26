import SwiftUI

struct FolderSidebarView: View {
    let workspace: Workspace
    @State private var selection: RowID?

    var body: some View {
        let favorites = workspace.favorites
        let favoritePaths = Set(favorites.map(\.path))
        let recents = workspace.recents.filter { !favoritePaths.contains($0.path) }
        let names = FolderNames(workspace.tabs.map { $0.lease.url.path } + favorites.map(\.path) + recents.map(\.path))
        let savedRows = Set(favorites.map { RowID.favorite($0.path) } + recents.map { RowID.recent($0.path) })
        VStack(spacing: 0) {
            sidebarButton("Open Folder…", icon: "folder.badge.plus", action: workspace.openFolder)
                .help("Open Folder (⌘O)")
            List(selection: Binding(get: { selection }, set: select)) {
                if !workspace.tabs.isEmpty {
                    Section("Open Folders") {
                        ForEach(workspace.tabs) { tab in
                            openRow(tab, names: names, favoritePaths: favoritePaths)
                                .tag(RowID.open(tab.id))
                        }
                    }
                }
                if !favorites.isEmpty {
                    Section("Favorites") {
                        ForEach(favorites) { reference in
                            savedRow(reference, names: names, isFavorite: true)
                                .tag(RowID.favorite(reference.path))
                        }
                    }
                }
                if !recents.isEmpty {
                    Section("Recent") {
                        ForEach(recents) { reference in
                            savedRow(reference, names: names, isFavorite: false)
                                .tag(RowID.recent(reference.path))
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .controlSize(.small)
            .environment(\.defaultMinListRowHeight, 23)
            .onKeyPress(.return, phases: .down) { _ in
                guard let selection else { return .ignored }
                return activate(selection)
            }
            .accessibilityLabel("Folders")
            .accessibilityIdentifier("folderSidebar")
            Divider()
            sidebarButton("Transfer History", icon: "tray.full", action: workspace.showHistory)
                .help("Transfer History (⌘J)")
        }
        .frame(width: 194)
        .background(.background)
        .disabled(workspace.hasReviewModal || workspace.isQuitting)
        .onChange(of: workspace.activeID, initial: true) { _, _ in synchronizeSelection(savedRows: savedRows) }
        .onChange(of: savedRows) { _, _ in
            if let selection, selection.savedPath != nil, !savedRows.contains(selection) {
                synchronizeSelection(savedRows: savedRows)
            }
        }
    }

    private enum RowID: Hashable {
        case open(UUID), favorite(String), recent(String)

        var savedPath: String? {
            switch self {
            case .open: nil
            case .favorite(let path), .recent(let path): path
            }
        }
    }

    private func select(_ row: RowID?) {
        guard selection != row, !workspace.hasReviewModal, !workspace.isQuitting else { return }
        selection = row
        // Saved rows open on activation so keyboard browsing does not start scans.
        if case .open(let id)? = row, let tab = workspace.tabs.first(where: { $0.id == id }) {
            workspace.activate(tab)
        } else {
            workspace.cancelSidebarFolderOpen()
        }
    }

    private func activate(_ row: RowID) -> KeyPress.Result {
        guard !workspace.hasReviewModal, !workspace.isQuitting else { return .ignored }
        switch row {
        case .open(let id):
            guard let tab = workspace.tabs.first(where: { $0.id == id }) else { return .ignored }
            if workspace.isSidebarFolderUnavailable(tab) {
                workspace.reconnectSidebarFolder(at: tab.lease.url.path)
            } else {
                workspace.activate(tab)
            }
        case .favorite(let path), .recent(let path):
            let references: [FolderReference]
            if case .favorite = row { references = workspace.favorites }
            else { references = workspace.recents }
            guard let reference = references.first(where: { $0.path == path }) else { return .ignored }
            if savedProblem(at: path) != nil {
                workspace.reconnectSidebarFolder(at: path)
            } else {
                workspace.openSidebarFolder(reference)
            }
        }
        return .handled
    }

    private func synchronizeSelection(savedRows: Set<RowID>) {
        guard let tab = workspace.activeTab else {
            selection = nil
            return
        }
        if let selection, selection.savedPath == tab.lease.url.path, savedRows.contains(selection) { return }
        selection = .open(tab.id)
    }

    private func sidebarButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon).frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .padding(.horizontal, 11)
        .padding(.vertical, 5)
    }

    private func openRow(_ tab: ReviewTab, names: FolderNames, favoritePaths: Set<String>) -> some View {
        let url = tab.lease.url
        let unavailable = workspace.isSidebarFolderUnavailable(tab)
        let problem = unavailable ? (workspace.folderReconnectProblems[url.path] ?? tab.scanError ?? "Folder unavailable") : nil
        let isFavorite = favoritePaths.contains(url.path)
        let label = names.name(for: url.path)
        return FolderSidebarRow(name: label, path: url.path, problem: problem) {
            if unavailable { reconnect(url.path, name: label.leaf).labelStyle(.iconOnly) }
            if workspace.activeID == tab.id {
                favorite(url, isFavorite: isFavorite).labelStyle(.iconOnly)
            }
            Button("Close \(label.leaf)", systemImage: "xmark") { workspace.close(tab) }
                .labelStyle(.iconOnly).help("Close \(label.leaf)")
        }
        .contextMenu {
            if unavailable { reconnect(url.path, name: label.leaf) }
            favorite(url, isFavorite: isFavorite)
            Button("Close Folder", systemImage: "xmark") { workspace.close(tab) }
        }
    }

    private func savedRow(_ reference: FolderReference, names: FolderNames, isFavorite: Bool) -> some View {
        let path = reference.path
        let url = URL(filePath: path, directoryHint: .isDirectory)
        let label = names.name(for: path)
        let problem = savedProblem(at: path)
        let rowID: RowID = isFavorite ? .favorite(path) : .recent(path)
        return FolderSidebarRow(name: label, path: path, problem: problem, activate: {
            selection = rowID
            _ = activate(rowID)
        }) {
            if problem != nil { reconnect(path, name: label.leaf).labelStyle(.iconOnly) }
        }
        .contextMenu {
            if problem != nil {
                reconnect(path, name: label.leaf)
                Button("Retry Open Folder", systemImage: "arrow.clockwise") { retrySavedFolder(reference) }
            } else {
                Button("Open Folder", systemImage: "folder") { workspace.openSidebarFolder(reference) }
            }
            favorite(url, isFavorite: isFavorite)
        }
    }

    private func savedProblem(at path: String) -> String? {
        workspace.folderReconnectProblems[path]
            ?? workspace.tabs.first(where: { $0.lease.url.path == path })?.scanError
    }

    private func retrySavedFolder(_ reference: FolderReference) {
        if let tab = workspace.tabs.first(where: { $0.lease.url.path == reference.path }) {
            workspace.activate(tab)
            workspace.refresh()
        } else {
            workspace.openSidebarFolder(reference)
        }
    }

    private func reconnect(_ path: String, name: String) -> some View {
        Button("Reconnect \(name)", systemImage: "link") { workspace.reconnectSidebarFolder(at: path) }
            .help("Reconnect \(path)")
    }

    private func favorite(_ url: URL, isFavorite: Bool) -> some View {
        let title = isFavorite ? "Remove from Favorites" : "Add to Favorites"
        return Button(title, systemImage: isFavorite ? "star.fill" : "star") {
            workspace.setFolderFavorite(!isFavorite, at: url)
        }
        .help(title)
    }
}

private struct FolderSidebarRow<Actions: View>: View {
    let name: FolderNames.Name
    let path: String
    let problem: String?
    var activate: (() -> Void)? = nil
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        HStack(spacing: 5) {
            if let activate {
                folderLabel
                    .contentShape(Rectangle())
                    .simultaneousGesture(TapGesture().onEnded { activate() })
                    .accessibilityAction { activate() }
            } else {
                folderLabel
            }
            actions()
                .imageScale(.small)
                .buttonStyle(.borderless)
                .controlSize(.small)
        }
        .listRowInsets(EdgeInsets(top: 1, leading: 10, bottom: 1, trailing: 7))
        .listRowBackground(Color.clear)
    }

    private var folderLabel: some View {
        Text(verbatim: name.location)
            .font(.callout)
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityLabel(Text(verbatim: name.location))
            .accessibilityValue(Text(verbatim: problem.map { "\(path), \($0)" } ?? path))
            .help(problem.map { "\(path)\n\($0)" } ?? path)
    }
}

private struct FolderNames {
    struct Name {
        let leaf: String
        var parent: String?

        var location: String { parent.map { NSString.path(withComponents: [$0, leaf]) } ?? leaf }
    }

    private let names: [String: Name]

    init(_ paths: [String]) {
        let components = Dictionary(uniqueKeysWithValues: Set(paths).map { ($0, ($0 as NSString).pathComponents) })
        let groups = Dictionary(grouping: components.keys) { (components[$0]?.last ?? $0).lowercased() }
        var names: [String: Name] = [:]
        for (_, group) in groups {
            for path in group {
                let parts = components[path, default: []]
                var name = Name(leaf: parts.last ?? path)
                let parents = parts.dropLast()
                if parents.count > 1 {
                    let depth = (1...parents.count).first { depth in
                        let suffix = parents.suffix(depth)
                        return group.allSatisfy { other in
                            other == path || !components[other, default: []].dropLast().suffix(depth).elementsEqual(suffix)
                        }
                    } ?? parents.count
                    name.parent = NSString.path(withComponents: Array(parents.suffix(depth)))
                }
                names[path] = name
            }
        }
        self.names = names
    }

    func name(for path: String) -> Name { names[path] ?? Name(leaf: path) }
}
