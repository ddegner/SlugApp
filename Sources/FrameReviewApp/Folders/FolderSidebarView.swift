import AppKit
import SwiftUI

struct FolderSidebarView: View {
    let workspace: Workspace
    var window: ReviewWindow = .contactSheet
    var onFocusChange: (Bool) -> Void = { _ in }

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.reviewPaneIsVisible) private var isPaneVisible
    @State private var selection: RowID?
    @FocusState private var listFocused: Bool
    @State private var openChildren: [UUID: OpenChildrenListing] = [:]
    @State private var expandedOpenFolders: Set<UUID> = []
    @State private var sectionDrag = PaneDragController<FolderSection>()
    @AppStorage("reviewFolderSidebarOpenExpanded") private var openExpanded = true
    @AppStorage("reviewFolderSidebarFavoritesExpanded") private var favoritesExpanded = true
    @AppStorage("reviewFolderSidebarSectionOrder") private var storedSectionOrder = ""

    var body: some View {
        let rows = sidebarRows
        let visibleIDs = rows.visibleIDs
        let observesListings = isPaneVisible && openExpanded && !workspace.isQuitting
        let observedOpenTabs = observesListings
            ? rows.open.map(\.tab).filter { workspace.listsSidebarChildren(in: $0) }
            : []

        folderList(rows, visibleIDs: visibleIDs)
            .background {
                ZStack {
                    ForEach(observedOpenTabs) { tab in
                        let lease = tab.lease
                        let identity = ObjectIdentifier(lease)
                        Color.clear.task(id: identity) {
                            await monitorOpenChildren(for: tab, lease: lease, identity: identity)
                        }
                    }
                }
                .accessibilityHidden(true)
                .allowsHitTesting(false)
            }
            .disabled(isInteractionBlocked)
            .onChange(of: listFocused) { _, focused in onFocusChange(focused) }
            .onChange(of: isPaneVisible) { _, visible in
                if !visible {
                    listFocused = false
                    sectionDrag.cancel()
                }
            }
            .onChange(of: isInteractionBlocked) { _, blocked in
                if blocked { sectionDrag.cancel() }
            }
            .onChange(of: workspace.activeID, initial: true) { _, _ in
                synchronizeSelection(visibleIDs: visibleIDs)
            }
            .onChange(of: visibleIDs) { previous, ids in
                if let selection, !ids.contains(selection) {
                    synchronizeSelection(visibleIDs: ids)
                } else if selection == nil, let active = workspace.activeID.map(RowID.open),
                          !previous.contains(active), ids.contains(active) {
                    synchronizeSelection(visibleIDs: ids)
                }
            }
            .onChange(of: workspace.tabs.map(\.id)) { _, ids in
                let valid = Set(ids)
                expandedOpenFolders.formIntersection(valid)
                openChildren = openChildren.filter { valid.contains($0.key) }
            }
            .onDisappear {
                sectionDrag.cancel()
                if listFocused { onFocusChange(false) }
            }
    }

    enum FolderSection: String, CaseIterable, Identifiable, Sendable {
        case open, favorites

        var id: Self { self }

        var title: String {
            switch self {
            case .open: "Open Folders"
            case .favorites: "Favorites"
            }
        }

        var addTitle: String {
            switch self {
            case .open: "Open Folder…"
            case .favorites: "Add Favorite…"
            }
        }

        var emptyTitle: String {
            switch self {
            case .open: "No folders open"
            case .favorites: "No favorites"
            }
        }
    }

    enum RowID: Hashable {
        case open(UUID)
        case openChild(parent: UUID, path: String)
        case favorite(String)

        var savedPath: String? {
            switch self {
            case .open: nil
            case .openChild(_, let path): URL(filePath: path, directoryHint: .isDirectory).standardizedFileURL.path
            case .favorite(let path): path
            }
        }

        var belongsToOpenFolder: Bool {
            switch self {
            case .open, .openChild: true
            case .favorite: false
            }
        }
    }

    private struct OpenChildrenListing {
        let lease: ObjectIdentifier
        let folders: [FolderReference]
    }

    private struct OpenFolderRows: Identifiable {
        let id: UUID
        let tab: ReviewTab
        let children: [FolderReference]
        let isExpanded: Bool

        var visibleChildren: [FolderReference] { isExpanded ? children : [] }

        func rowID(for child: FolderReference) -> RowID { .openChild(parent: id, path: child.path) }
    }

    private struct SidebarRows {
        let open: [OpenFolderRows]
        let favorites: [FolderReference]
        let openExpanded: Bool
        let favoritesExpanded: Bool

        var visibleIDs: Set<RowID> {
            var ids = favoritesExpanded ? Set(favorites.map { RowID.favorite($0.path) }) : []
            if openExpanded {
                for folder in open {
                    ids.insert(.open(folder.id))
                    ids.formUnion(folder.visibleChildren.map(folder.rowID(for:)))
                }
            }
            return ids
        }
    }

    private var isInteractionBlocked: Bool { workspace.hasReviewModal || workspace.isQuitting }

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

    private var sidebarRows: SidebarRows {
        let open = workspace.tabs.map { tab in
            OpenFolderRows(
                id: tab.id,
                tab: tab,
                children: children(of: tab),
                isExpanded: expandedOpenFolders.contains(tab.id)
            )
        }
        return SidebarRows(open: open, favorites: workspace.favorites,
                           openExpanded: openExpanded, favoritesExpanded: favoritesExpanded)
    }

    private func folderList(_ rows: SidebarRows, visibleIDs: Set<RowID>) -> some View {
        let favoritePaths = Set(workspace.favorites.map(\.path))
        let sections = sectionOrder
        return List(selection: Binding(
            get: { selection.flatMap { visibleIDs.contains($0) ? $0 : nil } },
            set: { select($0, visibleIDs: visibleIDs) }
        )) {
            ForEach(sections) { section in
                Section {
                    sectionHeader(section)
                    if expansion(for: section).wrappedValue {
                        sectionContent(section, rows: rows, favoritePaths: favoritePaths)
                    }
                }
                .listSectionSeparator(.visible, edges: .bottom)
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .paneDropContainer(sectionDrag)
        .focused($listFocused)
        .onKeyPress(.return, phases: .down) { _ in
            guard let selection, visibleIDs.contains(selection) else { return .ignored }
            return activate(selection, rows: rows)
        }
        .onKeyPress(.rightArrow, phases: .down) { _ in
            guard let selection, visibleIDs.contains(selection),
                  case .open(let id) = selection,
                  let folder = rows.open.first(where: { $0.id == id }),
                  !folder.isExpanded else { return .ignored }
            setOpenFolderExpanded(true, tab: folder.tab)
            return .handled
        }
        .onKeyPress(.leftArrow, phases: .down) { _ in
            guard let selection, visibleIDs.contains(selection) else { return .ignored }
            if case .openChild(let id, _) = selection {
                select(.open(id), visibleIDs: visibleIDs)
                return .handled
            }
            guard case .open(let id) = selection,
                  let folder = rows.open.first(where: { $0.id == id }),
                  !folder.children.isEmpty, folder.isExpanded else { return .ignored }
            setOpenFolderExpanded(false, tab: folder.tab)
            return .handled
        }
        .accessibilityLabel("Folders")
        .accessibilityIdentifier("folderSidebar")
    }

    @ViewBuilder
    private func sectionContent(
        _ section: FolderSection, rows: SidebarRows, favoritePaths: Set<String>
    ) -> some View {
        switch section {
        case .open:
            if rows.open.isEmpty {
                sectionPlaceholder(section)
            } else {
                ForEach(rows.open) { folder in
                    selectableRow(.open(folder.id)) {
                        if folder.children.isEmpty {
                            openRow(folder, favoritePaths: favoritePaths)
                                .paneSectionMember(.open, id: RowID.open(folder.id), drag: sectionDrag)
                        } else {
                            DisclosureGroup(isExpanded: openFolderExpansion(for: folder.tab)) {
                                ForEach(folder.children) { child in
                                    selectableRow(folder.rowID(for: child)) {
                                        openChildRow(child, of: folder.tab)
                                            .paneSectionMember(.open, id: folder.rowID(for: child), drag: sectionDrag)
                                    }
                                }
                            } label: {
                                openRow(folder, favoritePaths: favoritePaths)
                                    .paneSectionMember(.open, id: RowID.open(folder.id), drag: sectionDrag)
                            }
                        }
                    }
                }
                .onMove(perform: moveOpenFolders)
            }
        case .favorites:
            if rows.favorites.isEmpty {
                sectionPlaceholder(section)
            } else {
                ForEach(rows.favorites) { reference in
                    selectableRow(.favorite(reference.path)) {
                        favoriteRow(reference)
                            .paneSectionMember(.favorites, id: RowID.favorite(reference.path), drag: sectionDrag)
                    }
                }
                .onMove(perform: moveFavorites)
            }
        }
    }

    private func selectableRow<Content: View>(_ row: RowID, @ViewBuilder content: () -> Content) -> some View {
        content()
            .foregroundStyle(ReviewTheme.text(in: colorScheme, selected: selection == row))
            .tag(row)
            .listRowBackground(
                RoundedRectangle(cornerRadius: 7)
                    .fill(Color.primary.opacity(selection == row ? (listFocused ? 0.17 : 0.10) : 0))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
            )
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
                                help: section == .open && window == .contactSheet ? workspace.shortcutHelp("Open Folder", for: .openFolder) : nil) {
                addFolder(to: section)
            }
            .accessibilityIdentifier("folders-add-\(section.rawValue)")
        }
        .background {
            if section == .open {
                FolderSidebarSelectionStyle()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .modifier(reorder)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("folders-section-\(section.rawValue)")
        .listRowInsets(EdgeInsets())
        .selectionDisabled()
    }

    private func expansion(for section: FolderSection) -> Binding<Bool> {
        switch section {
        case .open: $openExpanded
        case .favorites: $favoritesExpanded
        }
    }

    private func openFolderExpansion(for tab: ReviewTab) -> Binding<Bool> {
        Binding(
            get: { expandedOpenFolders.contains(tab.id) },
            set: { setOpenFolderExpanded($0, tab: tab) }
        )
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
              let move = Self.moveTarget(from: offsets, to: destination, in: workspace.tabs.map(\.id)) else { return }
        workspace.moveOpenFolders(move.moving, before: move.before)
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

    private func select(_ row: RowID?, visibleIDs: Set<RowID>) {
        guard selection != row, !isInteractionBlocked else { return }
        if let row {
            guard visibleIDs.contains(row) else { return }
        } else if let selection, !visibleIDs.contains(selection) {
            return
        }
        selection = row
        // Arrow selection in saved folders and open children must not trigger photo scans.
        if case .open(let id)? = row, let tab = workspace.tabs.first(where: { $0.id == id }) {
            workspace.activate(tab)
        } else {
            workspace.cancelSidebarFolderOpen()
        }
    }

    private func clickRow(_ row: RowID, action: () -> Void) {
        guard !isInteractionBlocked else { return }
        listFocused = true
        selection = row
        action()
    }

    private func activate(_ row: RowID, rows: SidebarRows) -> KeyPress.Result {
        guard !isInteractionBlocked else { return .ignored }
        switch row {
        case .open(let id):
            guard let tab = workspace.tabs.first(where: { $0.id == id }) else { return .ignored }
            if workspace.isSidebarFolderUnavailable(tab) {
                workspace.reconnectSidebarFolder(at: tab.lease.url.path)
            } else {
                workspace.activate(tab)
            }
        case .openChild(let id, let path):
            guard let folder = rows.open.first(where: { $0.id == id }),
                  let child = folder.visibleChildren.first(where: { $0.path == path }) else { return .ignored }
            workspace.openSidebarChild(child, of: folder.tab)
        case .favorite(let path):
            guard let reference = rows.favorites.first(where: { $0.path == path }) else { return .ignored }
            openFavorite(reference)
        }
        return .handled
    }

    private func synchronizeSelection(visibleIDs: Set<RowID>) {
        guard let tab = workspace.activeTab else {
            if let selection, selection.belongsToOpenFolder || !visibleIDs.contains(selection) { self.selection = nil }
            return
        }
        if let selection, selection.savedPath == tab.lease.url.path, visibleIDs.contains(selection) { return }
        let active = RowID.open(tab.id)
        selection = visibleIDs.contains(active) ? active : nil
    }

    private func children(of tab: ReviewTab) -> [FolderReference] {
        guard workspace.listsSidebarChildren(in: tab),
              let listing = openChildren[tab.id],
              listing.lease == ObjectIdentifier(tab.lease) else { return [] }
        return listing.folders
    }

    private func monitorOpenChildren(for tab: ReviewTab, lease: FolderLease, identity: ObjectIdentifier) async {
        let id = tab.id
        let job = UUID()
        workspace.readingFolderListings[job] = lease.url.path
        defer { workspace.readingFolderListings.removeValue(forKey: job) }
        do {
            for try await folders in workspace.openFolderChildrenUpdates(lease) {
                workspace.readingFolderListings.removeValue(forKey: job)
                guard !Task.isCancelled, !workspace.isQuitting,
                      workspace.tabs.contains(where: {
                          $0.id == id && ObjectIdentifier($0.lease) == identity && workspace.listsSidebarChildren(in: $0)
                      }) else { return }
                openChildren[id] = OpenChildrenListing(lease: identity, folders: folders)
            }
        } catch {
            if !Task.isCancelled { openChildren.removeValue(forKey: id) }
        }
    }

    private func setOpenFolderExpanded(_ expanded: Bool, tab: ReviewTab) {
        guard !isInteractionBlocked else { return }
        if expanded {
            expandedOpenFolders.insert(tab.id)
        } else {
            expandedOpenFolders.remove(tab.id)
            if case .openChild(let parent, _) = selection, parent == tab.id {
                selection = .open(tab.id)
            }
        }
    }

    private func openRow(_ folder: OpenFolderRows, favoritePaths: Set<String>) -> some View {
        let tab = folder.tab
        let url = tab.lease.url
        let name = tab.title
        let unavailable = workspace.isSidebarFolderUnavailable(tab)
        let problem = unavailable
            ? (workspace.folderReconnectProblems[url.path] ?? reviewProblem(for: tab) ?? "Folder unavailable")
            : nil
        let isFavorite = favoritePaths.contains(url.path)
        let favorite = favoriteAction(url, isFavorite: isFavorite)
        let close = FolderSidebarAction(id: .close, title: "Close \(name)", symbol: "xmark") { workspace.close(tab) }
        let openIDs = workspace.tabs.map(\.id)
        let moveUp = moveAction(for: tab.id, offset: -1, in: openIDs) { workspace.moveOpenFolders([tab.id], before: $0) }
        let moveDown = moveAction(for: tab.id, offset: 1, in: openIDs) { workspace.moveOpenFolders([tab.id], before: $0) }

        return FolderSidebarRow(
            name: name,
            path: url.path,
            problem: problem,
            active: workspace.activeID == tab.id,
            includesSubfolders: tab.includesSubfolders,
            hoverActions: [favorite, close],
            revealsActionsForKeyboard: listFocused && selection == .open(tab.id),
            moveUp: moveUp,
            moveDown: moveDown,
            activate: { clickRow(.open(tab.id)) { workspace.activate(tab) } }
        ) {
            if unavailable { reconnect(url.path, name: name).labelStyle(.iconOnly) }
        }
        .reviewPhotoDrop(workspace: workspace, into: url)
        .contextMenu {
            if unavailable { reconnect(url.path, name: name) }
            favorite.menuItem
            includeSubfolders(url)
            Button("Close Folder", systemImage: close.symbol, action: close.perform)
            moveMenuItems(up: moveUp, down: moveDown)
        }
    }

    private func openChildRow(_ child: FolderReference, of tab: ReviewTab) -> some View {
        let url = child.url
        return FolderSidebarRow(
            name: child.name,
            path: child.path,
            problem: workspace.folderReconnectProblems[child.path],
            includesSubfolders: workspace.folderIncludesSubfolders(at: url),
            activate: {
                clickRow(.openChild(parent: tab.id, path: child.path)) {
                    workspace.openSidebarChild(child, of: tab)
                }
            }
        ) { EmptyView() }
        .reviewPhotoDrop(workspace: workspace, into: url)
        .contextMenu {
            Button("Open Folder", systemImage: "folder") { workspace.openSidebarChild(child, of: tab) }
            includeSubfolders(url)
        }
    }

    private func openFavorite(_ reference: FolderReference) {
        if savedProblem(at: reference.path) != nil {
            workspace.reconnectSidebarFolder(at: reference.path)
        } else {
            workspace.openSidebarFolder(reference)
        }
    }

    private func favoriteRow(_ reference: FolderReference) -> some View {
        let url = URL(filePath: reference.path, directoryHint: .isDirectory)
        let problem = savedProblem(at: reference.path)
        let favoritePaths = workspace.favorites.map(\.path)
        let moveUp = moveAction(for: reference.path, offset: -1, in: favoritePaths) { workspace.moveFavorites([reference.path], before: $0) }
        let moveDown = moveAction(for: reference.path, offset: 1, in: favoritePaths) { workspace.moveFavorites([reference.path], before: $0) }

        return FolderSidebarRow(
            name: reference.name,
            path: reference.path,
            problem: problem,
            includesSubfolders: workspace.folderIncludesSubfolders(at: url),
            moveUp: moveUp,
            moveDown: moveDown,
            activate: { clickRow(.favorite(reference.path)) { openFavorite(reference) } }
        ) {
            if problem != nil { reconnect(reference.path, name: reference.name).labelStyle(.iconOnly) }
            folderMenu(reference.name) {
                favoriteActions(reference, url: url, problem: problem, moveUp: moveUp, moveDown: moveDown)
            }
        }
        .reviewPhotoDrop(workspace: workspace, into: url)
        .contextMenu {
            favoriteActions(reference, url: url, problem: problem, moveUp: moveUp, moveDown: moveDown)
        }
    }

    @ViewBuilder
    private func favoriteActions(
        _ reference: FolderReference, url: URL, problem: String?,
        moveUp: (() -> Void)?, moveDown: (() -> Void)?
    ) -> some View {
        if problem != nil {
            reconnect(reference.path, name: reference.name)
            Button("Retry Open Folder", systemImage: "arrow.clockwise") { retrySavedFolder(reference) }
        } else {
            Button("Open Folder", systemImage: "folder") { workspace.openSidebarFolder(reference) }
        }
        favoriteAction(url, isFavorite: true).menuItem
        includeSubfolders(url)
        moveMenuItems(up: moveUp, down: moveDown)
    }

    private func folderMenu<Actions: View>(_ name: String, @ViewBuilder actions: () -> Actions) -> some View {
        Menu(content: actions) {
            Image(systemName: "ellipsis")
                .foregroundStyle(.secondary)
                .accessibilityLabel("Actions for \(name)")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .frame(width: SidebarRowIconButton.size, height: SidebarRowIconButton.size)
        .help("Actions for \(name)")
    }

    private func sectionPlaceholder(_ section: FolderSection) -> some View {
        Text(section.emptyTitle)
            .font(SidebarTypography.item)
            .foregroundStyle(.secondary)
            .paneSectionMember(section, id: "placeholder", drag: sectionDrag)
            .selectionDisabled()
    }

    private func savedProblem(at path: String) -> String? {
        workspace.folderReconnectProblems[path]
            ?? workspace.tabs.first(where: { $0.lease.url.path == path }).flatMap(reviewProblem)
    }

    private func reviewProblem(for tab: ReviewTab) -> String? {
        tab.isDriveDisconnected ? "Drive disconnected" : tab.scanError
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
    let name: String
    let path: String
    let problem: String?
    var active = false
    var includesSubfolders = false
    var hoverActions: [FolderSidebarAction] = []
    var revealsActionsForKeyboard = false
    var moveUp: (() -> Void)? = nil
    var moveDown: (() -> Void)? = nil
    let activate: () -> Void
    @ViewBuilder let actions: () -> Actions

    @State private var isHovered = false
    @FocusState private var focusedAction: FolderSidebarAction.ID?

    var body: some View {
        HStack(spacing: 4) {
            HStack(spacing: 6) {
                FolderSidebarIcon(includesSubfolders: includesSubfolders)
                Text(verbatim: name)
                    .font(SidebarTypography.item)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
            .contentShape(Rectangle())
            .simultaneousGesture(TapGesture().onEnded { activate() })
            .accessibilityElement(children: .combine)
            .accessibilityLabel(Text(verbatim: name))
            .accessibilityValue(Text(verbatim: problem.map { "\(path), \($0)" } ?? path))
            .accessibilityAddTraits(active ? .isSelected : [])
            .accessibilityAction { activate() }
            .accessibilityActions {
                if let moveUp { Button("Move Up", action: moveUp) }
                if let moveDown { Button("Move Down", action: moveDown) }
                ForEach(hoverActions) { action in
                    Button(action.title, action: action.perform)
                }
            }
            .help(problem.map { "\(path)\n\($0)" } ?? path)

            actions()
                .imageScale(.small)
                .buttonStyle(.borderless)
                .controlSize(.small)
                .foregroundStyle(.secondary)

            if isHovered || revealsActionsForKeyboard || focusedAction != nil {
                ForEach(hoverActions) { action in
                    SidebarRowIconButton(title: action.title, symbol: action.symbol, action: action.perform)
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
                .foregroundStyle(.secondary)
                .frame(width: Self.size, height: Self.size)
                .contentShape(Rectangle())
        }
        .buttonStyle(ReviewToolbarPressStyle())
        .controlSize(.small)
        .accessibilityLabel(title)
        .help(title)
    }
}


private struct FolderSidebarSelectionStyle: NSViewRepresentable {
    func makeNSView(context: Context) -> SelectionView { SelectionView() }

    func updateNSView(_ view: SelectionView, context: Context) {}

    final class SelectionView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return }
            var ancestor = superview
            while let view = ancestor {
                if let outline = view as? NSOutlineView {
                    // Keep native row selection and keyboard navigation, using the sidebar's own highlight.
                    outline.selectionHighlightStyle = .none
                    return
                }
                ancestor = view.superview
            }
        }
    }
}
