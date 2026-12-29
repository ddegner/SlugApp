import FrameReviewCore
import SwiftUI

enum ReviewStatusBarItem: String, Identifiable {
    case progress, statusMessages, folderPath, alignmentDivider, thumbnailSize, photoCount
    case linkZoom, previewZoom, framePosition, log

    var id: Self { self }

    var title: String {
        switch self {
        case .progress: "Progress"
        case .statusMessages: "Status Messages"
        case .folderPath: "Folder Path"
        case .alignmentDivider: "Alignment Divider"
        case .thumbnailSize: "Thumbnail Size"
        case .photoCount: "Photos in View"
        case .linkZoom: "Link Zoom"
        case .previewZoom: "Zoom"
        case .framePosition: "Photo Position"
        case .log: "Issues and Log"
        }
    }
}

extension ReviewWindow {
    var statusBarLayoutKey: String { "reviewStatusBar.\(rawValue).layout" }

    fileprivate var optionalStatusBarItems: [ReviewStatusBarItem] {
        switch self {
        case .contactSheet:
            [.thumbnailSize, .photoCount]
        case .preview:
            [.linkZoom, .previewZoom, .framePosition]
        }
    }
}

struct ReviewStatusBarLayout: Equatable {
    private struct Saved: Codable {
        let order: [String]
        let hidden: [String]
    }

    private(set) var order: [ReviewStatusBarItem]
    private var hidden: Set<ReviewStatusBarItem>

    init(window: ReviewWindow, data: Data = Data()) {
        let left: [ReviewStatusBarItem] = [.progress, .folderPath]
        let extras = window.optionalStatusBarItems
        order = left + [.alignmentDivider, .statusMessages] + extras + [.log]
        hidden = Set(extras)

        guard let saved = try? JSONDecoder().decode(Saved.self, from: data) else { return }
        var remaining = Set(order)
        let savedOrder = saved.order.compactMap(ReviewStatusBarItem.init(rawValue:))
            .filter { remaining.remove($0) != nil }
        let savedHidden = Set(saved.hidden.compactMap(ReviewStatusBarItem.init(rawValue:)))
            .intersection(order).subtracting([.alignmentDivider])
        let previousDefault: [ReviewStatusBarItem] = [.progress, .statusMessages, .folderPath] + extras + [.log]
        if savedOrder == previousDefault && savedHidden.isEmpty { return }

        hidden = savedHidden.union(hidden.intersection(remaining))
        let needsDivider = !savedOrder.isEmpty && remaining.remove(.alignmentDivider) != nil
        order = savedOrder + order.filter { remaining.contains($0) }
        if needsDivider {
            // Keep the order of customized layouts from before the alignment divider.
            let lastLeft = order.lastIndex { left.contains($0) } ?? -1
            order.insert(.alignmentDivider, at: lastLeft + 1)
        }
    }

    var data: Data {
        let saved = Saved(order: order.map(\.rawValue), hidden: order.filter(hidden.contains).map(\.rawValue))
        return (try? JSONEncoder().encode(saved)) ?? Data()
    }

    var visibleItems: [ReviewStatusBarItem] { items(showWarning: false, showIssues: false) }

    func items(showWarning: Bool, showIssues: Bool) -> [ReviewStatusBarItem] {
        let items = order.filter { !hidden.contains($0) || (showWarning && $0 == .statusMessages) }
        return showIssues ? items.filter { $0 != .log } + [.log] : items
    }

    func isVisible(_ item: ReviewStatusBarItem) -> Bool { order.contains(item) && !hidden.contains(item) }

