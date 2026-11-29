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
    @State private var drag = PaneDragController<OrderItem>(canMove: { $0.group == $1.group })
    @State private var listings: [ListingKey: FolderListing] = [:]
    @State private var expandedOpenFolders: Set<UUID> = []
    @AppStorage("reviewFolderSidebarOpenExpanded") private var openExpanded = true
    @AppStorage("reviewFolderSidebarFavoritesExpanded") private var favoritesExpanded = true
    @AppStorage("reviewFolderSidebarBrowseExpanded") private var browseExpanded = true
    @AppStorage("reviewFolderSidebarSectionOrder") private var storedSectionOrder = ""
    @AppStorage("reviewFolderSidebarBrowseBranches") private var storedBrowseExpansion: Data = Data()

    var body: some View {
        let rows = sidebarRows
        let observesListings = isPaneVisible && !workspace.isQuitting
        let observedOpenTabs = observesListings ? rows.open.map(\.tab).filter { workspace.listsSidebarChildren(in: $0) } : []
        let visibleIDs = rows.visibleIDs
        folderList(rows, visibleIDs: visibleIDs)
            .background {
                ZStack {
                    ForEach(observesListings ? rows.browse.filter { $0.isExpanded } : []) { node in
                        let revision = workspace.browseFolderRevision
                        Color.clear.task(id: revision) {
                            await monitorListing(.browse(node.id), version: .browse(revision), path: node.reference.path,
                                                 updates: workspace.browseFolderUpdates(node.reference, within: node.root))
                        }
                    }
                    ForEach(observedOpenTabs) { tab in
                        let lease = tab.lease
                        let identity = ObjectIdentifier(lease)
                        Color.clear.task(id: identity) {
                            await monitorListing(.open(tab.id), version: .open(identity), path: lease.url.path,
                                                 updates: workspace.openFolderChildrenUpdates(lease))
                        }
                    }
                }
                .accessibilityHidden(true)
                .allowsHitTesting(false)
            }
        .disabled(workspace.hasReviewModal || workspace.isQuitting)
        .onChange(of: listFocused) { _, focused in onFocusChange(focused) }
        .onChange(of: isPaneVisible) { _, visible in
            if !visible {
                listFocused = false
                drag.cancel()
            }
        }
        .onChange(of: workspace.activeID, initial: true) { _, _ in synchronizeSelection(visibleIDs: visibleIDs) }
        .onChange(of: visibleIDs) { previous, ids in
            if let selection, !ids.contains(selection) {
                synchronizeSelection(visibleIDs: ids)
            } else if selection == nil, let active = workspace.activeID.map(RowID.open),
                      !previous.contains(active), ids.contains(active) {
                synchronizeSelection(visibleIDs: ids)
            }
        }
        .onChange(of: workspace.browseFolders.map(\.path)) { _, roots in
            let expanded = expandedBranches
            let retained = expanded.filter { roots.contains($0.root) }
            if retained != expanded { saveExpansion(retained) }
            listings = listings.filter { key, _ in
                guard case .browse(let branch) = key else { return true }
                return roots.contains(branch.root)
            }
        }
        .onChange(of: workspace.tabs.map(\.id)) { _, ids in
            expandedOpenFolders.formIntersection(ids)
            listings = listings.filter { key, _ in
                guard case .open(let id) = key else { return true }
                return ids.contains(id)
            }
        }
        .onDisappear {
            if listFocused { onFocusChange(false) }
            drag.cancel()
        }
    }

    enum FolderSection: String, CaseIterable, Identifiable, Sendable {
        case open, favorites, browse

        var id: Self { self }
        var title: String {
            switch self {
            case .open: "Open Folders"
            case .favorites: "Favorites"
            case .browse: "Browse Folders"
            }
        }
        var addTitle: String {
            switch self {
            case .open: "Open Folder…"
            case .favorites: "Add Favorite…"
            case .browse: "Add Browse Folder…"
            }
        }
        var emptyTitle: String {
            switch self {
            case .open: "No folders open"
            case .favorites: "No favorites"
            case .browse: "No browse folders"
            }
        }
    }

    private enum RowID: Hashable {
        case open(UUID)
        case openChild(parent: UUID, path: String)
        case favorite(String)
        case browse(BrowseBranch)

        var savedPath: String? {
            switch self {
            case .open: nil
            case .openChild(_, let path): URL(filePath: path, directoryHint: .isDirectory).standardizedFileURL.path
            case .favorite(let path): path
            case .browse(let branch): branch.path
            }
        }

        var belongsToOpenFolder: Bool {
            switch self {
            case .open, .openChild: true
            case .favorite, .browse: false
            }
        }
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
        let browse: [BrowseNode]

        var visibleIDs: Set<RowID> {
            var ids = Set(favorites.map { RowID.favorite($0.path) })
            ids.formUnion(browse.map { .browse($0.id) })
            for folder in open {
                ids.insert(.open(folder.id))
                ids.formUnion(folder.visibleChildren.map(folder.rowID(for:)))
            }
            return ids
        }
    }

    private struct BrowseBranch: Hashable, Codable {
        let root: String
        let path: String
    }

    private struct BrowseNode: Identifiable {
        let reference: FolderReference
        let root: FolderReference
        let depth: Int
        let parent: BrowseBranch?
        let isExpanded: Bool

        var id: BrowseBranch { BrowseBranch(root: root.path, path: reference.path) }
    }

    private enum ListingKey: Hashable {
        case open(UUID)
        case browse(BrowseBranch)
    }

    private enum ListingVersion: Equatable {
        case open(ObjectIdentifier)
        case browse(Int)
    }

    private struct FolderListing {
        let version: ListingVersion
        let content: ListingContent
    }

    private enum ListingContent {
        case folders([FolderReference])
        case unavailable(String)
    }

    enum OrderItem: Hashable, Sendable {
        case section(FolderSection)
        case open(UUID)
        case favorite(String)
        case browseRoot(String)

        var group: FolderSection? {
            switch self {
            case .section: nil
            case .open: .open
            case .favorite: .favorites
            case .browseRoot: .browse
            }
        }
    }

    private var sectionOrder: [FolderSection] {
        let saved = storedSectionOrder.split(separator: ",").compactMap { FolderSection(rawValue: String($0)) }
        return (saved + FolderSection.allCases).reduce(into: []) { order, section in
            if !order.contains(section) { order.append(section) }
        }
    }

    private var sidebarRows: SidebarRows {
        let open = openExpanded ? workspace.tabs.map { tab in
            OpenFolderRows(id: tab.id, tab: tab, children: openChildren(of: tab),
                           isExpanded: expandedOpenFolders.contains(tab.id))
        } : []
        return SidebarRows(open: open, favorites: favoritesExpanded ? workspace.favorites : [],
                           browse: browseExpanded && !workspace.isQuitting ? browseNodes : [])
    }

    private func folderList(_ rows: SidebarRows, visibleIDs: Set<RowID>) -> some View {
        let favoritePaths = Set(workspace.favorites.map(\.path))
        let sections = sectionOrder
        return List(selection: Binding(get: {
            selection.flatMap { visibleIDs.contains($0) ? $0 : nil }
        }, set: { select($0, visibleIDs: visibleIDs) })) {
            ForEach(sections) { section in
                Section {
                    sectionHeader(section, configuresSelection: section == sections.first)
                    if expansion(for: section).wrappedValue {
                        switch section {
                        case .open:
                            if rows.open.isEmpty { sectionPlaceholder(section) }
                            ForEach(rows.open) { folder in
                                selectableRow(.open(folder.id)) {
                                    openRow(folder, favoritePaths: favoritePaths)
                                }
                                ForEach(folder.visibleChildren) { child in
                                    selectableRow(folder.rowID(for: child)) {
                                        openChildRow(child, of: folder.tab)
                                    }
                                }
                            }
                        case .favorites:
                            if rows.favorites.isEmpty { sectionPlaceholder(section) }
                            ForEach(rows.favorites) { reference in
                                selectableRow(.favorite(reference.path)) { favoriteRow(reference) }
                            }
                        case .browse:
                            if rows.browse.isEmpty { sectionPlaceholder(section) }
                            ForEach(rows.browse) { node in
                                selectableRow(.browse(node.id)) { browseRow(node, favoritePaths: favoritePaths) }
                                if node.isExpanded {
                                    browseStatus(node)
                                }
                            }
                        }
                    }
                }
                .listSectionSeparator(.visible, edges: .bottom)
            }
        }
        .listStyle(.sidebar)
        .contentMargins(.horizontal, 0, for: .scrollContent)
        .scrollContentBackground(.hidden)
        .foregroundStyle(ReviewTheme.text(in: colorScheme))
        .controlSize(.small)
        .environment(\.defaultMinListRowHeight, 24)
        .focused($listFocused)
        .onKeyPress(.return, phases: .down) { _ in
            guard let selection, visibleIDs.contains(selection) else { return .ignored }
            return activate(selection, rows: rows)
        }
        .onKeyPress(.rightArrow, phases: .down) { _ in
            if case .open(let id) = selection, let folder = rows.open.first(where: { $0.id == id }),
               !folder.children.isEmpty, !folder.isExpanded {
                setOpenFolderExpanded(true, tab: folder.tab)
                return .handled
            }
            guard let node = selectedBrowseNode(in: rows.browse), !node.isExpanded else { return .ignored }
            setExpanded(true, node: node)
            return .handled
        }
        .onKeyPress(.leftArrow, phases: .down) { _ in
            if case .openChild(let id, _) = selection {
                select(.open(id), visibleIDs: visibleIDs)
                return .handled
            }
            if case .open(let id) = selection, let folder = rows.open.first(where: { $0.id == id }),
               !folder.children.isEmpty, folder.isExpanded {
                setOpenFolderExpanded(false, tab: folder.tab)
                return .handled
            }
            guard let node = selectedBrowseNode(in: rows.browse) else { return .ignored }
            if node.isExpanded {
                setExpanded(false, node: node)
            } else if let parent = node.parent {
                select(.browse(parent), visibleIDs: visibleIDs)
            } else {
                return .ignored
            }
            return .handled
        }
        .accessibilityLabel("Folders")
        .accessibilityIdentifier("folderSidebar")
    }

    private func selectableRow<Content: View>(_ row: RowID, @ViewBuilder content: () -> Content) -> some View {
        content()
            .foregroundStyle(ReviewTheme.text(in: colorScheme, selected: selection == row))
            .reviewPhotoDrop(workspace: workspace, into: dropFolder(for: row))
            .tag(row)
            .listRowBackground(
                RoundedRectangle(cornerRadius: 7)
                    .fill(Color.primary.opacity(selection == row ? (listFocused ? 0.17 : 0.10) : 0))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
            )
    }

    private func dropFolder(for row: RowID) -> URL? {
        if case .open(let id) = row { return workspace.tabs.first { $0.id == id }?.lease.url }
        return row.savedPath.map { URL(filePath: $0, directoryHint: .isDirectory) }
    }

    private func sectionHeader(_ section: FolderSection, configuresSelection: Bool) -> some View {
        let reorder = reordering(.section(section))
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
            if configuresSelection {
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

    private func reordering(_ item: OrderItem) -> PaneReordering<OrderItem> {
        let order = items(in: item.group)
        func step(by offset: Int) -> (() -> Void)? {
            guard let index = order.firstIndex(of: item), order.indices.contains(index + offset) else { return nil }
            let target = order[index + offset]
            return { move(item, relativeTo: target, edge: offset < 0 ? .top : .bottom) }
        }
        return PaneReordering(item: item, drag: drag, spansListSection: item.group == nil,
                              moveUp: step(by: -1), moveDown: step(by: 1)) { source, edge in
            move(source, relativeTo: item, edge: edge)
        }
    }

    private func items(in group: FolderSection?) -> [OrderItem] {
        switch group {
        case nil: sectionOrder.map(OrderItem.section)
        case .open: workspace.tabs.map { .open($0.id) }
        case .favorites: workspace.favorites.map { .favorite($0.path) }
        case .browse: workspace.browseFolders.map { .browseRoot($0.path) }
        }
    }

    private func move(_ source: OrderItem, relativeTo target: OrderItem, edge: VerticalEdge) {
        guard !workspace.hasReviewModal, !workspace.isQuitting,
              source != target, source.group == target.group else { return }
        let order = items(in: source.group)
        guard order.contains(source), let index = order.firstIndex(of: target) else { return }
        let insertion = edge == .top ? index : index + 1
        let before = order.indices.contains(insertion) ? order[insertion] : nil
        guard before != source else { return }
        switch source {
        case .section(let section):
            let targetSection: FolderSection?
            if case .section(let section) = before { targetSection = section } else { targetSection = nil }
            var reordered = sectionOrder
            guard reordered.moveSidebarItems([section], before: targetSection, by: \.self) else { return }
            storedSectionOrder = reordered.map(\.rawValue).joined(separator: ",")
        case .open(let id):
            let targetID: UUID?
            if case .open(let id) = before { targetID = id } else { targetID = nil }
            workspace.moveOpenFolders([id], before: targetID)
        case .favorite(let path):
            let targetPath: String?
            if case .favorite(let path) = before { targetPath = path } else { targetPath = nil }
            workspace.moveFavorites([path], before: targetPath)
        case .browseRoot(let path):
            let targetPath: String?
            if case .browseRoot(let path) = before { targetPath = path } else { targetPath = nil }
            workspace.moveBrowseFolders([path], before: targetPath)
        }
    }

    private func expansion(for section: FolderSection) -> Binding<Bool> {
        switch section {
        case .open: $openExpanded
        case .favorites: $favoritesExpanded
        case .browse: $browseExpanded
        }
    }

    private func addFolder(to section: FolderSection) {
        switch section {
        case .open: workspace.openFolder(fromSidebar: window == .preview)
        case .favorites: workspace.chooseSidebarFavorite()
        case .browse: workspace.chooseBrowseFolders()
        }
    }

    private func select(_ row: RowID?, visibleIDs: Set<RowID>) {
        guard selection != row, !workspace.hasReviewModal, !workspace.isQuitting else { return }
        if let row {
            guard visibleIDs.contains(row) else { return }
        } else if let selection, !visibleIDs.contains(selection) {
            return
        }
        selection = row
        // Arrow selection in saved folders and browse locations must not trigger photo scans.
        if case .open(let id)? = row, let tab = workspace.tabs.first(where: { $0.id == id }) {
            workspace.activate(tab)
        } else {
            workspace.cancelSidebarFolderOpen()
        }
    }

    private func clickRow(_ row: RowID, action: () -> Void) {
        guard !workspace.hasReviewModal, !workspace.isQuitting else { return }
        listFocused = true
        selection = row
        action()
    }

    private func activate(_ row: RowID, rows: SidebarRows) -> KeyPress.Result {
        guard !workspace.hasReviewModal, !workspace.isQuitting else { return .ignored }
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
        case .browse(let branch):
            guard let node = rows.browse.first(where: { $0.id == branch }) else { return .ignored }
            openBrowseNode(node)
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

    private func openChildren(of tab: ReviewTab) -> [FolderReference] {
        guard workspace.listsSidebarChildren(in: tab),
              case .folders(let children) = listing(.open(tab.id), version: .open(ObjectIdentifier(tab.lease))) else { return [] }
        return children
    }

    private func listing(_ key: ListingKey, version: ListingVersion) -> ListingContent? {
        guard let listing = listings[key], listing.version == version else { return nil }
        return listing.content
    }

    private func listingVersion(for key: ListingKey) -> ListingVersion? {
        switch key {
        case .open(let id):
            guard openExpanded, let tab = workspace.tabs.first(where: { $0.id == id }),
                  workspace.listsSidebarChildren(in: tab) else { return nil }
            return .open(ObjectIdentifier(tab.lease))
        case .browse(let branch):
            guard browseExpanded, expandedBranches.contains(branch),
                  workspace.browseFolders.contains(where: { $0.path == branch.root }) else { return nil }
            return .browse(workspace.browseFolderRevision)
        }
    }

    private func monitorListing(_ key: ListingKey, version: ListingVersion, path: String,
                                updates: AsyncThrowingStream<[FolderReference], any Error>) async {
        let job = UUID()
        workspace.readingFolderListings[job] = path
        defer { workspace.readingFolderListings.removeValue(forKey: job) }
        do {
            for try await children in updates {
                workspace.readingFolderListings.removeValue(forKey: job)
                guard !Task.isCancelled, !workspace.isQuitting, listingVersion(for: key) == version else { return }
                listings[key] = FolderListing(version: version, content: .folders(children))
            }
        } catch {
            guard !Task.isCancelled, !workspace.isQuitting, listingVersion(for: key) == version else { return }
            listings[key] = FolderListing(version: version, content: .unavailable(error.localizedDescription))
        }
    }

    private func setOpenFolderExpanded(_ expanded: Bool, tab: ReviewTab) {
        if expanded {
            expandedOpenFolders.insert(tab.id)
        } else {
            expandedOpenFolders.remove(tab.id)
            if case .openChild(let parent, _) = selection, parent == tab.id { selection = .open(tab.id) }
        }
    }

    private func openRow(_ folder: OpenFolderRows, favoritePaths: Set<String>) -> some View {
        let tab = folder.tab
        let url = tab.lease.url
        let name = tab.title
        let unavailable = workspace.isSidebarFolderUnavailable(tab)
        let problem = unavailable ? (workspace.folderReconnectProblems[url.path] ?? reviewProblem(for: tab) ?? "Folder unavailable") : nil
        let isFavorite = favoritePaths.contains(url.path)
        let active = workspace.activeID == tab.id
        let favorite = favoriteAction(url, isFavorite: isFavorite)
        let close = FolderSidebarAction(id: .close, title: "Close \(name)", symbol: "xmark") { workspace.close(tab) }
        let disclosure = folder.children.isEmpty ? nil : FolderRowDisclosure(isExpanded: folder.isExpanded) {
            setOpenFolderExpanded(!folder.isExpanded, tab: tab)
        }
        return FolderSidebarRow(name: name, path: url.path,
                                problem: problem, active: active,
                                includesSubfolders: tab.includesSubfolders,
                                disclosure: disclosure, reorder: reordering(.open(tab.id)),
                                openActions: [favorite, close],
                                revealsActionsForKeyboard: listFocused && selection == .open(tab.id), activate: {
            clickRow(.open(tab.id)) { workspace.activate(tab) }
        }) {
            if unavailable { reconnect(url.path, name: name).labelStyle(.iconOnly) }
        }
        .contextMenu {
            if unavailable { reconnect(url.path, name: name) }
            favorite.menuItem
            includeSubfolders(url)
            Button("Close Folder", systemImage: close.symbol, action: close.perform)
            reordering(.open(tab.id)).moveActions
        }
    }

    private func openChildRow(_ child: FolderReference, of tab: ReviewTab) -> some View {
        FolderSidebarRow(name: child.name, path: child.path, problem: workspace.folderReconnectProblems[child.path],
                         indent: indent(1), includesSubfolders: workspace.folderIncludesSubfolders(at: child.url),
                         reservesDisclosureSpace: true, activate: {
            clickRow(.openChild(parent: tab.id, path: child.path)) { workspace.openSidebarChild(child, of: tab) }
        }) { EmptyView() }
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
        return FolderSidebarRow(name: reference.name, path: reference.path, problem: problem,
                                includesSubfolders: workspace.folderIncludesSubfolders(at: url),
                                reorder: reordering(.favorite(reference.path)), activate: {
            clickRow(.favorite(reference.path)) { openFavorite(reference) }
        }) {
            if problem != nil { reconnect(reference.path, name: reference.name).labelStyle(.iconOnly) }
            folderMenu(reference.name) { favoriteActions(reference, url: url, problem: problem) }
        }
        .contextMenu { favoriteActions(reference, url: url, problem: problem) }
    }

    @ViewBuilder
    private func favoriteActions(_ reference: FolderReference, url: URL, problem: String?) -> some View {
        if problem != nil {
            reconnect(reference.path, name: reference.name)
            Button("Retry Open Folder", systemImage: "arrow.clockwise") { retrySavedFolder(reference) }
        } else {
            Button("Open Folder", systemImage: "folder") { workspace.openSidebarFolder(reference) }
        }
        favoriteAction(url, isFavorite: true).menuItem
        includeSubfolders(url)
        reordering(.favorite(reference.path)).moveActions
    }

    private var expandedBranches: Set<BrowseBranch> {
        (try? JSONDecoder().decode(Set<BrowseBranch>.self, from: storedBrowseExpansion)) ?? []
    }

    private func saveExpansion(_ branches: Set<BrowseBranch>) {
        if let data = try? JSONEncoder().encode(branches) { storedBrowseExpansion = data }
    }

    private var browseNodes: [BrowseNode] {
        let expanded = expandedBranches
        return workspace.browseFolders.flatMap { root in
            browseNodes(root, within: root, depth: 0, parent: nil, expanded: expanded)
        }
    }

    private func browseNodes(_ reference: FolderReference, within root: FolderReference, depth: Int,
                             parent: BrowseBranch?, expanded: Set<BrowseBranch>) -> [BrowseNode] {
        let branch = BrowseBranch(root: root.path, path: reference.path)
        let node = BrowseNode(reference: reference, root: root, depth: depth, parent: parent, isExpanded: expanded.contains(branch))
        guard node.isExpanded, case .folders(let children) = browseContent(node) else { return [node] }
        return [node] + children.flatMap {
            browseNodes($0, within: root, depth: depth + 1, parent: node.id, expanded: expanded)
        }
    }

    private func selectedBrowseNode(in tree: [BrowseNode]) -> BrowseNode? {
        guard case .browse(let branch) = selection else { return nil }
        return tree.first { $0.id == branch }
    }

    private func setExpanded(_ expanded: Bool, node: BrowseNode) {
        var branches = expandedBranches
        if expanded {
            branches.insert(node.id)
        } else {
            branches.remove(node.id)
            // Keep the remembered descendants, but discard listings from hidden branches.
            let prefix = node.reference.path.hasSuffix("/") ? node.reference.path : node.reference.path + "/"
            if case .browse(let selected) = selection, selected.root == node.root.path, selected.path.hasPrefix(prefix) {
                selection = .browse(node.id)
            }
            listings = listings.filter { key, _ in
                guard case .browse(let branch) = key, branch.root == node.root.path else { return true }
                return branch != node.id && !branch.path.hasPrefix(prefix)
            }
        }
        saveExpansion(branches)
    }

    private func browseContent(_ node: BrowseNode) -> ListingContent? {
        listing(.browse(node.id), version: .browse(workspace.browseFolderRevision))
    }

    private func openBrowseNode(_ node: BrowseNode) {
        if browseProblem(node) != nil {
            workspace.reconnectBrowseFolder(node.root)
        } else {
            workspace.openSidebarFolder(node.reference, within: node.root)
        }
    }

    private func browseRow(_ node: BrowseNode, favoritePaths: Set<String>) -> some View {
        let name = node.reference.name
        let path = node.reference.path
        let isFavorite = favoritePaths.contains(path)
        let problem = browseProblem(node)
        return FolderSidebarRow(name: name, path: path, problem: problem, indent: indent(node.depth),
                                includesSubfolders: workspace.folderIncludesSubfolders(at: node.reference.url),
                                disclosure: FolderRowDisclosure(isExpanded: node.isExpanded) {
            setExpanded(!node.isExpanded, node: node)
        }, reorder: node.depth == 0 ? reordering(.browseRoot(path)) : nil, activate: {
            clickRow(.browse(node.id)) { openBrowseNode(node) }
        }) {
            if problem != nil {
                Button("Reconnect \(node.root.name)", systemImage: "link") { workspace.reconnectBrowseFolder(node.root) }
                    .labelStyle(.iconOnly)
                    .help("Reconnect \(node.root.name)")
            }
            if node.depth == 0 {
                folderMenu(name) { browseActions(node, isFavorite: isFavorite) }
            }
        }
        .contextMenu { browseActions(node, isFavorite: isFavorite) }
    }

    private func browseProblem(_ node: BrowseNode) -> String? {
        if case .unavailable(let message) = browseContent(node) { return message }
        return workspace.folderReconnectProblems[node.reference.path]
    }

    @ViewBuilder
    private func browseStatus(_ node: BrowseNode) -> some View {
        switch browseContent(node) {
        case nil:
            Text("Reading folders…").font(.caption).foregroundStyle(.secondary)
                .padding(.leading, indent(node.depth + 1))
                .selectionDisabled()
        case .folders(let children) where children.isEmpty:
            placeholder("No subfolders")
                .padding(.leading, indent(node.depth + 1))
        case .unavailable(let message):
            Label(message, systemImage: "exclamationmark.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.leading, indent(node.depth + 1))
                .selectionDisabled()
        default:
            EmptyView()
        }
    }

    @ViewBuilder
    private func browseActions(_ node: BrowseNode, isFavorite: Bool) -> some View {
        Button("Open Folder", systemImage: "folder") { openBrowseNode(node) }
        Button(isFavorite ? "Remove from Favorites" : "Add to Favorites", systemImage: isFavorite ? "star.fill" : "star") {
            workspace.setBrowseFolderFavorite(!isFavorite, node.reference, within: node.root)
        }
        includeSubfolders(URL(filePath: node.reference.path, directoryHint: .isDirectory))
        if node.depth == 0 {
            Divider()
            Button("Remove from Browse Folders", systemImage: "minus") { workspace.removeBrowseFolder(node.root) }
            reordering(.browseRoot(node.reference.path)).moveActions
        }
    }

    private func indent(_ depth: Int) -> CGFloat { CGFloat(min(depth, 5)) * 12 }

    private func folderMenu<Actions: View>(_ name: String, @ViewBuilder actions: () -> Actions) -> some View {
        Menu(content: actions) {
            Image(systemName: "ellipsis")
                .foregroundStyle(.secondary)
                .accessibilityLabel("Actions for \(name)")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .frame(width: PaneIconButton.size, height: PaneIconButton.size)
        .help("Actions for \(name)")
    }

    private func sectionPlaceholder(_ section: FolderSection) -> some View {
        placeholder(section.emptyTitle)
            .listRowInsets(EdgeInsets())
    }

    private func placeholder(_ message: String) -> some View {
        Text(message)
            .font(SidebarTypography.item)
            .foregroundStyle(ReviewTheme.secondaryText(in: colorScheme))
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

private struct FolderRowDisclosure {
    let isExpanded: Bool
    let toggle: () -> Void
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

private enum FolderSidebarLayout {
    static let disclosureWidth: CGFloat = 14
}

private struct FolderSidebarRow<Actions: View>: View {
    let name: String
    let path: String
    let problem: String?
    var active = false
    var indent: CGFloat = 0
    var includesSubfolders = false
    var disclosure: FolderRowDisclosure?
    var reservesDisclosureSpace = false
    var reorder: PaneReordering<FolderSidebarView.OrderItem>?
    var openActions: [FolderSidebarAction] = []
    var revealsActionsForKeyboard = false
    var activate: (() -> Void)? = nil
    @ViewBuilder let actions: () -> Actions

    @State private var isHovered = false
    @FocusState private var focusedAction: FolderSidebarAction.ID?

    var body: some View {
        Group {
            if let reorder {
                row.modifier(reorder)
            } else {
                row
            }
        }
        .padding(.leading, indent)
        .listRowInsets(EdgeInsets(top: 1, leading: 0, bottom: 1, trailing: 0))
    }

    private var row: some View {
        HStack(spacing: 5) {
            if let disclosure {
                let title = disclosure.isExpanded ? "Collapse \(name)" : "Expand \(name)"
                Button(action: disclosure.toggle) {
                    Image(systemName: disclosure.isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: FolderSidebarLayout.disclosureWidth, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(title)
                .help(title)
            } else if reservesDisclosureSpace {
                Color.clear
                    .frame(width: FolderSidebarLayout.disclosureWidth, height: 24)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            interactiveLabel
            actions()
                .imageScale(.small)
                .buttonStyle(.borderless)
                .controlSize(.small)
                .foregroundStyle(.secondary)
            if isHovered || revealsActionsForKeyboard || focusedAction != nil {
                ForEach(openActions) { action in
                    PaneIconButton(title: action.title, symbol: action.symbol, action: action.perform)
                        .focused($focusedAction, equals: action.id)
                }
            }
        }
        .overlay {
            if !openActions.isEmpty {
                FolderRowHoverTracking { isHovered = $0 }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityHidden(true)
            }
        }
    }

    @ViewBuilder private var interactiveLabel: some View {
        if let activate, let reorder {
            folderLabel.overlay {
                reorder.surface(help: "\(folderHelp)\nDrag to reorder", onClick: activate)
            }
            .accessibilityAction { activate() }
            .accessibilityActions {
                reorder.moveActions
                ForEach(openActions) { action in
                    Button(action.title, action: action.perform)
                }
            }
        } else if let activate {
            folderLabel
                .contentShape(Rectangle())
                .simultaneousGesture(TapGesture().onEnded { activate() })
                .accessibilityAction { activate() }
        } else {
            folderLabel
        }
    }

    private var folderLabel: some View {
        HStack(spacing: 6) {
            FolderSidebarGlyph(includesSubfolders: includesSubfolders)
            Text(verbatim: name)
                .font(SidebarTypography.item)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: name))
        .accessibilityValue(Text(verbatim: problem.map { "\(path), \($0)" } ?? path))
        .accessibilityAddTraits(active ? .isSelected : [])
        .help(folderHelp)
    }

    private var folderHelp: String { problem.map { "\(path)\n\($0)" } ?? path }
}

private struct FolderRowHoverTracking: NSViewRepresentable {
    let onHover: (Bool) -> Void

    func makeNSView(context: Context) -> HoverView { HoverView() }

    func updateNSView(_ view: HoverView, context: Context) { view.onHover = onHover }

    final class HoverView: NSView {
        var onHover: ((Bool) -> Void)?
        private var tracksHover = false

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            guard !tracksHover else { return }
            tracksHover = true
            addTrackingArea(NSTrackingArea(rect: .zero,
                                           options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                           owner: self, userInfo: nil))
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func mouseEntered(with event: NSEvent) { onHover?(true) }

        override func mouseExited(with event: NSEvent) { onHover?(false) }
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

private struct FolderSidebarGlyph: View {
    let includesSubfolders: Bool

    var body: some View {
        ZStack {
            if includesSubfolders {
                Image(systemName: "folder").offset(x: 2.5, y: -1.5)
                // Clear the rear outline where it would cross the front folder.
                Image(systemName: "folder.fill")
                    .foregroundStyle(.white)
                    .offset(x: -1.5, y: 1.5)
                    .blendMode(.destinationOut)
                Image(systemName: "folder").offset(x: -1.5, y: 1.5)
            } else {
                Image(systemName: "folder")
            }
        }
        .font(.system(size: includesSubfolders ? 10 : 12))
        .symbolRenderingMode(.monochrome)
        .foregroundStyle(.secondary)
        .compositingGroup()
        .frame(width: 16, height: 15)
        .accessibilityHidden(true)
    }
}
