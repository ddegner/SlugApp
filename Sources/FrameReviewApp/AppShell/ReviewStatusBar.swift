import SwiftUI

enum ReviewStatusBarItem: String, Identifiable {
    case progress, statusMessages, folderPath, findMatches, browseOnly, thumbnailSize, photoCount
    case linkZoom, previewZoom, framePosition, log

    var id: Self { self }

    var title: String {
        switch self {
        case .progress: "Progress"
        case .statusMessages: "Status Messages"
        case .folderPath: "Folder Path"
        case .findMatches: "Find Matches"
        case .browseOnly: "Browse Only"
        case .thumbnailSize: "Thumbnail Size"
        case .photoCount: "Photos in View"
        case .linkZoom: "Link Zoom"
        case .previewZoom: "Zoom"
        case .framePosition: "Frame Position"
        case .log: "Issues and Log"
        }
    }
}

extension ReviewWindow {
    var statusBarLayoutKey: String { "reviewStatusBar.\(rawValue).layout" }

    fileprivate var statusBarItems: [ReviewStatusBarItem] {
        [.progress, .statusMessages, .folderPath] + statusBarControls + [.log]
    }

    fileprivate var statusBarControls: [ReviewStatusBarItem] {
        switch self {
        case .contactSheet:
            [.findMatches, .browseOnly, .thumbnailSize, .photoCount]
        case .preview:
            [.linkZoom, .previewZoom, .framePosition]
        }
    }

    fileprivate var statusBarControlSpacing: CGFloat { self == .preview ? 6 : 10 }
}

struct ReviewStatusBarLayout: Equatable {
    private struct Saved: Codable {
        let order: [String]
        let hidden: [String]
    }

    private(set) var order: [ReviewStatusBarItem]
    private var hidden: Set<ReviewStatusBarItem>

    init(window: ReviewWindow, data: Data = Data()) {
        let saved = try? JSONDecoder().decode(Saved.self, from: data)
        let savedOrder = (saved?.order ?? []).compactMap(ReviewStatusBarItem.init(rawValue:))
        var remaining = Set(window.statusBarItems)
        order = (savedOrder + window.statusBarItems).filter { remaining.remove($0) != nil }
        hidden = Set((saved?.hidden ?? []).compactMap(ReviewStatusBarItem.init(rawValue:))).intersection(order)
    }

    var data: Data {
        let saved = Saved(order: order.map(\.rawValue), hidden: order.filter(hidden.contains).map(\.rawValue))
        return (try? JSONEncoder().encode(saved)) ?? Data()
    }

    var visibleItems: [ReviewStatusBarItem] { order.filter { !hidden.contains($0) } }

    func isDefault(for window: ReviewWindow) -> Bool {
        hidden.isEmpty && order == window.statusBarItems
    }

    func isVisible(_ item: ReviewStatusBarItem) -> Bool { order.contains(item) && !hidden.contains(item) }

    mutating func setVisible(_ visible: Bool, for item: ReviewStatusBarItem) {
        guard order.contains(item) else { return }
        if visible { hidden.remove(item) }
        else { hidden.insert(item) }
    }

    mutating func move(_ items: [ReviewStatusBarItem], before target: ReviewStatusBarItem?) {
        _ = order.moveSidebarItems(items, before: target, by: \.self)
    }
}

struct ReviewFooter<Content: View>: View {
    let workspace: Workspace
    let window: ReviewWindow
    let height: CGFloat
    let showsViewControls: Bool
    @ViewBuilder let content: (ReviewStatusBarItem) -> Content
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage private var layoutData: Data
    @State private var isCustomizing = false
    @State private var emailRecord: ExportJobRecord?

    init(workspace: Workspace, window: ReviewWindow, height: CGFloat, showsViewControls: Bool,
         @ViewBuilder content: @escaping (ReviewStatusBarItem) -> Content) {
        self.workspace = workspace
        self.window = window
        self.height = height
        self.showsViewControls = showsViewControls
        self.content = content
        _layoutData = AppStorage(wrappedValue: Data(), window.statusBarLayoutKey, store: workspace.defaults)
    }

    private var layout: ReviewStatusBarLayout {
        get { ReviewStatusBarLayout(window: window, data: layoutData) }
        nonmutating set {
            if newValue != layout { layoutData = newValue.data }
        }
    }

