import AppKit
import FrameReviewCore
import SwiftUI

extension Workspace {
    func openPhotosInPreview(_ captures: [PhotoCapture], lease: FolderLease) {
        guard !captures.isEmpty,
              let application = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Preview") else {
            return
        }
        NSWorkspace.shared.open(
            captures.map { $0.raster?.url ?? $0.primary.url }, withApplicationAt: application,
            configuration: .init()
        ) { _, _ in withExtendedLifetime(lease) {} }
    }

    func revealPhotos(_ captures: [PhotoCapture]) {
        guard !captures.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(captures.map { $0.primary.url })
    }

    func sharePhotos(_ captures: [PhotoCapture], from view: NSView? = nil) {
        guard let view = view ?? previewWindow?.contentView, !captures.isEmpty else { return }
        let point = view.convert(view.window?.mouseLocationOutsideOfEventStream ?? .zero, from: nil)
        NSSharingServicePicker(items: captures.map { $0.raster?.url ?? $0.primary.url })
            .show(relativeTo: CGRect(origin: point, size: .zero), of: view, preferredEdge: .minY)
    }
}

/// SwiftUI owns the gesture. AppKit hands off original URLs because SwiftUI's transferable
/// file drags stage copies, which would change open-in-place and internal move behavior.
struct PreviewOutgoingDrag: ViewModifier {
    let workspace: Workspace
    let capture: PhotoCapture?
    let enabled: Bool
    var image: CGImage? = nil
    @State private var source = PreviewFileDragSource()

    func body(content: Content) -> some View {
        content
            .background { PreviewFileDragAnchor(source: source).allowsHitTesting(false).accessibilityHidden(true) }
            .simultaneousGesture(
                DragGesture(minimumDistance: 5).onChanged { _ in
                    guard enabled, let capture else { return }
                    source.begin(workspace: workspace, capture: capture, image: image)
                })
    }
}

@MainActor
private final class PreviewFileDragSource {
    weak var view: NSView?
    private let drag = ReviewPhotoDrag()

    func begin(workspace: Workspace, capture: PhotoCapture, image: CGImage?) {
        guard let view, let window = view.window, let event = NSApp.currentEvent,
            event.type == .leftMouseDragged, event.window === window,
            workspace.permitsReviewInteraction(in: window), let tab = workspace.activeTab,
            tab.byID[capture.id] == capture
        else { return }
        drag.begin(
            from: view, event: event, grabbed: capture, captures: workspace.capturesForDragging(capture), lease: tab.lease,
            image: image.map { NSImage(cgImage: $0, size: .zero) })
    }
}

private struct PreviewFileDragAnchor: NSViewRepresentable {
    let source: PreviewFileDragSource
    func makeNSView(context: Context) -> Anchor {
        let view = Anchor()
        source.view = view
        return view
    }
    func updateNSView(_ view: Anchor, context: Context) { source.view = view }
    final class Anchor: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