    mutating func setVisible(_ visible: Bool, for item: ReviewStatusBarItem) {
        guard item != .alignmentDivider, order.contains(item) else { return }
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
    @ViewBuilder let content: (ReviewStatusBarItem) -> Content
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage private var layoutData: Data
    @State private var cached: (data: Data, layout: ReviewStatusBarLayout)
    @State private var isCustomizing = false
    @State private var emailRecord: ExportJobRecord?

    init(workspace: Workspace, window: ReviewWindow, height: CGFloat,
         @ViewBuilder content: @escaping (ReviewStatusBarItem) -> Content) {
        self.workspace = workspace
        self.window = window
        self.height = height
        self.content = content
        _layoutData = AppStorage(wrappedValue: Data(), window.statusBarLayoutKey, store: workspace.defaults)
        let initialData = workspace.defaults.data(forKey: window.statusBarLayoutKey) ?? Data()
        _cached = State(initialValue: (initialData, ReviewStatusBarLayout(window: window, data: initialData)))
    }

    private var layoutBinding: Binding<ReviewStatusBarLayout> {
        Binding(
            get: { cached.layout },
            set: { next in
                guard next != cached.layout else { return }
                let encoded = next.data
                cached = (encoded, next)
                if layoutData != encoded { layoutData = encoded }
            }
        )
    }

    private var canCustomize: Bool { !workspace.hasReviewModal && !workspace.isQuitting }

    var body: some View {
        let warning = workspace.reviewWarning(in: window)
        if window == .preview && workspace.activeTab?.mode == .survey {
            // Light Table normally hides the bar. Reserve space only for an active warning.
            if let warning {
                ReviewWarningText(workspace: workspace, window: window, warning: warning)
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity, minHeight: height, alignment: .trailing)
                    .background(ReviewTheme.sidebarBackground(in: colorScheme))
                    .accessibilityIdentifier("review-status-bar")
            }
        } else {
            bar(warning: warning)
        }
    }

    private func bar(warning: ReviewWarning?) -> some View {
        VStack(spacing: 0) {
            Divider()
            Group {
                if isCustomizing {
                    ReviewStatusBarEditor(layout: layoutBinding, window: window) {
                        isCustomizing = false
                    }
                } else {
                    HStack(spacing: 8) {
                        let items = cached.layout.items(showWarning: warning != nil, showIssues: workspace.reviewActivity.issueCount > 0)
                        ForEach(items) { item in
                            itemView(item, warning: warning)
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
            .onChange(of: layoutData, initial: true) { _, data in
                guard data != cached.data else { return }
                cached = (data, ReviewStatusBarLayout(window: window, data: data))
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

    private func customize() {
        guard canCustomize else { return }
        isCustomizing = true
    }

    @ViewBuilder
    private func itemView(_ item: ReviewStatusBarItem, warning: ReviewWarning?) -> some View {
        switch item {
        case .progress:
            ReviewActivityControl(workspace: workspace, window: window, pane: .progress)
        case .statusMessages:
            if let warning {
                ReviewWarningText(workspace: workspace, window: window, warning: warning)
                    .layoutPriority(1)
            } else {
                HStack(spacing: 8) { statusMessage }
            }
        case .folderPath:
            FolderBrowserNavigationBar(workspace: workspace, window: window, customizeStatusBar: customize)
                .reviewWindowControl()
        case .alignmentDivider:
            Spacer(minLength: 0)
        case .log:
            ReviewActivityControl(workspace: workspace, window: window, pane: .issues)
        default:
            content(item).reviewWindowControl().layoutPriority(1)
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
            Menu("Show Items") {
                ForEach(layout.order.filter { $0 != .alignmentDivider }) { item in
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
        let divider = item == .alignmentDivider
        return Group {
            if divider {
                HStack(spacing: 4) {
                    Label("Left", systemImage: "arrow.left")
                    Rectangle().fill(.secondary.opacity(0.5)).frame(width: 1, height: 13)
                    Text("Right")
                    Image(systemName: "arrow.right")
                }
                .foregroundStyle(.secondary)
            } else {
                Label(item.title, systemImage: "line.3.horizontal")
            }
        }
            .fixedSize()
            .padding(.horizontal, 7)
            .frame(height: 24)
            .background(.quaternary.opacity(divider ? 0.5 : 1), in: RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle())
            .pointerStyle(.grabIdle)
            .help(divider ? "Items on each side align with that edge of the window." : "Drag to reorder \(item.title)")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(item.title)
            .accessibilityHint(divider ? "Items before the divider align left. Items after it align right." : "")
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