    private var canCustomize: Bool { !workspace.hasReviewModal && !workspace.isQuitting }

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            Group {
                if isCustomizing {
                    ReviewStatusBarEditor(layout: Binding(get: { layout }, set: { layout = $0 }), window: window) {
                        isCustomizing = false
                    }
                } else if layout.isDefault(for: window) {
                    defaultRow
                } else {
                    HStack(spacing: 8) {
                        ForEach(layout.visibleItems) { item in
                            itemView(item)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 6)
            .padding(.trailing, 12)
            .frame(height: height)
            .contentShape(Rectangle())
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Status Bar")
            .accessibilityIdentifier("review-status-bar")
            .accessibilityActions {
                if !isCustomizing && canCustomize {
                    Button("Customize Status Bar…", action: customize)
                }
            }
            .contextMenu {
                if isCustomizing {
                    Button("Done Customizing Status Bar") { isCustomizing = false }
                } else {
                    Button("Customize Status Bar…", action: customize)
                        .disabled(!canCustomize)
                }
            }
            .onChange(of: canCustomize) { _, allowed in
                if !allowed { isCustomizing = false }
            }
            .sheet(item: $emailRecord) { record in
                if let link = record.finishedLink {
                    ExportEmailSheet(workflow: workspace.exports, record: record, link: link)
                }
            }
            .background(ReviewTheme.background(ReviewTheme.sidebar, in: colorScheme, light: .bar))
        }
    }

    // Keep the standard groups and their compression priorities when using the default layout.
    private var defaultRow: some View {
        HStack(spacing: 8) {
            itemView(.progress)
            statusMessage
            HStack(spacing: 10) {
                itemView(.folderPath)
                if showsViewControls {
                    HStack(spacing: window.statusBarControlSpacing) {
                        ForEach(window.statusBarControls) { item in
                            content(item)
                        }
                    }
                    .layoutPriority(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            itemView(.log)
        }
    }

    private func customize() {
        guard canCustomize else { return }
        isCustomizing = true
    }

    @ViewBuilder
    private func itemView(_ item: ReviewStatusBarItem) -> some View {
        switch item {
        case .progress:
            ReviewActivityControl(workspace: workspace, window: window, pane: .progress)
        case .statusMessages:
            HStack(spacing: 8) { statusMessage }
        case .folderPath:
            FolderBrowserNavigationBar(workspace: workspace, window: window, customizeStatusBar: customize)
        case .log:
            ReviewActivityControl(workspace: workspace, window: window, pane: .issues)
        default:
            content(item).layoutPriority(1)
        }
    }

    @ViewBuilder
    private var statusMessage: some View {
        if let status = workspace.reviewStatusMessage.text {
            Text(verbatim: status)
                .font(.caption)
                .foregroundStyle(ReviewTheme.secondaryText(in: colorScheme))
                .lineLimit(1)
                .help(status)
                .accessibilityIdentifier("reviewFooterStatusMessage")
            if let copy = workspace.exports.copiedStatus, status == copy.text {
                if copy.single, let record = workspace.exports.record(for: copy.job),
                   record.finishedLink != nil, record.draftStatus == nil, ExportEmailRequest.helper != nil {
                    Button("Draft Email…") { emailRecord = record }
                        .buttonStyle(.link).font(.caption)
                } else {
                    Button("Show in Log") { workspace.openJobLog(jobID: copy.job) }
                        .buttonStyle(.link).font(.caption)
                }
            }
        }
    }
}

private struct ReviewStatusBarEditor: View {
    @Binding var layout: ReviewStatusBarLayout
    let window: ReviewWindow
    let done: () -> Void

    var body: some View {
        let items = layout.visibleItems
        HStack(spacing: 8) {
            if items.isEmpty {
                Text("No items shown")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        ForEach(items) { item in
                            dragItem(item, among: items)
                        }
                        .reorderable()
                    }
                    .reorderContainer(for: ReviewStatusBarItem.self) { difference in
                        let target: ReviewStatusBarItem? = switch difference.destination.position {
                        case .before(let item): item
                        case .end: nil
                        }
                        layout.move(difference.sources, before: target)
                    }
                }
            }
            Menu("Show Items") {
                ForEach(layout.order) { item in
                    Toggle(item.title, isOn: Binding(
                        get: { layout.isVisible(item) },
                        set: { layout.setVisible($0, for: item) }
                    ))
                }
                Divider()
                Button("Restore Defaults") { layout = ReviewStatusBarLayout(window: window) }
            }
            .menuStyle(.borderlessButton)
            .help("Show or hide status bar items")
            Button("Done", action: done)
                .buttonStyle(.borderedProminent)
        }
        .font(.caption)
        .controlSize(.small)
        .onExitCommand(perform: done)
    }

    private func dragItem(_ item: ReviewStatusBarItem, among items: [ReviewStatusBarItem]) -> some View {
        let index = items.firstIndex(of: item)
        return Label(item.title, systemImage: "line.3.horizontal")
            .fixedSize()
            .padding(.horizontal, 7)
            .frame(height: 24)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle())
            .pointerStyle(.grabIdle)
            .help("Drag to reorder \(item.title)")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(item.title)
            .accessibilityActions {
                if let index, index > 0 {
                    Button("Move Earlier") { layout.move([item], before: items[index - 1]) }
                }
                if let index, index + 1 < items.count {
                    Button("Move Later") { layout.move([item], before: items.dropFirst(index + 2).first) }
                }
            }
    }
}
