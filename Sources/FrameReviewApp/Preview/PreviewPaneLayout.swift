import SwiftUI


/// Stable pane children; changing filmstrip orientation or visibility only changes placement.
struct ReviewPaneLayout: Layout {
    let configuration: ReviewSplitConfiguration

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions(
            by: configuration.isPreview ? CGSize(width: 1160, height: 800) : CGSize(width: 1380, height: 880)
        )
    }

    func placeSubviews(
        in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
    ) {
        let frames = frames(in: bounds.size)
        for (index, view) in subviews.enumerated() where index < frames.count {
            let frame = frames[index].offsetBy(dx: bounds.minX, dy: bounds.minY)
            view.place(at: frame.origin, anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }

    func frames(in size: CGSize) -> [CGRect] {
        let sizes = configuration.resolve(in: size, divider: 1)
        let folders = sizes[.folders] ?? 0
        let details = sizes[.details] ?? 0
        let x = folders > 0 ? folders + 1 : 0
        let right = details > 0 ? details + 1 : 0
        let middle = max(0, size.width - x - right)
        let left = sizes[.filmstripLeft] ?? 0
        let bottom = sizes[.filmstripBottom] ?? 0
        let canvasX = x + (left > 0 ? left + 1 : 0)
        let canvasHeight = max(0, size.height - (bottom > 0 ? bottom + 1 : 0))
        return [
            CGRect(x: 0, y: 0, width: folders, height: size.height),
            CGRect(
                x: canvasX, y: 0, width: max(0, middle - (left > 0 ? left + 1 : 0)), height: canvasHeight),
            CGRect(x: size.width - details, y: 0, width: details, height: size.height),
            configuration.position == .left
                ? CGRect(x: x, y: 0, width: left, height: size.height)
                : CGRect(x: x, y: size.height - bottom, width: middle, height: bottom),
        ]
    }

    func divider(for pane: ReviewResizablePane, in size: CGSize) -> CGRect {
        let frames = frames(in: size)
        switch pane {
        case .folders: return CGRect(x: frames[0].maxX, y: 0, width: 1, height: size.height)
        case .details: return CGRect(x: frames[2].minX - 1, y: 0, width: 1, height: size.height)
        case .filmstripLeft: return CGRect(x: frames[3].maxX, y: 0, width: 1, height: size.height)
        case .filmstripBottom:
            return CGRect(x: frames[3].minX, y: frames[3].minY - 1, width: frames[3].width, height: 1)
        }
    }

    func dividerHitArea(for pane: ReviewResizablePane, in size: CGSize) -> CGRect {
        divider(for: pane, in: size).insetBy(
            dx: pane == .filmstripBottom ? 0 : -5,
            dy: pane == .filmstripBottom ? -5 : 0)
    }
}

struct ReviewPanes<Folders: View, Canvas: View, Details: View, Filmstrip: View>: View {
    private struct LayoutSnapshot: Equatable {
        let presentation: ObjectIdentifier
        let visible: Set<ReviewResizablePane>
        let folders: CGRect
        let details: CGRect
        let size: CGSize

        var framesByPane: [ReviewResizablePane: CGRect] {
            var result: [ReviewResizablePane: CGRect] = [:]
            if visible.contains(.folders) { result[.folders] = folders }
            if visible.contains(.details) { result[.details] = details }
            return result
        }
    }

    let configuration: ReviewSplitConfiguration
    let presentation: ReviewSplitPresentation
    @ViewBuilder let folders: () -> Folders
    @ViewBuilder let canvas: () -> Canvas
    @ViewBuilder let details: () -> Details
    @ViewBuilder let filmstrip: () -> Filmstrip
    var onHidePanes: ((Set<ReviewResizablePane>, [ReviewResizablePane: CGRect], CGSize) -> Void)? = nil
    let sizeChanged: (ReviewResizablePane, CGFloat) -> Void
    @State private var adjustments: [ReviewResizablePane: CGFloat] = [:]
    @State private var previousVisible: Set<ReviewResizablePane> = []
    @State private var previousFrames: [ReviewResizablePane: CGRect] = [:]
    @FocusState private var foldersFocused: Bool
    @Environment(\.reviewPalette) private var palette

    private var adjusted: ReviewSplitConfiguration {
        var value = configuration
        if let size = adjustments[.folders] { value.folders = size }
        if let size = adjustments[.details] { value.details = size }
        if let size = adjustments[configuration.filmstripPane] { value.filmstrip = size }
        return value
    }

    var body: some View {
        GeometryReader { geometry in
            let layout = ReviewPaneLayout(configuration: adjusted)
            let sizes = adjusted.resolve(in: geometry.size, divider: 1)
            let frames = layout.frames(in: geometry.size)
            let visibleSet = Set(sizes.keys)
            let snapshot = LayoutSnapshot(
                presentation: ObjectIdentifier(presentation), visible: visibleSet,
                folders: frames[0], details: frames[2], size: geometry.size
            )
            let paneEnvironmentVisible: (ReviewResizablePane) -> Bool = { pane in
                onHidePanes != nil ? presentation.visible.contains(pane) : sizes[pane] != nil
            }
            layout {
                ReviewPaneSlot { folders().focused($foldersFocused) }
                    .foregroundStyle(palette.secondary)
                    .background { ReviewSidebarBackground(edge: .trailing) }
                    .modifier(PaneVisibility(
                        visible: sizes[.folders] != nil,
                        environmentVisible: paneEnvironmentVisible(.folders)
                    ))
                ReviewPaneSlot { canvas() }
                    .environment(\.reviewPhotosSubdued, foldersFocused)
                ReviewPaneSlot { details() }
                    .foregroundStyle(palette.secondary)
                    .background { ReviewSidebarBackground(edge: .leading) }
                    .modifier(PaneVisibility(
                        visible: sizes[.details] != nil,
                        environmentVisible: paneEnvironmentVisible(.details)
                    ))
                if Filmstrip.self != EmptyView.self {
                    ReviewPaneSlot { filmstrip() }
                        .environment(\.reviewPhotosSubdued, foldersFocused)
                        .modifier(PaneVisibility(
                            visible: sizes[adjusted.filmstripPane] != nil,
                            environmentVisible: paneEnvironmentVisible(adjusted.filmstripPane)
                        ))
                }
            }
            .overlay {
                ForEach(
                    [ReviewResizablePane.folders, .details, .filmstripLeft, .filmstripBottom], id: \.self
                ) { pane in
                    if let size = sizes[pane] {
                        let rect = layout.divider(for: pane, in: geometry.size)
                        let target = layout.dividerHitArea(for: pane, in: geometry.size)
                        ReviewDivider(
                            pane: pane, extent: size, changed: { adjustments[pane] = $0 },
                            ended: { value in
                                let resolved = adjusted.resolvedExtent(
                                    for: pane, requested: value, in: geometry.size, divider: 1
                                )
                                sizeChanged(pane, resolved)
                                adjustments[pane] = nil
                                presentation.isResizing = false
                            }, began: { presentation.isResizing = true }
                        )
                        .frame(width: target.width, height: target.height)
                        .position(x: rect.midX, y: rect.midY)
                    }
                }
            }
            .onChange(of: snapshot, initial: true) { _, current in
                let hidden = previousVisible.subtracting(current.visible)
                if !hidden.isEmpty {
                    onHidePanes?(hidden, previousFrames, current.size)
                }
                previousVisible = current.visible
                previousFrames = current.framesByPane
                if presentation.visible != current.visible {
                    presentation.visible = current.visible
                }
            }
        }
        .environment(\.reviewSplitIsResizing, presentation.isResizing)
        .onDisappear {
            adjustments.removeAll()
            presentation.isResizing = false
        }
    }
}

/// Each logical pane always contributes one layout child, even when its content is conditional.
/// Removing Details must not move the filmstrip into the Details slot.
private struct ReviewPaneSlot<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View {
        ZStack {
            Color.clear.allowsHitTesting(false)
            content()
        }
    }
}

