import SwiftUI

/// Reflows the same editor views, preserving their native text responders and local state.
struct InspectorFieldLayout: Layout {
    var minimumColumnWidth: CGFloat = 240
    var horizontalSpacing: CGFloat = 12
    var verticalSpacing: CGFloat = 8

    func columnCount(for width: CGFloat) -> Int {
        width >= minimumColumnWidth * 2 + horizontalSpacing ? 2 : 1
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? minimumColumnWidth
        let frames = frames(width: width, subviews: subviews)
        return CGSize(width: width, height: frames.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let frames = frames(width: bounds.width, subviews: subviews)
        for (view, frame) in zip(subviews, frames) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                       anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }

    private func frames(width: CGFloat, subviews: Subviews) -> [CGRect] {
        let columns = columnCount(for: width)
        let columnWidth = max(0, (width - CGFloat(columns - 1) * horizontalSpacing) / CGFloat(columns))
        var frames: [CGRect] = []
        var y: CGFloat = 0
        for start in stride(from: 0, to: subviews.count, by: columns) {
            let end = min(start + columns, subviews.count)
            let sizes = (start..<end).map { subviews[$0].sizeThatFits(ProposedViewSize(width: columnWidth, height: nil)) }
            let rowHeight = sizes.map(\.height).max() ?? 0
            for (column, size) in sizes.enumerated() {
                frames.append(CGRect(x: CGFloat(column) * (columnWidth + horizontalSpacing), y: y,
                                     width: columnWidth, height: size.height))
            }
            y += rowHeight + verticalSpacing
        }
        return frames
    }
}
