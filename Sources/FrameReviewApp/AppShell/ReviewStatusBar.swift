import AppKit
import FrameReviewCore
import SwiftUI

enum ReviewStatusBarItem: String, Identifiable {
    case progress, statusMessages, folderPath, alignmentDivider, thumbnailSize, photoCount
    case linkZoom, previewZoom, framePosition, log
    case tagFilter, ratingFilter, colorFilter

    static let filters: [Self] = [.tagFilter, .ratingFilter, .colorFilter]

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
        case .tagFilter: ReviewToolbarFilter.tag.title
        case .ratingFilter: ReviewToolbarFilter.stars.title
        case .colorFilter: ReviewToolbarFilter.colors.title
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
        let filters = ReviewStatusBarItem.filters
        order = left + [.alignmentDivider, .statusMessages] + extras + filters + [.log]
        hidden = Set(extras + filters)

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
        // Offer the new groups just before the Log in existing layouts, too.
        if remaining.isSuperset(of: filters) { move(filters, before: .log) }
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

    var showsAllFilters: Bool {
        get { ReviewStatusBarItem.filters.allSatisfy(isVisible) }
        set {
            for item in ReviewStatusBarItem.filters { setVisible(newValue, for: item) }
        }
    }

    mutating func move(_ items: [ReviewStatusBarItem], before target: ReviewStatusBarItem?) {
        _ = order.moveSidebarItems(items, before: target, by: \.self)
    }
}

extension FocusedValues {
    @Entry var isCustomizingStatusBar: Binding<Bool>?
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

    private var canCustomize: Bool { !workspace.reviewInteractionBlocked }

    var body: some View {
        let warning = workspace.reviewWarning(in: window)
        if window == .preview && workspace.activeTab?.mode == .survey {
            // Light Table normally hides the bar. Reserve space only for an active warning.
            if let warning {
                ReviewWarningText(workspace: workspace, window: window, warning: warning)
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity, minHeight: height, alignment: .trailing)
                    .background { ReviewBarBackground() }
                    .accessibilityIdentifier("review-status-bar")
            }
        } else {
            bar(warning: warning)
        }
    }

    private func bar(warning: ReviewWarning?) -> some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 8) {
                let items = cached.layout.items(showWarning: warning != nil, showIssues: workspace.reviewActivity.issueCount > 0)
                ForEach(items) { item in
                    itemView(item, warning: warning)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 6)
            .padding(.trailing, 12)
            .frame(height: height)
            .contentShape(Rectangle())
            .focusedSceneValue(\.isCustomizingStatusBar, canCustomize ? $isCustomizing : nil)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Status Bar")
            .accessibilityIdentifier("review-status-bar")
            .accessibilityActions {
                if !isCustomizing && canCustomize {
                    Button("Customize Status Bar…", action: customize)
                }
            }
            .contextMenu { customizationMenu }
            .popover(isPresented: $isCustomizing, arrowEdge: .bottom) {
                ReviewStatusBarEditor(layout: layoutBinding, window: window, owner: workspace.reviewWindow(for: window))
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
            .background { ReviewBarBackground() }
        }
    }

    @ViewBuilder
    private var customizationMenu: some View {
        ForEach(cached.layout.order.filter { $0 != .alignmentDivider }) { item in
            ReviewStatusBarToggle(item: item, layout: layoutBinding)
                .disabled(!canCustomize)
        }
        Divider()
        Button(cached.layout.showsAllFilters ? "Hide All Filters" : "Show All Filters") {
            layoutBinding.wrappedValue.showsAllFilters.toggle()
        }
        .disabled(!canCustomize)
        Button("Customize Status Bar…", action: customize)
            .disabled(!canCustomize)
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
        case .tagFilter: filterControl(.tag)
        case .ratingFilter: filterControl(.stars)
        case .colorFilter: filterControl(.colors)
        case .log:
            ReviewActivityControl(workspace: workspace, window: window, pane: .issues)
        default:
            content(item).reviewWindowControl().layoutPriority(1)
        }
    }

    private func filterControl(_ filter: ReviewToolbarFilter) -> some View {
        ReviewToolbarFilterControl(filter: filter, workspace: workspace, inStatusBar: true)
            .modifier(ReviewToolbarInk())
            .environment(\.reviewToolbarSize, .small)
            .layoutPriority(1)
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

private struct ReviewStatusBarToggle: View {
    let item: ReviewStatusBarItem
    @Binding var layout: ReviewStatusBarLayout

    var body: some View {
        Toggle(item.title, isOn: Binding(
            get: { layout.isVisible(item) },
            set: { layout.setVisible($0, for: item) }
        ))
    }
}

private struct ReviewStatusBarEditor: View {
    @Binding var layout: ReviewStatusBarLayout
    let window: ReviewWindow
    let owner: NSWindow?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let items = layout.order
        let defaults = ReviewStatusBarLayout(window: window)
        let rowHeight: CGFloat = 24
        ReviewPopoverSurface(owner: owner, width: 280) { cap in
            Text("Status Bar").font(.headline)
            List {
                ForEach(items) { item in
                    row(item, among: items)
                }
                .onMove { offsets, destination in
                    layout.move(offsets.map { items[$0] }, before: items.dropFirst(destination).first)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .environment(\.defaultMinListRowHeight, rowHeight)
            .frame(height: min(cap, CGFloat(items.count) * rowHeight + 6))
            HStack {
                Button("Restore Defaults") { layout = defaults }
                    .disabled(layout == defaults)
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("review-status-bar-editor")
        .onExitCommand { dismiss() }
    }

    private func row(_ item: ReviewStatusBarItem, among items: [ReviewStatusBarItem]) -> some View {
        let index = items.firstIndex(of: item)
        return HStack {
            if item == .alignmentDivider {
                HStack(spacing: 6) {
                    Label("Left", systemImage: "arrow.up")
                    Divider().frame(height: 12)
                    Label("Right", systemImage: "arrow.down")
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(item.title)
                .accessibilityHint("Items above the divider align left. Items below it align right.")
            } else {
                ReviewStatusBarToggle(item: item, layout: $layout).toggleStyle(.checkbox)
            }
            Spacer()
            Image(systemName: "line.3.horizontal")
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
        .contentShape(Rectangle())
        .help("Drag to reorder \(item.title)")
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