extension ReviewPanes where Filmstrip == EmptyView {
    init(
        configuration: ReviewSplitConfiguration,
        presentation: ReviewSplitPresentation,
        @ViewBuilder folders: @escaping () -> Folders,
        @ViewBuilder canvas: @escaping () -> Canvas,
        @ViewBuilder details: @escaping () -> Details,
        onHidePanes: ((Set<ReviewResizablePane>, [ReviewResizablePane: CGRect], CGSize) -> Void)? = nil,
        sizeChanged: @escaping (ReviewResizablePane, CGFloat) -> Void
    ) {
        self.init(
            configuration: configuration, presentation: presentation,
            folders: folders, canvas: canvas, details: details,
            filmstrip: { EmptyView() }, onHidePanes: onHidePanes, sizeChanged: sizeChanged
        )
    }
}

private struct PaneVisibility: ViewModifier {
    let visible: Bool
    let environmentVisible: Bool

    func body(content: Content) -> some View {
        content.clipped().opacity(visible ? 1 : 0).allowsHitTesting(visible).accessibilityHidden(
            !visible
        )
        .environment(\.reviewPaneIsVisible, environmentVisible)
    }
}

private struct ReviewDivider: View {
    let pane: ReviewResizablePane
    let extent: CGFloat
    let changed: (CGFloat) -> Void
    let ended: (CGFloat) -> Void
    let began: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @State private var start: CGFloat?
    private var horizontal: Bool { pane == .filmstripBottom }

