import AppKit
import SwiftUI

struct FolderSidebarView: View {
    let workspace: Workspace
    var window: ReviewWindow = .contactSheet

    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.reviewPaneIsVisible) private var isPaneVisible
    @Environment(\.reviewFocusCoordinator) private var coordinator
    @State private var navigation = FolderListFocus()
    @State private var selection: RowID?
    @State private var highlightedRow: (row: RowID, location: BrowserSelection)?
    @State private var selectionRecovery: Task<Void, Never>?
    @State private var typeahead = ""
    @State private var lastTypeahead: ContinuousClock.Instant?
    @FocusState private var listFocused: Bool
    @State private var roots: [RowID: FolderSidebarNode] = [:]
    @State private var sectionDrag = PaneDragController<FolderSection>()
    @AppStorage("reviewFolderSidebarRemoteExpanded") private var remoteExpanded = true
    @State private var collapsedServers = Set<ServerFolderRow>()
    @AppStorage("reviewFolderSidebarOpenExpanded") private var openExpanded = true
    @AppStorage("reviewFolderSidebarFavoritesExpanded") private var favoritesExpanded = true
    @AppStorage("reviewFolderSidebarSectionOrder") private var storedSectionOrder = ""

    var body: some View {
        let rows = sidebarRows
        let visibleIDs = Set(orderedRows(rows))
        folderList(rows, visibleIDs: visibleIDs)
            .onChange(of: rootLocations, initial: true) { _, _ in
                synchronizeRoots()
                scheduleSelectionSynchronization()
            }
            .onChange(of: disclosureSnapshot, initial: true) { _, _ in
                applyStoredDisclosure()
                scheduleSelectionSynchronization()
            }
            .onChange(of: browserSelection, initial: true) { _, location in
                // The next arrow can arrive after the folder opens but before
                // SwiftUI delivers this change. Keep that newer highlight.
                if highlightedRow?.location != location { highlightedRow = nil }
                scheduleSelectionSynchronization()
            }
            .onChange(of: workspace.serverFolders.items) { before, after in
                if after.count > before.count { remoteExpanded = true }
            }
            .onChange(of: visibleIDs) { _, _ in scheduleSelectionSynchronization() }
            .onChange(of: workspace.browser.error) { _, error in
                if error != nil { scheduleSelectionSynchronization() }
            }
            .disabled(isInteractionBlocked)
            .onChange(of: listFocused) { _, focused in
                if !focused {
                    typeahead = ""
                    if !isInteractionBlocked, highlightedRow != nil {
                        highlightedRow = nil
                        scheduleSelectionSynchronization()
                    }
                }
            }
            .onChange(of: rows.hasVisibleFolders, initial: true) { _, hasFolders in
                navigation.hasNavigableRows = hasFolders
                if !hasFolders, listFocused || navigation.outline.map({ $0.window?.firstResponder === $0 }) == true {
                    listFocused = false
                    highlightedRow = nil
                    typeahead = ""
                    workspace.focusPhoto(in: window)
                }
            }
            .onChange(of: isPaneVisible && !isInteractionBlocked, initial: true) { _, available in
                if available { coordinator?.folderNavigation = navigation }
                else if coordinator?.folderNavigation === navigation { coordinator?.folderNavigation = nil }
            }
            .onChange(of: isPaneVisible) { _, visible in
                if !visible {
                    listFocused = false
                    highlightedRow = nil
                    typeahead = ""
                    sectionDrag.cancel()
                }
            }
            .onChange(of: isInteractionBlocked) { _, blocked in
                if blocked { sectionDrag.cancel() }
                else {
                    if !listFocused { highlightedRow = nil }
                    scheduleSelectionSynchronization()
                }
            }
            .onDisappear {
                if coordinator?.folderNavigation === navigation { coordinator?.folderNavigation = nil }
                selectionRecovery?.cancel()
                sectionDrag.cancel()
                for node in roots.values { node.clearAuthorization() }
            }
    }

    enum FolderSection: String, CaseIterable, Identifiable, Sendable {
        case open, favorites

        var id: Self { self }

        var title: String {
            switch self {
            case .open: "Folders"
            case .favorites: "Favorites"
            }
        }

        var addTitle: String {
            switch self {
            case .open: "Open Folder…"
            case .favorites: "Add Favorite…"
            }
        }
    }

    enum RowID: Hashable {
        case addRemote
        case remote(ServerFolderRow)
        case add(FolderSection)
        case open(UUID)
        case openChild(parent: UUID, path: String)
        case favorite(String)
        case favoriteChild(root: String, path: String)

        var root: Self {
            switch self {
            case .openChild(let parent, _): .open(parent)
            case .favoriteChild(let root, _): .favorite(root)
            default: self
            }
        }
    }

    @MainActor private struct OpenFolderRows: Identifiable {
        let id: UUID
        let root: SidebarFolderRoot
        let node: FolderSidebarNode?

        func rowID(for child: FolderReference) -> RowID {
            child.path == root.path ? .open(id) : .openChild(parent: id, path: child.path)
        }
    }

    @MainActor private struct SidebarRows {
        let open: [OpenFolderRows]
        let favorites: [FolderReference]
        let favoriteNodes: [String: FolderSidebarNode]
        let remote: [ServerFolderRow]
        let openExpanded: Bool
        let favoritesExpanded: Bool

        // Keep empty panes out of the window's Tab cycle even though their buttons are visible.
        var hasVisibleFolders: Bool {
            !remote.isEmpty || (openExpanded && !open.isEmpty) || (favoritesExpanded && !favorites.isEmpty)
        }

        func node(for row: RowID) -> FolderSidebarNode? {
            switch row {
            case .add, .addRemote, .remote: nil
            case .open(let id): open.first { $0.id == id }?.node
            case .favorite(let path): favoriteNodes[path]
            case .openChild(let id, let path):
                open.first { $0.id == id }?.node?.visibleDescendants.first { $0.id == path }
            case .favoriteChild(let root, let path):
                favoriteNodes[root]?.visibleDescendants.first { $0.id == path }
            }
        }

        func parent(of row: RowID) -> RowID? {
            switch row {
            case .remote(let row): return row.parent.map(RowID.remote)
            case .openChild(let id, let path):
                guard let folder = open.first(where: { $0.id == id }) else { return nil }
                let components = URL(filePath: path).standardizedFileURL.pathComponents
                let root = folder.root.url.pathComponents
                guard components.count > root.count, components.starts(with: root) else { return .open(id) }
                return folder.rowID(for: FolderReference(path: URL(filePath: path).deletingLastPathComponent().path, bookmark: nil))
            case .favoriteChild(let root, let path):
                let components = URL(filePath: path).standardizedFileURL.pathComponents
                let rootComponents = URL(filePath: root).standardizedFileURL.pathComponents
                guard components.count > rootComponents.count, components.starts(with: rootComponents) else { return .favorite(root) }
                let parent = URL(filePath: path).deletingLastPathComponent().path
                return parent == root ? .favorite(root) : .favoriteChild(root: root, path: parent)
            default: return nil
            }
        }
    }

    private var isInteractionBlocked: Bool { workspace.hasReviewModal || workspace.isQuitting }
    private var showsKeyboardFocus: Bool { listFocused && appearsActive && isPaneVisible && !isInteractionBlocked }

    private var sectionOrder: [FolderSection] {
        Self.visibleSections(storedOrder: storedSectionOrder)
    }

    static func visibleSections(storedOrder: String) -> [FolderSection] {
        let saved = storedOrder.split(separator: ",").compactMap { FolderSection(rawValue: String($0)) }
        return (saved + FolderSection.allCases).reduce(into: []) { order, section in
            if !order.contains(section) { order.append(section) }
        }
    }

    static func reorderedSections(
        _ sections: [FolderSection], moving source: FolderSection, onto target: FolderSection, edge: VerticalEdge
    ) -> [FolderSection]? {
        guard source != target,
              let fromIndex = sections.firstIndex(of: source),
              let toIndex = sections.firstIndex(of: target) else { return nil }
        var updated = sections
        let insertion = edge == .top ? toIndex : toIndex + 1
        updated.move(fromOffsets: IndexSet(integer: fromIndex), toOffset: insertion)
        return updated == sections ? nil : updated
    }

    static func moveTarget<ID: Hashable>(
        from offsets: IndexSet, to destination: Int, in ids: [ID]
    ) -> (moving: [ID], before: ID?)? {
        let moving = offsets.compactMap { ids.indices.contains($0) ? ids[$0] : nil }
        guard !moving.isEmpty else { return nil }
        let movingSet = Set(moving)
        let clamped = max(0, min(destination, ids.count))
        let target = ids[clamped...].first { !movingSet.contains($0) }
        return (moving, target)
    }

    private struct FavoriteListingSource: Hashable {
        let bookmark: Data?
        let revision: Int
    }

    private var rootLocations: [RowID: String] {
        Dictionary(uniqueKeysWithValues: workspace.sidebarRoots.roots.map { (RowID.open($0.id), $0.path) }
            + workspace.favorites.map { (RowID.favorite($0.path), $0.path) })
    }

    private var disclosureSnapshot: [String: Set<String>] {
        Dictionary(uniqueKeysWithValues: rootLocations.keys.map { row in
            let key = disclosureKey(for: row)
            return (key, workspace.sidebarRoots.expandedPaths(in: key))
        })
    }

    private struct BrowserSelection: Equatable {
        let path: String?
        let origin: FolderBrowserOrigin?
        let remotePath: ServerFolderRow?
    }

    private var browserSelection: BrowserSelection {
        BrowserSelection(path: workspace.browser.current?.reference.path,
                         origin: workspace.browser.preferredSelection, remotePath: workspace.serverReview?.currentRow)
    }

    private func synchronizeRoots() {
        roots = roots.filter { rootLocations[$0.key] != nil }
        for root in workspace.sidebarRoots.roots where roots[.open(root.id)]?.id != root.path {
            roots[.open(root.id)] = FolderSidebarNode(root.reference)
        }
        for reference in workspace.favorites where roots[.favorite(reference.path)]?.id != reference.path {
            roots[.favorite(reference.path)] = FolderSidebarNode(reference)
        }
        applyStoredDisclosure()
    }

    private func applyStoredDisclosure() {
        for (rootID, node) in roots { applyStoredDisclosure(to: node, root: rootID) }
    }

    private func applyStoredDisclosure(to node: FolderSidebarNode, root: RowID) {
        let expanded = workspace.sidebarRoots.expandedPaths(in: disclosureKey(for: root))
        var pending = [node]
        while let current = pending.popLast() {
            current.isExpanded = expanded.contains(current.id)
            pending.append(contentsOf: current.children)
        }
    }

    private func disclosureKey(for row: RowID) -> String {
        switch row.root {
        case .open(let id): "folder:" + id.uuidString
        case .favorite(let path): "favorite:" + path
        default: preconditionFailure("A child always has a sidebar root")
        }
    }

    private var sidebarRows: SidebarRows {
        SidebarRows(open: workspace.sidebarRoots.roots.map { OpenFolderRows(id: $0.id, root: $0, node: roots[.open($0.id)]) },
                    favorites: workspace.favorites,
                    favoriteNodes: Dictionary(uniqueKeysWithValues: workspace.favorites.compactMap { reference in
                        roots[.favorite(reference.path)].map { (reference.path, $0) }
                    }), remote: remotePaths, openExpanded: openExpanded, favoritesExpanded: favoritesExpanded)
    }

    private var remotePaths: [ServerFolderRow] {
        guard remoteExpanded else { return [] }
        var result = [ServerFolderRow]()
        func append(_ row: ServerFolderRow) {
            result.append(row)
            guard !collapsedServers.contains(row), let server = session(for: row), server.connected else { return }
            for name in server.folders[row.path] ?? [] { append(row.child(name)) }
        }
        for folder in workspace.serverFolders.items { append(ServerFolderRow(folder: folder, path: folder.path)) }
        return result
    }

    private func session(for row: ServerFolderRow) -> ServerReview? {
        guard let server = workspace.serverReview, server.location?.id == row.folder.id else { return nil }
        return server
    }

    private func orderedRows(_ rows: SidebarRows) -> [RowID] {
        let local = sectionOrder.flatMap { section -> [RowID] in
            let header = RowID.add(section)
            switch section {
            case .open:
                guard rows.openExpanded else { return [header] }
                return [header] + rows.open.flatMap { folder in
                    [.open(folder.id)] + (folder.node?.visibleDescendants ?? []).map { folder.rowID(for: $0.reference) }
                }
            case .favorites:
                guard rows.favoritesExpanded else { return [header] }
                return [header] + rows.favorites.flatMap { reference in
                    [.favorite(reference.path)] + (rows.favoriteNodes[reference.path]?.visibleDescendants ?? []).map {
                        .favoriteChild(root: reference.path, path: $0.id)
                    }
                }
            }
        }
        return local + [.addRemote] + rows.remote.map(RowID.remote)
    }

    private func openRemote(_ row: ServerFolderRow) {
        collapsedServers.remove(row)
        workspace.openServerFolder(row.folder, path: row.path)
    }

    private func addRemote() {
        remoteExpanded = true
        workspace.presentAddServerFolder()
    }

    private func remoteRow(_ row: ServerFolderRow) -> some View {
        let id = RowID.remote(row)
        let server = session(for: row)
        let children = server?.folders[row.path] ?? []
        let expanded = !collapsedServers.contains(row)
        return selectableRow(id) {
            HStack(spacing: 3) {
                if !children.isEmpty || server?.folders[row.path] == nil {
                    Button {
                        if server?.folders[row.path] == nil { openRemote(row) }
                        else if expanded { collapsedServers.insert(row) }
                        else { collapsedServers.remove(row) }
                    } label: {
                        Image(systemName: !children.isEmpty && expanded ? "chevron.down" : "chevron.right")
                            .font(.caption.bold()).frame(width: 12)
                    }.buttonStyle(.plain).focusable(false)
                    .accessibilityLabel("Show folders in " + row.name)
                } else { Color.clear.frame(width: 12, height: 1) }
                FolderSidebarRow(row: id, name: row.name, path: ([row.folder.host] + row.path).joined(separator: "/"),
                                 problem: row.folder.parked != nil ? "Folder removed" : (row.isRoot ? server?.problem : nil),
                                 includesSubfolders: server?.includesSubfolders(at: row.path) == true,
                                 activate: { activateRow(id) { openRemote(row) } }) {
                    if row.isRoot, let server {
                        if server.loading { ProgressView().controlSize(.small) }
                        else if !server.connected { Image(systemName: "network.slash").help("Disconnected") }
                        else if !server.writable { Image(systemName: "lock").help("Read-only") }
                    }
                }
            }
            .padding(.leading, CGFloat(min(9, row.path.count - row.folder.path.count)) * 12)
            .reviewPhotoDrop(workspace: workspace, into: server.map { session in
                row.path.dropFirst(session.basePath.count).reduce(ServerFolder.displayRoot) {
                    $0.appendingPathComponent($1, isDirectory: true)
                }
            })
            .contextMenu {
                Button("Open Folder") { openRemote(row) }
                Button(ShortcutCommand.copyFolderPath.title, systemImage: "doc.on.doc",
                       action: ServerFolder.copyPathAction(row.path).perform)
                if let server {
                    ServerSubfoldersToggle(server: server, path: row.path)
                    let info = server.infoAction(for: row.path, in: window)
                    Button("Get Info", systemImage: "info.circle", action: info.perform).disabled(!info.isEnabled)
                    ServerFolderEditMenu(server: server, source: row.path, window: window)
                }
                if let server, server.currentRow == row || row.isRoot {
                    ServerFolderActions(server: server)
                }
                Divider()
                if row.isRoot {
                    Button("Remove from Sidebar") { workspace.removeServerFolder(row.folder) }
                } else if let server {
                    Button("Add to Remote") { server.pin(row.path) }
                }
            }
        }
    }

    private func folderList(_ rows: SidebarRows, visibleIDs: Set<RowID>) -> some View {
        let favoritePaths = Set(workspace.favorites.map(\.path))
        let sections = sectionOrder
        return List(selection: Binding(
            get: { selection.flatMap { visibleIDs.contains($0) ? $0 : nil } },
            set: { assignSelection($0, visibleIDs: visibleIDs) }
        )) {
            ForEach(sections) { section in
                Section {
                    sectionHeader(section)
                    if expansion(for: section).wrappedValue {
                        sectionContent(section, rows: rows, favoritePaths: favoritePaths)
                    }
                }
                .listSectionSeparator(.hidden)
            }
            Section {
                HStack(spacing: 4) {
                    DisclosureGroup(isExpanded: $remoteExpanded) { EmptyView() } label: {
                        Text("Remote").font(SidebarTypography.sectionHeading)
                            .frame(maxWidth: .infinity, minHeight: 29, alignment: .leading)
                    }
                    .focusable(false)
                    PaneIconButton(title: "Add Server Folder…", symbol: "plus",
                                   isHighlighted: showsKeyboardFocus && selection == .addRemote) { addRemote() }
                        .focusable(false)
                        .accessibilityIdentifier("folders-add-remote")
                }
                .padding(.vertical, 2)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("folders-section-remote")
                .listRowInsets(EdgeInsets())
                .tag(RowID.addRemote)
                ForEach(rows.remote, id: \.self) { row in remoteRow(row) }
            }.listSectionSeparator(.hidden)
        }
        .listStyle(.sidebar)
        .environment(\.folderSidebarHighlights, FolderSidebarHighlights(
            opened: preferredRow(in: rows), selection: selection,
            hasFocus: showsKeyboardFocus
        ))
        .scrollContentBackground(.hidden)
        .paneDropContainer(sectionDrag)
        .focused($listFocused)
        .onKeyPress(keys: [.return, KeyEquivalent("\u{3}")], phases: .down) { _ in
            guard let selection, visibleIDs.contains(selection) else { return .ignored }
            return activate(selection, rows: rows)
        }
        .onKeyPress(.upArrow, phases: [.down, .repeat]) { press in
            guard press.modifiers.isEmpty else { return .ignored }
            return moveSelection(-1, rows: rows)
        }
        .onKeyPress(.downArrow, phases: [.down, .repeat]) { press in
            guard press.modifiers.isEmpty else { return .ignored }
            return moveSelection(1, rows: rows)
        }
        .onKeyPress(.rightArrow, phases: .down) { _ in
            guard !isInteractionBlocked, let selection, visibleIDs.contains(selection) else { return .ignored }
            if case .remote(let path) = selection {
                if collapsedServers.remove(path) != nil { return .handled }
                if let first = session(for: path)?.folders[path.path]?.first { return highlight(.remote(path.child(first))) }
                openRemote(path)
                return .handled
            }
            guard let node = rows.node(for: selection) else { return .ignored }
            if node.isExpanded {
                guard let child = node.children.first else { return .ignored }
                let childID: RowID
                switch selection.root {
                case .open(let id): childID = .openChild(parent: id, path: child.id)
                case .favorite(let path): childID = .favoriteChild(root: path, path: child.id)
                default: return .ignored
                }
                guard visibleIDs.contains(childID) else { return .ignored }
                return highlight(childID)
            } else {
                guard !node.children.isEmpty || ungrantedFavorite(for: selection) != nil else { return .ignored }
                highlightedRow = (selection, browserSelection)
                setFolderExpanded(true, node: node, row: selection)
            }
            return .handled
        }
        .onKeyPress(.leftArrow, phases: .down) { _ in
            guard !isInteractionBlocked, let selection, visibleIDs.contains(selection) else { return .ignored }
            if case .remote(let path) = selection, !collapsedServers.contains(path),
               session(for: path)?.folders[path.path]?.isEmpty == false {
                collapsedServers.insert(path)
                return .handled
            }
            if let node = rows.node(for: selection), node.isExpanded, !node.children.isEmpty {
                highlightedRow = (selection, browserSelection)
                setFolderExpanded(false, node: node, row: selection)
            } else if let parent = rows.parent(of: selection), visibleIDs.contains(parent) {
                return highlight(parent)
            } else { return .ignored }
            return .handled
        }
        .onKeyPress(phases: .down) { press in
            guard !press.characters.isEmpty,
                  press.characters.unicodeScalars.allSatisfy({
                      !CharacterSet.controlCharacters.contains($0) && !(0xF700...0xF8FF).contains($0.value)
                  }) else { return .ignored }
            guard press.modifiers.intersection([.command, .control, .option]).isEmpty else { return .ignored }
            return selectMatching(press.characters, rows: rows)
        }
        .accessibilityLabel("Folders")
        .accessibilityIdentifier("folderSidebar")
    }

    @ViewBuilder
    private func sectionContent(
        _ section: FolderSection, rows: SidebarRows, favoritePaths: Set<String>
    ) -> some View {
        let observesWindow = isPaneVisible && workspace.windowRouter.isPresented(window) && !workspace.isQuitting
        switch section {
        case .open:
            ForEach(rows.open) { folder in
                if let node = folder.node {
                    let source = AnyHashable(FavoriteListingSource(bookmark: folder.root.reference.bookmark,
                                                                  revision: workspace.browseFolderRevision))
                    FolderSidebarBranch(node: node, source: source,
                                        observesListings: observesWindow && openExpanded,
                                        rowID: folder.rowID(for:),
                                        expand: { node, expanded in
                        setFolderExpanded(expanded, node: node, row: folder.rowID(for: node.reference))
                    }, observe: { child in
                        await observeRootFolder(child, within: folder.root.reference, rootNode: node,
                                                rootID: .open(folder.root.id), source: source)
                    }) { child in
                        Group {
                            if child.id == folder.root.path { openRow(folder, favoritePaths: favoritePaths) }
                            else {
                                childRow(child.reference, row: .openChild(parent: folder.root.id, path: child.reference.path),
                                         within: folder.root.reference, problem: child.problem) {
                                    workspace.openSidebarRoot(folder.root, selectionPath: child.reference.path, from: window)
                                }
                            }
                        }
                        .paneSectionMember(.open, id: folder.rowID(for: child.reference), drag: sectionDrag)
                    }
                } else {
                    selectableRow(.open(folder.id)) { openRow(folder, favoritePaths: favoritePaths) }
                }
            }
            .onMove(perform: moveOpenFolders)
        case .favorites:
            ForEach(rows.favorites) { reference in
                if let rootNode = rows.favoriteNodes[reference.path] {
                    let source = AnyHashable(FavoriteListingSource(bookmark: reference.bookmark, revision: workspace.browseFolderRevision))
                    FolderSidebarBranch(node: rootNode, source: source,
                                        observesListings: observesWindow && favoritesExpanded,
                                        needsInitialAccess: workspace.access.needsInitialAccess(reference),
                                        rowID: { favoriteRowID($0, within: reference) }, expand: { node, expanded in
                        setFolderExpanded(expanded, node: node, row: favoriteRowID(node.reference, within: reference))
                    }, observe: { node in
                        await observeRootFolder(node, within: reference, rootNode: rootNode, rootID: .favorite(reference.path), source: source)
                    }) { node in
                        Group {
                            if node.id == reference.path { favoriteRow(reference, listingProblem: node.problem) }
                            else {
                                childRow(node.reference, row: .favoriteChild(root: reference.path, path: node.reference.path),
                                         within: reference, problem: node.problem) {
                                    workspace.openSidebarFavorite(node.reference, within: reference, from: window)
                                }
                            }
                        }
                        .paneSectionMember(.favorites, id: favoriteRowID(node.reference, within: reference), drag: sectionDrag)
                    }
                } else {
                    selectableRow(.favorite(reference.path)) { favoriteRow(reference) }
                }
            }
            .onMove(perform: moveFavorites)
        }
    }

    private func selectableRow<Content: View>(_ row: RowID, @ViewBuilder content: () -> Content) -> some View {
        content().modifier(FolderSidebarRowStyle(row: row)).tag(row)
    }

    private func sectionHeader(_ section: FolderSection) -> some View {
        // Reuse the proven section drag without interfering with native List row moves.
        let reorder = PaneReordering(
            item: section, drag: sectionDrag, isEnabled: !isInteractionBlocked, spansListSection: true,
            moveUp: sectionMoveAction(for: section, offset: -1),
            moveDown: sectionMoveAction(for: section, offset: 1)
        ) { source, edge in
            moveSection(source, onto: section, edge: edge)
        }
        return PaneSectionHeader(title: section.title, isExpanded: expansion(for: section),
                                 horizontalInset: 0, reorder: reorder) {
            EmptyView()
        } actions: {
            PaneIconButton(title: section.addTitle, symbol: "plus",
                           help: section == .open && window == .contactSheet ? workspace.shortcutHelp("Open Folder", for: .openFolder) : nil,
                           isHighlighted: showsKeyboardFocus && selection == .add(section)) {
                addFolder(to: section)
            }
            .accessibilityIdentifier("folders-add-\(section.rawValue)")
        }
        .background {
            FolderSidebarSelectionStyle(navigation: navigation)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .modifier(reorder)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("folders-section-\(section.rawValue)")
        .listRowInsets(EdgeInsets())
        // The outline selects this row for keyboard navigation. Only the + button draws the highlight.
        .tag(RowID.add(section))
    }

    private func expansion(for section: FolderSection) -> Binding<Bool> {
        switch section {
        case .open: $openExpanded
        case .favorites: $favoritesExpanded
        }
    }

    private func addFolder(to section: FolderSection) {
        guard !isInteractionBlocked else { return }
        switch section {
        case .open: workspace.openFolder(fromSidebar: window == .preview)
        case .favorites: workspace.chooseSidebarFavorite()
        }
    }

    private func moveOpenFolders(from offsets: IndexSet, to destination: Int) {
        guard !isInteractionBlocked,
              let move = Self.moveTarget(from: offsets, to: destination, in: workspace.sidebarRoots.roots.map(\.id)) else { return }
        workspace.moveSidebarRoots(move.moving, before: move.before)
    }

    private func moveFavorites(from offsets: IndexSet, to destination: Int) {
        guard !isInteractionBlocked,
              let move = Self.moveTarget(from: offsets, to: destination, in: workspace.favorites.map(\.path)) else { return }
        workspace.moveFavorites(move.moving, before: move.before)
    }

    private func sectionMoveAction(for section: FolderSection, offset: Int) -> (() -> Void)? {
        let order = sectionOrder
        guard let index = order.firstIndex(of: section), order.indices.contains(index + offset) else { return nil }
        let target = order[index + offset]
        return { moveSection(section, onto: target, edge: offset < 0 ? .top : .bottom) }
    }

    private func moveAction<ID: Equatable>(
        for id: ID, offset: Int, in ids: [ID], perform: @escaping (ID?) -> Void
    ) -> (() -> Void)? {
        guard let index = ids.firstIndex(of: id), ids.indices.contains(index + offset) else { return nil }
        let insertion = offset < 0 ? index + offset : index + offset + 1
        let target = ids.indices.contains(insertion) ? ids[insertion] : nil
        return {
            guard !isInteractionBlocked else { return }
            perform(target)
        }
    }

    private func moveSection(_ source: FolderSection, onto target: FolderSection, edge: VerticalEdge) {
        guard !isInteractionBlocked,
              let updated = Self.reorderedSections(sectionOrder, moving: source, onto: target, edge: edge) else { return }
        storedSectionOrder = updated.map(\.rawValue).joined(separator: ",")
    }

    @ViewBuilder
    private func moveMenuItems(up: (() -> Void)?, down: (() -> Void)?) -> some View {
        if let up { Button("Move Up", systemImage: "chevron.up", action: up) }
        if let down { Button("Move Down", systemImage: "chevron.down", action: down) }
    }

    /// Native List synchronization is highlight-only. Navigation comes from explicit user intents.
    private func assignSelection(_ row: RowID?, visibleIDs: Set<RowID>) {
        guard !isInteractionBlocked, row.map(visibleIDs.contains) ?? true else { return }
        selection = row
    }

    private func activateRow(_ row: RowID, action: () -> Void) {
        guard !isInteractionBlocked else { return }
        selectionRecovery?.cancel()
        highlightedRow = nil
        listFocused = true
        selection = row
        action()
    }

    private func moveSelection(_ direction: Int, rows: SidebarRows) -> KeyPress.Result {
        guard !isInteractionBlocked else { return .ignored }
        let ids = orderedRows(rows)
        guard !ids.isEmpty else { return .ignored }
        let index = selection.flatMap(ids.firstIndex) ?? (direction > 0 ? -1 : ids.count)
        let next = min(max(index + direction, 0), ids.count - 1)
        typeahead = ""
        return highlight(ids[next])
    }

    private func selectMatching(_ characters: String, rows: SidebarRows) -> KeyPress.Result {
        guard !isInteractionBlocked else { return .ignored }
        let ids = orderedRows(rows)
        guard !ids.isEmpty else { return .ignored }
        let now = ContinuousClock.now
        if lastTypeahead.map({ now - $0 > .seconds(1) }) ?? true { typeahead = "" }
        lastTypeahead = now
        typeahead += characters
        func match(_ query: String) -> RowID? {
            ids.first { row in
                let name: String
                if case .remote(let path) = row { name = path.name }
                else if let local = reference(for: row, rows: rows)?.name { name = local }
                else { return false }
                return name.localizedStandardContains(query) && name.range(of: query, options: [.anchored, .caseInsensitive]) != nil
            }
        }
        var found = match(typeahead)
        if found == nil {
            typeahead = characters
            found = match(typeahead)
        }
        guard let found else { return .handled }
        return highlight(found)
    }

    private func highlight(_ row: RowID) -> KeyPress.Result {
        selectionRecovery?.cancel()
        highlightedRow = (row, browserSelection)
        selection = row
        return .handled
    }

    private func reference(for row: RowID, rows: SidebarRows) -> FolderReference? {
        switch row {
        case .add, .addRemote, .remote: nil
        case .open(let id): rows.open.first { $0.id == id }?.root.reference
        case .openChild(_, _), .favoriteChild(_, _): rows.node(for: row)?.reference
        case .favorite(let path): rows.favorites.first { $0.path == path }
        }
    }

    private func activate(_ row: RowID, rows: SidebarRows) -> KeyPress.Result {
        guard !isInteractionBlocked else { return .ignored }
        highlightedRow = nil
        typeahead = ""
        switch row {
        case .remote(let path): openRemote(path)
        case .addRemote: addRemote()
        case .add(let section):
            addFolder(to: section)
        case .open(let id):
            guard let root = rows.open.first(where: { $0.id == id })?.root else { return .ignored }
            workspace.openSidebarRoot(root, from: window)
        case .openChild(let id, let path):
            guard let root = rows.open.first(where: { $0.id == id })?.root else { return .ignored }
            workspace.openSidebarRoot(root, selectionPath: path, from: window)
        case .favoriteChild(let root, let path):
            guard let reference = rows.favorites.first(where: { $0.path == root }),
                  let child = rows.favoriteNodes[root]?.visibleDescendants.first(where: { $0.id == path }) else { return .ignored }
            workspace.openSidebarFavorite(child.reference, within: reference, from: window)
        case .favorite(let path):
            guard let reference = rows.favorites.first(where: { $0.path == path }) else { return .ignored }
            workspace.openSidebarFavorite(reference, from: window)
        }
        return .handled
    }

    private func preferredRow(in rows: SidebarRows) -> RowID? {
        if let current = workspace.serverReview?.currentRow { return .remote(current) }
        guard let current = workspace.browser.current?.reference else { return nil }
        switch workspace.browser.preferredSelection {
        case .folders(let id, let path):
            if let root = rows.open.first(where: { $0.id == id }) {
                return root.rowID(for: FolderReference(path: path, bookmark: nil))
            }
        case .favorite(let root, let path):
            if rows.favorites.contains(where: { $0.path == root }) {
                return favoriteRowID(FolderReference(path: path, bookmark: nil), within: FolderReference(path: root, bookmark: nil))
            }
        default: break
        }
        if let root = workspace.sidebarRoots.root(containing: current.url),
           let folder = rows.open.first(where: { $0.id == root.id }) {
            return folder.rowID(for: current)
        }
        let components = current.url.standardizedFileURL.pathComponents
        if let root = rows.favorites.filter({ components.starts(with: $0.url.standardizedFileURL.pathComponents) })
            .max(by: { $0.url.pathComponents.count < $1.url.pathComponents.count }) {
            return favoriteRowID(current, within: root)
        }
        return nil
    }

    private func scheduleSelectionSynchronization() {
        selectionRecovery?.cancel()
        selectionRecovery = Task { @MainActor in
            // AppKit's outline delegate must finish before a model-driven selection is assigned.
            await Task.yield()
            guard !Task.isCancelled else { return }
            let rows = sidebarRows
            let ids = Set(orderedRows(rows))
            var row = highlightedRow?.row ?? preferredRow(in: rows)
            var visited: Set<RowID> = []
            while let current = row, !ids.contains(current) {
                guard visited.insert(current).inserted else { row = nil; break }
                row = rows.parent(of: current)
            }
            selection = row
        }
    }

    private func ungrantedFavorite(for row: RowID) -> FolderReference? {
        guard case .favorite(let path) = row else { return nil }
        return workspace.favorites.first { $0.path == path && workspace.access.needsInitialAccess($0) }
    }

    private func setFolderExpanded(_ expanded: Bool, node: FolderSidebarNode, row: RowID) {
        guard !isInteractionBlocked else { return }
        let key = disclosureKey(for: row)
        if expanded, let favorite = ungrantedFavorite(for: row) {
            // Wait for the user's grant before changing disclosure. Cancel leaves the row collapsed.
            workspace.requestSidebarFavoriteAccess(favorite) {
                workspace.sidebarRoots.setExpanded(true, path: node.id, in: key)
            }
            return
        }
        node.isExpanded = expanded
        workspace.sidebarRoots.setExpanded(expanded, path: node.id, in: key)
    }

    private func favoriteRowID(_ reference: FolderReference, within root: FolderReference) -> RowID {
        reference.path == root.path ? .favorite(root.path) : .favoriteChild(root: root.path, path: reference.path)
    }

    private func observeRootFolder(_ node: FolderSidebarNode, within root: FolderReference,
                                   rootNode: FolderSidebarNode, rootID: RowID, source: AnyHashable) async {
        await observeFolder(node, root: rootID, isCurrent: {
            switch rootID {
            case .open(let id): workspace.sidebarRoots.root(id: id)?.path == root.path
            case .favorite: workspace.favorites.contains { $0.path == root.path }
            default: false
            }
        }, resolve: {
            let lease = try await rootNode.rootLease(for: source) { try await workspace.access.open(root) }
            if node.id == root.path { return lease }
            return try await FolderAccess.openDescendant(node.reference, within: lease)
        })
    }

    private func observeFolder(_ node: FolderSidebarNode, root: RowID, isCurrent: () -> Bool,
                               resolve: () async throws -> FolderLease) async {
        let job = UUID()
        workspace.readingFolderListings[job] = node.id
        defer { workspace.readingFolderListings.removeValue(forKey: job) }
        do {
            let lease = try await resolve()
            guard !Task.isCancelled, !workspace.isQuitting, isCurrent() else { return }
            for try await folders in workspace.openFolderChildrenUpdates(lease) {
                workspace.readingFolderListings.removeValue(forKey: job)
                guard !Task.isCancelled, !workspace.isQuitting, isCurrent() else { return }
                node.updateChildren(folders)
                applyStoredDisclosure(to: node, root: root)
            }
        } catch {
            guard !Task.isCancelled, isCurrent() else { return }
            node.updateChildren([])
            node.problem = error.localizedDescription
        }
    }

    private func openRow(_ folder: OpenFolderRows, favoritePaths: Set<String>) -> some View {
        let root = folder.root
        let row = RowID.open(root.id)
        let url = root.url
        let problem = workspace.folderReconnectProblems[root.path] ?? folder.node?.problem
        let open = { activateRow(row) { workspace.openSidebarRoot(root, from: window) } }
        let favorite = favoriteAction(url, isFavorite: favoritePaths.contains(root.path))
        let remove = FolderSidebarAction(id: .close, title: "Remove from Folders", symbol: "minus.circle") {
            workspace.removeSidebarRoot(root.id)
        }
        let openIDs = workspace.sidebarRoots.roots.map(\.id)
        let moveUp = moveAction(for: root.id, offset: -1, in: openIDs) { workspace.moveSidebarRoots([root.id], before: $0) }
        let moveDown = moveAction(for: root.id, offset: 1, in: openIDs) { workspace.moveSidebarRoots([root.id], before: $0) }
        return FolderSidebarRow(row: row, name: root.name, path: root.path, problem: problem,
                                includesSubfolders: workspace.folderIncludesSubfolders(at: url),
                                hoverActions: [favorite, remove],
                                moveUp: moveUp, moveDown: moveDown, activate: open) {
            if problem != nil {
                Button("Reconnect \(root.name)", systemImage: "link") { workspace.reconnectSidebarRoot(root) }
                    .labelStyle(.iconOnly)
            }
        }
        .reviewPhotoDrop(workspace: workspace, into: url)
        .contextMenu {
            folderMenuActions(root.reference, open: open,
                              reconnect: problem == nil ? nil : { workspace.reconnectSidebarRoot(root) })
            Divider()
            favorite.menuItem
            moveMenuItems(up: moveUp, down: moveDown)
            remove.menuItem
        }
    }

    private func childRow(
        _ child: FolderReference, row: RowID, within root: FolderReference, problem: String?,
        open action: @escaping () -> Void
    ) -> some View {
        let open = { activateRow(row, action: action) }
        let problem = workspace.folderReconnectProblems[child.path] ?? problem
        return FolderSidebarRow(row: row, name: child.name, path: child.path,
                                problem: problem,
                                includesSubfolders: workspace.folderIncludesSubfolders(at: child.url),
                                activate: open) { EmptyView() }
        .reviewPhotoDrop(workspace: workspace, into: child.url)
        .contextMenu {
            folderMenuActions(child, within: root, open: open, unavailable: problem != nil)
        }
    }

    private func favoriteRow(_ reference: FolderReference, listingProblem: String? = nil) -> some View {
        let row = RowID.favorite(reference.path)
        let url = URL(filePath: reference.path, directoryHint: .isDirectory)
        let problem = savedProblem(at: reference.path) ?? listingProblem
        let open = { activateRow(row) { workspace.openSidebarFavorite(reference, from: window) } }
        let favoritePaths = workspace.favorites.map(\.path)
        let moveUp = moveAction(for: reference.path, offset: -1, in: favoritePaths) { workspace.moveFavorites([reference.path], before: $0) }
        let moveDown = moveAction(for: reference.path, offset: 1, in: favoritePaths) { workspace.moveFavorites([reference.path], before: $0) }

        return FolderSidebarRow(
            row: row,
            name: reference.name,
            path: reference.path,
            problem: problem,
            includesSubfolders: workspace.folderIncludesSubfolders(at: url),
            moveUp: moveUp,
            moveDown: moveDown,
            activate: open
        ) {
            if problem != nil { reconnectFavorite(reference).labelStyle(.iconOnly) }
            folderMenu(reference.name) {
                favoriteActions(reference, problem: problem, open: open, moveUp: moveUp, moveDown: moveDown)
            }
        }
        .reviewPhotoDrop(workspace: workspace, into: url)
        .contextMenu {
            favoriteActions(reference, problem: problem, open: open, moveUp: moveUp, moveDown: moveDown)
        }
    }

    @ViewBuilder
    private func favoriteActions(
        _ reference: FolderReference, problem: String?, open: @escaping () -> Void,
        moveUp: (() -> Void)?, moveDown: (() -> Void)?
    ) -> some View {
        folderMenuActions(reference, open: open,
                          reconnect: problem == nil ? nil : { workspace.requestSidebarFavoriteAccess(reference) })
        Divider()
        moveMenuItems(up: moveUp, down: moveDown)
        favoriteAction(reference.url, isFavorite: true).menuItem
    }

    @ViewBuilder
    private func folderMenuActions(
        _ reference: FolderReference, within root: FolderReference? = nil, open: @escaping () -> Void,
        unavailable: Bool = false, reconnect: (() -> Void)? = nil
    ) -> some View {
        if let reconnect {
            Button("Reconnect \(reference.name)", systemImage: "link", action: reconnect)
            Button("Retry Open Folder", systemImage: "arrow.clockwise") {
                workspace.browseFolderRevision += 1
                open()
            }
        }
        FolderContextMenu(workspace: workspace, window: window,
                          location: FolderBrowserLocation(reference: reference, authorization: root),
                          open: reconnect == nil ? open : nil, unavailable: unavailable || reconnect != nil)
        Divider()
        includeSubfolders(reference.url)
        Button(ShortcutCommand.copyFolderPath.title, systemImage: "doc.on.doc") {
            ReviewPasteboard.copy(reference.path)
        }
    }

    private func folderMenu<Actions: View>(_ name: String, @ViewBuilder actions: () -> Actions) -> some View {
        Menu(content: actions) {
            Image(systemName: "ellipsis")
                .accessibilityLabel("Actions for \(name)")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .frame(width: SidebarRowIconButton.size, height: SidebarRowIconButton.size)
        .help("Actions for \(name)")
    }

    private func savedProblem(at path: String) -> String? {
        workspace.folderReconnectProblems[path]
            ?? workspace.tabs.first(where: { $0.lease.url.path == path }).flatMap(reviewProblem)
    }

    private func reviewProblem(for tab: ReviewTab) -> String? {
        tab.isDriveDisconnected ? "Drive disconnected" : tab.scanError
    }

    private func reconnectFavorite(_ reference: FolderReference) -> some View {
        Button("Reconnect \(reference.name)", systemImage: "link") { workspace.requestSidebarFavoriteAccess(reference) }
            .help("Reconnect \(reference.path)")
    }

    private func favoriteAction(_ url: URL, isFavorite: Bool) -> FolderSidebarAction {
        let title = isFavorite ? "Remove from Favorites" : "Add to Favorites"
        return FolderSidebarAction(id: .favorite, title: title, symbol: isFavorite ? "star.fill" : "star") {
            workspace.setFolderFavorite(!isFavorite, at: url)
        }
    }

    private func includeSubfolders(_ url: URL) -> some View {
        Toggle("Include Subfolders", isOn: Binding(
            get: { workspace.folderIncludesSubfolders(at: url) },
            set: { workspace.setFolderIncludesSubfolders($0, at: url) }
        ))
    }
}

private struct FolderSidebarAction: Identifiable {
    enum ID: Hashable { case favorite, close }

    let id: ID
    let title: String
    let symbol: String
    let perform: () -> Void

    var menuItem: some View {
        Button(title, systemImage: symbol, action: perform).help(title)
    }
}

private struct FolderSidebarRow<Actions: View>: View {
    let row: FolderSidebarView.RowID
    let name: String
    let path: String
    let problem: String?
    var includesSubfolders = false
    var hoverActions: [FolderSidebarAction] = []
    var moveUp: (() -> Void)? = nil
    var moveDown: (() -> Void)? = nil
    let activate: () -> Void
    @ViewBuilder let actions: () -> Actions

    @Environment(\.folderSidebarHighlights) private var highlights
    @State private var isHovered = false
    @FocusState private var focusedAction: FolderSidebarAction.ID?

    var body: some View {
        let opened = highlights.opened == row
        let keyboard = highlights.keyboard == row
        let actionColor = keyboard ? Color(nsColor: .alternateSelectedControlTextColor) : .secondary
        let value = problem.map { "\(path), \($0)" } ?? path
        HStack(spacing: 4) {
            Button(action: activate) {
                HStack(spacing: 6) {
                    if case .remote(let entry) = row, entry.isRoot && entry.path.isEmpty { Image(systemName: "server.rack").foregroundStyle(.secondary) }
                    else { FolderSidebarIcon(includesSubfolders: includesSubfolders, sidebarFocused: highlights.hasFocus) }
                    Text(verbatim: name)
                        .font(SidebarTypography.item)
                        .fontWeight(opened ? .semibold : nil)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable(false)
            .accessibilityLabel(Text(verbatim: name))
            .accessibilityValue(Text(verbatim: opened ? "Current folder, \(value)" : value))
            .accessibilityAddTraits(highlights.selection == row ? .isSelected : [])
            .accessibilityActions {
                if let moveUp { Button("Move Up", action: moveUp) }
                if let moveDown { Button("Move Down", action: moveDown) }
                ForEach(hoverActions) { action in Button(action.title, action: action.perform) }
            }
            .help(problem.map { "\(path)\n\($0)" } ?? path)

            actions()
                .imageScale(.small)
                .buttonStyle(.borderless)
                .controlSize(.small)
                .foregroundStyle(actionColor)

            if isHovered || keyboard || focusedAction != nil {
                ForEach(hoverActions) { action in
                    SidebarRowIconButton(title: action.title, symbol: action.symbol, action: action.perform)
                        .foregroundStyle(actionColor)
                        .focused($focusedAction, equals: action.id)
                }
            }
        }
        .onHover { hovering in
            if !hoverActions.isEmpty { isHovered = hovering }
        }
        .onDisappear { isHovered = false }
    }
}

private struct SidebarRowIconButton: View {
    static let size: CGFloat = 24
    let title: String
    let symbol: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .frame(width: Self.size, height: Self.size)
                .contentShape(Rectangle())
        }
        .buttonStyle(ReviewToolbarPressStyle())
        .controlSize(.small)
        .accessibilityLabel(title)
        .help(title)
    }
}


/// The outline outlives its reusable header rows. Only the visible sidebar participates in Tab.
@MainActor
final class FolderListFocus {
    weak var outline: NSOutlineView?
    var hasNavigableRows = true
}

private struct FolderSidebarSelectionStyle: NSViewRepresentable {
    let navigation: FolderListFocus

    func makeNSView(context: Context) -> SelectionView {
        let view = SelectionView()
        view.navigation = navigation
        return view
    }

    func updateNSView(_ view: SelectionView, context: Context) {}

    final class SelectionView: NSView {
        weak var navigation: FolderListFocus?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return }
            var ancestor = superview
            while let view = ancestor {
                if let outline = view as? NSOutlineView {
                    // Keep native row selection and keyboard navigation, using the sidebar's own highlight.
                    outline.selectionHighlightStyle = .none
                    navigation?.outline = outline
                    return
                }
                ancestor = view.superview
            }
        }
    }
}
