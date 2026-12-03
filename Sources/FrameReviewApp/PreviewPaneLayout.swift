import SwiftUI

/// Four stable children; changing filmstrip orientation only changes their placement.
struct PreviewPaneLayout: Layout {
    let configuration: ReviewSplitConfiguration

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions(by: CGSize(width: 1160, height: 800))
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

struct PreviewPanes<Folders: View, Canvas: View, Details: View, Filmstrip: View>: View {
    let configuration: ReviewSplitConfiguration
    let presentation: ReviewSplitPresentation
    @ViewBuilder let folders: () -> Folders
    @ViewBuilder let canvas: () -> Canvas
    @ViewBuilder let details: () -> Details
    @ViewBuilder let filmstrip: () -> Filmstrip
    let sizeChanged: (ReviewResizablePane, CGFloat) -> Void
    @State private var adjustments: [ReviewResizablePane: CGFloat] = [:]

    private var adjusted: ReviewSplitConfiguration {
        var value = configuration
        if let size = adjustments[.folders] { value.folders = size }
        if let size = adjustments[.details] { value.details = size }
        if let size = adjustments[configuration.filmstripPane] { value.filmstrip = size }
        return value
    }

    var body: some View {
        GeometryReader { geometry in
            let layout = PreviewPaneLayout(configuration: adjusted)
            let sizes = adjusted.resolve(in: geometry.size, divider: 1)
            layout {
                folders().modifier(PaneVisibility(visible: sizes[.folders] != nil))
                canvas()
                details().modifier(PaneVisibility(visible: sizes[.details] != nil))
                filmstrip().modifier(PaneVisibility(visible: sizes[adjusted.filmstripPane] != nil))
            }
            .overlay {
                ForEach(
                    [ReviewResizablePane.folders, .details, .filmstripLeft, .filmstripBottom], id: \.self
                ) { pane in
                    if let size = sizes[pane] {
                        let rect = layout.divider(for: pane, in: geometry.size)
                        let target = layout.dividerHitArea(for: pane, in: geometry.size)
                        PreviewDivider(
                            pane: pane, extent: size, changed: { adjustments[pane] = $0 },
                            ended: { value in
                                sizeChanged(pane, value)
                                adjustments[pane] = nil
                                presentation.isResizing = false
                            }, began: { presentation.isResizing = true }
                        )
                        .frame(width: target.width, height: target.height)
                        .position(x: rect.midX, y: rect.midY)
                    }
                }
            }
            .onChange(of: Set(sizes.keys), initial: true) { _, visible in presentation.visible = visible }
        }
        .environment(\.reviewSplitIsResizing, presentation.isResizing)
        .onDisappear {
            adjustments.removeAll()
            presentation.isResizing = false
        }
    }
}

private struct PaneVisibility: ViewModifier {
    let visible: Bool
    func body(content: Content) -> some View {
        content.clipped().opacity(visible ? 1 : 0).allowsHitTesting(visible).accessibilityHidden(
            !visible
        )
        .environment(\.reviewPaneIsVisible, visible)
    }
}

private struct PreviewDivider: View {
    let pane: ReviewResizablePane
    let extent: CGFloat
    let changed: (CGFloat) -> Void
    let ended: (CGFloat) -> Void
    let began: () -> Void
    @State private var start: CGFloat?
    private var horizontal: Bool { pane == .filmstripBottom }

    var body: some View {
        Color.clear
            .overlay {
                Rectangle().fill(.separator).frame(
                    width: horizontal ? nil : 1, height: horizontal ? 1 : nil)
            }
            .contentShape(Rectangle())
            .pointerStyle(horizontal ? .rowResize : .columnResize)
            .gesture(
                DragGesture(minimumDistance: 0).onChanged { value in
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