    var body: some View {
        Color.clear
            .overlay {
                Rectangle()
                    .fill(ReviewTheme.background(ReviewTheme.divider, in: colorScheme, light: .separator))
                    .frame(width: horizontal ? nil : 1, height: horizontal ? 1 : nil)
            }
            .contentShape(Rectangle())
            .pointerStyle(horizontal ? .rowResize : .columnResize)
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .global).onChanged { value in
                    if start == nil {
                        start = extent
                        began()
                    }
                    changed(size(for: value.translation))
                }.onEnded { value in
                    ended(size(for: value.translation))
                    start = nil
                }
            )
            .accessibilityElement()
            .accessibilityLabel(
                pane == .folders
                    ? "Folders divider" : pane == .details ? "Details divider" : "Filmstrip divider"
            )
            .accessibilityValue("\(Int(extent)) points")
            .accessibilityAdjustableAction { direction in
                ended(pane.clamped(extent + (direction == .increment ? 10 : -10)))
            }
    }

    private func size(for translation: CGSize) -> CGFloat {
        let delta =
            horizontal ? -translation.height : pane == .details ? -translation.width : translation.width
        return pane.clamped((start ?? extent) + delta)
    }
}

struct ReviewDetailsPane: View {
    let workspace: Workspace
    let window: ReviewWindow
    var coalescesBackgroundPresentation = false
    @Environment(\.reviewPaneIsVisible) private var isVisible

    var body: some View {
        Color.clear
            .overlay(alignment: .topLeading) {
                if isVisible, workspace.windowRouter.isPresented(window) {
                    let mode = workspace.reviewMode(for: window)
                    if workspace.batchEditor.window == window {
                        TemplateEditor(workspace: workspace, mode: mode)
                    } else if let tab = workspace.activeTab, tab.canReviewPhotos {
                        MetadataInspector(workspace: workspace, tab: tab, surfaceMode: mode,
                                          coalescesBackgroundPresentation: coalescesBackgroundPresentation)
                            .id(window == .preview ? tab.id : nil)
                    }
                }
            }
    }
}
